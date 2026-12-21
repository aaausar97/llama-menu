import Cocoa

private struct ListenerChanged: Error {}

private final class ExternalWire: URLProtocol {
    typealias Reply = (Int, String)
    private static let lock = NSLock()
    private static var base: URL?
    private static var replies: [String: Reply] = [:]

    static func expect(at base: URL, metrics: Reply, models: Reply) {
        lock.withLock {
            precondition(replies.isEmpty, "previous external GETs were not made")
            self.base = base
            replies = ["metrics": metrics, "v1/models": models]
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        let (code, body) = Self.lock.withLock {
            guard let path = Self.replies.keys.first(where: { Self.base?.appending(path: $0) == url }),
                  let reply = Self.replies.removeValue(forKey: path) else {
                fatalError("unexpected external GET: \(url)")
            }
            return reply
        }
        precondition(request.httpMethod == "GET" && request.value(forHTTPHeaderField: "Authorization") == nil
                     && request.value(forHTTPHeaderField: "Cookie") == nil, "external probe was not an anonymous GET")
        let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: nil,
                                       headerFields: ["Set-Cookie": "fixture=1"])!
        client!.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client!.urlProtocol(self, didLoad: Data(body.utf8))
        client!.urlProtocolDidFinishLoading(self)
    }
}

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
    var extraOwnedSocket = false
    var contested = false
    var observed: Bind = .standard
    var observedOwner: RuntimeID?
    override func inventory(childPID: pid_t?) async -> (RuntimeID?, Inventory) {
        if let injected { return (nil, injected) }
        let owner = childPID.flatMap(RuntimeID.read)
        observedOwner = owner
        let result = await gatedHealth()
        guard let owner else { return (nil, Inventory(fallback: result)) }
        var sockets = [Listener(bind: observed, generation: generation)]
        if extraOwnedSocket { sockets.append(Listener(bind: observed, generation: generation + 1)) }
        let observation = Observation(runtime: owner, destination: observed, sockets: Set(sockets))
        var current = observation
        current.contested = contested
        return (owner, Inventory.reconcile([observation: result], current: [current]))
    }
    var gateProof = false
    var authRequests: [CheckedContinuation<Inventory.AuthenticationProof, Never>] = []
    override func proveAuthentication(for observation: Observation, owner: RuntimeID, endpoint: Bind,
                                      key: BackendKey) async -> Inventory.AuthenticationProof {
        if gateProof { return await withCheckedContinuation { authRequests.append($0) } }
        return await super.proveAuthentication(for: observation, owner: owner, endpoint: endpoint, key: key)
    }

    var advertisedModel = "fake-advertised-model"
    var detailsKey: BackendKey?
    var detailsListener: Observation?
    var useExternalWire = false
    var rebindDuringDetails: Observation?
    override func fetchDetails(for selection: ObservationSelection, key: BackendKey?) async -> ObservationSelection.Details? {
        detailsKey = key
        detailsListener = selection.observation
        if useExternalWire {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [ExternalWire.self]
            let observed = injected!.observations
            let rebound = rebindDuringDetails
            var before = true
            return await selection.details(key: key, configuration: config) { owner in
                precondition(owner == nil)
                defer { before = false }
                if !before, let rebound { return [rebound] }
                return observed
            }
        }
        do {
            let sample = try await withCheckedThrowingContinuation { metricsRequests.append($0) }
            return .init(metrics: .success(sample), modelID: advertisedModel)
        } catch is ListenerChanged {
            return nil
        } catch let error as ProbeError {
            return .init(metrics: .failure(error), modelID: nil)
        } catch {
            return .init(metrics: .failure(.offline), modelID: nil)
        }
    }
    var title: String { rendered?.items.first?.title ?? "" }
    var primaryTitles: [String] { rendered?.items.map(\.title) ?? [] }
    var metricTitles: [String] {
        let advanced = rendered?.item(withTitle: "Advanced Settings")?.submenu
        return advanced?.items.first { $0.title.hasSuffix("Metrics") }?.submenu?.items.map(\.title) ?? []
    }
}

@main
struct MenuTests {
    private static func checkObservationTimeline() {
        let now = ContinuousClock.now
        let owner = RuntimeID(pid: 42, seconds: 1, micros: 0)
        let source = Observation(runtime: owner, destination: .standard,
                                 sockets: [Listener(bind: .standard, generation: 1)])
        let choice = ObservationChoice([source], owner: owner, ownedEndpoint: .standard)
        var state = MenuObservation()
        state.observe(choice, health: .ready, starting: false)

        let before = Metrics(generationRate: 41, promptRate: 70, generated: 20, promptTokens: 90, decodes: 45)
        state.receive(.init(metrics: .success(before), modelID: "advertised"), at: now)
        precondition(state.metrics(at: now + .seconds(11)) == .live(before, reset: false))
        precondition(state.fresh(at: now + .milliseconds(11_999)))
        precondition(!state.fresh(at: now + .seconds(12)) && state.metrics(at: now + .seconds(12)) == .stale,
                     "an expired sample remained live")

        let resetAt = now + .seconds(13)
        // Only the prompt total drops. Both rates are from the old epoch;
        // missing decodes must not carry its old counter into the new epoch.
        let reset = Metrics(generationRate: 91, promptRate: 80, generated: 21, promptTokens: 0, processing: 0)
        state.receive(.init(metrics: .success(reset), modelID: "advertised"), at: resetAt)
        precondition(state.metrics(at: resetAt) == .live(Metrics(generated: 21, promptTokens: 0, processing: 0), reset: true),
                     "prompt counter reset did not suppress both rates while preserving new counts")
        let next = Metrics(generationRate: 0, promptRate: 0, generated: 22, promptTokens: 1, decodes: 2, deferred: 0)
        state.receive(.init(metrics: .success(next), modelID: "advertised"), at: resetAt + .seconds(1))
        precondition(state.metrics(at: resetAt + .seconds(1)) == .live(next, reset: false),
                     "zero rates or a newly reported counter were lost after reset")
        state.receive(.init(metrics: .failure(.unsupported), modelID: nil), at: resetAt + .seconds(2))
        precondition(state.metrics(at: resetAt + .seconds(2)) == .unsupported)
        state.receive(.init(metrics: .failure(.offline), modelID: nil), at: resetAt + .seconds(3))
        precondition(state.metrics(at: resetAt + .seconds(3)) == .stale)
        let external = ObservationChoice([source], owner: nil, ownedEndpoint: nil)
        state.observe(external, health: .ready, starting: false)
        state.receive(.init(metrics: .success(before), modelID: "old-external"), at: .now - .seconds(12))
        precondition(state.metrics() == .stale && state.modelID == nil && !state.canCopy,
                     "expired external metrics or model ID remained visible or copyable")
        print("PASS: monotonic sample and model expiry, prompt reset, zero values, unsupported and stale metrics")
    }

    @MainActor static func main() throws {
        checkObservationTimeline()
        let events = CommandLine.arguments[1] + "/events"
        let server = CommandLine.arguments[1] + "/fake-server"
        setenv("LLAMA_SERVER_BIN", server, 1)
        setenv("EVENTS", events, 1)
        let suite = "llama-menu-tests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var copied: [String] = []
        var gatewayNow: UInt64 = 1
        let menu = Menu(preferences: defaults, gatewayClock: { gatewayNow }, clipboard: { copied.append($0) })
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
        let separateBind = Bind(host: "::1", port: 23456)
        let separate = Observation(runtime: other, destination: separateBind, sockets: [Listener(bind: separateBind, generation: 8)])
        menu.injected = Inventory(rows: [.init(observation: endpoint, health: .ready),
                                         .init(observation: idle, health: nil),
                                         .init(observation: separate, health: .ready)])
        menu.checkHealth()
        require(menu.title.contains("402") && menu.title.contains("127.0.0.1:11434"), "missing identified endpoint")
        let rows = menu.rendered!.items.filter { $0.title.contains("read-only") }
        precondition(rows.count == 3 && rows.allSatisfy { !$0.isEnabled && $0.action == nil })
        let ambiguity = "Telemetry: ambiguous listeners (multiple or overlapping sockets)"
        precondition(menu.primaryTitles.contains(ambiguity))
        precondition(menu.rendered?.item(withTitle: "Copy API Endpoint (/v1)")?.isEnabled == false &&
                     menu.rendered?.item(withTitle: "Copy Advertised Model ID")?.isEnabled == false)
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

        menu.extraOwnedSocket = true
        respond(.ready)
        require(menu.metricTitles.contains("Gen: ambiguous listener"), "grouped owned sockets were sampled")
        if !menu.modelLoaded || menu.rendered?.item(withTitle: "Restart Server")?.isEnabled != true {
            menu.stopServer()
            require(!menu.isRunning, "cleanup of fake child")
            print("FAIL: verified ready owned row with grouped sockets disabled restart")
            exit(1)
        }
        let retryDeadline = Date().addingTimeInterval(1.1)
        RunLoop.current.run(until: retryDeadline)
        precondition(menu.healthRequests.isEmpty && menu.metricsRequests.isEmpty,
                     "verified owned readiness did not finish startup polling")
        precondition(menu.rendered?.item(withTitle: "Stop Server")?.isEnabled == true &&
                     menu.rendered?.item(withTitle: "Copy API Endpoint (/v1)")?.isEnabled == false &&
                     menu.rendered?.item(withTitle: "Copy Advertised Model ID")?.isEnabled == false)
        menu.contested = true
        menu.checkHealth()
        respond(.ready)
        require(!menu.modelLoaded && menu.rendered?.item(withTitle: "Restart Server")?.isEnabled == false,
                "contested owned row retained readiness")
        precondition(menu.metricsRequests.isEmpty)
        menu.contested = false
        menu.extraOwnedSocket = false
        print("PASS: verified grouped owned row finishes startup and keeps controls without sampling; contested row fails closed")

        menu.checkHealth()
        respond(.ready)
        require(menu.metricsRequests.count == 1, "no metrics after readiness")
        menu.metricsRequests.removeFirst().resume(throwing: ProbeError.invalidPayload)
        require(menu.metricTitles.contains("Gen: unavailable"), "invalid first sample was not unavailable")
        menu.checkHealth()
        respond(.ready)
        require(menu.metricsRequests.count == 1, "unavailable sample prevented polling")
        menu.metricsRequests.removeFirst().resume(returning: Metrics(generationRate: 33, generated: 77))
        require(menu.title.contains("33 tok/s") && menu.metricTitles.contains("Generated: 77 tokens"), "missing live metrics")
        let endpointTitle = menu.rendered!.items.first { $0.title.hasPrefix("This app  ") }!.title
        menu.generation += 1
        menu.checkHealth()
        respond(.ready)
        require(menu.metricsRequests.count == 1, "missing gated metrics for rebound listener")
        precondition(menu.rendered?.item(withTitle: endpointTitle) != nil && menu.modelLoaded)
        precondition(!menu.title.contains("tok/s") && menu.metricTitles.contains("Generated: checking"),
                     "same-address rebind inherited metrics while new sample was pending")
        precondition(menu.rendered?.item(withTitle: "Copy API Endpoint (/v1)")?.isEnabled == false &&
                     menu.rendered?.item(withTitle: "Copy Advertised Model ID")?.isEnabled == false,
                     "same-address rebind inherited copy values")
        print("PASS: unchanged endpoint text, new socket generation clears rate and counts before metrics return")
        menu.metricsRequests.removeFirst().resume(returning: Metrics(generationRate: 41))
        require(menu.title.contains("41 tok/s"), "new listener missing metrics")
        menu.checkHealth()
        respond(.ready)
        require(menu.metricsRequests.count == 1, "no metrics refresh")
        menu.metricsRequests.removeFirst().resume(throwing: ListenerChanged())
        require(!menu.modelLoaded && !menu.title.contains("tok/s") &&
                menu.rendered?.item(withTitle: "Restart Server")?.isEnabled == false,
                "listener replaced during details retained owned readiness")
        precondition(menu.rendered?.item(withTitle: "Copy API Endpoint (/v1)")?.isEnabled == false &&
                     menu.rendered?.item(withTitle: "Copy Advertised Model ID")?.isEnabled == false)
        menu.checkHealth()
        respond(.ready)
        require(menu.metricsRequests.count == 1, "no metrics refresh after identity change")
        menu.metricsRequests.removeFirst().resume(throwing: ProbeError.unsupported)
        require(menu.metricTitles.contains("Gen: not supported") && menu.metricTitles.contains("Generated: not supported"),
                "unsupported metrics did not update the menu")
        precondition(!menu.title.contains("tok/s"), "stale rate after unavailable metrics")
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
        precondition(menu.detailsKey?.value == "fixture_only_Llama_Backend_0123456789",
                     "verified app-owned details did not retain the launch credential")
        let safeURL = "http://\(menu.observed)/v1"
        menu.metricsRequests.removeFirst().resume(returning: Metrics(generationRate: 51, promptRate: 70,
                                                                    generated: 24, promptTokens: 90))
        require(menu.title.contains("51 tok/s"), "verified GUI metrics missing")

        var copyChecks: [(source: Observation, reply: CheckedContinuation<Bool, Never>)] = []
        menu.copyListenerIsCurrent = { selection in
            await withCheckedContinuation { copyChecks.append((selection.observation, $0)) }
        }
        let apiTitle = "Copy API Endpoint (/v1)", modelTitle = "Copy Advertised Model ID"
        func invoke(_ item: NSMenuItem) {
            // Dispatch the actual target/action without starting NSApplication.
            guard item.isEnabled, let target = item.target as? NSObject, let action = item.action,
                  target.responds(to: action) else { fatalError("missing enabled copy action") }
            _ = target.perform(action, with: item)
        }
        func copyCheck(_ item: NSMenuItem) -> CheckedContinuation<Bool, Never> {
            invoke(item)
            require(copyChecks.count == 1, "copy did not check listener identity")
            let check = copyChecks.removeFirst()
            precondition(check.source == menu.detailsListener, "copy checked a different listener")
            return check.reply
        }
        func expectCopy(_ item: NSMenuItem, _ text: String) {
            let expected = copied + [text]
            copyCheck(item).resume(returning: true)
            require(copied == expected, "copy wrote the wrong endpoint or model ID")
        }
        func rejectCopies(_ items: NSMenuItem...) {
            let before = copied
            for item in items { invoke(item) }
            tick()
            precondition(copied == before && copyChecks.isEmpty, "retained copy item survived a proof or listener change")
        }
        func refreshVerified() {
            menu.checkHealth()
            respond(.ready)
            require(menu.authRequests.count == 1, "missing authenticated refresh proof")
            menu.authRequests.removeFirst().resume(returning: .verified)
            require(menu.metricsRequests.count == 1, "verified refresh did not request details")
            precondition(menu.detailsKey?.value == "fixture_only_Llama_Backend_0123456789")
        }
        expectCopy(menu.rendered!.item(withTitle: apiTitle)!, safeURL)
        expectCopy(menu.rendered!.item(withTitle: modelTitle)!, "fake-advertised-model")
        let beforeCopy = copied
        copyCheck(menu.rendered!.item(withTitle: apiTitle)!).resume(returning: false)
        tick()
        precondition(copied == beforeCopy, "copy ignored the current-listener check")

        refreshVerified()
        menu.metricsRequests.removeFirst().resume(returning: Metrics(generationRate: 900, promptRate: 800,
                                                                    generated: 0, promptTokens: 3, processing: 0))
        require(Set(["Gen: checking after reset", "Prompt: checking after reset", "Generated: 0 tokens",
                     "Prompt total: 3 tokens", "Processing: 0"]).isSubset(of: menu.metricTitles) &&
                !menu.title.contains("tok/s"), "reset did not render new counts while suppressing both rates")
        refreshVerified()
        menu.metricsRequests.removeFirst().resume(returning: Metrics(generationRate: 0, promptRate: 0, deferred: 0))
        require(Set(["Gen: 0 tok/s", "Prompt: 0 tok/s", "Queued: 0"]).isSubset(of: menu.metricTitles),
                "valid zero measurements were not rendered")
        refreshVerified()
        menu.metricsRequests.removeFirst().resume(throwing: ProbeError.unsupported)
        require(menu.metricTitles.contains("Gen: not supported"), "unsupported result did not replace the sample")
        refreshVerified()
        menu.metricsRequests.removeFirst().resume(throwing: ProbeError.offline)
        require(menu.metricTitles.contains("Gen: stale") && !menu.title.contains("tok/s"),
                "a failed refresh left a live metric")
        refreshVerified()
        menu.metricsRequests.removeFirst().resume(returning: Metrics(generationRate: 51))
        require(menu.title.contains("51 tok/s"), "live metrics did not return after stale data")
        let priorAPI = menu.rendered!.item(withTitle: apiTitle)!
        let priorModel = menu.rendered!.item(withTitle: modelTitle)!
        let inFlight = copyCheck(priorAPI)

        menu.checkHealth()
        respond(.ready)
        require(menu.authRequests.count == 1, "the same listener was not rechecked")
        precondition(menu.modelLoaded && menu.title.contains("51 tok/s") && menu.metricsRequests.isEmpty,
                     "pending same-socket proof cleared readiness or metrics")
        menu.authRequests.removeFirst().resume(returning: .unverified)
        require(!menu.modelLoaded && menu.title.contains("backend authentication not verified")
                && menu.metricTitles.contains("Gen: unavailable"), "failed proof did not clear the verified state")
        precondition(menu.metricsRequests.isEmpty &&
                     menu.rendered?.item(withTitle: "Copy API Endpoint (/v1)")?.isEnabled == false &&
                     menu.rendered?.item(withTitle: "Copy Advertised Model ID")?.isEnabled == false)
        inFlight.resume(returning: true)
        rejectCopies(priorAPI, priorModel)

        menu.checkHealth()
        respond(.ready)
        require(menu.authRequests.count == 1, "failed proof prevented retry")
        menu.authRequests.removeFirst().resume(returning: .verified)
        require(menu.modelLoaded && menu.metricsRequests.count == 1, "successful retry did not restore readiness")
        menu.metricsRequests.removeFirst().resume(returning: Metrics(generationRate: 52))
        require(menu.title.contains("52 tok/s"), "successful retry did not restore metrics")
        let oldAPI = menu.rendered!.item(withTitle: apiTitle)!
        let oldModel = menu.rendered!.item(withTitle: modelTitle)!
        let oldListener = menu.detailsListener
        menu.generation += 1
        refreshVerified()
        precondition(menu.detailsListener != oldListener)
        // Identical displayed URL and model ID on a different socket must not
        // make an item rendered for the old socket current again.
        menu.metricsRequests.removeFirst().resume(returning: Metrics(generationRate: 53))
        require(menu.title.contains("53 tok/s"), "replacement listener did not supply fresh details")
        rejectCopies(oldAPI, oldModel)
        expectCopy(menu.rendered!.item(withTitle: apiTitle)!, safeURL)
        expectCopy(menu.rendered!.item(withTitle: modelTitle)!, "fake-advertised-model")
        print("PASS: keyed app-owned observation copies loopback and model ID, rejecting stale actions and listeners")

        menu.generation += 1
        menu.checkHealth()
        respond(.ready)
        require(menu.authRequests.count == 1, "a rebound listener did not require a new proof")
        precondition(!menu.modelLoaded && menu.title.contains("backend authentication not verified")
                     && menu.metricsRequests.isEmpty && menu.metricTitles.contains("Gen: unavailable")
                     && !menu.rendered!.items.contains { $0.title.hasSuffix(" — ready") })
        precondition(menu.rendered?.item(withTitle: "Copy API Endpoint (/v1)")?.isEnabled == false &&
                     menu.rendered?.item(withTitle: "Copy Advertised Model ID")?.isEnabled == false)
        let oldProof = menu.authRequests.removeFirst()
        menu.stopServer()
        require(!menu.isRunning && history() == beforeAuth + "start\nstop\n", "authenticated GUI fake child was not stopped")
        oldProof.resume(returning: .verified)
        tick()
        precondition(!menu.modelLoaded && menu.metricsRequests.isEmpty)
        print("PASS: GUI preserves readiness during same-socket rechecks, clears it on failure or rebind, and ignores cancelled proof")

        var modelReadoutFailures: [String] = []
        func checkModelReadout(_ condition: Bool, _ message: String) {
            if !condition { modelReadoutFailures.append(message) }
        }
        guard let scratch = realpath(CommandLine.arguments[1], nil) else {
            fatalError("Could not canonicalize menu gateway fixture scratch parent: \(String(cString: strerror(errno)))")
        }
        let home = URL(fileURLWithPath: String(cString: scratch), isDirectory: true)
            .appendingPathComponent("gateway-home")
        free(scratch)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let directory = try CLIStateDirectory.open(home: home.path, create: true)
        defer { close(directory) }
        menu.launchEnvironment.env["HOME"] = home.path
        let statusJSON = """
        {"BackendState":"Running","TailscaleIPs":["100.101.102.103"],
         "Self":{"DNSName":"Node.example.ts.net.","TailscaleIPs":["100.101.102.103"],"CapMap":{"https":null}},
         "CurrentTailnet":{"MagicDNSSuffix":"example.ts.net","MagicDNSEnabled":true},"CertDomains":["node.example.ts.net"]}
        """
        let mapping = """
        {"Foreground":{"0123456789abcdef":{"TCP":{"8443":{"HTTPS":true}},"Web":{"node.example.ts.net:8443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:19001"}}}}}}}
        """
        var serveJSON = "{}"
        let cli = TailnetCLI(executable: { _ in true }, run: { _, args in
            switch args {
            case ["status", "--json", "--peers=false"]: return Data(statusJSON.utf8)
            case ["serve", "status", "--json"]: return Data(serveJSON.utf8)
            default: fatalError("unexpected Tailscale command in gateway fixture")
            }
        })
        let node = cli.detect()
        let plan = try GatewayPlan(["serve", "8443", "19001"], status: node, backend: socket.bind,
                                   serve: cli.serve, localAddresses: { nil })
        let key = try BackendKey(read: menu.launchEnvironment.readBackendKey)
        let advertisedID = " fixture/org-model:β "
        let model = TailnetGateway.modelSnapshot(key: key, hash: "fixture-hash") { token in
            precondition(token == key.value)
            return (200, Data(#"{"data":[{"id":" fixture/org-model:β "}]}"#.utf8))
        }
        var stillOwned = true
        let seal = BackendSeal(runtime: endpoint.runtime, endpoint: socket.bind, listener: endpoint) { stillOwned }
        func makeForwarding() -> GatewayForwarding {
            let writer = GatewayPublication.Writer(directory: directory)!
            return GatewayForwarding(plan: plan, initial: node, seal: seal, lease: GatewayLease(clock: { gatewayNow }),
                                     publisher: writer, modelID: model)
        }
        func advance(_ gateway: inout GatewayForwarding) throws -> GatewayForwarding.Step {
            try gateway.advance(status: cli.detect(), serve: { cli.serve(dns: $0, port: $1, gateway: plan.front.port) },
                                localAddresses: { nil }, proxyRunning: { true }, matches: { $0 == endpoint && $1 == endpoint.runtime && $2 == socket.bind })
        }
        var forwarding = makeForwarding()
        let waiting = try advance(&forwarding)
        precondition(waiting == .waiting && !forwarding.lease.forwards)

        menu.injected = Inventory(rows: [.init(observation: endpoint, health: .ready)])
        menu.checkHealth()
        require(menu.metricsRequests.count == 1, "read-only listener was not sampled after the authenticated child stopped")
        precondition(menu.detailsListener == endpoint && menu.detailsKey == nil && menu.authRequests.isEmpty,
                     "read-only listener inherited the authenticated child's credential")
        menu.metricsRequests.removeFirst().resume(returning: Metrics(generationRate: 1, promptRate: 27, generated: 35,
                                                                      promptTokens: 81, decodes: 12, processing: 0))
        let expectedReadout: Set<String> = ["Model: fake-advertised-model", "Gen: 1 tok/s", "Prompt: 27 tok/s",
                                            "Generated: 35 tokens", "Prompt total: 81 tokens", "Processing: 0",
                                            "Queued: not reported", "Decodes: 12"]
        require(expectedReadout.isSubset(of: menu.rendered!.items.map(\.title)),
                "verified ready external listener did not show model and measurements in the primary menu")
        precondition(menu.title.contains("External (read-only)") && menu.title.hasSuffix(" — ready")
                     && !menu.isRunning && !menu.modelLoaded)
        for title in ["Stop Server", "Restart Server", "Unload Model"] {
            precondition(menu.rendered?.item(withTitle: title)?.isEnabled == false)
        }
        let loopback = "http://127.0.0.1:11434/v1"
        let expectedGateway = "https://node.example.ts.net:8443/v1"
        func apiItem() -> NSMenuItem { menu.rendered!.item(withTitle: apiTitle)! }
        func modelItem() -> NSMenuItem { menu.rendered!.item(withTitle: modelTitle)! }
        expectCopy(apiItem(), loopback)
        serveJSON = mapping
        let active = try advance(&forwarding)
        precondition(active == .forwarding && forwarding.lease.forwards)
        menu.useExternalWire = true
        ExternalWire.expect(at: socket.bind.url!, metrics: (401, ""), models: (200, #"{"data":[{"id":"current-public-model"}]}"#))
        menu.checkHealth()
        let requiredAuth = "Metrics: authentication required (no key reused)"
        require(menu.primaryTitles.contains(requiredAuth) && menu.title.hasSuffix(" — ready"),
                "public health or gateway publication hid metrics authentication")
        precondition(menu.detailsKey == nil && menu.authRequests.isEmpty)
        expectCopy(apiItem(), expectedGateway)
        expectCopy(modelItem(), advertisedID)
        checkModelReadout(menu.primaryTitles.contains("Model: current-public-model") &&
                          !menu.primaryTitles.contains("Model: fixture/org-model:β"),
                          "gateway snapshot replaced the current public model readout")

        ExternalWire.expect(at: socket.bind.url!, metrics: (200, "llamacpp:requests_processing 2"), models: (403, ""))
        menu.checkHealth()
        require(menu.primaryTitles.contains("Processing: 2"), "gateway fixture did not refresh after models denied access")
        let modelAuth = "Model ID: authentication required (no key reused)"
        checkModelReadout(menu.primaryTitles.contains(modelAuth) && !menu.primaryTitles.contains { $0.hasPrefix("Model: ") },
                          "gateway snapshot hid the public model endpoint's authentication status")
        expectCopy(modelItem(), advertisedID)
        menu.useExternalWire = false

        let oldGateway = apiItem(), oldGatewayModel = modelItem()
        gatewayNow += 400_000_000
        let gatewayHeartbeat = try advance(&forwarding)
        precondition(gatewayHeartbeat == .forwarding)
        expectCopy(oldGateway, expectedGateway)
        let expiring = copyCheck(oldGateway)
        gatewayNow += GatewayPublication.leaseNanoseconds
        precondition(!forwarding.lease.forwards)
        expiring.resume(returning: true)
        rejectCopies(oldGateway, oldGatewayModel)
        menu.updateMenu()
        expectCopy(apiItem(), loopback)
        precondition(!modelItem().isEnabled)
        let renewed = try advance(&forwarding)
        precondition(renewed == .forwarding)
        // The same producer, URL, model and socket cannot resurrect an item
        // from an expired forwarding epoch.
        rejectCopies(oldGateway, oldGatewayModel)
        menu.updateMenu()
        let reboundAPI = apiItem(), reboundModel = modelItem()
        let replacement = Observation(runtime: endpoint.runtime, destination: socket.bind,
                                      sockets: [Listener(bind: socket.bind, generation: socket.generation + 1)])
        menu.injected = Inventory(rows: [.init(observation: replacement, health: .ready)])
        menu.checkHealth()
        require(menu.metricsRequests.count == 1, "replacement listener was not sampled")
        precondition(menu.primaryTitles.contains("Metrics: checking") &&
                     !menu.primaryTitles.contains { $0.hasPrefix("Model: ") || $0.hasPrefix("Gen: ") },
                     "replacement inherited the former listener's sample")
        menu.metricsRequests.removeFirst().resume(throwing: ProbeError.authentication)
        require(menu.primaryTitles.contains(requiredAuth), "replacement did not report its own metrics status")
        rejectCopies(reboundAPI, reboundModel)
        expectCopy(apiItem(), loopback)
        precondition(!modelItem().isEnabled)

        menu.injected = Inventory(rows: [.init(observation: endpoint, health: .ready)])
        menu.checkHealth()
        require(menu.metricsRequests.count == 1, "original listener fixture was not restored")
        menu.metricsRequests.removeFirst().resume(throwing: ProbeError.authentication)
        require(modelItem().isEnabled, "restored exact listener did not match the live publication")
        let revokedAPI = apiItem(), revokedModel = modelItem()
        let replacing = copyCheck(revokedModel)
        serveJSON = mapping.replacingOccurrences(of: "0123456789abcdef", with: "fedcba9876543210")
        precondition((try? advance(&forwarding)) == nil && !forwarding.lease.forwards)
        replacing.resume(returning: true)
        rejectCopies(revokedAPI, revokedModel)
        menu.updateMenu()
        expectCopy(apiItem(), loopback)
        precondition(!modelItem().isEnabled)

        serveJSON = mapping
        var second = makeForwarding()
        let secondActive = try advance(&second)
        precondition(secondActive == .forwarding)
        menu.updateMenu()
        let lostAPI = apiItem(), lostModel = modelItem()
        stillOwned = false
        precondition((try? advance(&second)) == nil && !second.lease.forwards)
        rejectCopies(lostAPI, lostModel)
        menu.updateMenu()
        expectCopy(apiItem(), loopback)
        precondition(!modelItem().isEnabled)
        print("PASS: exact foreground Serve publishes credential-free HTTPS and one authenticated advertised ID; waiting, expiry, listener change, session replacement and lost ownership fail closed")

        // A model advertised while the same socket was loading is public readout only. It
        // becomes copyable after details fetched in the current ready phase are accepted.
        func rejectUnavailableModel(_ message: String) {
            let item = modelItem()
            precondition(!item.isEnabled && item.representedObject == nil, message)
            let before = copied
            _ = (item.target as! NSObject).perform(item.action!, with: item)
            tick()
            precondition(copied == before && copyChecks.isEmpty, message)
        }
        func advertiseWhileLoading(_ id: String, rate: Int) {
            menu.advertisedModel = id
            menu.injected = Inventory(rows: [.init(observation: replacement, health: .loading)])
            menu.checkHealth()
            require(menu.metricsRequests.count == 1, "loading details fetch did not start")
            menu.metricsRequests.removeFirst().resume(returning: Metrics(generationRate: Double(rate)))
            require(menu.primaryTitles.contains("Model: \(id)") && menu.primaryTitles.contains("Gen: \(rate) tok/s"),
                    "loading model and metrics were not visible")
            rejectUnavailableModel("loading model ID was copyable")
        }
        func holdReady(_ loading: String, _ loadingRate: Int, then ready: String, _ readyRate: Int) {
            menu.injected = Inventory(rows: [.init(observation: replacement, health: .ready)])
            menu.checkHealth()
            // The held fetch is suspended inside the ready batch: health is already published.
            require(menu.metricsRequests.count == 1, "held ready details fetch did not start")
            precondition(menu.primaryTitles.contains { $0.hasPrefix("External (read-only)") && $0.hasSuffix(" — ready") })
            precondition(menu.primaryTitles.contains("Model: \(loading)") && menu.primaryTitles.contains("Gen: \(loadingRate) tok/s"),
                         "loading model or metrics disappeared while ready details were held")
            rejectUnavailableModel("loading model ID was copyable while ready details were held")
            menu.advertisedModel = ready
            menu.metricsRequests.removeFirst().resume(returning: Metrics(generationRate: Double(readyRate)))
            require(menu.primaryTitles.contains("Model: \(ready)") && menu.primaryTitles.contains("Gen: \(readyRate) tok/s")
                    && modelItem().isEnabled, "released ready details did not become copyable")
            expectCopy(modelItem(), ready)
        }
        advertiseWhileLoading("loading-model", rate: 11)
        holdReady("loading-model", 11, then: "ready-model", 22)
        advertiseWhileLoading("reloading-model", rate: 33)
        holdReady("reloading-model", 33, then: "latest-ready-model", 44)
        print("PASS: external model copy waits for details fetched in the current ready phase while loading readout stays visible")

        setenv("LLAMA_SERVER_HOST", "::1", 1)
        setenv("LLAMA_SERVER_PORT", "23456", 1)
        var configuredCopies: [String] = []
        let configured = Menu(preferences: defaults, clipboard: { configuredCopies.append($0) })
        configured.copyListenerIsCurrent = { $0.observation == endpoint }
        require(configured.serverURL == "http://[::1]:23456", "idle web chat ignored configured IPv6 address")
        let seed = try configured.editorArguments()
        let seeded = try LaunchCore.plan(.gui(configured.settings), model: "", custom: seed, environment: configured.launchEnvironment)
        require(seeded.endpoint == Bind(host: "::1", port: 23456) && seeded.arguments.prefix(4) == ["--host", "::1", "--port", "23456"],
                "configured editor seed did not round-trip to the launch endpoint")
        configured.injected = Inventory(fallback: .ready)
        configured.checkHealth()
        require(configured.title.contains("[::1]:23456"), "fallback status ignored configured IPv6 address")
        require(configured.rendered?.item(withTitle: "Start Server")?.isEnabled == false, "occupied configured endpoint allowed start")
        let unverified = "Telemetry: no verified loopback listener"
        precondition(configured.primaryTitles.contains(unverified) && configured.detailsListener == nil)
        configured.injected = Inventory(rows: [.init(observation: idle, health: nil)])
        configured.checkHealth()
        require(configured.title.contains("no observed listener") && configured.primaryTitles.contains(unverified),
                "process-only observation had no explanation")
        precondition(configured.detailsListener == nil)
        let distinct = Observation(runtime: idle.runtime, destination: separateBind, sockets: separate.sockets)
        configured.injected = Inventory(rows: [.init(observation: endpoint, health: .ready),
                                               .init(observation: distinct, health: .loading)])
        configured.checkHealth()
        require(configured.primaryTitles.contains(ambiguity), "distinct runtimes did not report ambiguity")
        precondition(configured.detailsListener == nil)
        var contested = endpoint
        contested.contested = true
        configured.injected = Inventory(rows: [.init(observation: contested, health: nil)])
        configured.checkHealth()
        require(configured.primaryTitles.contains(ambiguity), "a contested socket was eligible")
        precondition(configured.detailsListener == nil)
        let mapped = Bind(host: "::ffff:127.0.0.1", port: socket.bind.port)
        let overlap = Observation(runtime: other, destination: mapped, sockets: [Listener(bind: mapped, generation: 8)])
        configured.injected = Inventory(rows: [.init(observation: endpoint, health: .ready),
                                               .init(observation: overlap, health: nil)])
        configured.checkHealth()
        require(configured.primaryTitles.contains(ambiguity), "an overlapping non-probeable socket did not veto")
        precondition(configured.detailsListener == nil)

        let remoteBind = Bind(host: "192.0.2.1", port: socket.bind.port)
        let remote = Observation(runtime: other, destination: remoteBind, sockets: [Listener(bind: remoteBind, generation: 9)])
        let wildcard = Bind(host: "0.0.0.0", port: socket.bind.port)
        let wildcardEndpoint = Observation(runtime: other, destination: wildcard.destination,
                                           sockets: [Listener(bind: wildcard, generation: 10)])
        precondition(Bind(host: "127.example", port: 1234).url == nil)
        func externalReport(_ source: Observation, _ health: Health) -> Inventory {
            // The wildcard overlaps the remote bind on its own port, so use a
            // different port for the non-probeable socket in that fixture.
            let different = Bind(host: remoteBind.host, port: remoteBind.port + 1)
            let nonProbeable = source == wildcardEndpoint
                ? Observation(runtime: other, destination: different, sockets: [Listener(bind: different, generation: 11)])
                : remote
            return Inventory(rows: [.init(observation: nonProbeable, health: nil), .init(observation: source, health: health)],
                             fallback: .failed(.refused))
        }
        configured.injected = externalReport(wildcardEndpoint, .loading)
        configured.checkHealth()
        require(configured.metricsRequests.count == 1 && configured.primaryTitles.contains("Metrics: checking"),
                "a distinct non-probeable listener suppressed the verified wildcard or hid loading")
        precondition(configured.detailsListener == wildcardEndpoint && configured.detailsKey == nil)
        precondition(configured.primaryTitles.contains { $0.contains("0.0.0.0:11434") && $0.hasSuffix(" — loading") })
        precondition(configured.rendered?.item(withTitle: "Start Server")?.isEnabled == true,
                     "different external endpoint blocked start")
        configured.metricsRequests.removeFirst().resume(throwing: ProbeError.http(503))
        let unavailable = "Metrics: unavailable (request failed or response invalid)"
        require(configured.primaryTitles.contains(unavailable), "loading hid a temporary metrics failure")

        configured.useExternalWire = true
        let models: ExternalWire.Reply = (200, #"{"data":[{"id":" public/fixture:β "}]}"#)
        let modelRow = "Model: public/fixture:β"
        let noMetrics = "Metrics: /metrics disabled or missing (use --metrics on your next manual launch)"
        func pollWire(_ metrics: ExternalWire.Reply, _ models: ExternalWire.Reply, health: Health = .ready) {
            configured.injected = externalReport(endpoint, health)
            ExternalWire.expect(at: endpoint.destination!.url!, metrics: metrics, models: models)
            configured.checkHealth()
        }
        pollWire((404, ""), models)
        require(configured.primaryTitles.contains(noMetrics) && configured.primaryTitles.contains(modelRow),
                "missing /metrics hid the independently public model ID")
        precondition(configured.rendered?.item(withTitle: modelTitle)?.isEnabled == true)
        for code in [401, 403] {
            pollWire((code, ""), models)
            require(configured.primaryTitles.contains(requiredAuth) && configured.primaryTitles.contains(modelRow),
                    "public health obscured metrics authentication or public metadata")
            precondition(!configured.primaryTitles.contains(noMetrics))
            // Move to a different readout before the next poll so each status is observed.
            pollWire((500, #"{"error":{"type":"not_supported_error"}}"#), models)
            require(configured.primaryTitles.contains(noMetrics), "disabled /metrics did not suggest --metrics")
        }
        pollWire((200, "process_cpu_seconds_total 9"), models)
        require(configured.primaryTitles.contains("Metrics: no llama.cpp measurements reported"),
                "unrelated Prometheus data looked like a llama.cpp sample")
        pollWire((200, "invalid metrics"), models)
        require(configured.primaryTitles.contains(unavailable), "invalid metrics did not report unavailable")

        let live: ExternalWire.Reply = (200, """
            llamacpp:predicted_tokens_seconds 31
            llamacpp:prompt_tokens_seconds 47
            llamacpp:tokens_predicted_total 59
            llamacpp:prompt_tokens_total 71
            llamacpp:n_decode_total 83
            llamacpp:requests_processing 0
            llamacpp:requests_deferred 2
            """)
        pollWire(live, (403, ""), health: .failed(.authentication))
        let liveTitles: Set<String> = ["Gen: 31 tok/s", "Prompt: 47 tok/s", "Generated: 59 tokens", "Prompt total: 71 tokens",
                                      "Decodes: 83", "Processing: 0", "Queued: 2", modelAuth]
        require(liveTitles.isSubset(of: configured.primaryTitles), "protected health or models hid public metrics")
        precondition(!configured.primaryTitles.contains { $0.hasSuffix(" — ready") || $0 == modelRow })
        precondition(configured.rendered?.item(withTitle: apiTitle)?.isEnabled == false && !configured.modelLoaded)
        pollWire((503, ""), models, health: .loading)
        require(configured.primaryTitles.contains("Metrics: stale") && configured.primaryTitles.contains(modelRow),
                "temporary metrics failure retained rates or hid public model while loading")
        precondition(!configured.primaryTitles.contains("Gen: 31 tok/s") &&
                     configured.rendered?.item(withTitle: modelTitle)?.isEnabled == false)

        pollWire(live, (200, #"{"data":[{"id":"unsafe\u202Etext"}]}"#))
        require(configured.primaryTitles.contains("Gen: 31 tok/s"), "metrics never recovered")
        precondition(!configured.primaryTitles.contains { $0.hasPrefix("Model: ") },
                     "an unsafe advertised ID was rendered")
        let prefix = String(repeating: "a", count: 76)
        let longID = " \(prefix)e\u{301}-tail "
        let largeGrapheme = "model-e" + String(repeating: "\u{301}", count: 200)
        let exactLimit = prefix + "🐱"
        for (rate, id, preview) in [(33, longID, prefix + "…"), (34, largeGrapheme, "model-…"), (35, exactLimit, exactLimit)] {
            let data = try JSONEncoder().encode(["data": [["id": id]]])
            pollWire((200, "llamacpp:predicted_tokens_seconds \(rate)"), (200, String(decoding: data, as: UTF8.self)))
            require(configured.primaryTitles.contains("Gen: \(rate) tok/s"), "long ID fixture did not finish polling")
            checkModelReadout(configured.primaryTitles.contains("Model: \(preview)"),
                              "missing bounded model ID preview at a grapheme boundary (rate \(rate))")
            invoke(configured.rendered!.item(withTitle: modelTitle)!)
            require(configuredCopies.last?.utf8.elementsEqual(id.utf8) == true, "copy did not preserve the full advertised ID")
        }
        pollWire((200, "llamacpp:predicted_tokens_seconds 36"), (200, #"{"data":[{"id":"\#(longID)\n\u202E"}]}"#))
        require(configured.primaryTitles.contains("Gen: 36 tok/s"), "unsafe long ID fixture did not finish polling")
        checkModelReadout(!configured.primaryTitles.contains { $0.hasPrefix("Model: ") },
                          "an unsafe long model ID was rendered")
        pollWire((200, "llamacpp:predicted_tokens_seconds 32"), (200, #"{"data":[{"id":"a"},{"id":"b"}]}"#))
        require(configured.primaryTitles.contains("Gen: 32 tok/s"), "partial metrics did not recover")
        precondition(configured.primaryTitles.contains("Generated: not reported") &&
                     !configured.primaryTitles.contains { $0.hasPrefix("Model: ") } &&
                     configured.rendered?.item(withTitle: modelTitle)?.isEnabled == false)
        configured.rebindDuringDetails = replacement
        pollWire(live, models)
        require(configured.primaryTitles.contains(unverified), "socket rebind during the GETs kept the old selection")
        precondition(!configured.primaryTitles.contains { $0.hasSuffix(" — ready") || $0.hasPrefix("Gen: ") || $0 == modelRow })
        precondition(configured.rendered?.item(withTitle: apiTitle)?.isEnabled == false)
        configured.rebindDuringDetails = nil
        configured.useExternalWire = false
        configured.injected = externalReport(replacement, .ready)
        configured.checkHealth()
        require(configured.metricsRequests.count == 1, "replacement external poll did not start")
        let cancelled = configured.metricsRequests.removeFirst()
        precondition(configured.prepareToQuit { _ in exit(1) } == .terminateNow)
        configured.injected = externalReport(endpoint, .ready)
        configured.checkHealth()
        require(configured.metricsRequests.count == 1, "cancelled external poll blocked its successor")
        cancelled.resume(returning: Metrics(generationRate: 999))
        tick()
        configured.checkHealth()
        tick()
        precondition(configured.metricsRequests.count == 1 && configured.primaryTitles.contains("Metrics: checking") &&
                     !configured.primaryTitles.contains { $0.hasPrefix("Model: ") || $0.hasPrefix("Gen: ") },
                     "late external response escaped cancellation or released the successor poll")
        configured.metricsRequests.removeFirst().resume(returning: Metrics(generationRate: 55))
        require(configured.primaryTitles.contains("Gen: 55 tok/s"), "current external poll did not complete")
        if !modelReadoutFailures.isEmpty {
            for failure in modelReadoutFailures { print("FAIL: \(failure)") }
            exit(1)
        }
        print("PASS: external selection, loading and partial public data, anonymous GETs, metrics failures, recovery and exact rebind/cancellation")
    }
}
