import Foundation

// Only this test binary substitutes the two Darwin calls. Reap a real, short-
// lived child, then model its PID immediately being assigned to another live
// child with identical argv. A second wait would report that child as running.
private var recycled: pid_t?
private var lostWait = false
private var exitStatus: Int32 = -1
private var signals: [pid_t] = []

func waitpid(_ pid: pid_t, _ status: inout Int32, _ options: Int32) -> pid_t {
    if recycled == pid { return 0 }
    precondition(Darwin.waitpid(pid, &status, 0) == pid)
    exitStatus = status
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
        for name in ["LLAMA_ARG_HOST", "LLAMA_ARG_TOOLS", "LLAMA_ARG_UI_MCP_PROXY", "LLAMA_ARG_LOG_FILE",
                     "LLAMA_API_KEY", "LLAMA_SERVER_ROUTER_PORT", "LLAMA_SERVER_CHILD_ROLE", "AIP_HTTP_PORT",
                     "AUTH_FIXTURE_UNRELATED"] {
            setenv(name, "inherited", 1)
        }
        let script = """
            [[ ! ${LLAMA_ARG_HOST+x}${LLAMA_ARG_TOOLS+x}${LLAMA_ARG_UI_MCP_PROXY+x}${LLAMA_ARG_LOG_FILE+x} &&
               ! ${LLAMA_API_KEY+x}${LLAMA_SERVER_ROUTER_PORT+x}${LLAMA_SERVER_CHILD_ROLE+x}${AIP_HTTP_PORT+x} &&
               $AUTH_FIXTURE_UNRELATED == inherited ]]
            """
        let child = try OwnedChild(LaunchPlan(executable: "/bin/bash", arguments: ["-c", script], endpoint: .standard))
        guard !child.running, child.reaped, exitStatus == 0 else {
            print("FAIL: native server variables reached a real child or unrelated environment was lost"); exit(1)
        }
        print("PASS: native defaults scrubbed from a real child; unrelated environment preserved")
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
