import Cocoa

@MainActor
private final class FixtureMenu: AppDelegate {
    var rendered: NSMenu?
    var failure: String?
    var ownedListener: Observation?
    var inventoryCalls = 0
    var modelLaunches = 0
    var webOpens = 0
    var completedDetails = 0
    var holdDetails = false
    var heldDetails: CheckedContinuation<Void, Never>?
    var afterAvailability: ((Bind, Health) -> Void)?
    var controlledProfile: URL?
    private static let defaultPair: [UInt16: (role: ServerRole, file: String, id: String)] = [
        11434: (.chat, "chat.gguf", "fixture/chat:current"),
        8081: (.embeddings, "nomic-embed-text-v1.5.Q4_K_M.gguf", "fixture/embeddings:v1.5")
    ]
    override func health(at endpoint: Bind) async -> Health {
        if controlledProfile != nil { return .failed(.refused) }
        let result = await super.health(at: endpoint)
        afterAvailability?(endpoint, result)
        return result
    }
    override func inventory(childPID: pid_t?, target: Bind?) async -> (RuntimeID?, Inventory) {
        inventoryCalls += 1
        if let controlledProfile {
            guard let pid = childPID, let owner = RuntimeID.readLive(pid), let target,
                  let data = try? Data(contentsOf: controlledProfile.appending(path: "\(pid).argv")),
                  let args = try? JSONDecoder().decode([String].self, from: data),
                  let model = Self.defaultPair[target.port],
                  args.prefix(6).elementsEqual(["-m", controlledProfile.appending(path: model.file).path,
                                                "--host", "127.0.0.1", "--port", String(target.port)])
            else { return (nil, Inventory()) }
            let listener = Listener(bind: target, generation: 1)
            return (owner, Inventory(rows: [.init(observation: .init(runtime: owner, destination: target, sockets: [listener]),
                                                 health: .ready)]))
        }
        let (owner, report) = await super.inventory(childPID: childPID, target: target)
        ownedListener = report.preferred(owner)?.observation
        return (owner, report)
    }
    override func proveRole(_ selection: ObservationSelection, role: ServerRole, key: BackendKey?) async throws -> String {
        if controlledProfile != nil {
            guard let endpoint = selection.ownedEndpoint, let model = Self.defaultPair[endpoint.port],
                  model.role == role else { throw ProbeError.invalidPayload }
            return model.id
        }
        return try await super.proveRole(selection, role: role, key: key)
    }
    override func fetchDetails(for selection: ObservationSelection, key: BackendKey?) async -> ObservationSelection.Details? {
        if controlledProfile != nil, let endpoint = selection.ownedEndpoint {
            return .init(metrics: .success(Metrics()), modelID: Self.defaultPair[endpoint.port]?.id)
        }
        if holdDetails { await withCheckedContinuation { heldDetails = $0 } }
        defer { completedDetails += 1 }
        return await super.fetchDetails(for: selection, key: key)
    }
    override func updateMenu() {
        if statusItem == nil { rendered = makeMenu() }
        else { super.updateMenu() }
    }
    override func sa(_ title: String, _ message: String) { failure = "\(title): \(message)" }
    override func openWeb() { webOpens += 1 }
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

    @MainActor private static func runProfileUI(_ env: [String: String]) throws {
        let suite = "llama-menu-profile-ui.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        let home = URL(fileURLWithPath: env["PROFILE_FIXTURE"]!, isDirectory: true)
        let chatPort = env["LLAMA_SERVER_PORT"]!, embedPort = env["EMBEDDINGS_PORT"]!
        var copied: [String] = []
        let menu = FixtureMenu(preferences: defaults, clipboard: { copied.append($0) })
        menu.launchEnvironment.env.removeValue(forKey: "LLAMA_SERVER_HOST")
        menu.launchEnvironment.env.removeValue(forKey: "LLAMA_SERVER_PORT")
        menu.launchEnvironment.env["LLAMA_SERVER_BIN"] = env["CONTROLLED_SERVER"]!
        menu.controlledProfile = home
        menu.copyListenerIsCurrent = { [weak menu] selection in
            if menu?.controlledProfile != nil { return RuntimeID.readLive(selection.observation.runtime.pid) == selection.observation.runtime }
            return await selection.isCurrent()
        }
        let app = NSApplication.shared
        func wait(_ condition: () -> Bool) -> Bool {
            let deadline = ContinuousClock.now + .seconds(5)
            while !condition() && ContinuousClock.now < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            }
            return condition()
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        menu.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        defer {
            var quit = false
            if menu.prepareToQuit(reply: { quit = $0 }) == .terminateLater { _ = wait { quit } }
            NSStatusBar.system.removeStatusItem(menu.statusItem)
        }
        app.sendAction(NSSelectorFromString("openInspection"), to: menu, from: nil)
        guard let panel = app.windows.first(where: { $0.title == "Settings & Inspection" && $0.isVisible }),
              let content = panel.contentView else { throw Failure(message: "settings panel did not open") }
        defer { panel.close() }
        func views<T: NSView>(_ view: NSView, _ type: T.Type) -> [T] {
            (view as? T).map { [$0] } ?? view.subviews.flatMap { views($0, type) }
        }
        func visible(_ view: NSView) -> Bool {
            panel.isVisible && !view.isHiddenOrHasHiddenAncestor && !view.visibleRect.isEmpty
        }
        func popup(_ label: String) -> NSPopUpButton? {
            views(content, NSPopUpButton.self).first { $0.accessibilityLabel() == label && visible($0) }
        }
        func button(_ label: String) -> NSButton? {
            views(content, NSButton.self).first { ($0.title == label || $0.accessibilityLabel() == label) && visible($0) }
        }
        func choose(_ title: String, in control: NSPopUpButton) -> Bool {
            guard let action = control.action, control.item(withTitle: title) != nil else { return false }
            control.selectItem(withTitle: title)
            return app.sendAction(action, to: control.target, from: control)
        }
        func portShown(_ label: String, _ value: String, in window: NSWindow) -> Bool {
            guard let content = window.contentView else { return false }
            return views(content, NSTextField.self).contains {
                $0.stringValue == "\(label): \(value)" && window.isVisible &&
                    !$0.isHiddenOrHasHiddenAncestor && !$0.visibleRect.isEmpty
            }
        }
        func checkPorts(_ chat: String, _ embed: String, in window: NSWindow) throws {
            guard portShown("Chat Port", chat, in: window), portShown("Embeddings Port", embed, in: window) else {
                throw Failure(message: "expected visible Chat Port: \(chat) and Embeddings Port: \(embed)")
            }
        }
        func checkReopen(_ chat: String, _ embed: String) throws {
            let reopened = AppDelegate(preferences: UserDefaults(suiteName: suite)!)
            app.sendAction(NSSelectorFromString("openInspection"), to: reopened, from: nil)
            guard let next = app.windows.first(where: { $0 !== panel && $0.title == panel.title && $0.isVisible }),
                  let nextView = next.contentView else { throw Failure(message: "new settings instance did not open") }
            defer { next.close() }
            guard views(nextView, NSPopUpButton.self).contains(where: {
                $0.accessibilityLabel() == "Server Profile" && $0.titleOfSelectedItem == "Chat + Embeddings"
            }) else { throw Failure(message: "a new settings instance lost saved profile intent") }
            try checkPorts(chat, embed, in: next)
        }
        func edit(_ label: String, from original: String, to value: String) throws {
            guard let control = button("Edit \(label)"), control.isEnabled else {
                throw Failure(message: "missing accessible Edit \(label) action")
            }
            var saved = false
            let deadline = ContinuousClock.now + .seconds(2)
            let timer = Timer(timeInterval: 0.05, repeats: true) { _ in
                MainActor.assumeIsolated {
                    if ContinuousClock.now >= deadline { app.abortModal(); return }
                    guard let view = app.modalWindow?.contentView,
                          let field = views(view, NSTextField.self).first(where: { $0.isEditable }),
                          let save = views(view, NSButton.self).first(where: { $0.title == "Save" }) else { return }
                    guard field.stringValue == original,
                          views(view, NSTextField.self).contains(where: { $0.stringValue == label }) else {
                        app.abortModal()
                        return
                    }
                    field.stringValue = value
                    saved = true
                    save.performClick(nil)
                }
            }
            RunLoop.main.add(timer, forMode: .modalPanel)
            control.performClick(nil)
            timer.invalidate()
            guard saved && panel.isVisible else { throw Failure(message: "\(label) dialog did not show or save the expected value") }
        }
        func reset(_ label: String) throws {
            guard let control = button("Reset \(label)"), control.isEnabled else {
                throw Failure(message: "missing accessible Reset \(label) action")
            }
            control.performClick(nil)
        }
        func checkCopies(_ chat: String, _ embed: String) throws {
            for (title, expected) in [("Copy API Endpoint (/v1)", "http://127.0.0.1:\(chat)/v1"),
                                      ("Copy Advertised Model ID", "fixture/chat:current"),
                                      ("Copy Embeddings Endpoint (/v1)", "http://127.0.0.1:\(embed)/v1"),
                                      ("Copy Embeddings Model ID", "fixture/embeddings:v1.5")] {
                guard let control = button(title), wait({ control.isEnabled }) else {
                    throw Failure(message: "missing or disabled \(title)")
                }
                let count = copied.count
                control.performClick(nil)
                guard wait({ copied.count > count }), copied.last == expected, panel.isVisible else {
                    throw Failure(message: "\(title) did not copy \(expected) and preserve the panel")
                }
            }
        }
        func fixtureText(_ name: String) throws -> String {
            try String(contentsOfFile: "tests/fixtures/\(name)", encoding: .utf8)
        }
        func lineRect(in textView: NSTextView, prefix: String) -> NSRect? {
            guard let layout = textView.layoutManager, let container = textView.textContainer else { return nil }
            layout.ensureLayout(for: container)
            let text = textView.string as NSString
            let start: Int
            if text.range(of: prefix).location == 0 { start = 0 }
            else {
                let withNewline = text.range(of: "\n" + prefix)
                guard withNewline.location != NSNotFound else { return nil }
                start = withNewline.location + 1
            }
            let line = text.lineRange(for: NSRange(location: start, length: 0))
            let glyphs = layout.glyphRange(forCharacterRange: line, actualCharacterRange: nil)
            let origin = textView.textContainerOrigin
            return layout.boundingRect(forGlyphRange: glyphs, in: container).offsetBy(dx: origin.x, dy: origin.y)
        }
        func assertVisible(_ prefixes: [String], in textView: NSTextView, label: String) throws {
            let viewport = textView.visibleRect
            for prefix in prefixes {
                guard let rect = lineRect(in: textView, prefix: prefix), !rect.isEmpty, viewport.contains(rect) else {
                    throw Failure(message: "\(label) missing or clipped line '\(prefix)' in viewport \(viewport):\n\(textView.string)")
                }
            }
        }
        let chatPrefixes = ["Gen: ", "Prompt: ", "Generated: ", "Prompt total: ", "Processing: ", "Queued: ", "Decodes: "]
        func assertCompactVisibility(_ textView: NSTextView, label: String, decodes: Int,
                                     input: String = "not reported", rate: String = "not reported") throws {
            guard let clip = textView.enclosingScrollView?.contentView, clip.bounds.origin == .zero else {
                throw Failure(message: "\(label) was not at default top scroll")
            }
            try assertVisible(chatPrefixes + [
                "Embeddings · Backend decode calls: \(decodes)",
                "Embeddings · Input tokens: \(input)",
                "Embeddings · Input throughput: \(rate)",
            ], in: textView, label: label)
        }
        func assertCompactOrdering(_ text: String) throws {
            let lines = text.split(separator: "\n").map(String.init)
            func index(_ prefix: String) -> Int? { lines.firstIndex { $0.hasPrefix(prefix) } }
            guard let decode = index("Embeddings · Backend decode calls:"),
                  let input = index("Embeddings · Input tokens:"),
                  let inputRate = index("Embeddings · Input throughput:"),
                  let firstChatMetric = lines.firstIndex(where: { line in
                      !line.hasPrefix("Embeddings ·") && chatPrefixes.contains { line.hasPrefix($0) }
                  }) else {
                throw Failure(message: "compact ordering check missing expected rows:\n\(text)")
            }
            guard decode < firstChatMetric, input < firstChatMetric, inputRate < firstChatMetric else {
                throw Failure(message: "embeddings highlights were not prioritized before chat metrics:\n\(text)")
            }
            let chatOrder = chatPrefixes.compactMap { prefix in
                lines.firstIndex { line in !line.hasPrefix("Embeddings ·") && line.hasPrefix(prefix) }
            }
            guard chatOrder.count == chatPrefixes.count,
                  zip(chatOrder, chatOrder.dropFirst()).allSatisfy({ $0 < $1 }) else {
                throw Failure(message: "chat measurement ordering changed in compact readout:\n\(text)")
            }
        }
        guard let profile = popup("Server Profile"), profile.titleOfSelectedItem == "Single Server",
              portShown("Server Port", "11434", in: panel), button("Edit Server Port")?.isEnabled == true,
              button("Reset Server Port")?.isEnabled == true, button("Edit Embeddings Port") == nil,
              let role = popup("Server Role"), role.titleOfSelectedItem == "Auto",
              choose("Embeddings", in: role), role.titleOfSelectedItem == "Embeddings",
              choose("Chat + Embeddings", in: profile),
              let chat = popup("Chat Model"), let embed = popup("Embeddings Model"),
              choose("chat.gguf", in: chat), choose("nomic-embed-text-v1.5.Q4_K_M.gguf", in: embed),
              let start = button("Start / Apply Pair"), start.isEnabled,
              let readout = views(content, NSTextView.self).first,
              let chatStatus = views(content, NSTextField.self).first(where: { $0.stringValue.hasPrefix("Web chat:") })
        else { throw Failure(message: "settings has no usable single-server or combined profile controls") }
        try checkPorts("11434", "8081", in: panel)
        guard button("Edit Server Port") == nil, button("Reset Server Port") == nil else {
            throw Failure(message: "combined primary port actions still use the single-server accessibility labels")
        }

        start.performClick(nil)
        try checkCopies("11434", "8081")
        guard readout.string.contains(":11434 — ready"), readout.string.contains(":8081 — ready") else {
            throw Failure(message: "controlled default launches not shown at both exact endpoints: \(readout.string)")
        }
        var stopped = false
        guard menu.prepareToQuit(reply: { stopped = $0 }) == .terminateLater, wait({ stopped }) else {
            throw Failure(message: "controlled launch fixtures did not stop")
        }

        try edit("Chat Port", from: "11434", to: chatPort)
        try checkPorts(chatPort, "8081", in: panel)
        try edit("Embeddings Port", from: "8081", to: embedPort)
        try checkPorts(chatPort, embedPort, in: panel)
        try checkReopen(chatPort, embedPort)
        try reset("Chat Port")
        try checkPorts("11434", embedPort, in: panel)
        try checkReopen("11434", embedPort)
        try edit("Chat Port", from: "11434", to: chatPort)
        try reset("Embeddings Port")
        try checkPorts(chatPort, "8081", in: panel)
        try checkReopen(chatPort, "8081")
        try edit("Embeddings Port", from: "8081", to: embedPort)
        guard choose("Single Server", in: profile), portShown("Server Port", chatPort, in: panel),
              button("Edit Server Port")?.isEnabled == true, button("Reset Server Port")?.isEnabled == true,
              choose("Chat + Embeddings", in: profile) else {
            throw Failure(message: "profile switch changed the saved primary port or single-server controls")
        }
        try checkPorts(chatPort, embedPort, in: panel)

        menu.launchEnvironment.env["LLAMA_SERVER_BIN"] = env["LLAMA_SERVER_BIN"]!
        menu.launchEnvironment.env["LLAMA_SERVER_ALLOW_REMOTE"] = "1"
        menu.launchEnvironment.readBackendKey = { Data("fixture_only_Llama_Backend_0123456789".utf8) }
        menu.controlledProfile = nil
        let hold = home.appending(path: "hold-chat")
        let metricPath = home.appending(path: "embed-metrics")
        let b8500Before = try fixtureText("embeddings-b8500-before.prom")
        let b8500After = try fixtureText("embeddings-b8500-after.prom")
        let b13735Modern = try fixtureText("embeddings-b13735-metrics-3.prom")
        func writeEmbeddingsMetrics(_ text: String) throws {
            try Data(text.utf8).write(to: metricPath, options: .atomic)
        }
        try Data().write(to: hold)
        try Data().write(to: home.appending(path: "embed-ready"))
        start.performClick(nil)
        guard wait({ readout.string.contains(":\(embedPort) — ready") }),
              !readout.string.contains(":\(chatPort) — ready"), !chatStatus.stringValue.hasSuffix("server ready"),
              panel.isVisible else { throw Failure(message: "slow chat blocked embeddings or reported false readiness: \(readout.string)") }
        try FileManager.default.removeItem(at: hold)
        // Verbatim b8500 pre-request capture (copied into tracked fixture asset).
        try writeEmbeddingsMetrics(b8500Before)
        guard wait({
            menu.checkHealth()
            return readout.string.contains(":\(chatPort) — ready") &&
                readout.string.contains("Embeddings · Backend decode calls: 0") &&
                readout.string.contains("Embeddings · Input tokens: not reported") &&
                readout.string.contains("Embeddings · Input throughput: not reported") &&
                readout.string.contains("Embeddings · Completed requests: not reported") &&
                readout.string.contains("Embeddings · Processing now: 0") &&
                readout.string.contains("Embeddings · Queued now: 0") &&
                readout.string.contains("Embeddings · Generation: n/a") &&
                !readout.string.contains("Embeddings · Prompt total: 0 tokens") &&
                !readout.string.contains("Embeddings · Gen:") &&
                !readout.string.contains("Embeddings · Generated:") &&
                readout.string.contains("Prompt total: 23 tokens")
        }),
              button("Stop Embeddings")?.isEnabled == true, button("Restart Embeddings")?.isEnabled == true
        else { throw Failure(message: "settings did not expose both live roles and verified actions: \(readout.string)") }
        try checkCopies(chatPort, embedPort)

        var shownPopover: NSPopover?
        let observer = NotificationCenter.default.addObserver(forName: NSPopover.didShowNotification,
                                                               object: nil, queue: nil) { notification in
            MainActor.assumeIsolated { shownPopover = notification.object as? NSPopover }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        guard let primary = menu.statusItem.button, let statusView = primary.superview,
              let action = primary.action else { throw Failure(message: "no status button anchor") }
        let statusFrame = primary.frame
        let anchor = NSPanel(contentRect: NSRect(x: 80, y: 560, width: 60, height: 36),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        primary.removeFromSuperview()
        primary.frame.origin = .zero
        anchor.contentView?.addSubview(primary)
        anchor.orderFront(nil)
        defer {
            shownPopover?.close()
            anchor.orderOut(nil)
            primary.removeFromSuperview()
            primary.frame = statusFrame
            statusView.addSubview(primary)
        }
        guard app.sendAction(action, to: primary.target, from: primary), wait({ shownPopover != nil }),
              let popover = shownPopover, let dropdownContent = popover.contentViewController?.view,
              let dropdownReadout = views(dropdownContent, NSTextView.self).first else {
            throw Failure(message: "no readout in the real compact dropdown")
        }
        guard abs((dropdownReadout.enclosingScrollView?.contentView.bounds.origin.y ?? 1) - 0) < 0.5 else {
            throw Failure(message: "compact dropdown readout was not at default top scroll")
        }
        guard dropdownReadout.string.contains("Embeddings · Backend decode calls: 0"),
              dropdownReadout.string.contains("Embeddings · Input tokens: not reported"),
              dropdownReadout.string.contains("Embeddings · Input throughput: not reported"),
              dropdownReadout.string.contains("Embeddings · Generation: n/a"),
              !dropdownReadout.string.contains("Embeddings · Prompt total: 0 tokens"),
              !dropdownReadout.string.contains("Embeddings · Gen:"),
              !dropdownReadout.string.contains("Embeddings · Generated:") else {
            throw Failure(message: "compact dropdown did not surface owned embeddings decode/input semantics:\n\(dropdownReadout.string)")
        }
        try assertCompactVisibility(dropdownReadout, label: "initial compact b8500 sample", decodes: 0)
        try assertCompactOrdering(dropdownReadout.string)

        // Verbatim b8500 post-request capture: decode 0 -> 3.
        try writeEmbeddingsMetrics(b8500After)
        let firstPeriodic = ContinuousClock.now + .seconds(8)
        while !dropdownReadout.string.contains("Embeddings · Backend decode calls: 3") && ContinuousClock.now < firstPeriodic {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        guard popover.isShown, shownPopover === popover,
              dropdownReadout.string.contains("Embeddings · Backend decode calls: 3"),
              dropdownReadout.string.contains("Embeddings · Input tokens: not reported"),
              dropdownReadout.string.contains("Prompt total: 23 tokens") else {
            throw Failure(message: "owned embeddings decode did not advance on the same open compact dropdown")
        }
        try assertCompactVisibility(dropdownReadout, label: "first periodic compact b8500 update", decodes: 3)
        try assertCompactOrdering(dropdownReadout.string)

        // Verbatim modern positive-input capture (b13735 metrics-3 fixture).
        try writeEmbeddingsMetrics(b13735Modern)
        let secondPeriodic = ContinuousClock.now + .seconds(8)
        while !dropdownReadout.string.contains("Embeddings · Input tokens: 34 tokens") && ContinuousClock.now < secondPeriodic {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        guard popover.isShown, shownPopover === popover,
              dropdownReadout.string.contains("Embeddings · Backend decode calls: 3"),
              dropdownReadout.string.contains("Embeddings · Input tokens: 34 tokens"),
              dropdownReadout.string.contains("Embeddings · Input throughput: 1354 tok/s") else {
            throw Failure(message: "modern positive input sample did not appear as a second periodic update on the same open compact dropdown")
        }
        try assertCompactVisibility(dropdownReadout, label: "second periodic compact b13735 update", decodes: 3,
                                    input: "34 tokens", rate: "1354 tok/s")
        try assertCompactOrdering(dropdownReadout.string)
        let pairedSize = popover.contentSize
        popover.close()
        for (name, size) in [("Single Server", NSSize(width: 490, height: 438)), ("Chat + Embeddings", pairedSize)] {
            shownPopover = nil
            guard choose(name, in: profile), app.sendAction(action, to: primary.target, from: primary),
                  wait({ shownPopover != nil }), shownPopover === popover, popover.contentSize == size else {
                throw Failure(message: "\(name) did not restore the expected size \(size) on the reused dropdown: \(popover.contentSize)")
            }
            popover.close()
        }

        // Synthetic: same-sample positive cumulative with zero input rate must keep genuine zero.
        try writeEmbeddingsMetrics("""
            llamacpp:prompt_tokens_total 34
            llamacpp:prompt_tokens_seconds 0
            llamacpp:tokens_predicted_total 0
            llamacpp:predicted_tokens_seconds 0
            llamacpp:n_decode_total 4
            llamacpp:requests_processing 0
            llamacpp:requests_deferred 0
            """)
        guard wait({
            menu.checkHealth()
            return readout.string.contains("Embeddings · Input tokens: 34 tokens") &&
                readout.string.contains("Embeddings · Input throughput: 0 tok/s") &&
                readout.string.contains("Embeddings · Backend decode calls: 4")
        }) else { throw Failure(message: "positive cumulative embeddings input did not preserve genuine zero throughput: \(readout.string)") }

        // Synthetic: ensure processing/deferred are not swapped and use role-specific labels.
        try writeEmbeddingsMetrics("""
            llamacpp:prompt_tokens_total 34
            llamacpp:prompt_tokens_seconds 0
            llamacpp:tokens_predicted_total 0
            llamacpp:predicted_tokens_seconds 0
            llamacpp:n_decode_total 5
            llamacpp:requests_processing 2
            llamacpp:requests_deferred 7
            """)
        guard wait({
            menu.checkHealth()
            return readout.string.contains("Embeddings · Processing now: 2") &&
                readout.string.contains("Embeddings · Queued now: 7") &&
                !readout.string.contains("Embeddings · Processing now: 7") &&
                !readout.string.contains("Embeddings · Queued now: 2")
        }) else { throw Failure(message: "processing/deferred embeddings gauges were swapped or mislabeled: \(readout.string)") }

        // Synthetic: missing prompt fields remain missing even with other gauges present.
        try writeEmbeddingsMetrics("""
            llamacpp:n_decode_total 6
            llamacpp:requests_processing 0
            llamacpp:requests_deferred 0
            """)
        guard wait({
            menu.checkHealth()
            return readout.string.contains("Embeddings · Backend decode calls: 6") &&
                readout.string.contains("Embeddings · Input tokens: not reported") &&
                readout.string.contains("Embeddings · Input throughput: not reported")
        }) else { throw Failure(message: "missing embeddings input fields were not kept missing: \(readout.string)") }

        // Synthetic reset: new totals win and old rates are suppressed.
        try writeEmbeddingsMetrics("""
            llamacpp:prompt_tokens_total 3
            llamacpp:prompt_tokens_seconds 999
            llamacpp:tokens_predicted_total 0
            llamacpp:predicted_tokens_seconds 0
            llamacpp:n_decode_total 1
            llamacpp:requests_processing 0
            llamacpp:requests_deferred 0
            """)
        guard wait({
            menu.checkHealth()
            return readout.string.contains("Embeddings · Input tokens: 3 tokens") &&
                readout.string.contains("Embeddings · Input throughput: checking after reset") &&
                readout.string.contains("Embeddings · Backend decode calls: 1")
        }) else { throw Failure(message: "embeddings counter reset did not suppress carried rates: \(readout.string)") }

        for (fixture, expected) in [("stale", "stale"), ("disabled", "not supported")] {
            try writeEmbeddingsMetrics(fixture)
            guard wait({ menu.checkHealth(); return readout.string.contains("Embeddings · Backend decode calls: \(expected)") }),
                  !readout.string.contains("Embeddings · Input tokens: 3 tokens"),
                  !readout.string.contains("Embeddings · Input throughput: checking after reset"),
                  readout.string.contains("Prompt total: 23 tokens"), panel.isVisible
            else { throw Failure(message: "metrics did not update in place or stale/disabled leaked across roles: \(readout.string)") }
        }
        try checkReopen(chatPort, embedPort)
        // Populate the pre-upgrade keys directly, independent of what the current edit actions write.
        defaults.set(embedPort, forKey: "serverPort")
        defaults.set(chatPort, forKey: "embeddingsPort")
        try checkReopen(embedPort, chatPort)
        guard !FileManager.default.fileExists(atPath: env["AUTH_VIOLATION"]!) else {
            throw Failure(message: "paired launch sent a key on public health or accessed protected routes before authentication")
        }
        print("PASS: native pair defaults, independent port edits/resets, saved and legacy values on reopen, controlled default argv/copies, real dynamic socket launches and four verified copies, authenticated independent readiness and metrics")
    }

    @MainActor private static func runProfile(_ env: [String: String], mode: String) throws {
        let suite = "llama-menu-profile.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        let home = URL(fileURLWithPath: env["PROFILE_FIXTURE"]!, isDirectory: true)
        let chatPort = env["LLAMA_SERVER_PORT"]!, embedPort = env["EMBEDDINGS_PORT"]!
        let embedding = "nomic-embed-text-v1.5.Q4_K_M.gguf"
        let api = "Copy API Endpoint (/v1)", model = "Copy Advertised Model ID"
        var copied: [String] = []
        let menu = FixtureMenu(preferences: defaults, clipboard: { copied.append($0) })
        let app = NSApplication.shared
        defer { defaults.removePersistentDomain(forName: suite) }
        func require(_ condition: Bool, _ message: String) throws {
            if !condition { throw Failure(message: "\(message); \(menu.failure ?? ""); \(menu.titles)") }
        }
        func wait(_ condition: () -> Bool) -> Bool {
            let until = ContinuousClock.now + .seconds(4)
            while !condition() && ContinuousClock.now < until {
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            }
            return condition()
        }
        func item(_ title: String) -> NSMenuItem? { menu.rendered?.item(withTitle: title) }
        func send(_ title: String) throws {
            guard let item = item(title) ?? menu.rendered?.items.first(where: { $0.title.hasPrefix(title + " (") }),
                  item.isEnabled, let action = item.action else { throw Failure(message: "missing or disabled action: \(title)") }
            app.sendAction(action, to: item.target, from: item)
        }
        func logs() -> [String] {
            ((try? String(contentsOf: home.appending(path: "requests"), encoding: .utf8)) ?? "")
                .split(separator: "\n").map(String.init)
        }
        func pid(_ port: String, _ file: String) -> String? {
            logs().last(where: { $0.contains(" \(port) \(file) /health ") })?.split(separator: " ").first.map(String.init)
        }
        func stopped(_ id: String) -> Bool { RuntimeID.readLive(pid_t(id)!) == nil }
        func ready(_ port: String) -> Bool { menu.titles.contains { $0.contains(":\(port) — ready") } }
        func copy(_ title: String, _ exact: String) throws {
            let before = copied.count
            try send(title)
            try require(wait { copied.count > before } && copied.last == exact, "wrong copy for \(title)")
        }
        defer {
            // Use the ownership path before leaving even when an assertion fails.
            if let item = item("Stop Embeddings"), let action = item.action, item.isEnabled {
                app.sendAction(action, to: item.target, from: item)
                _ = wait { pid(embedPort, embedding).map(stopped) ?? true }
            }
            menu.stopServer()
            _ = wait { !menu.isRunning }
        }
        menu.updateMenu()
        if mode == "wrong-role" {
            try send("reject.gguf")
            try require(wait { menu.titles.contains(where: { $0.contains("/v1/chat/completions") && $0.contains("unsupported") }) },
                        "healthy wrong-role model never reported /v1/chat/completions rejection")
            try require(!menu.modelLoaded && item(api)?.isEnabled == false, "wrong-role model was ready or copyable")
            let healthChecks = logs().filter { $0.contains("/health ") }.count
            try send("Refresh Chat")
            try require(wait { menu.checkHealth(); return logs().filter { $0.contains("/health ") }.count >= healthChecks + 2 },
                        "wrong-role refresh did not finish")
            try require(logs().filter { $0.hasSuffix("/v1/chat/completions 501") }.count == 1,
                        "refresh replayed permanent wrong-role evidence or the initial probe was missing")
            try Data("""
                llamacpp:prompt_tokens_total 0
                llamacpp:prompt_tokens_seconds 0
                llamacpp:tokens_predicted_total 17
                llamacpp:predicted_tokens_seconds 88
                llamacpp:n_decode_total 1
                llamacpp:requests_processing 0
                llamacpp:requests_deferred 0
                """.utf8).write(to: home.appending(path: "embed-metrics"), options: .atomic)
            try Data().write(to: home.appending(path: "embed-ready"))
            try send(embedding)
            try require(wait { ready(chatPort) && item(model)?.isEnabled == true } && item("Open Web Chat")?.isEnabled == false,
                        "single Auto embeddings was not ready, or offered web chat")
            let embeddingMeasurements = menu.measurements
            try require(embeddingMeasurements.contains("Generation: n/a") &&
                        embeddingMeasurements.contains("Input throughput: not reported") &&
                        embeddingMeasurements.contains("Input tokens: not reported") &&
                        embeddingMeasurements.contains("Backend decode calls: 1") &&
                        embeddingMeasurements.contains("Completed requests: not reported") &&
                        embeddingMeasurements.contains("Processing now: 0") &&
                        embeddingMeasurements.contains("Queued now: 0") &&
                        !embeddingMeasurements.contains(where: {
                            $0.hasPrefix("Gen: ") || $0.hasPrefix("Prompt: ") ||
                                $0.hasPrefix("Generated: ") || $0.hasPrefix("Prompt total: ")
                        }) && !(menu.titles.first?.contains("tok/s") ?? false),
                        "single Auto embeddings still showed generation metrics or hid decode/input semantics")
            try copy(model, "fixture/embeddings:v1.5")
            try require(logs().filter { $0.contains(" \(embedding) /v1/") && $0.hasSuffix("/v1/embeddings 200") }.count == 1,
                        "single Auto model did not make exactly one actual embeddings probe")
            print("PASS: HTTP-healthy generation rejection withheld readiness; single Auto embeddings verified its route and did not offer web chat")
            return
        }
        let chatGate = home.appending(path: "hold-chat-route")
        try Data().write(to: chatGate)
        try send("chat.gguf")
        try require(wait { menu.titles.contains { $0.contains("/v1/chat/completions") && $0.contains("HTTP 503") } }
                    && !ready(chatPort) && item(api)?.isEnabled == false, "transient chat failure did not withhold readiness and copies")
        let original = pid(chatPort, "chat.gguf")!
        try FileManager.default.removeItem(at: chatGate)
        let polls = menu.inventoryCalls
        try require(wait { menu.checkHealth(); return menu.inventoryCalls >= polls + 2 },
                    "periodic chat poll did not finish")
        try require(logs().filter { $0.contains("/v1/chat/completions ") }.count == 1 && !ready(chatPort),
                    "periodic poll replayed failed chat evidence")
        try send("Refresh Server")
        try require(wait { ready(chatPort) && item(api)?.isEnabled == true } && pid(chatPort, "chat.gguf") == original,
                    "Refresh Server did not recover chat on the original listener")
        defaults.set(true, forKey: "combinedProfile")
        defaults.set("chat.gguf", forKey: "chatModel")
        defaults.set(embedding, forKey: "embeddingsModel")
        for (port, diagnostic) in [(chatPort, "different ports"), (env["COLLISION_PORT"]!, "occupied")] {
            defaults.set(port, forKey: "embeddingsPort")
            menu.updateMenu()
            try send("Start / Apply Pair")
            try require(wait { menu.titles.contains(where: { $0.contains(diagnostic) }) },
                        "did not report pair preflight failure: \(diagnostic)")
            try require(!stopped(original) && ready(chatPort) && !stopped(env["COLLISION_PID"]!),
                        "pair preflight disturbed original chat or unrelated listener")
        }
        defaults.set(embedPort, forKey: "embeddingsPort")
        menu.updateMenu()
        try send("Start / Apply Pair")
        try require(wait { pid(embedPort, embedding) != nil && ready(chatPort) } && !ready(embedPort) && !stopped(original),
                    "embedding load blocked ready chat or either child launched at the wrong address")
        let embedGate = home.appending(path: "hold-embed-route")
        try Data().write(to: embedGate)
        try Data().write(to: home.appending(path: "embed-ready"))
        try require(wait { menu.titles.contains { $0.contains("/v1/embeddings") && $0.contains("HTTP 503") } }
                    && !ready(embedPort) && ready(chatPort) && item("Copy Embeddings Endpoint (/v1)")?.isEnabled == false,
                    "transient embedding failure affected chat readiness or exposed embeddings copies")
        let firstEmbed = pid(embedPort, embedding)!
        try FileManager.default.removeItem(at: embedGate)
        try send("Refresh Chat")
        try require(wait { ready(embedPort) && ready(chatPort) } && pid(embedPort, embedding) == firstEmbed,
                    "Refresh Chat did not recover embeddings on the original listener")
        try require(firstEmbed != original, "pair did not have distinct children")
        try copy(api, "http://127.0.0.1:\(chatPort)/v1")
        try copy(model, "fixture/chat:current")
        try copy("Copy Embeddings Endpoint (/v1)", "http://127.0.0.1:\(embedPort)/v1")
        try copy("Copy Embeddings Model ID", "fixture/embeddings:v1.5")
        try require(menu.measurements.contains("Prompt total: 23 tokens") &&
                    menu.titles.contains("Embeddings · Input tokens: 81 tokens"), "metrics landed on the wrong role")
        let chatPath = "chat/completions", embedPath = "embeddings"
        try require(logs().filter { $0.hasSuffix("/v1/\(chatPath) 200") }.count == 1 &&
                    logs().filter { $0.hasSuffix("/v1/\(embedPath) 200") }.count == 1,
                    "readiness sent extra inference requests or sent them to the wrong listener")
        try require(logs().filter { $0.hasSuffix("/v1/\(chatPath) 503") }.count == 1 &&
                    logs().filter { $0.hasSuffix("/v1/\(embedPath) 503") }.count == 1,
                    "transient role evidence was retried more than once")
        for title in ["Refresh Server", "Refresh Chat"] {
            let samples = menu.completedDetails
            try send(title)
            try require(wait { menu.completedDetails >= samples + 2 }, "\(title) did not resample both roles")
            try require(logs().filter { $0.contains("/v1/\(chatPath) ") || $0.contains("/v1/\(embedPath) ") }.count == 4,
                        "\(title) replayed successful role evidence")
        }
        print("PASS: transient chat and embeddings evidence retried via explicit refresh on the same listeners; periodic poll and successful cache did not replay inference")
        let chatBody = #"{"model":"fixture/chat:current","messages":[{"role":"user","content":"fixture request"}]}"#
        let embedBody = #"{"model":"fixture/embeddings:v1.5","input":"fixture request"}"#
        for (port, path, body, expected) in [(chatPort, chatPath, chatBody, 200), (embedPort, embedPath, embedBody, 200),
                                             (chatPort, embedPath, embedBody, 501), (embedPort, chatPath, chatBody, 501)] {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/\(path)")!, timeoutInterval: 2)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(body.utf8)
            var status: Int?
            let client = URLSession(configuration: .ephemeral)
            Task { status = (try? await client.data(for: request).1 as? HTTPURLResponse)?.statusCode ?? 0 }
            try require(wait { status != nil } && status == expected, "wrong route isolation on \(port)/v1/\(path): \(status ?? 0)")
        }
        try send("Restart Server")
        try require(wait { stopped(original) && ready(chatPort) && pid(chatPort, "chat.gguf") != original } &&
                    !stopped(firstEmbed) && ready(embedPort), "chat restart affected embeddings")
        let secondChat = pid(chatPort, "chat.gguf")!
        try send("Restart Embeddings")
        try require(wait { stopped(firstEmbed) && ready(embedPort) && pid(embedPort, embedding) != firstEmbed } &&
                    !stopped(secondChat) && ready(chatPort), "embeddings restart affected chat")
        let secondEmbed = pid(embedPort, embedding)!
        try send("Stop Server")
        try require(wait { stopped(secondChat) && !ready(chatPort) && item("Start Server")?.isEnabled == true } &&
                    ready(embedPort) && !stopped(secondEmbed),
                    "chat stop affected embeddings")
        let compactAfterChatStop = menu.makeDropdownMenu().items.prefix { !$0.isSeparatorItem }.map(\.title)
        let chatPrefixes = ["Gen: ", "Prompt: ", "Generated: ", "Prompt total: ", "Processing: ", "Queued: ", "Decodes: "]
        try require(compactAfterChatStop.contains(where: { $0.hasPrefix("Embeddings · Backend decode calls:") }) &&
                    !compactAfterChatStop.contains(where: { line in
                        !line.hasPrefix("Embeddings ·") && chatPrefixes.contains { line.hasPrefix($0) }
                    }),
                    "compact dropdown showed phantom chat metrics after stopping chat with embeddings still running")
        try send("Start Server")
        try require(wait { ready(chatPort) }, "chat did not restart beside live embeddings")
        let beforeOccupiedRestart = pid(chatPort, "chat.gguf")!
        try send("Stop Embeddings")
        try require(wait { stopped(secondEmbed) && !ready(embedPort) && item("Start / Apply Pair")?.isEnabled == true } &&
                    ready(chatPort) && !stopped(beforeOccupiedRestart),
                    "embeddings stop affected chat")

        let collisionPort = env["COLLISION_PORT"]!, collisionPID = env["COLLISION_PID"]!
        let embedRequests = logs().filter { $0.contains(" \(embedding) ") }
        defaults.set(collisionPort, forKey: "embeddingsPort")
        menu.updateMenu()
        try send("Restart Server")
        try require(wait { stopped(beforeOccupiedRestart) && ready(chatPort) &&
                           pid(chatPort, "chat.gguf") != beforeOccupiedRestart },
                    "Chat restart was blocked by the stopped Embeddings role's occupied saved port")
        var collisionHealth: Health?
        Task { collisionHealth = await menu.health(at: Bind(host: "127.0.0.1", port: UInt16(collisionPort)!)) }
        try require(wait { collisionHealth != nil } && collisionHealth?.endpoint == .occupied && !stopped(collisionPID) &&
                    item("Start Embeddings")?.isEnabled == true && logs().filter { $0.contains(" \(embedding) ") } == embedRequests,
                    "Chat restart disturbed the unrelated listener or started Embeddings")
        print("PASS: enabled Chat restart reached readiness with a new PID despite the stopped Embeddings role's occupied port")

        defaults.set(embedPort, forKey: "embeddingsPort")
        menu.updateMenu()
        try send("Start / Apply Pair")
        try require(wait { ready(embedPort) && ready(chatPort) }, "pair did not recover after independent stops")
        let beforeMissingStart = pid(chatPort, "chat.gguf")!, retainedEmbed = pid(embedPort, embedding)!
        try send("Stop Server")
        try require(wait { stopped(beforeMissingStart) && item("Start Server")?.isEnabled == true },
                    "Chat did not stop before the individual start")
        defaults.set("missing-embeddings.gguf", forKey: "embeddingsModel")
        menu.updateMenu()
        try send("Start Server")
        try require(wait { ready(chatPort) } && pid(chatPort, "chat.gguf") != beforeMissingStart &&
                    ready(embedPort) && pid(embedPort, embedding) == retainedEmbed && !stopped(retainedEmbed),
                    "missing saved Embeddings model blocked Chat start or disturbed running Embeddings")
        let thirdChat = pid(chatPort, "chat.gguf")!
        defaults.set(embedding, forKey: "embeddingsModel")
        defaults.set("missing-chat.gguf", forKey: "chatModel")
        menu.updateMenu()
        try send("Restart Embeddings")
        try require(wait { stopped(retainedEmbed) && ready(embedPort) && pid(embedPort, embedding) != retainedEmbed } &&
                    ready(chatPort) && pid(chatPort, "chat.gguf") == thirdChat && !stopped(thirdChat),
                    "missing saved Chat model blocked Embeddings restart or disturbed running Chat")
        let thirdEmbed = pid(embedPort, embedding)!
        print("PASS: individual Chat start and Embeddings restart ignored missing sibling models and retained live sibling PIDs and readiness")
        defaults.set("chat.gguf", forKey: "chatModel")

        let racePort = env["OTHER_PORT"]!
        for (primaryPort, secondaryPort, host, diagnostic) in [
            (chatPort, chatPort, "127.0.0.1", "different ports"),
            (racePort, chatPort, "127.0.0.1", "occupied"),
            (chatPort, embedPort, "::1", "shared Host")
        ] {
            menu.launchEnvironment.env["LLAMA_SERVER_PORT"] = primaryPort
            menu.launchEnvironment.env["LLAMA_SERVER_HOST"] = host
            defaults.set(secondaryPort, forKey: "embeddingsPort")
            menu.updateMenu()
            try send("Restart Embeddings")
            try require(wait { menu.titles.contains(where: { $0.contains(diagnostic) }) } &&
                        ready(chatPort) && ready(embedPort) && pid(chatPort, "chat.gguf") == thirdChat &&
                        pid(embedPort, embedding) == thirdEmbed && !stopped(thirdChat) && !stopped(thirdEmbed),
                        "individual restart failed to guard \(diagnostic) or disturbed a running child")
        }
        print("PASS: individual restart rejected equal configured ports and live sibling port/host conflicts without replacing either child")
        menu.launchEnvironment.env["LLAMA_SERVER_PORT"] = chatPort
        menu.launchEnvironment.env["LLAMA_SERVER_HOST"] = "127.0.0.1"
        // Make a distinct role fail after healthy preflight; the chat child
        // must never be replaced or mistaken for the embeddings listener.
        defaults.set(racePort, forKey: "embeddingsPort")
        menu.updateMenu()
        var checks = 0, racer: Int32 = -1
        defer { if racer >= 0 { close(racer) } }
        menu.afterAvailability = { endpoint, health in
            guard endpoint.port == UInt16(racePort), health == .failed(.refused) else { return }
            checks += 1
            guard checks == 2 else { return }
            racer = socket(AF_INET, SOCK_STREAM, 0)
            precondition(racer >= 0 && fcntl(racer, F_SETFD, FD_CLOEXEC) != -1)
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = UInt16(racePort)!.bigEndian
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            let length = socklen_t(address.sin_len)
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(racer, $0, length) }
            }
            precondition(result == 0 && listen(racer, 4) == 0)
        }
        try send("Restart Embeddings")
        try require(wait { menu.titles.contains(where: { $0.contains("Embeddings") && $0.contains(racePort) && $0.contains("exited") }) }
                    && stopped(thirdEmbed) && !stopped(thirdChat) && ready(chatPort) && !ready(racePort)
                    && item("Copy Embeddings Endpoint (/v1)")?.isEnabled == false,
                    "post-preflight foreign bind was adopted or affected healthy chat")
        menu.afterAvailability = nil
        close(racer)
        racer = -1
        defaults.set("reject.gguf", forKey: "embeddingsModel")
        menu.updateMenu()
        try send("Start Embeddings")
        try require(wait { menu.titles.contains(where: { $0.contains("Embeddings") && $0.contains("/v1/embeddings") && $0.contains("unsupported") }) } &&
                    !stopped(thirdChat) && ready(chatPort) && !ready(racePort),
                    "wrong embedding role was marked ready or chat stopped")
        let rejectedEmbed = pid(racePort, "reject.gguf")!
        var quit: Bool?
        try require(menu.prepareToQuit { quit = $0 } == .terminateLater &&
                    wait { quit == true } && stopped(thirdChat) && stopped(rejectedEmbed) && !stopped(env["COLLISION_PID"]!),
                    "quit did not reap both owned children or touched the unrelated listener")
        print("PASS: equal ports and occupied/racing listener retained chat; isolated chat/embedding requests; exact copies, metrics, independent restart/stop, wrong-role errors and owned quit")
    }

    @MainActor static func run() throws {
        let env = ProcessInfo.processInfo.environment
        if CommandLine.arguments[1] == "direct" { try runDirect(env); return }
        if CommandLine.arguments[1] == "profile-ui" { try runProfileUI(env); return }
        if ["wrong-role", "profile"].contains(CommandLine.arguments[1]) {
            try runProfile(env, mode: CommandLine.arguments[1])
            return
        }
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
            let compact = menu.makeDropdownMenu().items.prefix { !$0.isSeparatorItem }.map(\.title)
            guard compact.first == "Started outside llama-menu · read-only",
                  compact.contains("Gen: 19 tok/s"),
                  !compact.contains(where: { $0.hasPrefix("External (read-only)") }) else {
                throw Failure(message: "real discovery did not render the compact read-only status and sample: \(compact)")
            }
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
        if gui {
            guard !item(model).isEnabled else { throw Failure(message: "unproven replacement model ID was copyable") }
            try write(#"{"data":[{"id":" advertised/opaque:β "}]}"#, to: "MODELS_FILE")
            menu.checkHealth()
            try wait("restored original proven model ID") { item(model).isEnabled }
            try verifyCopy(model, expected: " advertised/opaque:β ")
        } else {
            try verifyCopy(model, expected: "new-advertisement")
        }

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
        if gui {
            try assertNoAuthViolation()
        } else {
            let compact = menu.makeDropdownMenu().items.prefix { !$0.isSeparatorItem }.map(\.title)
            guard compact == ["Started outside llama-menu · read-only", "No verified loopback listener"] else {
                throw Failure(message: "external fixture lost its socket but is still a read-only process: \(compact)")
            }
        }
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
        let settingsTitle = "Settings & Inspection"
        let originalWindows = app.windows
        func settingsWindow() -> NSWindow? {
            app.windows.first { $0.isVisible && $0.title == settingsTitle }
        }

        func controls<T: NSView>(_ view: NSView, _: T.Type) -> [T] {
            (view as? T).map { [$0] } ?? view.subviews.flatMap { controls($0, T.self) }
        }
        func invoke(_ control: NSControl) -> Bool {
            guard let action = control.action else { return false }
            return app.sendAction(action, to: control.target, from: control)
        }
        func button(_ title: String, in view: NSView) -> NSButton? {
            controls(view, NSButton.self).first { $0.title == title }
        }
        var shownPopover: NSPopover?
        let observer = NotificationCenter.default.addObserver(forName: NSPopover.didShowNotification,
                                                               object: nil, queue: nil) { notification in
            MainActor.assumeIsolated { shownPopover = notification.object as? NSPopover }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        guard let primary = menu.statusItem.button, let statusView = primary.superview else {
            throw Failure(message: "\(target): no status button anchor")
        }
        // The menu bar's remote host isn't presented in this non-running fixture.
        // Host the actual status button in a local nonactivating window for AppKit anchoring.
        let statusFrame = primary.frame
        let anchorWindow = NSPanel(contentRect: NSRect(x: 80, y: 560, width: 60, height: 36),
                                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        anchorWindow.ignoresMouseEvents = true
        anchorWindow.isReleasedWhenClosed = false
        primary.removeFromSuperview()
        primary.frame = NSRect(origin: .zero, size: primary.bounds.size)
        anchorWindow.contentView?.addSubview(primary)
        anchorWindow.orderFront(nil)
        defer {
            anchorWindow.orderOut(nil)
            primary.removeFromSuperview()
            primary.frame = statusFrame
            statusView.addSubview(primary)
        }
        guard invoke(primary) else {
            throw Failure(message: "\(target): could not dispatch the status button target/action")
        }
        if settingsWindow() != nil {
            throw Failure(message: "\(target.host): primary status button opened the standalone Settings & Inspection panel instead of the attached dropdown")
        }
        var otherVisibleWindows: [NSWindow] {
            app.windows.filter { $0.isVisible && $0 !== primary.window && !originalWindows.contains($0) }
        }
        guard menu.statusItem.menu == nil, primary.window != nil,
              wait(.default, 1, { shownPopover != nil }),
              let popover = shownPopover, popover.behavior == .transient, popover.positioningRect == primary.bounds,
              let dropdownContent = popover.contentViewController?.view, let dropdown = dropdownContent.window,
              let settings = button("Settings & Inspection…", in: dropdownContent),
              dropdown.frame.height < 520, dropdown.frame.width < 600 else {
            throw Failure(message: "\(target): no compact native dropdown with an explicit settings row (anchor visible: \(anchorWindow.isVisible), rect: \(primary.visibleRect), popover: \(shownPopover != nil), new visible windows: \(otherVisibleWindows.map(\.frame)))")
        }
        var panel = dropdown
        var content = dropdownContent
        func sendKey(_ character: String, code: UInt16, repeatKey: Bool = false) {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                         windowNumber: panel.windowNumber, context: nil, characters: character,
                                         charactersIgnoringModifiers: character, isARepeat: repeatKey, keyCode: code)!
            // The host is not active, so the popover cannot receive WindowServer key routing.
            // Deliver to its real first responder; the settings panel still exercises its key equivalents.
            if panel === dropdown { panel.firstResponder?.keyDown(with: event) }
            else { panel.sendEvent(event) }
        }
        guard var readout = controls(content, NSTextView.self).first,
              var chat = controls(content, NSTextField.self).first(where: { $0.stringValue.hasPrefix("Web chat: ") }),
              let table = controls(content, NSTableView.self).first,
              let refreshServer = button("Refresh Server", in: content),
              let refreshChat = button("Refresh Chat", in: content),
              let browser = button("Open Web Chat", in: content),
              var endpoint = button("Copy API Endpoint (/v1)", in: content),
              var model = button("Copy Advertised Model ID", in: content) else {
            throw Failure(message: "native primary controls missing")
        }
        func visible(_ view: NSView) -> Bool {
            panel.isVisible && view.window === panel && !view.isHiddenOrHasHiddenAncestor && !view.visibleRect.isEmpty
        }
        func sameSurface(allowing modal: NSWindow? = nil) -> Bool {
            [readout, chat, endpoint, model].allSatisfy(visible) && menu.webOpens == 0 &&
                otherVisibleWindows.allSatisfy { $0 === panel || $0 === modal } &&
                (panel === dropdown
                    ? popover.isShown && settingsWindow() == nil && [table, refreshServer, refreshChat, browser, settings].allSatisfy(visible)
                    : settingsWindow() === panel && !popover.isShown)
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
                  (panel === dropdown
                   ? lines.contains("This app · \(target)") && menu.modelLoaded
                   : lines.contains(where: { $0.hasPrefix("This app  ") && $0.contains("\(target) — ready") })),
                  menu.ownedListener?.isBound(to: target) == true else { return 0 }
            return value
        }

        let path = env["LLAMA_MODELS_DIR"]! + "/fixture.gguf"
        try require(panel.firstResponder === table, "dropdown did not initially focus the model list")
        sendKey("\t", code: 48)
        try require(panel.firstResponder is NSButton, "Tab did not move focus from the models to a quick control")
        let firstQuickControl = panel.firstResponder
        sendKey("\t", code: 48)
        try require(panel.firstResponder is NSButton && panel.firstResponder !== firstQuickControl,
                    "Tab did not continue across quick controls")
        try require(sameSurface() && table.numberOfRows == 1 && panel.makeFirstResponder(table),
                    "primary panel, model table or focus missing")
        guard let originalCell = cell(0) else { throw Failure(message: "initial model row missing") }
        try require(readout.string == "○ Stopped", "idle dropdown showed more than its stopped status")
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
        try require(!readout.string.localizedCaseInsensitiveContains("external") &&
                    !readout.string.contains("Started outside llama-menu"),
                    "app-owned exact-bind fixture was rendered as external")
        print("PASS: \(target) Gen/Generated fit the dropdown viewport \(readout.visibleRect) without scrolling; exact-bound samples \(initial) → \(next) → \(rate()) (last in event-tracking mode)")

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
        sendKey("\u{f700}", code: 126)
        try require(table.selectedRow == 0 && menu.modelLaunches == launches, "Up did not select without launching")
        sendKey("\u{f701}", code: 125)
        try require(table.selectedRow == 1 && menu.modelLaunches == launches, "Down did not select without launching")
        sendKey("\u{f700}", code: 126)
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
        let clicked = table.rect(ofRow: 1)
        let point = table.convert(NSPoint(x: clicked.midX, y: clicked.midY), to: nil)
        func mouseEvent(_ type: NSEvent.EventType) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: dropdown.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        table.mouseDown(with: mouseEvent(.leftMouseDown))
        try require(menu.modelLaunches == launches + 2, "mouse-down launched before model click completed")
        table.mouseUp(with: mouseEvent(.leftMouseUp))
        try require(menu.modelLaunches == launches + 3 &&
                    wait { rate() > 0 && menu.currentModel == "fixture.gguf" } &&
                    sameSurface() && table.selectedRow == 1 && panel.firstResponder === table,
                    "model click did not launch on the same dropdown after keyboard launches (launches: \(menu.modelLaunches - launches), selected: \(table.selectedRow), hit: \(table.row(at: table.convert(point, from: nil))))")
        print("PASS: \(target) Refresh Server rescanned; Refresh Chat rechecked without overlap; Tab, Up/Down, Return, keypad Enter and click worked on one dropdown")

        endpoint.performClick(nil)
        try require(wait(.default, 4) { copied == ["http://\(target)/v1"] } && sameSurface(),
                    "endpoint copy did not stay on the dropdown")
        model.performClick(nil)
        try require(wait(.default, 4) { copied == ["http://\(target)/v1", "direct-fixture"] } && sameSurface(),
                    "model copy did not stay on the dropdown")
        copied.removeAll()
        sendKey("\u{1b}", code: 53)
        try require(wait(.default, 1) { !dropdown.isVisible } && settingsWindow() == nil,
                    "Escape did not dismiss just the dropdown")
        try require(invoke(primary) && wait(.default, 1) { sameSurface() }, "dropdown did not reopen")
        try require(invoke(primary) && wait(.default, 1) { !dropdown.isVisible } && settingsWindow() == nil,
                    "second status click did not dismiss just the dropdown")
        try require(invoke(primary) && wait(.default, 1) { sameSurface() }, "dropdown did not reopen after toggle")
        anchorWindow.close()
        try require(wait(.default, 1) { !popover.isShown } && settingsWindow() == nil,
                    "closing the positioning window did not dismiss just the dropdown")
        anchorWindow.orderFront(nil)
        try require(invoke(primary) && wait(.default, 1) { sameSurface() }, "dropdown did not recover after anchor closure")
        menu.applicationDidResignActive(Notification(name: NSApplication.didResignActiveNotification))
        try require(wait(.default, 1) { !dropdown.isVisible } && settingsWindow() == nil,
                    "deactivation did not dismiss just the dropdown")
        try require(invoke(primary) && wait(.default, 1) { sameSurface() } && invoke(settings) &&
                    wait(.default, 1) { settingsWindow() != nil && !dropdown.isVisible },
                    "explicit Settings & Inspection did not replace the dropdown with the settings panel")
        panel = settingsWindow()!
        content = panel.contentView!
        let buttons = controls(content, NSButton.self)
        guard let context = controls(content, NSSegmentedControl.self).first(where: { $0.accessibilityLabel() == "Context Size" }),
              let size = (0..<context.segmentCount).first(where: { context.label(forSegment: $0) == "8K" }),
              let resetPort = buttons.first(where: { $0.accessibilityLabel() == "Reset Server Port" }),
              let editPort = buttons.first(where: { $0.accessibilityLabel() == "Edit Server Port" }),
              let editHost = buttons.first(where: { $0.accessibilityLabel() == "Edit Server Host" }),
              let resetHost = buttons.first(where: { $0.accessibilityLabel() == "Reset Server Host" }),
              let close = button("Close", in: content),
              let more = controls(content, NSPopUpButton.self).first(where: { $0.accessibilityLabel() == "More Settings" }),
              let moreMenu = more.menu,
              let settingsReadout = controls(content, NSTextView.self).first,
              let settingsChat = controls(content, NSTextField.self).first(where: { $0.stringValue.hasPrefix("Web chat: ") }),
              let settingsEndpoint = button("Copy API Endpoint (/v1)", in: content),
              let settingsModel = button("Copy Advertised Model ID", in: content) else {
            throw Failure(message: "explicit panel lost directly reachable settings or readout controls")
        }
        readout = settingsReadout
        chat = settingsChat
        endpoint = settingsEndpoint
        model = settingsModel
        try require(visible(editHost) && visible(resetHost) && editHost.isEnabled && resetHost.isEnabled &&
                    controls(content, NSTextField.self).contains(where: { $0.stringValue == "Server Host: 127.0.0.1" }),
                    "explicit settings lost the saved Host or its edit/reset controls")

        func reopenSettings() -> Bool {
            invoke(primary) && wait(.default, 1) { settings.window?.isVisible == true } &&
                invoke(settings) && wait(.default, 1) { sameSurface() }
        }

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
                modalSaved = sameSurface(allowing: modal)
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

        let tuningPath = path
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
        try require(reopenSettings() && invoke(close) && !panel.isVisible,
                    "Close did not dismiss the original panel")
        try require(reopenSettings(), "explicit action did not reopen the original settings panel")
        menu.applicationDidResignActive(Notification(name: NSApplication.didResignActiveNotification))
        try require(!panel.isVisible, "deactivation did not dismiss the panel")
        try FileManager.default.removeItem(at: status)
        let beforeClosedPoll = menu.completedDetails
        try require(wait { menu.completedDetails > beforeClosedPoll } && !panel.isVisible &&
                    reopenSettings() && rate() > 0,
                    "closed panel did not keep polling or present the updated sample on reopen")
        print("PASS: \(target) dropdown copies, Escape, status toggle, anchor closure and deactivation; explicit settings modal port edit, tuning, copies, live/stale/disabled readout and dismissal")
        try require(invoke(close) && invoke(primary) && wait(.default, 1) { popover.isShown } &&
                    invoke(browser) && menu.webOpens == 1 && popover.isShown && settingsWindow() == nil,
                    "only explicit Open Web Chat should dispatch the browser action on the dropdown")
        popover.close()
    }
}
