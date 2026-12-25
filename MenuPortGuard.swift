import Foundation

// GUI only. The guard holds the *same* listening socket, not a new bind. Its
// only input is a private pipe; it never accepts on the listener.
final class MenuPortGuard {
    private static let option = "--private-menu-port-guard"
    private static let heldFD: Int32 = 3, commandFD: Int32 = 4, readyFD: Int32 = 5
    private static let ready: UInt8 = 0x52, release: UInt8 = 0x4c
    private static func failure(_ step: String, code: Int32? = nil) -> LaunchFailure {
        let message = "Could not establish the passive loopback reservation"
        #if MENU_TEST
        return LaunchFailure("\(message): \(step)" + (code.map { " (errno \($0))" } ?? ""))
        #else
        return LaunchFailure(message)
        #endif
    }
    private let pid: pid_t
    private var control: Int32

    private init(pid: pid_t, control: Int32) {
        self.pid = pid
        self.control = control
    }

    static func reserve() throws -> (Int32, Bind, MenuPortGuard) {
        // Darwin pipe()/socket() need a separate CLOEXEC step. Serialize just
        // descriptor creation with the GUI's main-thread backend spawn. Fixed
        // tools and the guard itself already use CLOEXEC_DEFAULT.
        let (fd, endpoint, commands, readiness) = try DispatchQueue.main.sync {
            let (fd, endpoint) = try SocketAddress.reserveLoopback()
            do {
                let (commands, readiness) = try pipes()
                return (fd, endpoint, commands, readiness)
            } catch {
                close(fd)
                throw error
            }
        }
        do {
            return (fd, endpoint, try start(holding: fd, target: String(endpoint.port), commands: commands, readiness: readiness))
        } catch {
            close(fd)
            throw error
        }
    }

    private static func makePipe() throws -> [Int32] {
        var ends = [Int32](repeating: -1, count: 2)
        guard pipe(&ends) == 0 else { throw failure("pipe", code: errno) }
        do {
            for fd in ends {
                guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { throw failure("pipe CLOEXEC", code: errno) }
            }
            guard fcntl(ends[1], F_SETNOSIGPIPE, 1) == 0 else { throw failure("pipe NOSIGPIPE", code: errno) }
        } catch {
            ends.forEach { close($0) }
            throw error
        }
        return ends
    }

    private static func pipes() throws -> ([Int32], [Int32]) {
        let commands = try makePipe()
        do { return (commands, try makePipe()) }
        catch {
            commands.forEach { close($0) }
            throw error
        }
    }

    // Consumes both pipes, leaving only the control writer in the returned guard.
    private static func start(holding fd: Int32, target: String, commands: [Int32], readiness: [Int32]) throws -> MenuPortGuard {
        var inherited = [commands[0], readiness[1]]
        defer { inherited.forEach { close($0) }; close(readiness[0]) }
        var writer = commands[1]
        defer { if writer >= 0 { close(writer) } }
        var action = sigaction()
        // Reject dispositions that discard exit status. A handler is allowed;
        // if it takes this child's status, the bounded wait cannot prove release.
        guard sigaction(SIGCHLD, nil, &action) == 0 else { throw failure("inspect SIGCHLD", code: errno) }
        guard action.sa_flags & SA_NOCLDWAIT == 0,
              unsafeBitCast(action.__sigaction_u.__sa_handler, to: UInt.self) != unsafeBitCast(SIG_IGN, to: UInt.self)
        else { throw failure("SIGCHLD discards child status") }
        guard let path = Bundle.main.executableURL?.path else { throw failure("resolve guard executable") }
        var actions: posix_spawn_file_actions_t?, attrs: posix_spawnattr_t?
        try checkSpawn(posix_spawn_file_actions_init(&actions), "initialize spawn actions")
        defer { posix_spawn_file_actions_destroy(&actions) }
        try checkSpawn(posix_spawnattr_init(&attrs), "initialize spawn attributes")
        defer { posix_spawnattr_destroy(&attrs) }
        for (source, dest) in [(fd, heldFD), (commands[0], commandFD), (readiness[1], readyFD)] {
            // Avoid cross-clobbering a source in the ordered spawn actions.
            let duplicate = fcntl(source, F_DUPFD_CLOEXEC, readyFD + 1)
            guard duplicate >= 0 else { throw failure("duplicate inherited descriptor", code: errno) }
            inherited.append(duplicate)
            try checkSpawn(posix_spawn_file_actions_adddup2(&actions, duplicate, dest), "add spawn descriptor action")
        }
        var mask = sigset_t()
        sigemptyset(&mask)
        var flags = POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK
        #if MENU_TEST
        // Keep the pipe fixture inside the sandbox watchdog's process group.
        if target != "fixture" { flags |= POSIX_SPAWN_SETSID }
        #else
        // The reservation must outlive ordinary GUI exit, independently of its session.
        flags |= POSIX_SPAWN_SETSID
        #endif
        var argv: [UnsafeMutablePointer<CChar>?] = []
        defer { argv.forEach { free($0) } }
        for value in [path, option, target] {
            guard let copy = strdup(value) else { throw failure("allocate spawn argument", code: errno) }
            argv.append(copy)
        }
        argv.append(nil)
        var env: [UnsafeMutablePointer<CChar>?] = [nil]
        var pid: pid_t = 0
        try checkSpawn(posix_spawnattr_setflags(&attrs, Int16(bitPattern: UInt16(flags))), "set spawn flags")
        try checkSpawn(posix_spawnattr_setsigmask(&attrs, &mask), "set spawn signal mask")
        try checkSpawn(posix_spawn(&pid, path, &actions, &attrs, &argv, &env), "spawn guard")
        inherited.forEach { close($0) }
        inherited.removeAll()
        let guardChild = MenuPortGuard(pid: pid, control: writer)
        writer = -1
        do {
            try awaitReadiness(readiness[0])
        } catch {
            // No Serve attempt is possible until this handshake succeeds.
            _ = guardChild.finish(release: true)
            #if MENU_TEST
            if target == "fixture" { guardChild.stopFixture() }
            #endif
            throw error
        }
        return guardChild
    }

    private static func checkSpawn(_ result: Int32, _ step: String) throws {
        // posix_spawn APIs return the error number directly.
        guard result == 0 else { throw failure(step, code: result) }
    }

    private static func awaitReadiness(_ fd: Int32) throws {
        let deadline = (DispatchTime.now() + .milliseconds(1500)).uptimeNanoseconds
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else { throw failure("readiness timeout") }
            // Round up to avoid an early timeout on poll's millisecond clock.
            let remaining = Int32((deadline - now + 999_999) / 1_000_000)
            var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let result = poll(&event, 1, remaining)
            if result < 0 {
                let code = errno
                if code == EINTR { continue }
                throw failure("poll readiness", code: code)
            }
            guard result > 0 else { throw failure("readiness timeout") }
            guard event.revents & Int16(POLLIN) != 0 else { throw failure("readiness poll events \(event.revents)") }
            var byte: UInt8 = 0
            let count = read(fd, &byte, 1)
            if count < 0 {
                let code = errno
                if code == EINTR { continue }
                throw failure("read readiness", code: code)
            }
            guard count == 1, byte == ready else { throw failure("missing or invalid readiness acknowledgement") }
            return
        }
    }

    private static func readByte(_ fd: Int32) -> Int {
        var byte: UInt8 = 0
        var n: Int
        repeat { n = read(fd, &byte, 1) } while n < 0 && errno == EINTR
        return n == 1 ? Int(byte) : n - 1 // EOF = -1; error = -2
    }

    private static func send(_ byte: UInt8, to fd: Int32) -> Bool {
        var byte = byte
        var n: Int
        repeat { n = write(fd, &byte, 1) } while n < 0 && errno == EINTR
        return n == 1
    }

    private func closeControl() {
        if control >= 0 { close(control); control = -1 }
    }

    private func reap() -> Int32? {
        let deadline = DispatchTime.now() + 1
        repeat {
            var status: Int32 = 0
            let result = waitpid(pid, &status, WNOHANG)
            if result == pid { return status }
            if result < 0 && errno != EINTR { return nil }
            usleep(10_000)
        } while DispatchTime.now() < deadline
        return nil
    }

    func finish(release: Bool) -> Bool {
        let sent = release && Self.send(Self.release, to: control)
        closeControl()
        if !release { return true } // EOF parks, even if the GUI exits.
        let status = reap()
        return sent && status == 0
    }

    deinit { closeControl() } // Never authorize release implicitly.

    private static func fifo(_ fd: Int32, mode: Int32) -> Bool {
        var info = stat()
        let flags = fcntl(fd, F_GETFL)
        return flags >= 0 && flags & O_ACCMODE == mode && fstat(fd, &info) == 0 && info.st_mode & S_IFMT == S_IFIFO
    }

    private static func isListener(port: UInt16) -> Bool {
        guard SocketAddress.endpoint(heldFD, peer: false) == Bind(host: "127.0.0.1", port: port) else { return false }
        var value: Int32 = 0, size = socklen_t(MemoryLayout<Int32>.size)
        return getsockopt(heldFD, SOL_SOCKET, SO_ACCEPTCONN, &value, &size) == 0 && value == 1 &&
            getsockopt(heldFD, IPPROTO_TCP, TCP_NODELAY, &value, &size) == 0
    }

    static func enterIfRequested() {
        let args = CommandLine.arguments
        guard args.dropFirst().first == option else { return }
        guard args.count == 3, fifo(commandFD, mode: O_RDONLY), fifo(readyFD, mode: O_WRONLY) else { _exit(2) }
        #if MENU_TEST
        if args[2] == "fixture" {
            guard fifo(heldFD, mode: O_RDONLY) else { _exit(2) }
            run()
        }
        #endif
        guard let port = UInt16(args[2]), port != 0, String(port) == args[2], isListener(port: port) else { _exit(2) }
        run()
    }

    private static func run() -> Never {
        signal(SIGPIPE, SIG_IGN)
        // If the acknowledgement cannot be delivered, no route can start.
        guard send(ready, to: readyFD) else { _exit(2) }
        close(readyFD)
        if readByte(commandFD) == Int(release), readByte(commandFD) == -1 { _exit(0) }
        close(commandFD)
        while true { pause() } // EOF, malformed input, or read failure: park.
    }

    #if MENU_TEST
    private func stopFixture() {
        closeControl()
        // Signal only an unreaped child: the PID cannot be reused until reaped.
        var result: pid_t
        repeat { result = waitpid(pid, nil, WNOHANG) } while result < 0 && errno == EINTR
        if result == 0 {
            kill(pid, SIGKILL)
            _ = reap()
        }
    }

    private static func startFixture(holding fd: Int32) throws -> MenuPortGuard {
        defer { close(fd) }
        let (commands, readiness) = try pipes()
        return try start(holding: fd, target: "fixture", commands: commands, readiness: readiness)
    }

    static func checkPipeProtocol() throws {
        // Leave SIGCHLD alone: its disposition also governs unrelated fixture children.
        for command in [release, nil, 0xff] as [UInt8?] {
            let held = try makePipe()
            defer { close(held[1]) }
            let child = try startFixture(holding: held[0])
            defer { child.stopFixture() }
            if command == release {
                guard child.finish(release: true), !send(1, to: held[1]), errno == EPIPE else {
                    throw LaunchFailure("Guard did not release its inherited descriptor and reap")
                }
            } else {
                if let command, !send(command, to: child.control) {
                    throw LaunchFailure("Could not send malformed fixture command")
                }
                child.closeControl()
                guard child.reap() == nil, waitpid(child.pid, nil, WNOHANG) == 0 else {
                    throw LaunchFailure("Guard exited without a release")
                }
                guard send(1, to: held[1]) else { throw LaunchFailure("Parked guard dropped its inherited descriptor") }
            }
        }
        print("PASS: passive guard releases and reaps on explicit command; EOF and invalid input retain the inherited descriptor")
    }
    #endif
}
