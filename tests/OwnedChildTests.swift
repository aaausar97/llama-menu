import Foundation

// Only this test binary substitutes the two Darwin calls. Reap a real, short-
// lived child, then model its PID immediately being assigned to another live
// child with identical argv. A second wait would report that child as running.
private var recycled: pid_t?
private var lostWait = false
private var signals: [pid_t] = []

func waitpid(_ pid: pid_t, _ status: inout Int32, _ options: Int32) -> pid_t {
    if recycled == pid { return 0 }
    precondition(Darwin.waitpid(pid, &status, 0) == pid)
    recycled = pid
    if lostWait { errno = ECHILD; return -1 }
    return pid
}

func kill(_ pid: pid_t, _ signal: Int32) -> Int32 {
    signals.append(pid)
    return 0
}

@main
struct OwnedChildTests {
    static func main() throws {
        for lost in [false, true] {
            lostWait = lost
            recycled = nil
            let child = try OwnedChild(LaunchPlan(executable: "/usr/bin/true", arguments: [], endpoint: .standard))
            for _ in 0..<2 {
                do { try child.requestStop(); exit(1) } catch is LaunchFailure {}
            }
            guard recycled != nil, child.reaped == !lost, signals.isEmpty else {
                print("FAIL: recycled PID targeted after waitpid"); exit(1)
            }
        }
        print("PASS: reap and ECHILD permanently revoke the recycled PID")
    }
}
