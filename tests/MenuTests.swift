import Cocoa

@MainActor
private final class Menu: AppDelegate {
    var rendered: NSMenu?
    override func updateMenu() { rendered = makeMenu() }
    override func sa(_ t: String, _ m: String) { print(t, m) }
    // Deliberately ignore cancellation to deliver old generations out of order.
    var healthRequests: [CheckedContinuation<Health, Never>] = []
    var metricsRequests: [CheckedContinuation<Metrics, Error>] = []
    override func health() async -> Health {
        await withCheckedContinuation { healthRequests.append($0) }
    }
    var injected: Inventory?
    var generation: UInt64 = 1
    override func inventory(childPID: pid_t?) async -> (RuntimeID?, Inventory) {
        if let injected { return (nil, injected) }
        let owner = childPID.flatMap(RuntimeID.read)
        let result = await health()
        guard let owner else { return (nil, Inventory(fallback: result)) }
        let listener = Listener(bind: .standard, generation: generation)
        let observation = Observation(runtime: owner, destination: .standard, sockets: [listener])
        return (owner, Inventory(rows: [.init(observation: observation, health: result)]))
    }
    override func fetchMetrics(for observation: Observation) async -> (valid: Bool, sample: Metrics?) {
        let sample = try? await withCheckedThrowingContinuation { metricsRequests.append($0) }
        return (true, sample)
    }
    var title: String { rendered?.items.first?.title ?? "" }
    var metricTitles: [String] {
        let advanced = rendered?.item(withTitle: "Advanced Settings")?.submenu
        return advanced?.items.first { $0.title.hasSuffix("Metrics") }?.submenu?.items.map(\.title) ?? []
    }
}

@main
struct MenuTests {
    @MainActor static func main() throws {
        let events = CommandLine.arguments[1] + "/events"
        let menu = Menu()
        func require(_ condition: @autoclosure () -> Bool, _ message: String) {
            let deadline = Date().addingTimeInterval(2)
            while !condition() {
                if Date() >= deadline { print("FAIL: \(message)"); exit(1) }
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            }
        }
        func respond(_ result: Health) {
            require(menu.healthRequests.count == 1, "missing or stacked health request")
            menu.healthRequests.removeFirst().resume(returning: result)
        }
        func tick() { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
        func history() -> String { (try? String(contentsOfFile: events, encoding: .utf8)) ?? "" }
        menu.customFlags = ["-c", """
            trap 'echo stop >> "$0"; exit' TERM
            echo start >> "$0"
            for ((i=0;i<300;i++)); do /bin/sleep .05; done
            """, events]
        let before = Date()
        menu.startServer()
        guard Date().timeIntervalSince(before) < 0.25 else { print("FAIL: stalled preflight blocked main"); exit(1) }
        var heartbeat = false
        DispatchQueue.main.async { heartbeat = true }
        menu.startServer()
        menu.checkHealth()
        require(heartbeat && menu.rendered?.item(withTitle: "Start Server")?.isEnabled == false, "main blocked or preflight unlocked")
        respond(.failed(.authentication))
        require(menu.title.contains("read-only") && menu.title.contains("authentication"), "missing read-only auth status")
        menu.restartServer()
        menu.stopServer()
        menu.unload()
        require(!menu.isRunning && history().isEmpty, "external endpoint adopted")
        for title in ["Start Server", "Stop Server", "Restart Server", "Unload Model"] {
            require(menu.rendered?.item(withTitle: title)?.isEnabled == false, "external control enabled: \(title)")
        }
        require(menu.prepareToQuit { _ in exit(1) } == .terminateNow, "external server blocked quit")
        menu.checkHealth()
        respond(.failed(.refused))
        require(menu.rendered?.item(withTitle: "Start Server")?.isEnabled == true, "external endpoint not cleared")
        print("PASS: GUI responsive preflight and read-only external endpoint")

        let other = RuntimeID(pid: 402, seconds: 10, micros: 1)
        let socket = Listener(bind: .standard, generation: 7)
        let endpoint = Observation(runtime: other, destination: .standard, sockets: [socket])
        let idle = Observation(runtime: RuntimeID(pid: 403, seconds: 10, micros: 2), destination: nil, sockets: [])
        menu.injected = Inventory(rows: [.init(observation: endpoint, health: .ready), .init(observation: idle, health: nil)])
        menu.checkHealth()
        require(menu.title.contains("402") && menu.title.contains("127.0.0.1:11434"), "missing identified endpoint")
        let rows = menu.rendered!.items.filter { $0.title.contains("read-only") }
        precondition(rows.count == 2 && rows.allSatisfy { !$0.isEnabled && $0.action == nil })
        precondition(rows[1].title.contains("403") && rows[1].title.contains("unknown"))
        precondition(!menu.modelLoaded && !menu.isRunning && menu.metricsRequests.isEmpty)
        precondition(menu.rendered?.item(withTitle: "Start Server")?.isEnabled == false)
        menu.injected = nil
        menu.checkHealth()
        respond(.failed(.refused))
        require(menu.title.contains("Stopped"), "stale external listener")
        print("PASS: identified read-only menu rows, process-only and no adoption")

        menu.startServer()
        menu.startServer()
        respond(.failed(.refused))
        require(history() == "start\n", "duplicate GUI launch while loading")
        require(menu.healthRequests.count == 1, "startup poll not pending")
        let oldHealth = menu.healthRequests.removeFirst()
        menu.unload()
        menu.startServer()
        require(!menu.isRunning && history() == "start\nstop\n", "unload or duplicate launch during stop")
        menu.startServer()
        respond(.failed(.refused))
        require(history() == "start\nstop\nstart\n", "second generation not started")
        oldHealth.resume(returning: .ready)
        tick()
        menu.checkHealth()
        tick()
        require(menu.isRunning && !menu.modelLoaded, "stale readiness marked a new child ready")
        respond(.loading)
        require(menu.title.contains("loading") && !menu.modelLoaded, "503 marked ready")
        print("PASS: GUI unload, duplicate exclusion and stale startup callback")

        respond(.ready)
        require(menu.metricsRequests.count == 1, "no metrics after readiness")
        menu.metricsRequests.removeFirst().resume(returning: Metrics(generationRate: 33, generated: 77))
        require(menu.title.contains("33 tok/s") && menu.metricTitles.contains("Generated: 77 tokens"), "missing live metrics")
        let endpointTitle = menu.rendered!.items.first { $0.title.hasPrefix("This app  ") }!.title
        menu.generation += 1
        menu.checkHealth()
        respond(.ready)
        require(menu.metricsRequests.count == 1, "missing gated metrics for rebound listener")
        precondition(menu.rendered?.item(withTitle: endpointTitle) != nil && menu.modelLoaded)
        precondition(!menu.title.contains("tok/s") && menu.metricTitles.contains("Generated: unavailable"),
                     "same-address rebind inherited metrics while new sample was pending")
        print("PASS: unchanged endpoint text, new socket generation clears rate and counts before metrics return")
        menu.metricsRequests.removeFirst().resume(returning: Metrics(generationRate: 41))
        require(menu.title.contains("41 tok/s"), "new listener missing metrics")
        menu.checkHealth()
        respond(.ready)
        require(menu.metricsRequests.count == 1, "no metrics refresh")
        menu.metricsRequests.removeFirst().resume(throwing: ProbeError.unsupported)
        require(!menu.title.contains("tok/s"), "stale rate after unavailable metrics")
        precondition(menu.metricTitles.contains("Gen: unavailable") && menu.metricTitles.contains("Generated: unavailable"))
        menu.checkHealth()
        respond(.ready)
        require(menu.metricsRequests.count == 1, "no stalled metrics")
        let oldMetrics = menu.metricsRequests.removeFirst()
        menu.checkHealth()
        tick()
        precondition(menu.healthRequests.isEmpty, "overlapping periodic poll")
        let missing = NSMenuItem()
        missing.representedObject = "missing.gguf"
        menu.switchModel(missing)
        require(menu.modelLoaded && !menu.customFlags.isEmpty && history() == "start\nstop\nstart\n", "invalid switch stopped server")
        menu.restartServer()
        respond(.failed(.refused))
        require(history() == "start\nstop\nstart\nstop\nstart\n", "restart did not replace owned child")
        respond(.ready)
        require(menu.metricsRequests.count == 1, "replacement metrics missing")
        oldMetrics.resume(returning: Metrics(generationRate: 999))
        tick()
        menu.checkHealth()
        tick()
        precondition(!menu.title.contains("tok/s") && menu.healthRequests.isEmpty, "stale metrics or cleared new poll")
        var quit = false
        let reply = menu.prepareToQuit { quit = $0 }
        require(reply == .terminateLater, "quit did not wait for child")
        require(quit && !menu.isRunning && history().hasSuffix("start\nstop\n"), "GUI quit failed")
        menu.metricsRequests.removeFirst().resume(returning: Metrics(generationRate: 42))
        tick()
        precondition(!menu.title.contains("tok/s"))
        menu.startServer()
        require(menu.healthRequests.count == 1, "preflight did not start")
        precondition(menu.prepareToQuit { _ in exit(1) } == .terminateNow)
        respond(.failed(.refused))
        tick()
        precondition(!menu.isRunning && history().hasSuffix("start\nstop\n"), "quit allowed a late launch")
        print("PASS: GUI unavailable/stale metrics, validation before switch, restart and quit")
    }
}
