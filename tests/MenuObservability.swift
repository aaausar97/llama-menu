import Cocoa

@MainActor
private final class FixtureMenu: AppDelegate {
    var rendered: NSMenu?
    var failure: String?
    var ownedListener: Observation?
    var inventoryCalls = 0
    var modelLaunches = 0
    var completedDetails = 0
    var holdDetails = false
    var heldDetails: CheckedContinuation<Void, Never>?
    override func inventory(childPID: pid_t?, target: Bind?) async -> (RuntimeID?, Inventory) {
        inventoryCalls += 1
        let (owner, report) = await super.inventory(childPID: childPID, target: target)
        ownedListener = report.preferred(owner)?.observation
        return (owner, report)
    }
    override func fetchDetails(for selection: ObservationSelection, key: BackendKey?) async -> ObservationSelection.Details? {
        if holdDetails { await withCheckedContinuation { heldDetails = $0 } }
        defer { completedDetails += 1 }
        return await super.fetchDetails(for: selection, key: key)
    }
    override func updateMenu() {
        if statusItem == nil { rendered = makeMenu() }
        else { super.updateMenu() }
    }
    override func sa(_ title: String, _ message: String) { failure = "\(title): \(message)" }
    override func switchModel(_ item: NSMenuItem) {
        modelLaunches += 1
        super.switchModel(item)
    }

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
            try wait("authenticated owned listener reporting loading") {
                menu.ownedListener != nil && menu.measurements.contains("Gen: checking") &&
                    menu.titles.contains { $0.hasPrefix("This app  ") && $0.hasSuffix("backend authentication not verified") }
            }
            guard !item(api).isEnabled, !item(model).isEnabled else {
                throw Failure(message: "loading server had copy values")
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
        menu.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        defer {
            menu.holdDetails = false
            menu.heldDetails?.resume()
            menu.stopServer()
            _ = wait { !menu.isRunning }
            if let item = menu.statusItem { NSStatusBar.system.removeStatusItem(item) }
        }
        guard let primary = menu.statusItem.button, let action = primary.action,
              app.sendAction(action, to: primary.target, from: primary),
              let panel = app.windows.first(where: { $0 is NSPanel && $0.isVisible && $0.title == "Settings & Inspection" }) as? NSPanel,
              let content = panel.contentView, menu.statusItem.menu == nil else {
            throw Failure(message: "\(target.host): primary status button did not open a persistent panel (tracking NSMenu attached: \(menu.statusItem.menu != nil))")
        }

        func controls<T: NSView>(_ view: NSView, _: T.Type) -> [T] {
            (view as? T).map { [$0] } ?? view.subviews.flatMap { controls($0, T.self) }
        }
        func invoke(_ control: NSControl) -> Bool {
            guard let action = control.action else { return false }
            return app.sendAction(action, to: control.target, from: control)
        }
        func sendKey(_ character: String, code: UInt16, repeatKey: Bool = false) {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                         windowNumber: panel.windowNumber, context: nil, characters: character,
                                         charactersIgnoringModifiers: character, isARepeat: repeatKey, keyCode: code)!
            panel.sendEvent(event)
        }
        let buttons = controls(content, NSButton.self)
        guard let context = controls(content, NSSegmentedControl.self).first(where: { $0.accessibilityLabel() == "Context Size" }),
              let size = (0..<context.segmentCount).first(where: { context.label(forSegment: $0) == "8K" }),
              let resetPort = buttons.first(where: { $0.accessibilityLabel() == "Reset Server Port" }) else {
            throw Failure(message: "no directly reachable Context Size and Reset Server Port controls on the panel")
        }
        guard let readout = controls(content, NSTextView.self).first,
              let chat = controls(content, NSTextField.self).first(where: { $0.stringValue.hasPrefix("Web chat: ") }),
              let table = controls(content, NSTableView.self).first,
              let refreshServer = buttons.first(where: { $0.title == "Refresh Server" }),
              let refreshChat = buttons.first(where: { $0.title == "Refresh Chat" }),
              let browser = buttons.first(where: { $0.title == "Open Web Chat" }),
              let endpoint = buttons.first(where: { $0.title == "Copy API Endpoint (/v1)" }),
              let model = buttons.first(where: { $0.title == "Copy Advertised Model ID" }),
              let editPort = buttons.first(where: { $0.accessibilityLabel() == "Edit Server Port" }),
              let close = buttons.first(where: { $0.title == "Close" }),
              let more = controls(content, NSPopUpButton.self).first(where: { $0.accessibilityLabel() == "More Settings" }),
              let moreMenu = more.menu else {
            throw Failure(message: "native primary controls missing")
        }
        func visible(_ view: NSView) -> Bool {
            panel.isVisible && view.window === panel && !view.isHiddenOrHasHiddenAncestor && !view.visibleRect.isEmpty
        }
        func sameSurface() -> Bool {
            panel.contentView === content && [readout, chat, table, refreshServer, refreshChat, browser].allSatisfy(visible) &&
                app.windows.filter { $0.isVisible && $0.title == "Settings & Inspection" } == [panel]
        }
        func require(_ condition: Bool, _ reason: String) throws {
            if !condition {
                throw Failure(message: "\(target) \(reason); \(menu.failure ?? ""); \(chat.stringValue)\n\(readout.string)")
            }
        }
        func cell(_ row: Int) -> NSTextField? {
            table.view(atColumn: 0, row: row, makeIfNecessary: false) as? NSTextField
        }
        func requireCoreMetricsVisible() throws {
            guard let layout = readout.layoutManager, let container = readout.textContainer else {
                throw Failure(message: "\(target) readout has no text layout")
            }
            layout.ensureLayout(for: container)
            let viewport = readout.visibleRect
            let origin = readout.textContainerOrigin
            let string = readout.string as NSString
            for prefix in ["Gen: ", "Generated: "] {
                let start = string.range(of: "\n" + prefix)
                try require(start.location != NSNotFound, "\(prefix)missing from readout")
                let line = string.lineRange(for: NSRange(location: start.location + 1, length: 0))
                let glyphs = layout.glyphRange(forCharacterRange: line, actualCharacterRange: nil)
                let rect = layout.boundingRect(forGlyphRange: glyphs, in: container).offsetBy(dx: origin.x, dy: origin.y)
                try require(!rect.isEmpty && viewport.contains(rect),
                            "\(prefix)clipped at initial layout (line \(rect), viewport \(viewport))")
            }
        }
        func rate() -> Int {
            let lines = readout.string.split(separator: "\n")
            guard let gen = lines.first(where: { $0.hasPrefix("Gen: ") }), gen.hasSuffix(" tok/s"),
                  let value = Int(gen.dropFirst(5).dropLast(6)),
                  lines.contains("Generated: \(100 * value) tokens"),
                  lines.contains(where: { $0.hasPrefix("This app  ") && $0.contains("\(target) — ready") }),
                  menu.ownedListener?.isBound(to: target) == true else { return 0 }
            return value
        }

        let path = env["LLAMA_MODELS_DIR"]! + "/fixture.gguf"
        try require(sameSurface() && table.numberOfRows == 1 && panel.makeFirstResponder(table),
                    "primary panel, model table or focus missing")
        guard let originalCell = cell(0) else { throw Failure(message: "initial model row missing") }
        try requireCoreMetricsVisible()
        sendKey("\r", code: 36)
        try require(table.selectedRow == -1 && menu.modelLaunches == 0, "Return launched with no selected model")
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        sendKey("\r", code: 36)
        try require(menu.modelLaunches == 1, "Return did not dispatch exactly one model launch")
        try require(wait { rate() > 0 } && sameSurface() && cell(0) === originalCell &&
                    originalCell.stringValue.hasSuffix(" ✓") && table.selectedRow == 0 && panel.firstResponder === table,
                    "owned model launch did not publish to the same focused table and readout")
        try requireCoreMetricsVisible()
        let initial = rate()
        try require(wait { rate() > initial } && sameSurface() && panel.firstResponder === table && table.selectedRow == 0,
                    "first periodic sample failed to render in the original open readout")
        try requireCoreMetricsVisible()
        let next = rate()
        try require(wait(tracking) { rate() > next } && sameSurface() && cell(0) === originalCell &&
                    panel.firstResponder === table && table.selectedRow == 0,
                    "second periodic sample failed to render in event-tracking mode without changing model focus")
        try requireCoreMetricsVisible()
        print("PASS: \(target) Gen/Generated fit the initial panel viewport \(readout.visibleRect) without user scrolling; exact-bound samples \(initial) → \(next) → \(rate()) (last in event-tracking mode)")

        let alternate = URL(fileURLWithPath: env["LLAMA_MODELS_DIR"]! + "/alternate.gguf")
        try Data().write(to: alternate)
        let beforeRescan = menu.completedDetails
        try require(panel.makeFirstResponder(refreshServer) && invoke(refreshServer) && sameSurface() &&
                    table.numberOfRows == 2 && table.selectedRow == 1 && panel.firstResponder === refreshServer &&
                    wait(.default, 2) { menu.completedDetails > beforeRescan },
                    "Refresh Server did not recheck and discover the added model without losing selection")
        guard let refreshedCell = cell(1) else { throw Failure(message: "model row missing after rescan") }
        let file = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try file.truncate(atOffset: 2_000_000)
        try file.close()
        try require(panel.makeFirstResponder(table) && invoke(refreshServer) && sameSurface() &&
                    cell(1) === refreshedCell && refreshedCell.stringValue.contains("(2 MB) ✓") &&
                    panel.firstResponder === table && table.selectedRow == 1,
                    "a model label change replaced its cell or lost focus")

        // Let the second server refresh finish, then leave the chat refresh in flight while clicking both controls again.
        try require(wait(.default, 2) { menu.completedDetails > beforeRescan + 1 }, "second Refresh Server did not check")
        let inventoryCount = menu.inventoryCalls
        menu.holdDetails = true
        try require(panel.makeFirstResponder(refreshChat) && invoke(refreshChat) &&
                    wait(.default, 2) { menu.heldDetails != nil } &&
                    sameSurface() && menu.inventoryCalls == inventoryCount + 1 &&
                    panel.firstResponder === refreshChat && table.selectedRow == 1 &&
                    chat.stringValue == "Web chat: \(target.directURL!.absoluteString) — server ready",
                    "Refresh Chat did not recheck the current address in place")
        try require(invoke(refreshChat) && invoke(refreshServer) &&
                    !wait(.default, 1) { menu.inventoryCalls != inventoryCount + 1 } &&
                    sameSurface() && panel.firstResponder === refreshChat && table.selectedRow == 1,
                    "overlapping refreshes started a second poll or reset focus")
        let beforeRelease = menu.completedDetails
        menu.holdDetails = false
        menu.heldDetails?.resume()
        menu.heldDetails = nil
        try require(wait(.default, 2) { menu.completedDetails > beforeRelease }, "chat refresh did not complete")

        let readyGate = URL(fileURLWithPath: env["READY_GATE"]!)
        try FileManager.default.removeItem(at: readyGate)
        try require(invoke(refreshChat) && wait(.default, 2) { chat.stringValue.hasSuffix(" — loading") } &&
                    sameSurface() && panel.firstResponder === refreshChat && table.selectedRow == 1 &&
                    !endpoint.isEnabled && !model.isEnabled,
                    "Refresh Chat did not render loading or withhold copies at the same address")
        let launches = menu.modelLaunches
        try require(panel.makeFirstResponder(table), "could not focus the disabled model row")
        sendKey("\r", code: 36)
        try require(menu.modelLaunches == launches, "Return dispatched a disabled model launch")
        try Data().write(to: readyGate)
        try require(panel.makeFirstResponder(refreshChat) && invoke(refreshChat) &&
                    wait(.default, 2) { rate() > 0 && endpoint.isEnabled && model.isEnabled } &&
                    sameSurface() && panel.firstResponder === refreshChat && table.selectedRow == 1,
                    "Refresh Chat did not render recovered readiness without losing focus")

        try require(panel.makeFirstResponder(table), "model list lost keyboard access")
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        guard let alternateCell = cell(0) else { throw Failure(message: "alternate model cell missing") }
        sendKey("\r", code: 36, repeatKey: true)
        try require(menu.modelLaunches == launches, "autorepeated Return dispatched a model launch")
        for (index, key) in [("\r", UInt16(36)), ("\u{3}", UInt16(76))].enumerated() {
            let owner = menu.ownedListener?.runtime
            sendKey(key.0, code: key.1)
            try require(menu.modelLaunches == launches + index + 1 &&
                        wait { rate() > 0 && menu.currentModel == "alternate.gguf" && menu.ownedListener?.runtime != owner } &&
                        sameSurface() && panel.firstResponder === table && table.selectedRow == 0 &&
                        cell(0) === alternateCell && alternateCell.stringValue.hasSuffix(" ✓") &&
                        cell(1) === refreshedCell && !refreshedCell.stringValue.hasSuffix(" ✓"),
                        "switch or same-model launch did not retain the original surface, cells and selection")
        }
        print("PASS: \(target) Refresh Server rescanned; Refresh Chat rechecked without overlap; Return switched and keypad Enter relaunched; no selection, disabled launch and autorepeat ignored")

        try require(visible(more) && panel.makeFirstResponder(more), "More Settings lost keyboard access")
        moreMenu.delegate?.menuNeedsUpdate?(moreMenu)
        try require(sameSurface() && panel.firstResponder === more && moreMenu.item(withTitle: "Custom Flags...")?.isEnabled == true &&
                    moreMenu.item(withTitle: "Reset to Defaults")?.isEnabled == true,
                    "More Settings could not prepare its actions on the same focused panel")

        // A modal editor uses real AppKit dispatch; no physical events or real preferences.
        let editedPort = target.port == 24000 ? "24001" : "24000"
        var modalSaved = false
        let modalDeadline = ContinuousClock.now + .seconds(2)
        let saveTimer = Timer(timeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated {
                if ContinuousClock.now >= modalDeadline { app.abortModal(); return }
                guard let modal = app.modalWindow, let view = modal.contentView,
                      let field = controls(view, NSTextField.self).first(where: { $0.isEditable }),
                      let save = controls(view, NSButton.self).first(where: { $0.title == "Save" }) else { return }
                menu.applicationDidResignActive(Notification(name: NSApplication.didResignActiveNotification))
                field.stringValue = editedPort
                modalSaved = sameSurface()
                save.performClick(nil)
            }
        }
        RunLoop.main.add(saveTimer, forMode: .modalPanel)
        let editDispatched = invoke(editPort)
        saveTimer.invalidate()
        try require(editDispatched && modalSaved && sameSurface() &&
                    GUISettings.load(from: defaults).serverPort == UInt16(editedPort) &&
                    controls(content, NSTextField.self).contains(where: { $0.stringValue == "Server Port: \(editedPort)" }) &&
                    readout.string.contains("Next launch port: \(target.port) (LLAMA_SERVER_PORT)") && rate() > 0,
                    "modal port editor did not save on the same panel or changed the active endpoint")

        let tuningPath = alternate.path
        guard visible(context), visible(resetPort), context.isEnabled, resetPort.isEnabled,
              GUISettings.load(for: tuningPath, defaults: defaults).modelTuning().contextSize != 8192,
              GUISettings.load(from: defaults).serverPort != Bind.standard.port,
              panel.makeFirstResponder(context), panel.firstResponder === context,
              let action = context.action else {
            throw Failure(message: "initial directly reachable settings or keyboard focus missing")
        }

        // Dispatch the native controls themselves, not any NSMenu actions.
        context.selectedSegment = size
        app.sendAction(action, to: context.target, from: context)
        guard visible(context), panel.firstResponder === context, context.selectedSegment == size,
              GUISettings.load(for: tuningPath, defaults: defaults).modelTuning().contextSize == 8192 else {
            throw Failure(message: "direct context action did not save and retain focus")
        }
        guard visible(resetPort), panel.makeFirstResponder(resetPort), panel.firstResponder === resetPort else {
            throw Failure(message: "port reset not reachable after context edit")
        }
        resetPort.performClick(nil)
        guard visible(resetPort), panel.firstResponder === resetPort, context.selectedSegment == size,
              controls(content, NSTextField.self).contains(where: { $0.stringValue == "Server Port: 11434" }),
              GUISettings.load(from: defaults).serverPort == Bind.standard.port,
              GUISettings.load(for: tuningPath, defaults: defaults).modelTuning().contextSize == 8192 else {
            throw Failure(message: "direct port reset did not save and retain the panel context")
        }
        endpoint.performClick(nil)
        guard wait(.default, 4, { copied == ["http://\(target)/v1"] }), sameSurface() else {
            throw Failure(message: "endpoint copy did not stay on the panel")
        }
        model.performClick(nil)
        guard wait(.default, 4, { copied == ["http://\(target)/v1", "direct-fixture"] }),
              panel.isVisible, close.keyEquivalent == "\u{1b}", panel.makeFirstResponder(context) else {
            throw Failure(message: "second copy or keyboard access failed on the same panel")
        }
        let last = rate()
        try require(wait { rate() > last } && sameSurface() && visible(context) &&
                    panel.firstResponder === context && context.selectedSegment == size,
                    "telemetry displaced focused settings or selection")
        let status = URL(fileURLWithPath: env["MENU_METRICS_STATUS"]!)
        try Data("503".utf8).write(to: status, options: .atomic)
        guard wait(.default, 7, { readout.string.contains("Gen: stale") && !readout.string.contains("tok/s") }) else {
            throw Failure(message: "panel kept the previous live rate after HTTP 503: \(readout.string)")
        }
        try Data("404".utf8).write(to: status, options: .atomic)
        try Data(#"{"data":[{"id":"a"},{"id":"b"}]}"#.utf8)
            .write(to: URL(fileURLWithPath: env["MODELS_FILE"]!), options: .atomic)
        guard wait(.default, 7, { readout.string.contains("Gen: not supported") && !model.isEnabled }),
              sameSurface(), endpoint.isEnabled else {
            throw Failure(message: "panel did not show disabled metrics after HTTP 404: \(readout.string)")
        }
        sendKey("\u{1b}", code: 53)
        try require(!panel.isVisible, "Escape did not dismiss the panel")
        try require(invoke(primary) && sameSurface() && invoke(close) && !panel.isVisible,
                    "Close did not dismiss the original panel")
        try require(invoke(primary) && sameSurface(), "status button rebuilt the panel")
        menu.applicationDidResignActive(Notification(name: NSApplication.didResignActiveNotification))
        try require(!panel.isVisible, "deactivation did not dismiss the panel")
        try FileManager.default.removeItem(at: status)
        let beforeClosedPoll = menu.completedDetails
        try require(wait { menu.completedDetails > beforeClosedPoll } && !panel.isVisible &&
                    invoke(primary) && sameSurface() && rate() > 0,
                    "closed panel did not keep polling or present the updated sample on reopen")
        print("PASS: \(target) modal port edit, direct settings, both copies, live/stale/disabled readout, Escape, Close and deactivation on one panel")
    }
}
