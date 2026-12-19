import Foundation

enum Endpoint {
    case occupied, unavailable, uncertain

    static func probe(curl: String) -> Endpoint {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: curl)
        task.arguments = (curl == "/usr/bin/env" ? ["curl"] : []) +
            ["-q", "-s", "--noproxy", "*", "--max-time", "2", "http://\(LaunchCore.host):\(LaunchCore.port)/health"]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        do { try task.run(); task.waitUntilExit() } catch { return .uncertain }
        guard task.terminationReason == .exit else { return .uncertain }
        switch task.terminationStatus {
        case 0: return .occupied
        case 7: return .unavailable
        default: return .uncertain
        }
    }
}

// Confined to one caller (the menu's main thread or the supervisor loop).
// Never hand this PID to Foundation.Process or a second waiter. With normal
// SIGCHLD semantics an exit between waitpid and kill leaves a zombie, not a
// reusable PID. Even an unexpected wait error permanently revokes authority.
final class OwnedChild {
    private(set) var pid: pid_t = 0
    private(set) var reaped = false
    private(set) var stopping = false

    init(_ plan: LaunchPlan) throws {
        var action = sigaction()
        guard sigaction(SIGCHLD, nil, &action) == 0,
              action.__sigaction_u.__sa_handler == nil, action.sa_flags & SA_NOCLDWAIT == 0 else {
            throw LaunchFailure("Cannot exclusively wait for server")
        }
        var argv = ([plan.executable] + plan.arguments).map { strdup($0) }
        defer { argv.forEach { free($0) } }
        guard !argv.contains(nil) else { throw LaunchFailure("Cannot allocate server arguments") }
        argv.append(nil)
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw LaunchFailure("Cannot prepare server") }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn(&pid, plan.executable, &actions, nil, &argv, environ) == 0, pid > 0 else {
            throw LaunchFailure("Cannot spawn \(plan.executable)")
        }
    }

    var running: Bool {
        guard pid > 0 else { return false }
        var status: Int32 = 0
        var result: pid_t
        repeat { result = waitpid(pid, &status, WNOHANG) } while result == -1 && errno == EINTR
        if result == 0 { return true }
        reaped = result == pid && (status & 0x7f) != 0x7f
        pid = 0
        return false
    }

    func requestStop() throws {
        guard !stopping, running, kill(pid, SIGTERM) == 0 else { throw LaunchFailure("Cannot stop owned server") }
        stopping = true
    }
}
