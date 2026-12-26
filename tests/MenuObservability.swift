import Cocoa

@MainActor
private final class FixtureMenu: AppDelegate {
    private var headlessMenu: NSMenu?
    var rendered: NSMenu? { statusItem?.menu ?? headlessMenu }
    var failure: String?
    var ownedListener: Observation?
    override func inventory(childPID: pid_t?, target: Bind?) async -> (RuntimeID?, Inventory) {
        let (owner, report) = await super.inventory(childPID: childPID, target: target)
        ownedListener = report.preferred(owner)?.observation
        return (owner, report)
    }
    override func updateMenu() {
        if statusItem == nil { headlessMenu = makeMenu() }
        else { super.updateMenu() }
    }
    override func sa(_ title: String, _ message: String) { failure = "\(title): \(message)" }

    var titles: [String] { rendered?.items.map(\.title) ?? [] }
    var measurements: [String] {
        if !isRunning { return titles }
        return rendered?.item(withTitle: "Advanced Settings")?.submenu?.item(withTitle: "📊 Metrics")?.submenu?.items.map(\.title) ?? []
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
        if CommandLine.arguments[1] == "direct" { try runDirect(env); return }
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

        let effectiveAPI = endpoint + "/v1"
        if gui {
            try assertNoAuthViolation()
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
            print("PASS: keyed details and current proof gate identity-bound loopback and model copy")
        }

        let oldModel = item(model)
        try write("@503", to: "METRICS_FILE")
        try write(#"{"data":[{"id":"a"},{"id":"b"}]}"#, to: "MODELS_FILE")
        menu.checkHealth()
        try wait("stale metrics and disabled ambiguous model ID") {
            menu.measurements.contains(gui ? "Gen: stale" : "Metrics: stale") && !item(model).isEnabled
        }
        guard !menu.titles[0].contains("tok/s") else { throw Failure(message: "stale badge still live") }
        try verifyNoCopy(oldModel, item(model))
        try verifyCopy(api, expected: effectiveAPI)

        try write("@404", to: "METRICS_FILE")
        try write(#"{"data":[{"id":false}]}"#, to: "MODELS_FILE")
        menu.checkHealth()
        try wait("unsupported metrics and malformed model payload") {
            menu.measurements.contains(gui ? "Gen: not supported" :
                "Metrics: /metrics disabled or missing (use --metrics on your next manual launch)") && !item(model).isEnabled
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

    @MainActor private static func runDirect(_ env: [String: String]) throws {
        let app = NSApplication.shared
        let host = env["LLAMA_SERVER_HOST"]!
        let target = Bind(host: host, port: UInt16(env["LLAMA_SERVER_PORT"]!)!)
        let suite = "llama-menu-direct.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var copied: [String] = []
        let menu = FixtureMenu(preferences: defaults, clipboard: { copied.append($0) })
        let savedPort = target.port == 23000 ? "23001" : "23000"
        try menu.settings.selectServerPort(savedPort, defaults: defaults)
        let tracking = RunLoop.Mode.eventTracking
        let trackingMode = CFRunLoopMode(tracking.rawValue as CFString)
        let loop = CFRunLoopGetMain()
        // Model a native AppKit tracking mode, not a click in a logged-in status menu.
        CFRunLoopAddCommonMode(loop, trackingMode)
        let keepAlive = Timer(timeInterval: 60, repeats: true) { _ in }
        RunLoop.main.add(keepAlive, forMode: tracking)
        defer { keepAlive.invalidate() }
        func wait(_ mode: RunLoop.Mode = .default, _ seconds: Int = 7, _ condition: () -> Bool) -> Bool {
            let deadline = ContinuousClock.now + .seconds(seconds)
            while !condition(), menu.failure == nil, ContinuousClock.now < deadline {
                RunLoop.main.run(mode: mode, before: Date().addingTimeInterval(0.025))
            }
            return condition()
        }
        func require(_ condition: Bool, _ reason: String) throws {
            if !condition {
                throw Failure(message: "\(target) \(reason); \(menu.failure ?? ""); \(menu.titles); \(menu.measurements)")
            }
        }
        func rate() -> Int {
            guard let title = menu.measurements.first(where: { $0.hasPrefix("Gen: ") }),
                  title.hasSuffix(" tok/s") else { return 0 }
            return Int(title.split(separator: " ")[1]) ?? 0
        }
        func assertSample(after previous: Int) -> Bool {
            let value = rate()
            return value > previous &&
                menu.measurements.contains("Generated: \(100 * value) tokens") &&
                menu.titles[0].hasSuffix("~\(value) tok/s")
        }
        menu.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        defer {
            menu.stopServer()
            _ = wait { !menu.isRunning }
            if let item = menu.statusItem { NSStatusBar.system.removeStatusItem(item) }
        }
        let launch = menu.rendered!.items.first { $0.title.hasPrefix("fixture.gguf (") }!
        app.sendAction(launch.action!, to: launch.target, from: launch)
        try require(wait { menu.modelLoaded && assertSample(after: 0) }, "initial owned direct sample never published")
        try require(menu.ownedListener?.isBound(to: target) == true, "missing exact owned listener")
        let initial = rate()
        try require(wait { assertSample(after: initial) }, "closed menu did not advance without manual refresh")
        let closed = rate()
        print("PASS: \(target) exact owned socket and closed-menu periodic live samples \(initial) → \(closed)")
        var failures: [String] = []
        let tracked = menu.rendered!
        tracked.delegate?.menuWillOpen?(tracked)
        let advancedInTracking = wait(tracking) { assertSample(after: closed) }
        tracked.delegate?.menuDidClose?(tracked)
        if advancedInTracking && menu.rendered === tracked {
            print("PASS: \(target) samples advanced on the same menu tree in AppKit event-tracking mode \(closed) → \(rate())")
        } else {
            failures.append("event tracking did not advance on the same menu tree (last value \(rate()) tok/s)")
            let beforeResume = rate()
            if wait(.default, 7, { assertSample(after: beforeResume) }) {
                print("PASS: \(target) default run-loop mode resumed at \(rate()) tok/s")
            }
        }

        let entry = menu.rendered!.item(withTitle: "Settings & Inspection…")
        if let entry {
            app.sendAction(entry.action!, to: entry.target, from: entry)
            try verifyPanel(app, target: target, defaults: defaults, env: env, wait: { wait($0, $1, $2) },
                            copied: { copied })
        } else {
            failures.append("no persistent settings and inspection surface")
        }
        try require(failures.isEmpty, failures.joined(separator: "; "))
    }

    @MainActor private static func verifyPanel(
        _ app: NSApplication, target: Bind, defaults: UserDefaults, env: [String: String],
        wait: (RunLoop.Mode, Int, () -> Bool) -> Bool, copied: @escaping () -> [String]
    ) throws {
        guard let panel = app.windows.first(where: { $0.title == "Settings & Inspection" }) as? NSPanel,
              panel.isVisible, let content = panel.contentView else {
            throw Failure(message: "settings action did not present a native panel")
        }
        func controls<T: NSView>(_ view: NSView, _: T.Type) -> [T] {
            (view as? T).map { [$0] } ?? view.subviews.flatMap { controls($0, T.self) }
        }
        let buttons = controls(content, NSButton.self)
        guard let context = controls(content, NSSegmentedControl.self).first(where: { $0.accessibilityLabel() == "Context Size" }),
              let size = (0..<context.segmentCount).first(where: { context.label(forSegment: $0) == "8K" }),
              let resetPort = buttons.first(where: { $0.accessibilityLabel() == "Reset Server Port" }) else {
            throw Failure(message: "no directly reachable Context Size and Reset Server Port controls on the panel")
        }
        guard let readout = controls(content, NSTextView.self).first,
              let endpoint = buttons.first(where: { $0.title == "Copy API Endpoint (/v1)" }),
              let model = buttons.first(where: { $0.title == "Copy Advertised Model ID" }),
              let close = buttons.first(where: { $0.title == "Close" }) else {
            throw Failure(message: "native inspection controls missing")
        }
        func visible(_ control: NSControl) -> Bool {
            panel.isVisible && control.window === panel && !control.isHiddenOrHasHiddenAncestor &&
                !control.visibleRect.isEmpty
        }
        let path = env["LLAMA_MODELS_DIR"]! + "/fixture.gguf"
        guard visible(context), visible(resetPort), context.isEnabled, resetPort.isEnabled,
              GUISettings.load(for: path, defaults: defaults).modelTuning().contextSize != 8192,
              GUISettings.load(from: defaults).serverPort != Bind.standard.port,
              panel.makeFirstResponder(context), panel.firstResponder === context,
              let action = context.action else {
            throw Failure(message: "initial directly reachable settings or keyboard focus missing")
        }

        // Dispatch the native controls themselves, not any NSMenu actions.
        context.selectedSegment = size
        app.sendAction(action, to: context.target, from: context)
        guard visible(context), panel.firstResponder === context, context.selectedSegment == size,
              GUISettings.load(for: path, defaults: defaults).modelTuning().contextSize == 8192 else {
            throw Failure(message: "direct context action did not save and retain focus")
        }
        guard visible(resetPort), panel.makeFirstResponder(resetPort), panel.firstResponder === resetPort else {
            throw Failure(message: "port reset not reachable after context edit")
        }
        resetPort.performClick(nil)
        guard visible(resetPort), panel.firstResponder === resetPort, context.selectedSegment == size,
              controls(content, NSTextField.self).contains(where: { $0.stringValue == "Server Port: 11434" }),
              GUISettings.load(from: defaults).serverPort == Bind.standard.port,
              GUISettings.load(for: path, defaults: defaults).modelTuning().contextSize == 8192 else {
            throw Failure(message: "direct port reset did not save and retain the panel context")
        }
        endpoint.performClick(nil)
        guard wait(.default, 4, { copied() == ["http://\(target)/v1"] }), panel.isVisible else {
            throw Failure(message: "endpoint copy did not stay on the panel")
        }
        model.performClick(nil)
        guard wait(.default, 4, { copied() == ["http://\(target)/v1", "direct-fixture"] }),
              panel.isVisible, close.keyEquivalent == "\u{1b}", panel.makeFirstResponder(context) else {
            throw Failure(message: "second copy or keyboard access failed on the same panel")
        }
        let initial = readout.string
        guard wait(.default, 7, { readout.string != initial && readout.string.contains("tok/s") }),
              visible(context), visible(resetPort), panel.firstResponder === context, context.selectedSegment == size else {
            throw Failure(message: "visible panel metrics did not advance while retaining the focused setting")
        }
        let status = URL(fileURLWithPath: env["MENU_METRICS_STATUS"]!)
        try Data("503".utf8).write(to: status, options: .atomic)
        guard wait(.default, 7, { readout.string.contains("Gen: stale") && !readout.string.contains("tok/s") }) else {
            throw Failure(message: "panel kept the previous live rate after HTTP 503: \(readout.string)")
        }
        try Data("404".utf8).write(to: status, options: .atomic)
        guard wait(.default, 7, { readout.string.contains("Gen: not supported") }) else {
            throw Failure(message: "panel did not show disabled metrics after HTTP 404: \(readout.string)")
        }
        let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                      windowNumber: panel.windowNumber, context: nil, characters: "\u{1b}",
                                      charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
        panel.sendEvent(escape)
        guard !panel.isVisible else { throw Failure(message: "Escape did not dismiss the panel") }
        print("PASS: \(target) direct Context Size and Reset Server Port saved on one panel without opening a settings menu; focus survived telemetry, both copies worked, metrics showed live/stale/disabled, and Escape closed")
    }
}
