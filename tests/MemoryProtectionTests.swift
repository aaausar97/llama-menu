import Foundation

@main enum MemoryProtectionTests {
    static func main() {
        var guardrail = MemoryProtection()
        var actions = [String]()
        func start(_ level: Int32?, _ time: Double) {
            if guardrail.refusal(level, at: time) == nil { actions += ["replace", "spawn"] }
        }
        start(4, 0)
        precondition(actions == ["replace", "spawn"])
        guardrail.enabled = true
        actions.removeAll()
        start(nil, 0); start(8, 0); start(4, 0)
        for i in 1...5 { start(1, Double(i)) }
        start(2, 6)
        for i in 7...11 { start(1, Double(i)) }
        precondition(actions.isEmpty)
        start(1, 12); start(2, 13)
        precondition(actions == ["replace", "spawn", "replace", "spawn"])
        print("PASS: off, preflight, interrupted recovery, warning")
        typealias Load = MemoryProtection.Load
        let id = RuntimeID(pid: 42, seconds: 10, micros: 8)
        let load = Load(generation: 2, role: .chat, runtime: id)
        let stale = [nil, Load(generation: 3, role: .chat, runtime: id),
                     Load(generation: 2, role: .embeddings, runtime: id),
                     Load(generation: 2, role: .chat, runtime: .init(pid: 42, seconds: 10, micros: 9))]
        for interruption: Int32? in [nil, 1, 2, 4] {
            var policy = MemoryProtection()
            policy.enabled = true
            for i in 0...2 { precondition(policy.tick(4, at: Double(i), loading: load) == nil) }
            precondition(policy.tick(interruption, at: interruption == 4 ? 4 : 3, loading: load) == nil)
        }
        for current in stale + [load] {
            var policy = MemoryProtection()
            policy.enabled = true
            for i in 0...2 { precondition(policy.tick(4, at: Double(i), loading: load) == nil) }
            let ticket = policy.tick(4, at: 3, loading: load)!
            var requests = 0
            for _ in 0...2 {
                if policy.authorize(ticket, level: 4, at: 3.1, loading: current) { requests += 1 }
            }
            precondition(requests == (current == load ? 1 : 0))
            policy.enabled = false
            precondition(!policy.authorize(ticket, level: 4, at: 3.2, loading: load))
            for i in 4...10 { precondition(policy.tick(4, at: Double(i), loading: load) == nil) }
        }
        for event in ["disabled", "late", "warning", "missing", "gap", "normal"] {
            var policy = MemoryProtection()
            policy.enabled = true
            for i in 0...2 { _ = policy.tick(4, at: Double(i), loading: load) }
            let ticket = policy.tick(4, at: 3, loading: load)!
            if event == "disabled" { policy.enabled = false }
            if event == "late" { _ = policy.tick(2, at: 3.1, loading: load) }
            let level: Int32? = event == "missing" ? nil : (event == "warning" ? 2 : (event == "normal" ? 1 : 4))
            precondition(!policy.authorize(ticket, level: level, at: event == "gap" ? 5 : 3.2, loading: load))
        }
        let log = ServerLogHistory()
        var stops = 0
        log.append(.loading)
        log.whileStarting { stops += 1 }
        log.append(.loaded)
        for _ in 1...150 { log.append(.loading) }
        log.whileStarting { stops += 1 }
        precondition(stops == 1)
        for change in ["ready", "serving", "external", "ambiguous", "exited", "older", "unknown"] {
            let candidate = load.verified(latest: change == "older" ? 3 : 2,
                                          live: change == "exited" ? nil : id,
                                          owned: change != "external", uniqueSocket: change != "ambiguous",
                                          health: change == "unknown" ? nil : (change == "ready" ? .ready : .loading),
                                          pastStartup: change == "serving")
            precondition(candidate == nil)
        }
        precondition(load.verified(latest: 2, live: id, owned: true, uniqueSocket: true,
                                   health: .loading, pastStartup: false) == load)
        print("PASS: ready/serving/external/ambiguous/exit/older/missing; sticky load end")
        let body = Data(#"{"error":{"message":"Loading model","type":"unavailable_error","code":503}}"#.utf8)
        precondition(MemoryProtection.isLoading(503, body))
        precondition(!MemoryProtection.isLoading(200, body))
        precondition(!MemoryProtection.isLoading(503, Data("busy".utf8)))
        print("PASS: timing, disabled, stale generation/role/birth, one stop, strict loading response")
    }
}
