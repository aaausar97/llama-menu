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
    var externalFixture: Observation?
    var generation: UInt64 = 1
    var extraOwnedSocket = false
    var contested = false
    var observed: Bind = .standard
    var observedOwner: RuntimeID?
    var inventoryTarget: Bind?
    var checkedOwnedEndpoint: Bind?
    var ownedListenerMissing = false
    override func observesOwnedBind(_ pid: pid_t, at endpoint: Bind) async -> Bool {
        checkedOwnedEndpoint = endpoint
        guard let owner = RuntimeID.readLive(pid) else { return false }
        let owned = ownedListenerMissing ? Observation(runtime: owner, destination: nil, sockets: []) :
            Observation(runtime: owner, destination: observed, sockets: [Listener(bind: observed, generation: generation)],
                        contested: contested)
        let rows = externalFixture.map { [owned, $0] } ?? [owned]
        return Inventory.ownsBind(endpoint, owner: owner, in: rows)
    }
    override func inventory(childPID: pid_t?, target: Bind?) async -> (RuntimeID?, Inventory) {
        inventoryTarget = target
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
        if let externalFixture {
            return (owner, Inventory.reconcile([observation: result, externalFixture: .ready], current: [current, externalFixture],
                                               owner: owner, ownedEndpoint: target))
        }
        return (owner, Inventory.reconcile([observation: result], current: [current], owner: owner, ownedEndpoint: target))
    }
    var gateProof = false
    var authRequests: [CheckedContinuation<Inventory.AuthenticationProof, Never>] = []
    override func proveAuthentication(for observation: Observation, owner: RuntimeID, endpoint: Bind,
                                      key: BackendKey) async -> Inventory.AuthenticationProof {
        if gateProof { return await withCheckedContinuation { authRequests.append($0) } }
        return await super.proveAuthentication(for: observation, owner: owner, endpoint: endpoint, key: key)
    }

    var roleFailure: ProbeError?
    var roleRequests = 0
    var advertisedModel = "fake-advertised-model"
    override func proveRole(_ selection: ObservationSelection, role: ServerRole, key: BackendKey?) async throws -> String {
        roleRequests += 1
        if let roleFailure { throw roleFailure }
        return advertisedModel
    }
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

@MainActor
private extension NSAlert {
    static var portFixture: ((NSAlert) -> NSApplication.ModalResponse)?

    @objc dynamic func runPortFixture() -> Int {
        if let fixture = Self.portFixture { return fixture(self).rawValue }
        return runPortFixture()
    }

    static func withPortFixture(_ response: @escaping (NSAlert) -> NSApplication.ModalResponse, run: () -> Void) {
        let original = class_getInstanceMethod(NSAlert.self, #selector(NSAlert.runModal))!
        let replacement = class_getInstanceMethod(NSAlert.self, #selector(runPortFixture))!
        method_exchangeImplementations(original, replacement)
        portFixture = response
        defer {
            portFixture = nil
            method_exchangeImplementations(original, replacement)
        }
        run()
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

    @MainActor private static func checkServerPort(in root: String) throws {
        let suite = "llama-menu-port-tests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(512, forKey: "batchSize")
        let log = root + "/port-events", fake = root + "/port-server", model = "port-test.gguf"
        let dummy = "fixture_only_Port_Backend_0123456789"
        try Data("""
            #!/bin/bash
            trap 'echo stopped >> "\(log)"; exit' TERM
            echo started >> "\(log)"
            printf '%s\\n' "$@" >> "\(log)"
            if [[ "$LLAMA_API_KEY" == "\(dummy)" ]]; then echo keyed >> "\(log)"; fi
            for ((i=0;i<300;i++)); do /bin/sleep .05; done
            """.utf8).write(to: URL(fileURLWithPath: fake))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake)
        try Data().write(to: URL(fileURLWithPath: root + "/" + model))

        var copied: [String] = []
        let menu = Menu(preferences: defaults, clipboard: { copied.append($0) })
        menu.launchEnvironment = LaunchEnvironment(env: ["LLAMA_MODELS_DIR": root, "LLAMA_SERVER_BIN": fake], home: root)
        let target = Bind(host: "100.115.189.67", port: 8001), ipv6 = Bind(host: "fd12::beef", port: 8001)
        var assigned = Set([Bind.standard.host, target.host, ipv6.host])
        menu.launchEnvironment.bindAddressAvailability = { assigned.contains($0.text) ? .assigned : .unassigned }
        menu.copyListenerIsCurrent = { $0.observation == menu.detailsListener }
        defer { menu.copyListenerIsCurrent = { _ in false } }
        let api = "Copy API Endpoint (/v1)"
        func require(_ condition: @autoclosure () -> Bool, _ message: String) {
            let deadline = Date().addingTimeInterval(2)
            while !condition() {
                if Date() >= deadline { print("FAIL: \(message)"); exit(1) }
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            }
        }
        func invoke(_ item: NSMenuItem) {
            _ = (item.target as! NSObject).perform(item.action!, with: item)
        }
        func advanced(_ title: String) -> NSMenuItem? {
            menu.rendered?.item(withTitle: "Advanced Settings")?.submenu?.item(withTitle: title)
        }
        func hostMenu() -> NSMenu? {
            menu.rendered?.item(withTitle: "Advanced Settings")?.submenu?.items
                .first(where: { $0.title.hasPrefix("Server Host:") })?.submenu
        }
        func enterHost(_ text: String) {
            NSAlert.withPortFixture({ alert in
                (alert.accessoryView as! NSTextField).stringValue = text
                return .alertFirstButtonReturn
            }, run: { invoke(hostMenu()!.item(withTitle: "Edit Server Host…")!) })
        }
        func portMenu() -> NSMenu? {
            menu.rendered?.item(withTitle: "Advanced Settings")?.submenu?.items
                .first(where: { $0.title.hasPrefix("Server Port:") })?.submenu
        }
        func respond(_ result: Health, line: UInt = #line) {
            require(menu.healthRequests.count == 1, "missing or stacked port fixture probe at line \(line)")
            menu.healthRequests.removeFirst().resume(returning: result)
        }
        func sample(_ rate: Double) {
            require(menu.metricsRequests.count == 1, "no metrics at launched port")
            menu.metricsRequests.removeFirst().resume(returning: Metrics(generationRate: rate))
            require(menu.metricTitles.contains("Gen: \(Int(rate)) tok/s"), "missing port fixture metrics")
        }
        func copy(_ expected: String) {
            let before = copied.count
            let item = menu.rendered!.item(withTitle: api)!
            require(item.isEnabled, "owned copy disabled")
            invoke(item)
            require(copied.count == before + 1 && copied.last == expected, "copy did not use the verified owned port")
        }
        func history() -> String { (try? String(contentsOfFile: log, encoding: .utf8)) ?? "" }

        menu.updateMenu()
        require(advanced("Server Host: 127.0.0.1")?.submenu?.item(withTitle: "Edit Server Host…")?.isEnabled == true,
                "Advanced Settings lacks an editable Server Host defaulting to 127.0.0.1")
        require(menu.rendered?.item(withTitle: "Network") == nil, "draft GUI Tailnet controls are still present")
        require(portMenu()?.item(withTitle: "Edit Server Port…")?.isEnabled == true &&
                portMenu()?.item(withTitle: "Reset Server Port to 11434")?.isEnabled == true,
                "Advanced Settings lacks editable Server Port and dedicated reset")
        let modelItem = menu.rendered!.items.first { $0.representedObject as? String == model }!
        invoke(modelItem)
        menu.startServer()
        respond(.failed(.refused))
        respond(.ready)
        sample(31)
        let original = menu.observedOwner!
        copy("http://127.0.0.1:11434/v1")
        require(history().contains("started\n-m\n\(root)/\(model)\n--host\n127.0.0.1\n--port\n11434\n"),
                "default launch did not get the expected host and port argv")
        let before = history()

        menu.ownedListenerMissing = true
        menu.restartServer()
        require(menu.checkedOwnedEndpoint == .standard && menu.alert.contains("exclusive app-owned listener") &&
                menu.healthRequests.isEmpty && RuntimeID.readLive(original.pid) == original && history() == before,
                "process-only evidence allowed an unchecked same-endpoint replacement")
        menu.ownedListenerMissing = false
        let wildcard = Listener(bind: Bind(host: "0.0.0.0", port: Bind.standard.port), generation: 2)
        let distinct = Listener(bind: Bind(host: target.host, port: Bind.standard.port), generation: 3)
        func external(_ socket: Listener) -> Observation {
            Observation(runtime: RuntimeID(pid: 990, seconds: 2, micros: 0),
                        destination: socket.bind.destination, sockets: [socket])
        }
        menu.externalFixture = external(wildcard)
        menu.alert = ""
        menu.restartServer()
        require(menu.alert.contains("exclusive app-owned listener") && RuntimeID.readLive(original.pid) == original &&
                menu.healthRequests.isEmpty && history() == before, "wildcard conflict did not protect the child")
        let exact = Observation(runtime: original, destination: .standard, sockets: [Listener(bind: .standard, generation: 1)])
        require(Inventory.ownsBind(.standard, owner: original, in: [exact, external(distinct)]),
                "a distinct same-port address falsely collided with the owned bind")
        menu.externalFixture = nil

        // Keep an existing details poll in flight while entering invalid and valid input.
        menu.checkHealth()
        respond(.ready)
        require(menu.metricsRequests.count == 1, "missing in-flight owned details before port edit")
        var entries = ["+8001", "8001"]
        NSAlert.withPortFixture({ alert in
            let field = alert.accessoryView as! NSTextField
            if entries.count == 2 {
                require(field.stringValue == "11434", "port dialog did not prefill the saved port")
            } else {
                require(alert.informativeText.contains("ASCII decimal port from 1 to 65535") &&
                        field.stringValue == "+8001", "invalid edit did not explain the error and permit correction")
                require(defaults.object(forKey: "serverPort") == nil && menu.serverURL == "http://127.0.0.1:11434" &&
                        RuntimeID.read(original.pid) == original && history() == before, "invalid edit mutated settings or runtime")
            }
            field.stringValue = entries.removeFirst()
            return .alertFirstButtonReturn
        }, run: { invoke(portMenu()!.item(withTitle: "Edit Server Port…")!) })
        require(entries.isEmpty && defaults.string(forKey: "serverPort") == "8001", "corrected port was not persisted")
        require(menu.modelLoaded && menu.observedOwner == original && RuntimeID.read(original.pid) == original &&
                menu.serverURL == "http://127.0.0.1:11434" && menu.inventoryTarget == .standard &&
                history() == before && menu.healthRequests.isEmpty,
                "saving changed the running child, health or endpoint")
        require(portMenu()?.items.contains { $0.title.contains("Active managed port: 11434") && $0.title.contains("Restart Server") } == true,
                "pending port did not distinguish the active port or give restart guidance")
        sample(32)
        var hosts = ["example.test", "192.0.2.1", target.host]
        NSAlert.withPortFixture({ alert in
            let field = alert.accessoryView as! NSTextField
            switch hosts.count {
            case 3: require(field.stringValue == Bind.standard.host, "host dialog did not prefill the default")
            case 2: require(alert.informativeText.contains("single numeric unicast IP"), "invalid host error omitted guidance")
            default: require(alert.informativeText.contains("not assigned to an active local interface"), "unassigned host error omitted guidance")
            }
            require(defaults.object(forKey: "serverHost") == nil, "invalid host was saved")
            field.stringValue = hosts.removeFirst()
            return .alertFirstButtonReturn
        }, run: { invoke(hostMenu()!.item(withTitle: "Edit Server Host…")!) })
        require(hosts.isEmpty && defaults.string(forKey: "serverHost") == target.host &&
                hostMenu()?.items.contains { $0.title.contains("Active managed host: 127.0.0.1") } == true &&
                RuntimeID.readLive(original.pid) == original && history() == before, "host edit was not save-only")
        copy("http://127.0.0.1:11434/v1")

        assigned.remove(target.host)
        menu.updateMenu()
        require(advanced("Next launch unavailable: Server Host: \(target.host) is not assigned to an active local interface.") != nil &&
                menu.rendered?.item(withTitle: "Restart Server")?.isEnabled == true, "saved host preflight did not remain actionable")
        invoke(menu.rendered!.item(withTitle: "Restart Server")!)
        require(menu.alert.contains("not assigned") && menu.healthRequests.isEmpty &&
                RuntimeID.readLive(original.pid) == original && history() == before, "unavailable target stopped the child")
        copy("http://127.0.0.1:11434/v1")
        assigned.insert(target.host)
        menu.updateMenu()

        do {
            // This scratch child never listens; an injected availability result
            // represents its occupied TCP port without using sockets.
            let occupant = try OwnedChild(.init(executable: "/bin/sleep", arguments: ["8"], endpoint: target))
            let occupantPID = occupant.pid
            invoke(menu.rendered!.item(withTitle: "Restart Server")!)
            respond(.failed(.authentication))
            require(menu.checkedEndpoint == target && menu.alert.contains(target.description) && menu.alert.contains("occupied") &&
                    menu.modelLoaded && RuntimeID.read(original.pid) == original && history() == before &&
                    occupant.running && occupant.pid == occupantPID, "port conflict replaced or signalled a child")
            copy("http://127.0.0.1:11434/v1")
            try occupant.requestStop()
            require(!occupant.running && occupant.reaped, "scratch occupant did not exit during fixture cleanup")
        }

        invoke(menu.rendered!.item(withTitle: "Restart Server")!)
        respond(.failed(.refused))
        respond(.failed(.refused))
        menu.observed = target
        respond(.ready)
        sample(33)
        require(menu.observedOwner != original && history().contains("stopped\nstarted\n") &&
                history().contains("started\n-m\n\(root)/\(model)\n--host\n\(target.host)\n--port\n8001\n") &&
                menu.inventoryTarget == target && menu.detailsListener?.destination == target,
                "explicit restart did not use the selected host and port for argv, health and details")
        copy("http://\(target)/v1")

        let reloadedWithHost = Menu(preferences: UserDefaults(suiteName: suite)!, clipboard: { _ in })
        reloadedWithHost.launchEnvironment = menu.launchEnvironment
        require(reloadedWithHost.serverURL == "http://\(target)" && reloadedWithHost.settings.batchSize == 512,
                "host and port did not survive reload")
        enterHost("FD12:0::BEEF")
        copy("http://\(target)/v1")
        invoke(menu.rendered!.item(withTitle: "Restart Server")!)
        respond(.failed(.refused))
        require(menu.checkedEndpoint == ipv6, "different host on the same port skipped preflight")
        respond(.failed(.refused))
        menu.observed = ipv6
        respond(.ready)
        sample(35)
        require(menu.inventoryTarget == ipv6 && history().contains("--host\nfd12::beef\n--port\n8001\n"),
                "IPv6 was not canonicalized and traced through launch and health")
        copy("http://[fd12::beef]:8001/v1")
        invoke(hostMenu()!.item(withTitle: "Reset Server Host to 127.0.0.1")!)
        require(defaults.object(forKey: "serverHost") == nil && defaults.string(forKey: "serverPort") == "8001",
                "host-only reset changed another preference")
        copy("http://[fd12::beef]:8001/v1")

        menu.stopServer()
        let loopback = Bind(host: Bind.standard.host, port: 8001)
        menu.observed = loopback
        require(!menu.isRunning, "port fixture child did not stop")
        require(menu.serverURL == "http://127.0.0.1:8001" &&
                menu.rendered?.item(withTitle: api)?.isEnabled == false,
                "idle fallback did not use saved port or made an unverified port copyable")
        invoke(menu.rendered!.item(withTitle: "Refresh Server")!)
        let refreshing = menu.rendered
        respond(.ready)
        require(menu.rendered !== refreshing && menu.title.contains("Stopped") && menu.inventoryTarget == loopback,
                "refresh did not use the saved port or made an unowned bind actionable status")

        let reloaded = Menu(preferences: UserDefaults(suiteName: suite)!, clipboard: { _ in })
        reloaded.launchEnvironment = menu.launchEnvironment
        require(reloaded.serverURL == "http://127.0.0.1:8001" && reloaded.settings.batchSize == 512, "port or batch lost on reload")

        menu.launchEnvironment.env["LLAMA_SERVER_PORT"] = "8002"
        menu.updateMenu()
        require(portMenu()?.items.contains { $0.title.contains("8002") && $0.title.contains("LLAMA_SERVER_PORT") } == true &&
                menu.serverURL == "http://127.0.0.1:8002" && !menu.title.contains("127.0.0.1:8001"),
                "environment override not previewed or old fallback status remained")
        menu.customFlags = ["-m", root + "/" + model, "--port", "8003"]
        menu.updateMenu()
        let seed = try menu.editorArguments()
        require(portMenu()?.items.contains { $0.title.contains("8003") && $0.title.contains("Custom Flags") } == true &&
                menu.serverURL == "http://127.0.0.1:8003" && seed.prefix(6).suffix(2) == ["--port", "8003"],
                "custom port disagreed across preview, editor and idle fallback")
        menu.customFlags = []
        menu.launchEnvironment.env.removeValue(forKey: "LLAMA_SERVER_PORT")
        menu.launchEnvironment.env["LLAMA_SERVER_ALLOW_REMOTE"] = "1"
        menu.launchEnvironment.readBackendKey = { Data(dummy.utf8) }
        menu.gateProof = true
        menu.updateMenu()
        require(advanced("Custom Flags...")?.isEnabled == false, "auth enabled Custom Flags")
        invoke(menu.rendered!.item(withTitle: "Refresh Server")!)
        respond(.failed(.refused))
        require(menu.rendered?.item(withTitle: "Start Server")?.isEnabled == true, "free configured port did not restore Start")
        let beforeAuth = history()
        invoke(menu.rendered!.item(withTitle: "Start Server")!)
        respond(.failed(.refused))
        respond(.ready)
        require(menu.authRequests.count == 1 && !menu.modelLoaded && menu.checkedEndpoint == loopback &&
                history().hasSuffix("keyed\n") && history().dropFirst(beforeAuth.count).hasPrefix(
                    "started\n-m\n\(root)/\(model)\n--host\n127.0.0.1\n--port\n8001\n") &&
                !history().contains(dummy), "authenticated 8001 launch missing proof, credential or loopback argv")
        menu.authRequests.removeFirst().resume(returning: .verified)
        sample(34)
        require(menu.detailsKey?.value == dummy && menu.detailsListener?.destination == loopback, "auth probes used wrong key or endpoint")
        copy("http://127.0.0.1:8001/v1")

        let securedOwner = menu.observedOwner!
        let securedHistory = history()
        invoke(portMenu()!.item(withTitle: "Reset Server Port to 11434")!)
        require(defaults.object(forKey: "serverPort") == nil && menu.settings.batchSize == 512 &&
                RuntimeID.read(securedOwner.pid) == securedOwner && menu.modelLoaded && history() == securedHistory,
                "port-only reset changed batch or running child")
        copy("http://127.0.0.1:8001/v1")
        NSAlert.withPortFixture({ alert in
            let field = alert.accessoryView as! NSTextField
            require(field.stringValue == "11434", "reset port was not prefilled")
            field.stringValue = "65535"
            return .alertFirstButtonReturn
        }, run: { invoke(portMenu()!.item(withTitle: "Edit Server Port…")!) })
        require(defaults.string(forKey: "serverPort") == "65535", "upper-bound port edit was not saved")
        invoke(advanced("Reset to Defaults")!)
        require(defaults.object(forKey: "serverPort") == nil && defaults.object(forKey: "batchSize") == nil &&
                menu.modelLoaded && RuntimeID.read(securedOwner.pid) == securedOwner && history() == securedHistory,
                "Reset All did not clear preferences or changed the child")
        menu.stopServer()
        require(!menu.isRunning && menu.serverURL == "http://127.0.0.1:11434", "reset idle port not restored")
        print("PASS: menu Host/Port defaults, edits and persistence, assigned fixture argv, conflict-safe restart, active IPv4/IPv6 copy and auth")
    }

    @MainActor private static func checkModelTuningMenu(in root: String) throws {
        let suite = "llama-menu-model-tuning-tests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let modelA = "tuning-a.gguf", modelB = "tuning-b.gguf"
        let modelAPath = root + "/" + modelA
        let modelBPath = root + "/" + modelB
        let log = root + "/tuning-events", fake = root + "/tuning-server"
        for path in [modelAPath, modelBPath] { try Data().write(to: URL(fileURLWithPath: path)) }
        try Data("""
            #!/bin/bash
            trap 'echo stop >> "\(log)"; exit' TERM
            echo start >> "\(log)"
            printf '%s\\n' "$@" >> "\(log)"
            echo args-end >> "\(log)"
            for ((i=0;i<300;i++)); do /bin/sleep .05; done
            """.utf8).write(to: URL(fileURLWithPath: fake))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake)
        let menu = Menu(preferences: defaults)
        menu.launchEnvironment = LaunchEnvironment(env: ["LLAMA_MODELS_DIR": root, "LLAMA_SERVER_BIN": fake], home: root)
        func require(_ condition: @autoclosure () -> Bool, _ message: String) {
            let deadline = Date().addingTimeInterval(2)
            while !condition() {
                if Date() >= deadline { print("FAIL: \(message)"); exit(1) }
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            }
        }
        func respond(_ result: Health) {
            require(menu.healthRequests.count == 1, "missing tuning fixture health request")
            menu.healthRequests.removeFirst().resume(returning: result)
        }
        func invoke(_ item: NSMenuItem) {
            _ = (item.target as! NSObject).perform(item.action!, with: item)
        }
        func advanced(_ title: String) -> NSMenuItem {
            menu.rendered!.item(withTitle: "Advanced Settings")!.submenu!.item(withTitle: title)!
        }
        func hasAdvancedTitle(_ title: String) -> Bool {
            menu.rendered?.item(withTitle: "Advanced Settings")?.submenu?.items.contains(where: { $0.title == title }) == true
        }
        func modelItem(_ model: String) -> NSMenuItem {
            menu.rendered!.items.first { $0.representedObject as? String == model }!
        }
        func history() -> String { (try? String(contentsOfFile: log, encoding: .utf8)) ?? "" }
        func launches() -> [[String]] {
            let lines = history().split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            var groups: [[String]] = []
            var i = 0
            while i < lines.count {
                guard lines[i] == "start" else { i += 1; continue }
                i += 1
                var args: [String] = []
                var complete = false
                while i < lines.count {
                    let line = lines[i]
                    if line == "args-end" {
                        complete = true
                        i += 1
                        break
                    }
                    if line == "start" || line == "stop" {
                        break
                    }
                    args.append(line)
                    i += 1
                }
                if complete { groups.append(args) }
            }
            return groups
        }
        func flagValue(_ flag: String, in args: [String]) -> String? {
            guard let index = args.firstIndex(of: flag), index + 1 < args.count else { return nil }
            return args[index + 1]
        }
        func flagCount(_ flag: String, in args: [String]) -> Int {
            args.filter { $0 == flag }.count
        }
        func requireLaunch(_ args: [String], ctx: String, batch: String, cache: String, parallel: String?,
                           modelPath: String, label: String, endpoint: Bind = .standard) {
            require(flagValue("-m", in: args) == modelPath, "\(label): missing model path")
            require(flagValue("--host", in: args) == endpoint.host && flagCount("--host", in: args) == 1,
                    "\(label): missing or duplicated --host")
            require(flagValue("--port", in: args) == String(endpoint.port) && flagCount("--port", in: args) == 1,
                    "\(label): missing or duplicated --port")
            require(flagValue("--ctx-size", in: args) == ctx && flagCount("--ctx-size", in: args) == 1,
                    "\(label): wrong --ctx-size")
            require(flagValue("--batch-size", in: args) == batch && flagCount("--batch-size", in: args) == 1,
                    "\(label): wrong --batch-size")
            require(flagValue("--cache-type-k", in: args) == cache && flagCount("--cache-type-k", in: args) == 1,
                    "\(label): wrong --cache-type-k")
            require(flagValue("--cache-type-v", in: args) == cache && flagCount("--cache-type-v", in: args) == 1,
                    "\(label): wrong --cache-type-v")
            if let parallel {
                require(flagValue("--parallel", in: args) == parallel && flagCount("--parallel", in: args) == 1,
                        "\(label): wrong --parallel")
            } else {
                require(flagCount("--parallel", in: args) == 0, "\(label): unexpected --parallel")
            }
            require(menu.authRequests.isEmpty, "\(label): tuning flow unexpectedly requested remote auth proof")
        }

        menu.updateMenu()
        require(hasAdvancedTitle("Model tuning unavailable — Choose a model before editing model tuning"),
                "fresh menu did not explain unavailable model tuning")
        menu.customFlags = ["-m", modelAPath]
        menu.updateMenu()
        require(hasAdvancedTitle("Model tuning unavailable — Custom Flags supersede generated model tuning"),
                "custom flags hint did not take priority without a selected model")
        menu.customFlags = []
        menu.updateMenu()

        menu.checkHealth()
        respond(.ready)
        require(menu.title.contains("Stopped"), "inventory published a persistent conflict")
        require(modelItem(modelA).isEnabled, "occupied port disabled model selection")
        invoke(modelItem(modelA))
        require(advanced("Workload Presets").isEnabled && menu.healthRequests.isEmpty && history().isEmpty &&
                menu.rendered!.item(withTitle: "Start Server")?.isEnabled == true,
                "occupied selection left tuning or Start disabled, or launched")
        menu.startServer()
        require(menu.healthRequests.count == 1, "missing preflight")
        invoke(modelItem(modelB))
        require(!menu.rendered!.item(withTitle: "Start Server")!.isEnabled && advanced("Workload Presets").isEnabled,
                "preflight disabled tuning or enabled start")
        menu.startServer()
        respond(.failed(.refused))
        require(menu.isRunning && menu.selectedModel == modelB &&
                menu.rendered!.item(withTitle: "Apply Model")?.isEnabled == false &&
                menu.rendered!.item(withTitle: "Restart Server")?.isEnabled == false,
                "start completion stole selection or allowed a busy replacement")
        menu.applyModel()
        menu.restartServer()
        respond(.ready)
        require(menu.metricsRequests.count == 1, "model A did not reach details")
        require(modelItem(modelA).title.hasSuffix(" ✓") && menu.selectedModel == modelB,
                "running and selected identity confused")
        invoke(modelItem(modelA))
        menu.metricsRequests.removeFirst().resume(returning: Metrics(generationRate: 1))
        require(menu.isRunning && menu.modelLoaded, "model A did not become ready")
        // Injected readiness can precede the fixture shell writing its argv.
        // Compare lifecycle events only after the initial start is complete.
        require(launches().count == 1, "model A did not record its initial launch")
        require(menu.primaryTitles.contains("Gen: 1 tok/s") && !menu.primaryTitles.contains { $0.contains("not reported") },
                "partial metrics filled Settings with placeholders")
        let ownerA = menu.observedOwner
        let endpointA = menu.serverURL
        let before = history()

        let presetA = advanced("Workload Presets").submenu!.item(withTitle: WorkloadPreset.concurrentRequests.title)!
        invoke(presetA)
        require(menu.settings.modelTuning() == WorkloadPreset.concurrentRequests.tuning &&
                menu.isRunning && menu.observedOwner == ownerA && menu.serverURL == endpointA &&
                history() == before, "A preset changed lifecycle, PID or endpoint")
        let contextA = advanced("Context: 32K").submenu!.items.first { $0.title.hasPrefix("16K") }!
        invoke(contextA)
        require(menu.settings.contextSize == 16384 && menu.observedOwner == ownerA && history() == before,
                "A context edit changed lifecycle or PID")

        menu.customFlags = ["-m", modelAPath]
        menu.updateMenu()
        require(hasAdvancedTitle("Model tuning unavailable — Custom Flags supersede generated model tuning"),
                "custom flags did not explain that generated tuning is bypassed")
        menu.customFlags = []
        menu.updateMenu()

        invoke(menu.rendered!.item(withTitle: "Restart Server")!)
        respond(.failed(.refused))
        respond(.ready)
        require(menu.metricsRequests.count == 1, "A restart did not request tuning details")
        menu.metricsRequests.removeFirst().resume(returning: Metrics(generationRate: 2))
        require(launches().count == 2, "A restart did not produce exactly one replacement launch")
        requireLaunch(launches().last!, ctx: "16384", batch: "2048", cache: "q8_0", parallel: "2",
                      modelPath: modelAPath, label: "model A explicit restart")

        let pending = Bind(host: "192.0.2.1", port: 8001)
        menu.launchEnvironment.bindAddressAvailability = { [Bind.standard.host, pending.host].contains($0.text) ? .assigned : .unassigned }
        try menu.settings.selectServerHost(pending.host, defaults: defaults, check: menu.launchEnvironment.bindAddressAvailability)
        try menu.settings.selectServerPort(String(pending.port), defaults: defaults)
        invoke(modelItem(modelB))
        require(modelItem(modelA).title.hasSuffix(" ✓") && !modelItem(modelB).title.hasSuffix(" ✓") &&
                menu.healthRequests.isEmpty && launches().count == 2, "selection replaced the running model")
        require(menu.rendered?.item(withTitle: "Restart Server")?.isEnabled == true, "selecting B removed Restart")
        invoke(menu.rendered!.item(withTitle: "Apply Model")!)
        respond(.failed(.refused))
        respond(.ready)
        require(menu.metricsRequests.count == 1, "model B switch did not request details")
        menu.metricsRequests.removeFirst().resume(returning: Metrics(generationRate: 3))
        require(launches().count == 3 && menu.checkedEndpoint == .standard &&
                menu.serverURL == endpointA && defaults.string(forKey: "serverPort") == String(pending.port) &&
                defaults.string(forKey: "serverHost") == pending.host,
                "Apply Model changed the active endpoint or discarded the pending Host/Port")
        requireLaunch(launches().last!, ctx: "16384", batch: "2048", cache: "q8_0", parallel: nil,
                      modelPath: modelBPath, label: "model B initial launch")

        let presetB = advanced("Workload Presets").submenu!.item(withTitle: WorkloadPreset.singleRequest.title)!
        let beforeB = history()
        invoke(presetB)
        require(menu.settings.modelTuning() == WorkloadPreset.singleRequest.tuning && history() == beforeB,
                "B preset changed lifecycle unexpectedly")

        defaults.set(512, forKey: "batchSize")
        invoke(advanced("Revert Model Tuning to Fallback"))
        require(advanced("Batch Size: 512").isEnabled, "revert did not restore displayed legacy batch fallback")
        let contextAfterRevert = advanced("Context: 16K").submenu!.items.first { $0.title.hasPrefix("32K") }!
        invoke(contextAfterRevert)
        let persistedB = GUISettings.load(for: modelBPath, defaults: defaults).modelTuning()
        require(persistedB.batchSize == 512 && persistedB.contextSize == 32768,
                "context-only edit after revert lost displayed legacy batch fallback")

        invoke(modelItem(modelA))
        invoke(menu.rendered!.item(withTitle: "Apply Model")!)
        respond(.failed(.refused))
        respond(.ready)
        require(menu.metricsRequests.count == 1, "switch back to A did not request details")
        menu.metricsRequests.removeFirst().resume(returning: Metrics(generationRate: 4))
        require(launches().count == 4, "switch back to A did not produce a launch")
        requireLaunch(launches().last!, ctx: "16384", batch: "2048", cache: "q8_0", parallel: "2",
                      modelPath: modelAPath, label: "model A restored launch")

        invoke(modelItem(modelB))
        invoke(menu.rendered!.item(withTitle: "Restart Server")!)
        respond(.failed(.refused))
        respond(.failed(.refused))
        menu.observed = pending
        respond(.ready)
        require(menu.metricsRequests.count == 1, "restart on pending Host/Port did not request details")
        menu.metricsRequests.removeFirst().resume(returning: Metrics(generationRate: 5))
        require(launches().count == 5 && menu.checkedEndpoint == pending && menu.serverURL == "http://\(pending)",
                "Restart did not apply the selected model and pending Host/Port")
        requireLaunch(launches().last!, ctx: "32768", batch: "512", cache: "q8_0", parallel: nil,
                      modelPath: modelBPath, label: "model B restart at pending endpoint", endpoint: pending)

        menu.stopServer()
        print("PASS: selection/tuning save-only; Apply Model restores A→B→A profiles on the active Host/Port; separate Restart applies pending Host/Port")
    }

    @MainActor private static func checkDropdownOwnership() {
        let suite = "llama-menu-dropdown.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let menu = Menu(preferences: defaults)
        menu.launchEnvironment.env["LLAMA_SERVER_HOST"] = "127.0.0.1"
        menu.launchEnvironment.env["LLAMA_SERVER_PORT"] = "23456"
        let bind = Bind(host: "127.0.0.1", port: 23456)
        let runtime = RuntimeID(pid: 402, seconds: 10, micros: 1)
        let listener = Observation(runtime: runtime, destination: bind, sockets: [Listener(bind: bind, generation: 1)])
        let processOnly = Observation(runtime: runtime, destination: nil, sockets: [])
        let nonLoopback = Bind(host: "192.0.2.1", port: bind.port)
        let nonLoopbackListener = Observation(runtime: runtime, destination: nonLoopback,
                                              sockets: [Listener(bind: nonLoopback, generation: 2)])
        let external = "Started outside llama-menu · read-only"
        let api = "Copy API Endpoint (/v1)"
        let model = "Copy Advertised Model ID"
        let manage = ["Stop Server", "Restart Server", "Unload Model"]
        var failures = 0
        func wait(_ done: () -> Bool) {
            let deadline = Date().addingTimeInterval(2)
            while !done() {
                if Date() >= deadline { print("FAIL: dropdown inventory did not publish"); exit(1) }
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            }
        }
        func poll(_ inventory: Inventory) {
            let previous = menu.rendered
            menu.injected = inventory
            menu.checkHealth()
            wait { menu.rendered != nil && menu.rendered !== previous }
        }
        func expect(_ state: String, _ check: ([String], (String) -> Bool) -> Bool) {
            let compact = menu.makeDropdownMenu()
            let lines = compact.items.prefix { !$0.isSeparatorItem }.map(\.title)
            let enabled: (String) -> Bool = { compact.item(withTitle: $0)?.isEnabled == true }
            // Host memory is independent of listener state and optional.
            if !check(lines.filter { !$0.hasPrefix("Swap:") && !$0.hasPrefix("Pressure:") && $0 != "Try a smaller model" }, enabled) ||
                lines.contains(where: { $0.hasPrefix("RAM: ") }) {
                print("FAIL: compact dropdown \(state): \(lines)")
                failures += 1
            }
        }
        func stopped(_ lines: [String], _ enabled: (String) -> Bool) -> Bool {
            lines == ["Stopped"] && !enabled("Start Server") && !(manage + [api, model]).contains(where: enabled)
        }

        poll(Inventory(fallback: .failed(.refused)))
        expect("no process", stopped)
        poll(Inventory(rows: [.init(observation: listener, health: .ready)]))
        wait { menu.metricsRequests.count == 1 }
        menu.metricsRequests.removeFirst().resume(returning: Metrics(generationRate: 12, generated: 42))
        wait { menu.rendered?.item(withTitle: model)?.isEnabled == true }
        expect("verified external listener") { lines, enabled in
                lines.first == external && lines.filter { $0 == external }.count == 1 &&
                lines.contains("Endpoint: \(bind) · Ready") &&
                lines.contains("Generation: 12 tok/s") && lines.contains("Generated: 42 tokens") &&
                enabled(api) && enabled(model) && !(manage + ["Start Server"]).contains(where: enabled)
        }
        for (error, warning) in [(ProbeError.authentication, "Metrics: authentication required (no key reused)"),
                                 (.offline, "Metrics: stale"),
                                 (.unsupported, "Enable --metrics on the next manual launch")] {
            poll(Inventory(rows: [.init(observation: listener, health: .ready)]))
            wait { menu.metricsRequests.count == 1 }
            menu.metricsRequests.removeFirst().resume(throwing: error)
            wait { menu.makeDropdownMenu().item(withTitle: warning) != nil }
            expect("selected external \(warning)") { lines, enabled in
                lines == [external, "Endpoint: \(bind) · Ready", warning] &&
                    enabled(api) && !enabled(model) && !manage.contains(where: enabled)
            }
        }
        poll(Inventory(rows: [.init(observation: listener, health: nil)]))
        wait { menu.metricsRequests.count == 1 }
        let prior = menu.rendered
        menu.metricsRequests.removeFirst().resume(throwing: ProbeError.unsupported)
        wait { menu.rendered !== prior }
        expect("selected external unknown health") { lines, enabled in
            lines.contains("Endpoint: \(bind) · Status unknown") && !enabled(api) && !enabled(model)
        }
        poll(Inventory(fallback: .failed(.refused)))
        expect("external exit clears status and stale samples", stopped)
        for (state, observation) in [("process without a listener", processOnly),
                                     ("independent non-loopback listener", nonLoopbackListener)] {
            poll(Inventory(rows: [.init(observation: observation, health: nil)], fallback: .failed(.refused)))
            expect(state) { lines, enabled in
                lines == ["Stopped"] && !(manage + [api, model]).contains(where: enabled)
            }
        }
        for (state, health) in [("generic responding endpoint", Health.ready),
                                ("generic TCP conflict", .failed(.occupied)),
                                ("unknown endpoint after conflict", .failed(.timeout))] {
            poll(Inventory(fallback: health))
            expect(state, stopped)
        }
        poll(Inventory(fallback: .failed(.refused)))
        expect("conflict clears after refusal", stopped)
        defaults.set(true, forKey: "combinedProfile")
        menu.launchEnvironment.env["LLAMA_SERVER_PORT"] = "11434"
        let pair = "Chat + Embeddings · Stopped"
        // Only the synthetic interface and loopback exist in this fixture.
        menu.launchEnvironment.bindAddressAvailability = { ["127.0.0.1", "192.0.2.1"].contains($0.text) ? .assigned : .unassigned }
        let sockets = [UInt16(8081), 11434].map { port -> Inventory.Row in
            let address = Bind(host: "192.0.2.1", port: port)
            let id = RuntimeID(pid: pid_t(port), seconds: 10, micros: 1)
            return .init(observation: Observation(runtime: id, destination: address,
                         sockets: [Listener(bind: address, generation: 1)]), health: nil)
        }
        for host in ["127.0.0.1", "192.0.2.1"] {
            menu.launchEnvironment.env["LLAMA_SERVER_HOST"] = host
            poll(Inventory(rows: sockets, fallback: .failed(.refused)))
            let expected = [pair]
            expect("pair \(host)") { lines, enabled in lines == expected && !enabled(api) && !enabled(model) }
            let settings = menu.makeMenu().items.prefix { !$0.isSeparatorItem }.map(\.title)
            if settings != expected || !menu.metricsRequests.isEmpty {
                print("FAIL: Settings \(host): \(settings)"); failures += 1
            }
        }
        if failures != 0 { exit(1) }
        print("PASS: compact dropdown ownership, external sampling, stale clearance and no persistent conflict")
    }

    @MainActor static func checkFailures(in root: String) throws {
        let suite = "failure-tests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        let binary = root + "/failure-server"
        let previous = String(cString: getenv("LLAMA_SERVER_BIN"))
        defer {
            defaults.removePersistentDomain(forName: suite)
            setenv("LLAMA_SERVER_BIN", previous, 1)
        }
        setenv("LLAMA_SERVER_BIN", binary, 1)
        var copies: [String] = []
        let menu = Menu(preferences: defaults, clipboard: { copies.append($0) })
        menu.customFlags = ["-m", root + "/SENTINEL.gguf"]
        menu.readMacMemory = { .init(swap: 0, pressure: 2) }
        func wait(_ condition: @autoclosure () -> Bool, _ message: String) {
            let deadline = Date().addingTimeInterval(3)
            while !condition() {
                if Date() >= deadline { print("FAIL: \(message) \(menu.primaryTitles.prefix(4))"); exit(1) }
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            }
        }
        func reply(_ health: Health) {
            wait(menu.healthRequests.count == 1, "missing health request")
            menu.healthRequests.removeFirst().resume(returning: health)
        }
        func launch(_ script: String) throws {
            try Data(("#!/bin/bash\n" + script).utf8).write(to: URL(fileURLWithPath: binary))
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary)
            menu.startServer()
            reply(.failed(.refused))
        }
        func copy(_ role: String) -> String {
            let snapshot = menu.makeMenu()
            let index = snapshot.indexOfItem(withTitle: "Copy Last Failure · " + role)
            precondition(index >= 0)
            let count = copies.count
            let action = snapshot.items[index]
            precondition(action.target === menu && action.isEnabled)
            _ = menu.perform(action.action!, with: action)
            precondition(copies.count == count + 1)
            let value = copies.last!
            precondition(value.utf8.count < 512 && !value.contains("SENTINEL") && !value.contains(root))
            return value
        }
        precondition(!menu.makeMenu().items.contains { $0.title.contains("Last Failure") })
        try launch("""
            echo 'prompt: out of memory /private/SENTINEL' >&2
            echo 'main: exiting due to model loading error' >&2
            exit 1
            """)
        wait(!menu.healthRequests.isEmpty || !menu.isRunning && menu.primaryTitles.contains { $0.contains("Startup") }, "exit not observed")
        if !menu.healthRequests.isEmpty { reply(.failed(.refused)) }
        wait(!menu.isRunning && menu.primaryTitles.contains { $0.contains("model load failed") }, "startup reason lost")
        let chat = copy("Chat")
        precondition(chat.contains("Startup") && chat.contains("Warning") && chat.contains("swap used: 0") &&
                     !chat.contains("allocation"))
        print("PASS: early exit retains safe startup evidence and memory snapshot")
        defaults.set("embeddings", forKey: "serverRole")
        menu.roleFailure = .http(500)
        menu.readMacMemory = { .init(swap: 1024, pressure: 4) }
        try launch("exec /bin/sleep 5")
        reply(.ready)
        wait(menu.primaryTitles.contains { $0.contains("HTTP 500") }, "role failure lost")
        wait(menu.primaryTitles.contains("Copy Last Failure · Embeddings"), "missing role diagnostics")
        let generic = copy("Embeddings")
        precondition(generic.contains("HTTP 500") && generic.contains("Critical") && !generic.contains("allocation") &&
                     !generic.contains("smaller") && copy("Chat") == chat)
        menu.stopServer()
        wait(!menu.isRunning, "stop failed")
        precondition(copy("Embeddings") == generic)
        menu.roleFailure = .allocation(500)
        menu.readMacMemory = { .init(swap: nil, pressure: nil) }
        try launch("exec /bin/sleep 0.7")
        reply(.ready)
        wait(menu.primaryTitles.contains { $0.contains("allocation failed") }, "allocation not visible")
        let compact = menu.makeDropdownMenu().items.prefix { !$0.isSeparatorItem }.map(\.title)
        let line = compact.first { $0.contains("allocation failed") }!
        let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        precondition(line.contains("Embeddings") && line.contains("500") &&
                     (line as NSString).size(withAttributes: [.font: font]).width < 440)
        let allocation = copy("Embeddings")
        precondition(allocation.contains("smaller") && !allocation.contains("pressure") && !allocation.contains("swap"))
        RunLoop.current.run(until: Date().addingTimeInterval(0.9))
        menu.checkHealth()
        wait(!menu.isRunning, "unexpected exit not collected")
        precondition(copy("Embeddings").contains("allocation failed") && copy("Chat") == chat)
        print("PASS: role-isolated failure copy, pressure is not a cause, compact width and exit retention")
        try launch("exec /bin/sleep 15")
        reply(.ready)
        wait(menu.primaryTitles.contains { $0.contains("API: HTTP 500 · allocation failed") }, "missing new role failure")
        let requests = menu.roleRequests
        menu.roleFailure = nil
        func views() -> [String] {
            [menu.makeMenu(), menu.makeDropdownMenu()].map { snapshot in
                snapshot.items.prefix { !$0.isSeparatorItem }.map(\.title).joined(separator: "\n")
            }
        }
        menu.readMacMemory = { .init(swap: 1024, pressure: 1) }
        menu.checkHealth()
        reply(.failed(.http(500)))
        wait(copy("Embeddings").contains("Health: HTTP 500"), "health observation missing")
        let latest = copy("Embeddings")
        precondition(latest.contains("Normal") && latest.contains("1 KiB"))
        precondition(views().allSatisfy { $0.contains("Health: HTTP 500") && !$0.contains("allocation failed") },
                     "stale role failure alongside newer health failure")
        menu.checkHealth()
        reply(.loading)
        wait(menu.title.contains("loading"), "loading not published")
        precondition(views().allSatisfy { !$0.contains("HTTP 500") } && copy("Embeddings") == latest)
        menu.readMacMemory = { .init(swap: 2048, pressure: 4) }
        menu.checkHealth()
        reply(.ready)
        wait(menu.title.contains("not ready"), "cached proof must still block readiness")
        precondition(!menu.modelLoaded && menu.roleRequests == requests && menu.metricsRequests.isEmpty)
        precondition(copy("Embeddings") == latest && views().allSatisfy { !$0.contains("allocation failed") },
                     "cached proof fabricated new API evidence")
        let refresh = menu.makeMenu().item(withTitle: "Refresh Server")!
        _ = menu.perform(refresh.action!, with: refresh)
        reply(.ready)
        wait(menu.metricsRequests.count == 1 && menu.modelLoaded, "fresh role proof did not recover")
        menu.metricsRequests.removeFirst().resume(returning: Metrics(generationRate: 0))
        wait(menu.primaryTitles.contains { $0.contains("fake-advertised-model") }, "recovered model missing")
        precondition(menu.roleRequests == requests + 1 && copy("Embeddings") == latest && copy("Chat") == chat)
        precondition(views().allSatisfy { !$0.contains("HTTP 500") && !$0.contains("not ready") })
        menu.stopServer()
        wait(!menu.isRunning, "recovered child did not stop")
        precondition(copy("Embeddings") == latest)
        print("PASS: cached role failure blocks readiness without replaying evidence; manual refresh recovers")
        try launch("""
            sleep 1.5
            echo 'libc++abi: terminating due to uncaught exception of type std::bad_alloc: std::bad_alloc' >&2
            exit 1
            """)
        reply(.failed(.http(500)))
        wait(menu.primaryTitles.contains { $0.contains("Health: HTTP 500") }, "missing startup probe")
        precondition(copy("Embeddings").contains("Critical"))
        menu.readMacMemory = { .init(swap: 4096, pressure: 1) }
        reply(.loading)
        wait(!menu.isRunning && views().allSatisfy { $0.contains("Startup: allocation failed") && !$0.contains("500") },
             "startup allocation evidence masked by health probe")
        let exited = copy("Embeddings")
        precondition(exited.contains("Startup: allocation failed") && exited.contains("Normal") &&
                     exited.contains("4 KiB") && copy("Chat") == chat)
        print("PASS: confirmed startup failure supersedes health probe with exit-time memory")
        menu.testFastStartup = true
        try launch("exec /bin/sleep 15")
        for _ in 1...60 { reply(.failed(.http(500))) }
        wait(menu.testStartupTimedOut, "startup did not reach timeout")
        menu.testFastStartup = false
        let timedOut = copy("Embeddings")
        precondition(timedOut.contains("Health: HTTP 500"))
        menu.checkHealth()
        reply(.loading)
        wait(menu.title.contains("loading"), "missing loading after timeout")
        let clean = views().allSatisfy { !$0.contains("HTTP 500") && !$0.contains("not ready") }
        precondition(menu.testStartupTimedOut && !menu.modelLoaded && menu.roleRequests == requests + 1 &&
                     copy("Embeddings") == timedOut)
        menu.stopServer()
        wait(!menu.isRunning, "timed out child did not stop")
        precondition(clean, "startup timeout leaked stale HTTP diagnosis while loading")
        print("PASS: loading after startup timeout retains the HTTP failure only in history")
        try launch("""
            echo 'libc++abi: terminating due to uncaught exception of type std::bad_alloc: std::bad_alloc' >&2
            echo 'main: exiting due to model loading error' >&2
            exit 1
            """)
        wait(!menu.healthRequests.isEmpty || !menu.isRunning && menu.primaryTitles.contains { $0.contains("Startup") },
             "startup exit not observed")
        if !menu.healthRequests.isEmpty { reply(.failed(.refused)) }
        wait(!menu.isRunning && menu.primaryTitles.contains { $0.contains("Startup") && $0.contains("allocation failed") },
             "lost explicit allocation failure")
        precondition(copy("Embeddings").contains("allocation failed"))
        try launch("exec /bin/sleep 5")
        reply(.failed(.http(500)))
        wait(menu.makeDropdownMenu().items.contains { $0.title.contains("Health: HTTP 500") }, "missing health stage")
        precondition(copy("Embeddings").contains("Health: HTTP 500"))
        menu.stopServer()
        wait(!menu.isRunning, "failed health stop")
        try launch("exit 0")
        try FileManager.default.removeItem(atPath: binary)
        wait(!menu.alert.isEmpty, "spawn failure not reported")
        precondition(!menu.alert.contains(root) && copy("Embeddings").contains("could not start"))
        menu.alert = ""
        menu.startServer()
        wait(!menu.alert.isEmpty, "missing executable not reported")
        precondition(!menu.alert.contains(root) && menu.alert.contains("LLAMA_SERVER_BIN"), "executable path leaked")
        print("PASS: owned allocation signature, health stage and safe spawn error")
    }

    @MainActor static func main() throws {
        let root = CommandLine.arguments[1]
        checkDropdownOwnership()
        try checkFailures(in: root)
        if CommandLine.arguments.dropFirst(2).first == "endpoint" {
            try checkServerPort(in: root)
            return
        }
        checkObservationTimeline()
        try checkServerPort(in: root)
        try checkModelTuningMenu(in: root)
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
        func respond(_ result: Health, line: UInt = #line) {
            require(menu.healthRequests.count == 1, "missing or stacked health request at line \(line) (\(menu.title))")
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
        require(menu.alert.contains("occupied") && menu.alert.contains("authentication") &&
                menu.title.contains("Stopped"), "preflight did not report the conflict only on attempt")
        menu.restartServer()
        menu.stopServer()
        menu.unload()
        require(!menu.isRunning && history().isEmpty, "external endpoint adopted")
        for title in ["Stop Server", "Restart Server", "Unload Model"] {
            require(menu.rendered?.item(withTitle: title)?.isEnabled == false, "external control enabled: \(title)")
        }
        require(menu.rendered?.item(withTitle: "Start Server")?.isEnabled == true, "conflict stranded Start")
        require(menu.prepareToQuit { _ in exit(1) } == .terminateNow, "external server blocked quit")
        let beforePoll = menu.rendered
        menu.checkHealth()
        respond(.failed(.refused))
        require(menu.rendered !== beforePoll && menu.rendered?.item(withTitle: "Start Server")?.isEnabled == true,
                "idle poll did not finish with Start still available")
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
        let ambiguity = "Multiple or overlapping listeners"
        require(menu.primaryTitles.contains(ambiguity), "missing inventory ambiguity")
        precondition(!menu.primaryTitles.contains { $0.contains("read-only") || $0.contains("PID:") })
        precondition(menu.rendered!.items.prefix { !$0.isSeparatorItem }.allSatisfy { !$0.isEnabled && $0.action == nil })
        precondition(menu.rendered?.item(withTitle: "Copy API Endpoint (/v1)")?.isEnabled == false &&
                     menu.rendered?.item(withTitle: "Copy Advertised Model ID")?.isEnabled == false)

        precondition(!menu.modelLoaded && !menu.isRunning && menu.metricsRequests.isEmpty)
        precondition(menu.rendered?.item(withTitle: "Start Server")?.isEnabled == true)
        menu.injected = nil
        menu.checkHealth()
        respond(.failed(.refused))
        require(menu.title.contains("Stopped") && !menu.primaryTitles.contains(ambiguity), "stale external listener")
        print("PASS: neutral ambiguous conflict, process-only suppression and no adoption")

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
        require(!menu.modelLoaded && menu.rendered?.item(withTitle: "Restart Server")?.isEnabled == false,
                "ambiguous socket incorrectly inherited verified role readiness")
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
        tick()
        require(!menu.modelLoaded && menu.rendered?.item(withTitle: "Restart Server")?.isEnabled == false,
                "contested owned row retained readiness")
        precondition(menu.metricsRequests.isEmpty)
        menu.contested = false
        menu.extraOwnedSocket = false
        print("PASS: grouped and contested sockets do not inherit role readiness; Stop remains available")

        menu.checkHealth()
        respond(.ready)
        require(menu.metricsRequests.count == 1, "no metrics after readiness")
        menu.metricsRequests.removeFirst().resume(throwing: ProbeError.invalidPayload)
        require(menu.metricTitles.contains("Gen: unavailable"), "invalid first sample was not unavailable")
        menu.checkHealth()
        respond(.ready)
        require(menu.metricsRequests.count == 1, "unavailable sample prevented polling")
        menu.metricsRequests.removeFirst().resume(returning: Metrics(generationRate: 33, generated: 77))
        require(Set(["Gen: 33 tok/s", "Generated: 77 tokens"]).isSubset(of: menu.metricTitles), "missing live metrics")
        let endpointTitle = menu.rendered!.items.first { $0.title.hasPrefix("This app  ") }!.title
        menu.generation += 1
        menu.checkHealth()
        respond(.ready)
        require(menu.metricsRequests.count == 1, "missing gated metrics for rebound listener")
        precondition(menu.rendered?.item(withTitle: endpointTitle) != nil && menu.modelLoaded)
        precondition(!menu.primaryTitles.contains("Gen: 33 tok/s") && menu.metricTitles.contains("Generated: checking"),
                     "same-address rebind inherited metrics while new sample was pending")
        precondition(menu.rendered?.item(withTitle: "Copy API Endpoint (/v1)")?.isEnabled == false &&
                     menu.rendered?.item(withTitle: "Copy Advertised Model ID")?.isEnabled == false,
                     "same-address rebind inherited copy values")
        print("PASS: unchanged endpoint text, new socket generation clears rate and counts before metrics return")
        menu.metricsRequests.removeFirst().resume(returning: Metrics(generationRate: 41))
        require(menu.metricTitles.contains("Gen: 41 tok/s"), "new listener missing metrics")
        menu.checkHealth()
        respond(.ready)
        require(menu.metricsRequests.count == 1, "no metrics refresh")
        menu.metricsRequests.removeFirst().resume(throwing: ListenerChanged())
        require(!menu.modelLoaded && !menu.primaryTitles.contains { $0.contains("tok/s") } &&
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
        precondition(!menu.primaryTitles.contains { $0.contains("tok/s") }, "stale rate after unavailable metrics")
        menu.checkHealth()
        respond(.ready)
        require(menu.metricsRequests.count == 1, "no stalled metrics")
        let oldMetrics = menu.metricsRequests.removeFirst()
        menu.checkHealth()
        tick()
        precondition(menu.healthRequests.isEmpty, "overlapping periodic poll")
        let missing = NSMenuItem()
        missing.representedObject = "missing.gguf"
        let savedFlags = menu.customFlags
        menu.selectModel(missing)
        require(menu.customFlags == savedFlags && menu.healthRequests.isEmpty, "selection cleared Custom Flags")
        menu.customFlags = []
        menu.restartServer()
        menu.customFlags = savedFlags
        require(menu.alert.contains("Model not found") && !menu.alert.contains(root), "launch error leaked model path")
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
        precondition(!menu.primaryTitles.contains { $0.contains("tok/s") } && menu.healthRequests.isEmpty,
                     "stale metrics or cleared new poll")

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
        menu.selectModel(newModel)
        menu.customFlags = []
        menu.restartServer()
        require(menu.alert.contains("Keychain") && !menu.alert.contains("private fixture diagnostic"), "GUI did not report key failure safely")
        menu.customFlags = ordinaryFlags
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
        precondition(!menu.primaryTitles.contains { $0.contains("tok/s") })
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
        menu.customFlags = []
        menu.selectModel(newModel)
        menu.startServer()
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
        require(menu.metricTitles.contains("Gen: 51 tok/s"), "verified GUI metrics missing")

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
                !menu.primaryTitles.contains { $0.contains("tok/s") }, "reset did not render new counts while suppressing both rates")
        refreshVerified()
        menu.metricsRequests.removeFirst().resume(returning: Metrics(generationRate: 0, promptRate: 0, deferred: 0))
        require(Set(["Gen: 0 tok/s", "Prompt: 0 tok/s", "Queued: 0"]).isSubset(of: menu.metricTitles),
                "valid zero measurements were not rendered")
        refreshVerified()
        menu.metricsRequests.removeFirst().resume(throwing: ProbeError.unsupported)
        require(menu.metricTitles.contains("Gen: not supported"), "unsupported result did not replace the sample")
        refreshVerified()
        menu.metricsRequests.removeFirst().resume(throwing: ProbeError.offline)
        require(menu.metricTitles.contains("Gen: stale") && !menu.primaryTitles.contains { $0.contains("tok/s") },
                "a failed refresh left a live metric")
        refreshVerified()
        menu.metricsRequests.removeFirst().resume(returning: Metrics(generationRate: 51))
        require(menu.metricTitles.contains("Gen: 51 tok/s"), "live metrics did not return after stale data")
        let priorAPI = menu.rendered!.item(withTitle: apiTitle)!
        let priorModel = menu.rendered!.item(withTitle: modelTitle)!
        let inFlight = copyCheck(priorAPI)

        menu.checkHealth()
        respond(.ready)
        require(menu.authRequests.count == 1, "the same listener was not rechecked")
        precondition(menu.modelLoaded && menu.metricTitles.contains("Gen: 51 tok/s") && menu.metricsRequests.isEmpty,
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
        require(menu.metricTitles.contains("Gen: 52 tok/s"), "successful retry did not restore metrics")
        let oldAPI = menu.rendered!.item(withTitle: apiTitle)!
        let oldModel = menu.rendered!.item(withTitle: modelTitle)!
        let oldListener = menu.detailsListener
        menu.generation += 1
        refreshVerified()
        precondition(menu.detailsListener != oldListener)
        // Identical displayed URL and model ID on a different socket must not
        // make an item rendered for the old socket current again.
        menu.metricsRequests.removeFirst().resume(returning: Metrics(generationRate: 53))
        require(menu.metricTitles.contains("Gen: 53 tok/s"), "replacement listener did not supply fresh details")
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
                                            "Queued: not reported", "Backend Decode Calls: 12"]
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
        require(configured.title.contains("Stopped") && configured.serverURL == "http://[::1]:23456",
                "fallback status claimed the configured IPv6 listener")
        let unverified = "Telemetry: no verified loopback listener"
        precondition(!configured.primaryTitles.contains(unverified) && configured.detailsListener == nil)
        configured.injected = Inventory(rows: [.init(observation: idle, health: nil)])
        configured.checkHealth()
        require(configured.title.contains("Stopped") && !configured.primaryTitles.contains(unverified),
                "process-only observation claimed a listener")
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
        configured.customFlags = ["-m", "fixture.gguf"]
        configured.updateMenu()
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
                                      "Backend Decode Calls: 83", "Processing: 0", "Queued: 2", modelAuth]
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
        require(configured.title.contains("Stopped") && !configured.primaryTitles.contains(unverified), "socket rebind during the GETs kept the old selection")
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
