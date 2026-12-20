import Cocoa

@MainActor
private final class FixtureMenu: AppDelegate {
    var rendered: NSMenu?
    var failure: String?
    var ownedListener: Observation?
    var publication: (listener: Observation, url: URL)?
    override func inventory(childPID: pid_t?) async -> (RuntimeID?, Inventory) {
        let (owner, report) = await super.inventory(childPID: childPID)
        ownedListener = report.preferred(owner)?.observation
        return (owner, report)
    }
    override func effectiveURL(for source: Observation) -> URL? {
        if let publication, publication.listener == source { return publication.url }
        return super.effectiveURL(for: source)
    }
    override func updateMenu() { rendered = makeMenu() }
    override func sa(_ title: String, _ message: String) { failure = "\(title): \(message)" }

    var titles: [String] { rendered?.items.map(\.title) ?? [] }
    var measurements: [String] {
        rendered?.item(withTitle: "Advanced Settings")?.submenu?.item(withTitle: "📊 Metrics")?.submenu?.items.map(\.title) ?? []
    }
}

private struct Failure: Error { let message: String }

@main
struct MenuObservability {
    @MainActor static func main() {
        do { try run() }
        catch let error as Failure { print("FAIL: \(error.message)"); exit(1) }
        catch { print("FAIL: \(error)"); exit(1) }
    }

    @MainActor static func run() throws {
        let env = ProcessInfo.processInfo.environment
        let gui = CommandLine.arguments[1] == "gui"
        let kind = gui ? "GUI-owned" : "CLI read-only"
        let suite = "llama-menu-observability.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var copied: [String] = []
        let menu = FixtureMenu(preferences: defaults, clipboard: { copied.append($0) })
        let api = "Copy API Endpoint (/v1)"
        let model = "Copy Advertised Model ID"
        let endpoint = "http://127.0.0.1:\(env["LLAMA_SERVER_PORT"]!)"
        func item(_ title: String) -> NSMenuItem { menu.rendered!.item(withTitle: title)! }
        func invoke(_ item: NSMenuItem) {
            NSApplication.shared.sendAction(item.action!, to: item.target, from: item)
        }
        func write(_ text: String, to key: String) throws {
            try Data(text.utf8).write(to: URL(fileURLWithPath: env[key]!), options: .atomic)
        }
        func tick() { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        func wait(_ message: String, _ condition: () -> Bool) throws {
            let deadline = ContinuousClock.now + .seconds(4)
            while !condition() {
                if let failure = menu.failure { throw Failure(message: failure) }
                if ContinuousClock.now >= deadline {
                    throw Failure(message: "\(kind) \(message); \(menu.titles); \(menu.measurements)")
                }
                tick()
            }
        }
        func verifyCopy(_ title: String, expected: String) throws {
            let before = copied.count
            invoke(item(title))
            try wait("copy \(title) to recording sink") { copied.count == before + 1 }
            guard copied.last == expected else { throw Failure(message: "wrong \(title) value in recording sink") }
        }
        func verifyNoCopy(_ items: NSMenuItem...) throws {
            let before = copied.count
            for item in items { invoke(item) }
            let deadline = ContinuousClock.now + .milliseconds(150)
            while ContinuousClock.now < deadline { tick() }
            guard copied.count == before else { throw Failure(message: "unavailable value reached recording sink") }
        }
        defer {
            if gui && menu.isRunning {
                menu.stopServer()
                try? wait("child cleanup") { !menu.isRunning }
            }
        }
        func assertNoAuthViolation() throws {
            guard !FileManager.default.fileExists(atPath: env["AUTH_VIOLATION"]!) else {
                throw Failure(message: "protected details were requested before proof or without the key, or health carried a key")
            }
        }
        menu.updateMenu()
        if gui {
            menu.launchEnvironment.env["LLAMA_SERVER_ALLOW_REMOTE"] = "1"
            menu.launchEnvironment.readBackendKey = { Data("fixture_only_Llama_Backend_0123456789".utf8) }
            let choice = menu.rendered!.items.first { $0.title.hasPrefix("fixture.gguf (") }!
            NSApplication.shared.sendAction(choice.action!, to: choice.target, from: choice)
            try wait("checking authenticated ownership") {
                menu.ownedListener != nil && menu.titles.contains { $0.hasPrefix("This app  ") && $0.hasSuffix("backend authentication not verified") }
            }
            guard !item(api).isEnabled, !item(model).isEnabled, menu.measurements.contains("Gen: checking") else {
                throw Failure(message: "loading server had copy values or no checking state")
            }
            try verifyNoCopy(item(api), item(model))
            try assertNoAuthViolation()
            try write("", to: "READY_GATE")
        } else {
            menu.checkHealth()
        }
        let label = gui ? "This app  " : "External (read-only)  "
        try wait("ready with ownership") { menu.titles.contains { $0.hasPrefix(label) && $0.hasSuffix("ready") } }
        try wait("live prompt/generated totals and processing/queued slots") {
            Set(["Gen: 19 tok/s", "Prompt: 64 tok/s", "Generated: 23 tokens", "Prompt total: 101 tokens",
                 "Processing: 0", "Queued: 2"]).isSubset(of: menu.measurements)
        }
        try wait("copy menu items enabled") { item(api).isEnabled && item(model).isEnabled }
        if !gui {
            guard !menu.isRunning, !item("Stop Server").isEnabled, !item("Restart Server").isEnabled,
                  !item("Unload Model").isEnabled else { throw Failure(message: "CLI child was adopted") }
        }
        try verifyCopy(api, expected: endpoint + "/v1")
        try verifyCopy(model, expected: " advertised/opaque:β ")
        print("PASS: \(kind) headless AppKit launch/discovery, readiness, live metrics and both copy actions")

        var effectiveAPI = endpoint + "/v1"
        if gui {
            try assertNoAuthViolation()
            guard let listener = menu.ownedListener else { throw Failure(message: "missing exact owned listener identity") }
            for (url, expected) in [
                ("http://[::1]:4711/", "http://[::1]:4711/v1"),
                ("https://user:secret@proxy.invalid/team%2Fwest/v1/?token=secret#secret", "https://proxy.invalid/team%2Fwest/v1"),
                ("https://proxy.invalid/team/", "https://proxy.invalid/team/v1"),
            ] {
                menu.publication = (listener, URL(string: url)!)
                menu.updateMenu()
                try verifyCopy(api, expected: expected)
            }
            for invalid in ["file:///tmp/models", "https:///no-host", "https://[not-ipv6]/prefix", "http://proxy.invalid:65536"] {
                guard let url = URL(string: invalid) else { continue } // Foundation already rejects this input.
                menu.publication = (listener, url)
                menu.updateMenu()
                guard !item(api).isEnabled else { throw Failure(message: "invalid effective URL enabled copy") }
                try verifyNoCopy(item(api))
            }
            let replacement = Observation(runtime: listener.runtime, destination: listener.destination,
                                          sockets: [Listener(bind: listener.sockets.first!.bind,
                                                             generation: listener.sockets.first!.generation &+ 1)])
            let proxy = URL(string: "https://user:fixture@proxy.invalid/team%2Fwest/?token=fixture#fixture")!
            menu.publication = (replacement, proxy)
            menu.updateMenu()
            try verifyCopy(api, expected: effectiveAPI) // Same address is not the same socket.
            menu.publication = (listener, proxy)
            menu.updateMenu()
            effectiveAPI = "https://proxy.invalid/team%2Fwest/v1"
            try verifyCopy(api, expected: effectiveAPI)

            let formerlyProvedAPI = item(api), formerlyProvedModel = item(model)
            try write("", to: "BLOCK_PROOF")
            menu.checkHealth()
            try wait("failed reproof disables both copy actions and clears readiness") {
                !menu.modelLoaded && !item(api).isEnabled && !item(model).isEnabled &&
                    menu.titles.contains { $0.hasPrefix("This app  ") && $0.hasSuffix("backend authentication not verified") }
            }
            try verifyNoCopy(formerlyProvedAPI, formerlyProvedModel)
            try assertNoAuthViolation()
            try FileManager.default.removeItem(atPath: env["BLOCK_PROOF"]!)
            menu.checkHealth()
            try wait("restored proof enables both copy actions") { item(api).isEnabled && item(model).isEnabled }
            try verifyCopy(api, expected: effectiveAPI)
            try verifyCopy(model, expected: " advertised/opaque:β ")
            print("PASS: keyed details and current proof gate identity-bound, sanitized copy; proxy publication never changes probe transport")
        }

        let oldModel = item(model)
        try write("@503", to: "METRICS_FILE")
        try write(#"{"data":[{"id":"a"},{"id":"b"}]}"#, to: "MODELS_FILE")
        menu.checkHealth()
        try wait("stale metrics and disabled ambiguous model ID") {
            menu.measurements.contains("Gen: stale") && !item(model).isEnabled
        }
        guard !menu.titles[0].contains("tok/s") else { throw Failure(message: "stale badge still live") }
        try verifyNoCopy(oldModel, item(model))
        try verifyCopy(api, expected: effectiveAPI)

        try write("@404", to: "METRICS_FILE")
        try write(#"{"data":[{"id":false}]}"#, to: "MODELS_FILE")
        menu.checkHealth()
        try wait("unsupported metrics and malformed model payload") {
            menu.measurements.contains("Gen: not supported") && !item(model).isEnabled
        }
        try verifyNoCopy(item(model))

        try write("""
            llamacpp:predicted_tokens_seconds 999
            llamacpp:prompt_tokens_seconds 81
            llamacpp:tokens_predicted_total 0
            llamacpp:prompt_tokens_total 3
            llamacpp:requests_processing 1.5
            llamacpp:requests_deferred 0
            """, to: "METRICS_FILE")
        try write(#"{"data":[{"id":"new-advertisement"}]}"#, to: "MODELS_FILE")
        menu.checkHealth()
        try wait("post-reset totals with both rates suppressed and optional fields independent") {
            Set(["Gen: checking after reset", "Prompt: checking after reset", "Generated: 0 tokens",
                 "Prompt total: 3 tokens", "Processing: not reported", "Queued: 0"]).isSubset(of: menu.measurements)
        }
        try verifyCopy(model, expected: "new-advertisement")

        try write("""
            llamacpp:predicted_tokens_seconds 7
            llamacpp:prompt_tokens_seconds 0
            llamacpp:tokens_predicted_total 5
            """, to: "METRICS_FILE")
        menu.checkHealth()
        try wait("fresh rates and no old prompt total") {
            Set(["Gen: 7 tok/s", "Prompt: 0 tok/s", "Generated: 5 tokens", "Prompt total: not reported"])
                .isSubset(of: menu.measurements)
        }
        print("PASS: \(kind) unavailable/unsupported, stale badge suppression, counter reset and partial recovery")

        let formerAPI = item(api)
        let formerModel = item(model)
        try write("", to: "CLOSE_AFTER")
        var health: Health?
        Task { health = await ProbeClient(baseURL: URL(string: endpoint)!).health() }
        try wait("fixture closed its old listening socket") { health != nil && health != .ready }
        try verifyNoCopy(formerAPI, formerModel) // Deliberately before the next inventory poll.
        menu.checkHealth()
        try wait("disabled copy actions after listener disappeared") { !item(api).isEnabled && !item(model).isEnabled }
        if gui { try assertNoAuthViolation() }
        print("PASS: \(kind) retained copy items cannot write after the listener disappears")
    }
}
