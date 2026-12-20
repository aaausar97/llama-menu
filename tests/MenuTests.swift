import Cocoa

@MainActor
private final class Menu: AppDelegate {
    var rendered: NSMenu?
    var presentedReady = false
    override func updateMenu() {
        let visible = makeMenu()
        rendered = visible
        presentedReady = presentedReady || modelLoaded || visible.items.contains {
            $0.title.hasPrefix("This app  ") && $0.title.hasSuffix(" — ready")
        }
    }
    var alert = ""
    override func sa(_ t: String, _ m: String) { alert = "\(t) \(m)"; print(alert) }
    // Deliberately ignore cancellation to deliver old generations out of order.
    var healthRequests: [CheckedContinuation<Health, Never>] = []
    var metricsRequests: [CheckedContinuation<Metrics, Error>] = []
    var checkedEndpoint: Bind?
    override func health(at endpoint: Bind) async -> Health {
        checkedEndpoint = endpoint
        return await gatedHealth()
    }
    private func gatedHealth() async -> Health {
        await withCheckedContinuation { healthRequests.append($0) }
    }
    var injected: Inventory?
    var generation: UInt64 = 1
    var observed: Bind = .standard
    var observedOwner: RuntimeID?
    override func inventory(childPID: pid_t?) async -> (RuntimeID?, Inventory) {
        if let injected { return (nil, injected) }
        let owner = childPID.flatMap(RuntimeID.read)
        observedOwner = owner
        let result = await gatedHealth()
        guard let owner else { return (nil, Inventory(fallback: result)) }
        let listener = Listener(bind: observed, generation: generation)
        let observation = Observation(runtime: owner, destination: observed, sockets: [listener])
        return (owner, Inventory(rows: [.init(observation: observation, health: result)]))
    }
    var gateProof = false
    var authRequests: [CheckedContinuation<Inventory.AuthenticationProof, Never>] = []
    override func proveAuthentication(for observation: Observation, owner: RuntimeID, endpoint: Bind,
                                      key: BackendKey) async -> Inventory.AuthenticationProof {
        if gateProof { return await withCheckedContinuation { authRequests.append($0) } }
        return await super.proveAuthentication(for: observation, owner: owner, endpoint: endpoint, key: key)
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
        let server = CommandLine.arguments[1] + "/fake-server"
        setenv("LLAMA_SERVER_BIN", server, 1)
        setenv("EVENTS", events, 1)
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
        try Data("""
            #!/bin/bash
            trap 'echo stop >> "$EVENTS"; exit' TERM
            echo start >> "$EVENTS"
            for ((i=0;i<300;i++)); do /bin/sleep .05; done
            """.utf8).write(to: URL(fileURLWithPath: server))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: server)
        menu.customFlags = ["-m", events]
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
        menu.customFlags += ["--host", "::"]
        menu.restartServer()
        tick()
        require(menu.modelLoaded && menu.healthRequests.isEmpty && history() == "start\nstop\nstart\n", "invalid endpoint stopped the child")
        menu.customFlags.removeLast(2)
        menu.customFlags += ["--host", "::1", "--port", "12345"]
        menu.restartServer()
        respond(.failed(.authentication))
        require(menu.alert.contains("[::1]:12345"), "preflight did not report the changed endpoint")
        require(menu.modelLoaded && history() == "start\nstop\nstart\n", "conflicting changed endpoint stopped the child")
        require(menu.serverURL == "http://127.0.0.1:11434", "rejected settings changed the owned chat target")
        menu.restartServer()
        respond(.failed(.refused))
        respond(.failed(.refused))
        require(history() == "start\nstop\nstart\nstop\nstart\n", "restart did not replace owned child")
        require(menu.checkedEndpoint == Bind(host: "::1", port: 12345), "replacement preflight checked the wrong address")
        require(menu.serverURL == "http://[::1]:12345", "chat did not follow the launched IPv6 endpoint")
        menu.observed = Bind(host: "::1", port: 12345)
        menu.launchEnvironment.env["LLAMA_SERVER_PORT"] = "23456"
        menu.customFlags = ["-m", events]
        respond(.ready)
        require(menu.metricsRequests.count == 1, "replacement metrics missing")
        require(menu.serverURL == "http://[::1]:12345", "new environment changed the running owner's chat target")
        oldMetrics.resume(returning: Metrics(generationRate: 999))
        tick()
        menu.checkHealth()
        tick()
        precondition(!menu.title.contains("tok/s") && menu.healthRequests.isEmpty, "stale metrics or cleared new poll")

        guard let owner = menu.observedOwner else { print("FAIL: missing fake child identity"); exit(1) }
        let beforePreset = history()
        let ordinaryFlags = menu.customFlags
        menu.customFlags += ["--host", "::1", "--port", "12345", "--embd-gemma-default"]
        menu.restartServer()
        tick()
        require(menu.modelLoaded && menu.healthRequests.isEmpty && RuntimeID.read(owner.pid) == owner
                && history() == beforePreset, "port-changing preset did not preserve the running child PID and start/stop history")
        menu.customFlags = ordinaryFlags

        let fixture = "auth-test.gguf"
        try Data().write(to: URL(fileURLWithPath: menu.launchEnvironment.modelPath(fixture)))
        let newModel = NSMenuItem()
        newModel.representedObject = fixture
        menu.launchEnvironment.env["LLAMA_SERVER_ALLOW_REMOTE"] = "1"
        menu.launchEnvironment.readBackendKey = { throw LaunchFailure("private fixture diagnostic") }
        menu.switchModel(newModel)
        require(menu.alert.contains("Keychain") && !menu.alert.contains("private fixture diagnostic"), "GUI did not report key failure safely")
        menu.restartServer()
        require(menu.alert.contains("Custom Flags"), "GUI did not refuse Custom Flags under auth")
        require(menu.modelLoaded && menu.healthRequests.isEmpty && RuntimeID.read(owner.pid) == owner && history() == beforePreset,
                "refused authenticated launch affected the GUI-owned child")
        menu.launchEnvironment.env.removeValue(forKey: "LLAMA_SERVER_ALLOW_REMOTE")
        print("PASS: GUI key and auth-mode Custom Flags errors preserve the running child")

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

        let beforeAuth = history()
        menu.presentedReady = false
        menu.observed = try menu.launchEnvironment.endpoint()
        menu.launchEnvironment.env["LLAMA_SERVER_ALLOW_REMOTE"] = "1"
        menu.launchEnvironment.readBackendKey = { Data("fixture_only_Llama_Backend_0123456789".utf8) }
        menu.switchModel(newModel)
        respond(.failed(.refused))
        require(history() == beforeAuth + "start\n" && menu.healthRequests.count == 1,
                "authenticated GUI fake child did not reach its first inventory poll")
        require(menu.checkedEndpoint == menu.observed && menu.observedOwner != nil,
                "missing exact owned listener observation for the authenticated GUI child")
        // Inventory supplies an exact owned listener, but only synthetic public health.
        // Wait for a retry, a stop, or the readiness/metrics behavior that regressed.
        respond(.ready)
        require(menu.healthRequests.count == 1 || !menu.isRunning || menu.presentedReady || !menu.metricsRequests.isEmpty,
                "authenticated GUI did not handle the public health result")
        require(!menu.presentedReady && !menu.modelLoaded && menu.metricsRequests.isEmpty
                && menu.title.contains("backend authentication not verified"),
                "public health alone marked the authenticated GUI child ready or fetched metrics")

        menu.gateProof = true
        respond(.ready)
        require(menu.authRequests.count == 1 && menu.title.contains("backend authentication not verified"),
                "pending authentication proof was not indicated")
        precondition(!menu.modelLoaded && menu.metricsRequests.isEmpty)
        menu.authRequests.removeFirst().resume(returning: .verified)
        require(menu.modelLoaded && menu.metricsRequests.count == 1, "verified GUI child did not become ready")
        menu.metricsRequests.removeFirst().resume(returning: Metrics(generationRate: 51))
        require(menu.title.contains("51 tok/s"), "verified GUI metrics missing")

        menu.checkHealth()
        respond(.ready)
        require(menu.authRequests.count == 1, "the same listener was not rechecked")
        precondition(menu.modelLoaded && menu.title.contains("51 tok/s") && menu.metricsRequests.isEmpty,
                     "pending same-socket proof cleared readiness or metrics")
        menu.authRequests.removeFirst().resume(returning: .unverified)
        require(!menu.modelLoaded && menu.title.contains("backend authentication not verified")
                && menu.metricTitles.contains("Gen: unavailable"), "failed proof did not clear the verified state")

        menu.checkHealth()
        respond(.ready)
        require(menu.authRequests.count == 1, "failed proof prevented retry")
        menu.authRequests.removeFirst().resume(returning: .verified)
        require(menu.modelLoaded && menu.metricsRequests.count == 1, "successful retry did not restore readiness")
        menu.metricsRequests.removeFirst().resume(returning: Metrics(generationRate: 52))
        require(menu.title.contains("52 tok/s"), "successful retry did not restore metrics")

        menu.generation += 1
        menu.checkHealth()
        respond(.ready)
        require(menu.authRequests.count == 1, "a rebound listener did not require a new proof")
        precondition(!menu.modelLoaded && menu.title.contains("backend authentication not verified")
                     && menu.metricsRequests.isEmpty && menu.metricTitles.contains("Gen: unavailable")
                     && !menu.rendered!.items.contains { $0.title.hasSuffix(" — ready") })
        let oldProof = menu.authRequests.removeFirst()
        menu.stopServer()
        require(!menu.isRunning && history() == beforeAuth + "start\nstop\n", "authenticated GUI fake child was not stopped")
        oldProof.resume(returning: .verified)
        tick()
        precondition(!menu.modelLoaded && menu.metricsRequests.isEmpty)
        print("PASS: GUI preserves readiness during same-socket rechecks, clears it on failure or rebind, and ignores cancelled proof")

        setenv("LLAMA_SERVER_HOST", "::1", 1)
        setenv("LLAMA_SERVER_PORT", "23456", 1)
        let configured = Menu()
        require(configured.serverURL == "http://[::1]:23456", "idle web chat ignored configured IPv6 address")
        let seed = try configured.editorArguments()
        let seeded = try LaunchCore.plan(.gui(configured.settings), model: "", custom: seed, environment: configured.launchEnvironment)
        require(seeded.endpoint == Bind(host: "::1", port: 23456) && seeded.arguments.prefix(4) == ["--host", "::1", "--port", "23456"],
                "configured editor seed did not round-trip to the launch endpoint")
        configured.injected = Inventory(fallback: .ready)
        configured.checkHealth()
        require(configured.title.contains("[::1]:23456"), "fallback status ignored configured IPv6 address")
        require(configured.rendered?.item(withTitle: "Start Server")?.isEnabled == false, "occupied configured endpoint allowed start")
        configured.injected = Inventory(rows: [.init(observation: endpoint, health: .ready)], fallback: .failed(.refused))
        configured.checkHealth()
        require(configured.rendered?.item(withTitle: "Start Server")?.isEnabled == true, "different external endpoint blocked start")
        require(configured.title.contains("127.0.0.1:11434"), "external inventory lost its actual endpoint")
        print("PASS: GUI chat target, configured fallback status and independent external inventory")
    }
}
