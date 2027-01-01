import Cocoa

@MainActor
private final class FixtureMenu: AppDelegate {
    var rendered: NSMenu?
    var failure: String?
    var ownedListener: Observation?
    var inventoryCalls = 0
    var confirmations = 0
    var allowReplacement = false
    override func confirmSingleReplacement() -> Bool {
        confirmations += 1
        return allowReplacement
    }
    var modelLaunches = 0
    var webOpens = 0
    var completedDetails = 0
    var completedDecodes: [UInt16: Int] = [:]
    var holdDetails = false
    var holdDetailsAt: Bind?
    var heldDetails: CheckedContinuation<Void, Never>?
    var afterAvailability: ((Bind, Health) -> Void)?
    var controlledProfile: URL?
    var externalFixture: (Observation, Result<Metrics, ProbeError>)?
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
        if let (listener, _) = externalFixture, childPID == nil {
            return (nil, Inventory(rows: [.init(observation: listener, health: .ready)]))
        }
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
        // A new poll invalidates the lane's completion even while the old
        // decode is still visible during health, authentication or details.
        if childPID != nil, let target { completedDecodes[target.port] = nil }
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
        if let (listener, metrics) = externalFixture, selection.observation == listener, selection.ownedEndpoint == nil {
            precondition(key == nil)
            return .init(metrics: metrics, modelID: nil, modelRequiresAuthentication: metrics == .failure(.authentication))
        }
        if controlledProfile != nil, let endpoint = selection.ownedEndpoint {
            return .init(metrics: .success(Metrics()), modelID: Self.defaultPair[endpoint.port]?.id)
        }
        if holdDetails && (holdDetailsAt == nil || holdDetailsAt == selection.ownedEndpoint) {
            await withCheckedContinuation { heldDetails = $0 }
        }
        let details = await super.fetchDetails(for: selection, key: key)
        completedDetails += 1
        if let endpoint = selection.ownedEndpoint, case .success(let metrics) = details?.metrics {
            completedDecodes[endpoint.port] = metrics.decodes
        }
        return details
    }
    override func updateMenu() {
        if statusItem == nil { rendered = makeMenu() }
        else { super.updateMenu() }
    }
    override func sa(_ title: String, _ message: String) { failure = "\(title): \(message)" }
    override func openWeb() { webOpens += 1 }
    override func startServer() {
        modelLaunches += 1
        super.startServer()
    }
    override func applyModel() {
        modelLaunches += 1
        super.applyModel()
    }

    var titles: [String] { rendered?.items.map(\.title) ?? [] }
    var measurements: [String] {
        if !isRunning { return titles }
        return rendered?.item(withTitle: "Advanced Settings")?.submenu?.item(withTitle: "📊 Metrics")?.submenu?.items.map(\.title) ?? []
    }
}

private struct Failure: Error { let message: String }

@MainActor
private func editBindControl(_ control: NSButton?, label: String, from original: String, to value: String,
                             in panel: NSWindow, rejection: String? = nil) throws {
    guard let control, control.isEnabled else { throw Failure(message: "missing accessible Edit \(label) action") }
    func views<T: NSView>(_ view: NSView, _ type: T.Type) -> [T] {
        (view as? T).map { [$0] } ?? view.subviews.flatMap { views($0, type) }
    }
    let app = NSApplication.shared
    var submitted = false, rejected = false
    let deadline = ContinuousClock.now + .seconds(2)
    let timer = Timer(timeInterval: 0.05, repeats: true) { _ in
        MainActor.assumeIsolated {
            if ContinuousClock.now >= deadline { app.abortModal(); return }
            guard let view = app.modalWindow?.contentView else { return }
            let fields = views(view, NSTextField.self)
            let buttons = views(view, NSButton.self)
            if submitted {
                guard let rejection, !rejected, fields.contains(where: { $0.stringValue.contains(rejection) }),
                      let cancel = buttons.first(where: { $0.title == "Cancel" }) else { return }
                rejected = true
                cancel.performClick(nil)
            } else {
                guard fields.contains(where: { $0.stringValue == label }),
                      let field = fields.first(where: { $0.isEditable }), field.stringValue == original,
                      let save = buttons.first(where: { $0.title == "Save" }) else { return }
                field.stringValue = value
                submitted = true
                save.performClick(nil)
            }
        }
    }
    RunLoop.main.add(timer, forMode: .modalPanel)
    control.performClick(nil)
    timer.invalidate()
    guard submitted && rejected == (rejection != nil) && panel.isVisible else {
        throw Failure(message: "\(label) editor did not \(rejection == nil ? "save \(value)" : "reject \(value)") on the same panel")
    }
}

@main
struct MenuObservability {
    @MainActor static func main() {
        do { try run() }
        catch let error as Failure { print("FAIL: \(error.message)"); exit(1) }
        catch { print("FAIL: \(error)"); exit(1) }
    }

    private static func checkTracePolicy() throws {
        final class Memory: @unchecked Sendable {
            private let lock = NSLock()
            private var time: UInt64 = 100
            private var records: [Data] = []
            var now: UInt64 { lock.withLock { time } }
            func set(_ time: UInt64) { lock.withLock { self.time = time } }
            func append(_ row: Data) { lock.withLock { records.append(row) } }
            func read() throws -> [[String: Any]] {
                try lock.withLock { try records.map { try JSONSerialization.jsonObject(with: $0) as! [String: Any] } }
            }
        }
        func require(_ condition: Bool, _ label: String) throws {
            guard condition else { throw Failure(message: "trace policy: \(label)") }
        }
        for value in [nil, "", "0", "true", "01", "1 "] as [String?] {
            try require(!RefreshTrace.enabled(value), "non-exact opt-in")
        }
        try require(RefreshTrace.enabled("1"), "exact opt-in")
        let memory = Memory()
        let trace = RefreshTrace(clock: { memory.now }, sink: { memory.append($0) })
        let ids = RefreshTrace.Surface(popover: trace.nextID(), view: trace.nextID())
        let tick = RefreshTrace.Event.tick(poll: 3, origin: .timer, lane: .primary, role: .chat, state: .scheduled)
        func viewport(_ state: RefreshTrace.Viewport, decode: Int? = nil) {
            trace.record(.viewport(poll: 3, surface: ids, lane: .primary, role: .chat, state: state,
                                   decode: decode, observation: .cooldown))
        }
        trace.record(tick)
        memory.set(100_000)
        try require(!trace.active, "clock started before first show")
        trace.record(.shown(surface: ids, state: .open))
        viewport(.visible, decode: 3)
        viewport(.visible, decode: 3)
        memory.set(104_999)
        viewport(.visible, decode: 3)
        memory.set(105_000)
        viewport(.visible, decode: 3)
        viewport(.clipped)
        viewport(.visible, decode: 4)
        trace.record(tick)
        trace.record(tick)
        let skip = RefreshTrace.Event.tick(poll: 3, origin: .timer, lane: .primary, role: .chat, state: .inFlight)
        trace.record(skip)
        trace.record(skip)
        trace.record(.tick(poll: 3, origin: .timer, lane: .primary, role: .chat, state: .stopping))
        let inventory = RefreshTrace.Event.inventory(poll: 3, state: .owned, selection: .owned, readiness: .loading)
        trace.record(inventory)
        trace.record(inventory)
        trace.record(.inventory(poll: 3, state: .owned, selection: .owned, readiness: .ready))
        trace.record(.shown(surface: ids, state: .closed))
        memory.set(159_999)
        trace.record(.shown(surface: ids, state: .open))
        trace.record(tick)
        memory.set(160_000)
        trace.record(tick)
        trace.record(.shown(surface: ids, state: .closed))
        trace.record(.shown(surface: ids, state: .open))
        try require(!trace.active, "close/reopen restarted window")
        trace.drain()
        let windowRows = try memory.read()
        try require(windowRows.compactMap { $0["elapsed_ms"] as? UInt64 } ==
                    [0, 0] + Array(repeating: 5_000, count: 10) + [59_999, 59_999],
                    "cooldown, changed state, repeated polls, or first-show expiry")

        let bounded = Memory()
        let capped = RefreshTrace(clock: { bounded.now }, sink: { bounded.append($0) })
        capped.record(.shown(surface: ids, state: .open))
        for _ in 0..<300 { capped.record(tick) }
        capped.record(.shown(surface: ids, state: .closed))
        capped.record(.shown(surface: ids, state: .open))
        capped.drain()
        try require(try bounded.read().count == 256 && !capped.active, "hard event cap")
        print("PASS: exact trace opt-in, fake-clock first-show window across reopen, cooldown/dedup, poll retention and hard cap")
    }

    @MainActor private static func runProfileUI(_ env: [String: String], memory: Bool = false, canaryOnly: Bool = false) throws {
        if !memory && !canaryOnly && env["CAPTURE_BASELINE"] != "1" { try checkTracePolicy() }
        let suite = "llama-menu-profile-ui.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        let home = URL(fileURLWithPath: env["PROFILE_FIXTURE"]!, isDirectory: true)
        let chatPort = env["LLAMA_SERVER_PORT"]!, embedPort = env["EMBEDDINGS_PORT"]!
        var copied: [String] = []
        let menu = FixtureMenu(preferences: defaults, clipboard: { copied.append($0) })
        if !memory && env["CAPTURE_BASELINE"] != "1" {
            // Keep geometry deterministic from the first sample; no extra
            // HTTP polls are needed to install this reading on later opens.
            menu.readMacMemory = { .init(swap: 2 * 1024 * 1024, pressure: 1) }
        }
        menu.launchEnvironment.env.removeValue(forKey: "LLAMA_SERVER_HOST")
        menu.launchEnvironment.env.removeValue(forKey: "LLAMA_SERVER_PORT")
        menu.launchEnvironment.env["LLAMA_SERVER_BIN"] = env["CONTROLLED_SERVER"]!
        menu.controlledProfile = home
        menu.copyListenerIsCurrent = { [weak menu] selection in
            if menu?.controlledProfile != nil { return RuntimeID.readLive(selection.observation.runtime.pid) == selection.observation.runtime }
            return await selection.isCurrent()
        }
        let app = NSApplication.shared
        func wait(_ condition: () throws -> Bool, seconds: Int = 5) rethrows -> Bool {
            let deadline = ContinuousClock.now + .seconds(seconds)
            while ContinuousClock.now < deadline {
                if try condition() { return true }
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            }
            return try condition()
        }
        // Read the real diagnostic from the fixture's stderr capture. This
        // barrier neither drives publication nor substitutes for the trace oracle.
        let traceLog = try (env["CAPTURE_BASELINE"] != "1" && RefreshTrace.enabled(env["LLAMA_MENU_REFRESH_TRACE"])
            ? env["PROFILE_TRACE_LOG"] : nil).map { try FileHandle(forReadingFrom: URL(fileURLWithPath: $0)) }
        var unread = Data()
        func awaitViewport(_ lane: RefreshTrace.Lane, _ role: RefreshTrace.Role, _ state: RefreshTrace.Viewport,
                           decode: Int? = nil) throws {
            guard let traceLog else { return }
            guard try wait({
                if let chunk = try traceLog.read(upToCount: 16_384) { unread.append(chunk) }
                while let newline = unread.firstIndex(of: 0x0a) {
                    let line = unread.prefix(upTo: newline)
                    unread.removeFirst(line.count + 1)
                    guard line.starts(with: #"{"elapsed_ms":"#.utf8),
                          let record = try JSONSerialization.jsonObject(with: line) as? [String: Any],
                          let events = record["event"] as? [String: Any],
                          let viewport = events["viewport"] as? [String: Any],
                          viewport["observation"] as? String == "cooldown",
                          viewport["lane"] as? String == lane.rawValue,
                          viewport["role"] as? String == role.rawValue,
                          viewport["state"] as? String == state.rawValue,
                          viewport["decode"] as? Int == decode else { continue }
                    return true
                }
                return false
            }) else {
                throw Failure(message: "no passive \(lane.rawValue) \(role.rawValue) \(state.rawValue) readback, decode: \(String(describing: decode))")
            }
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
            try editBindControl(button("Edit \(label)"), label: label, from: original, to: value, in: panel)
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
        let captureBaseline = env["CAPTURE_BASELINE"] == "1"
        let pressureAdvice = "Try a smaller model"
        func pressureRow(_ state: String, swap: String? = nil) -> String {
            let swapText = swap.map { "Swap: \($0) · " } ?? ""
            return "\(swapText)Pressure: ● \(state)"
        }
        func memoryLines(_ text: NSTextView) -> [String] {
            text.string.components(separatedBy: "\n").filter {
                $0.hasPrefix("RAM:") || $0.hasPrefix("Swap:") || $0.hasPrefix("Pressure:") ||
                $0.hasPrefix("Mac ·") || $0.hasPrefix("Server RAM:")
            }
        }
        func checkPressureDot(_ text: NSTextView, _ state: String, color: NSColor) throws {
            let storage = (text.textLayoutManager?.textContentManager as? NSTextContentStorage)?.textStorage
                ?? text.textStorage
            let marker = (text.string as NSString).range(of: "● \(state)")
            let foreground = marker.location == NSNotFound ? nil :
                storage?.attribute(.foregroundColor, at: marker.location, effectiveRange: nil) as? NSColor
            guard foreground == color else {
                throw Failure(message: "missing semantic \(state) pressure dot color: \(text.string)")
            }
        }
        func compactGeometry(_ textView: NSTextView, _ popover: NSPopover?, label: String,
                             required: @autoclosure () -> [String], forbidden: [String] = [], capture: Bool = true,
                             settled: Bool = false) throws {
            if !settled { RunLoop.current.run(until: Date().addingTimeInterval(0.2)) }
            guard let clip = textView.enclosingScrollView?.contentView, clip.bounds.origin == .zero,
                  popover.map({ $0.isShown && $0.contentSize.width == 490 }) ?? (textView.window?.isVisible == true) else {
                throw Failure(message: "\(label): missing visible surface at initial scroll position")
            }
            let viewport = textView.visibleRect
            let origin = textView.textContainerOrigin
            if capture {
                let size = popover?.contentSize ?? content.bounds.size
                print("GEOMETRY \(label): surface=\(size) view=\(textView.bounds) viewport=\(viewport)")
            }
            // Read the active text system without causing a compatibility switch.
            // In TextKit 2, inventory actual native line fragments (no estimates).
            var fragments: [Int: [NSRect]] = [:]
            let native = textView.textLayoutManager
            if let native, let storage = native.textContentManager {
                native.enumerateTextLayoutFragments(from: nil, options: []) { fragment in
                    guard fragment.state == .layoutAvailable else { return true }
                    let offset = storage.offset(from: storage.documentRange.location, to: fragment.rangeInElement.location)
                    let frame = fragment.layoutFragmentFrame
                    fragments[offset] = fragment.textLineFragments.compactMap { line in
                        let rect = line.typographicBounds
                        return rect.isEmpty ? nil : rect.offsetBy(dx: frame.minX + origin.x, dy: frame.minY + origin.y)
                    }
                    return true
                }
            }
            var visible: [String] = []
            var start = 0
            for line in textView.string.components(separatedBy: "\n") {
                let length = line.utf16.count
                defer { start += length + 1 }
                guard length > 0 else { continue }
                let rect: NSRect
                let unwrapped: Bool
                if native == nil, let layout = textView.layoutManager, let container = textView.textContainer {
                    let glyphs = layout.glyphRange(forCharacterRange: NSRange(location: start, length: length),
                                                   actualCharacterRange: nil)
                    rect = layout.boundingRect(forGlyphRange: glyphs, in: container).offsetBy(dx: origin.x, dy: origin.y)
                    var fragment = NSRange()
                    _ = layout.lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: &fragment)
                    unwrapped = NSIntersectionRange(fragment, glyphs) == glyphs
                } else {
                    let lines = fragments[start] ?? []
                    rect = lines.reduce(.null) { $0.union($1) }
                    unwrapped = lines.count == 1
                }
                if capture { print("  \(rect) unwrapped=\(unwrapped) \(line)") }
                if unwrapped && !rect.isEmpty && viewport.contains(rect) { visible.append(line) }
            }
            if captureBaseline { return }
            for line in required() where !visible.contains(where: { $0 == line }) {
                throw Failure(message: "\(label): required line not fully visible and unwrapped: '\(line)'\n\(textView.string)")
            }
            for text in forbidden where textView.string.contains(text) {
                throw Failure(message: "\(label): unexpected '\(text)'\n\(textView.string)")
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
              let start = button("Start Pair"), start.isEnabled,
              let readout = views(content, NSTextView.self).first
        else { throw Failure(message: "settings has no usable single-server or combined profile controls") }
        if canaryOnly {
            menu.launchEnvironment.env["LLAMA_SERVER_PORT"] = chatPort
            defaults.set(embedPort, forKey: "embeddingsPort")
        } else {
            guard !readout.string.contains("Model tuning:"), !readout.string.contains("Binding is not authentication"),
                  !readout.string.contains("\n\n"), !readout.string.hasSuffix("\n"),
                  !readout.string.contains("share this Mac’s memory"), !readout.string.contains("generated arguments"),
                  readout.string.contains("Chat + Embeddings · Stopped"), webBanner(content) == nil,
                  content.bounds.height < 702, readout.visibleRect.height < 95 else {
                throw Failure(message: "Settings spacing or notes: \(content.bounds) \(readout.string)")
            }
            try compactGeometry(readout, nil, label: "idle pair Settings", required: ["Chat + Embeddings · Stopped"],
                                forbidden: ["PID:", "Telemetry:", "Gen: checking", "Started outside"])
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
        }

        menu.launchEnvironment.env["LLAMA_SERVER_BIN"] = env["LLAMA_SERVER_BIN"]!
        menu.launchEnvironment.env["LLAMA_SERVER_ALLOW_REMOTE"] = "1"
        menu.launchEnvironment.readBackendKey = { Data("fixture_only_Llama_Backend_0123456789".utf8) }
        menu.controlledProfile = nil
        let hold = home.appending(path: "hold-chat")
        let metricPath = home.appending(path: "embed-metrics")
        let b8500Before = try fixtureText("embeddings-b8500-before.prom")
        let b8500After = try fixtureText("embeddings-b8500-after.prom")
        let b13735Modern = try fixtureText("embeddings-b13735-metrics-3.prom")
        let compactStarting = "Chat · Starting · 127.0.0.1:\(chatPort)"
        func writeChatMetrics(decode: Int, generated: Int = 1, input: Int = 36) throws {
            try Data("""
                llamacpp:prompt_tokens_total \(input)
                llamacpp:tokens_predicted_total \(generated)
                llamacpp:predicted_tokens_seconds 19
                llamacpp:prompt_tokens_seconds 64
                llamacpp:n_decode_total \(decode)
                llamacpp:requests_processing 0
                llamacpp:requests_deferred 2
                """.utf8).write(to: home.appending(path: "chat-metrics"), options: .atomic)
        }
        try writeChatMetrics(decode: 31)
        func writeEmbeddingsMetrics(_ text: String) throws {
            try Data(text.utf8).write(to: metricPath, options: .atomic)
        }
        var shownPopover: NSPopover?
        var shows = 0
        let observer = NotificationCenter.default.addObserver(forName: NSPopover.didShowNotification,
                                                               object: nil, queue: nil) { notification in
            MainActor.assumeIsolated {
                shownPopover = notification.object as? NSPopover
                shows += 1
            }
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
        func showCompact() throws -> (NSPopover, NSView, NSTextView) {
            shownPopover = nil
            guard app.sendAction(action, to: primary.target, from: primary), wait({ shownPopover != nil }),
                  let popover = shownPopover, let content = popover.contentViewController?.view,
                  let text = views(content, NSTextView.self).first else {
                throw Failure(message: "no readout in the real compact dropdown")
            }
            return (popover, content, text)
        }

        func webBanner(_ view: NSView) -> String? {
            views(view, NSTextField.self).first {
                !$0.isHiddenOrHasHiddenAncestor && $0.stringValue.hasPrefix("Web chat:")
            }?.stringValue
        }
        func occurrences(_ text: String, in rendered: String) -> Int {
            rendered.components(separatedBy: text).count - 1
        }
        func checkWeb(_ view: NSView, _ expected: String?) throws {
            guard webBanner(view) == expected else {
                throw Failure(message: "Web chat banner: expected \(expected ?? "none"), got \(webBanner(view) ?? "none")")
            }
        }

        let embedLines = ["Embeddings · Ready · 127.0.0.1:\(embedPort)", "Model: fixture/embeddings:v1.5"]
        let modernWithDistinctDecode = b13735Modern.replacingOccurrences(
            of: "llamacpp:n_decode_total 3", with: "llamacpp:n_decode_total 4")
        try Data().write(to: home.appending(path: "embed-ready"))
        if canaryOnly {
            // A rejected role must not turn a local filename into status rows.
            let fakeHeading = "Embeddings · trace-filename-canary"
            let fakeDecode = "Backend Decode Calls: 918273645"
            let canary = "trace-filename-canary-🧪\n\(fakeHeading)\n\(fakeDecode)\ntail.gguf"
            try Data().write(to: home.appending(path: canary))
            try writeEmbeddingsMetrics(modernWithDistinctDecode)
            defaults.set(canary, forKey: "chatModel")
            guard choose("Chat + Embeddings", in: profile), start.isEnabled else {
                throw Failure(message: "cannot start the multiline-filename pair")
            }
            start.performClick(nil)
            let roleError = "Chat · /v1/chat/completions: unsupported endpoint"
            let forged = ["trace-filename-canary", fakeHeading, fakeDecode]
            guard wait({
                readout.string.contains(roleError) &&
                    readout.string.contains("Embeddings · Backend Decode Calls: 4")
            }) else { throw Failure(message: "missing role rejection alongside live embeddings") }
            guard !forged.contains(where: readout.string.contains) else {
                throw Failure(message: "filename injected inspection rows")
            }
            let (canaryPopover, canaryContent, canaryReadout) = try showCompact()
            try checkWeb(content, "Web chat: Chat is not ready")
            try checkWeb(canaryContent, "Web chat: Chat is not ready")
            try compactGeometry(canaryReadout, canaryPopover, label: "multiline model error",
                                required: [roleError, embedLines[0], "Backend Decode Calls: 4"], forbidden: forged, capture: false)
            try awaitViewport(.secondary, .embeddings, .visible, decode: 4)
            print("PASS: forged heading/count suppressed; visible genuine Embeddings decode")
            return
        }
        try Data().write(to: hold)
        // The initial launch poll can take the verbatim b8500 pre-request sample.
        try writeEmbeddingsMetrics(b8500Before)
        // Start the trace before the launch poll that applies the initial zero.
        let startingDropdown = captureBaseline ? nil : try showCompact()
        if let (popover, dropdown, text) = startingDropdown {
            try checkWeb(dropdown, nil)
            try compactGeometry(text, popover, label: "idle pair", required: ["Chat + Embeddings · Stopped"],
                                forbidden: ["Chat · Stopped", "Telemetry:", "generated arguments"])
            guard text.visibleRect.height < 95 else { throw Failure(message: "idle pair retained empty rows") }
        }
        start.performClick(nil)
        guard wait({ readout.string.contains(":\(embedPort) — ready") }),
              !readout.string.contains(":\(chatPort) — ready"), webBanner(content)?.hasSuffix("server ready") != true,
              panel.isVisible else { throw Failure(message: "slow chat blocked embeddings or reported false readiness: \(readout.string)") }
        if let (popover, dropdown, text) = startingDropdown {
            try checkWeb(content, "Web chat: waiting for Chat readiness")
            try checkWeb(dropdown, "Web chat: waiting for Chat readiness")
            guard occurrences("127.0.0.1:\(chatPort)", in: text.string) == 1,
                  occurrences("127.0.0.1:\(chatPort)", in: readout.string) == 1 else {
                throw Failure(message: "pending Chat repeats the live address")
            }
            func startingRSS() -> [String] {
                guard memory else { return [] }
                return memoryLines(text).filter { $0.hasPrefix("RAM: Chat ") && !$0.hasPrefix("RAM: Chat 0 B") }
            }
            if memory, startingRSS().count != 1 {
                throw Failure(message: "starting Chat did not show real nonzero RSS")
            }
            try compactGeometry(text, popover, label: "starting and auth not verified",
                                required: [compactStarting, "backend authentication not verified"] + startingRSS(),
                                forbidden: ["Chat · Ready · 127.0.0.1:\(chatPort)"], capture: false)
            popover.close()
        }
        try FileManager.default.removeItem(at: hold)
        guard wait({
            readout.string.contains(":\(chatPort) — ready") &&
                readout.string.contains("Embeddings · Queued now: 0") &&
                readout.string.contains("Prompt total: 36 tokens")
        }),
              button("Stop Embeddings")?.isEnabled == true, button("Restart Embeddings")?.isEnabled == true
        else { throw Failure(message: "settings did not expose both live roles and verified actions: \(readout.string)") }
        try checkCopies(chatPort, embedPort)

        if let traceLog {
            // Do not accept Decode 0 from the earlier starting presentation.
            RefreshTrace.launch?.drain()
            _ = try traceLog.seekToEnd()
        }
        let (popover, dropdownContent, dropdownReadout) = try showCompact()
        let openCount = shows
        let chatBase = ["Chat · Ready · 127.0.0.1:\(chatPort)", "Model: fixture/chat:current",
                        "Generation: 19 tok/s · Input: 64 tok/s", "Generated: 1 token · Input: 36 tokens",
                        "Processing: 0 · Queued: 2"]
        let placeholders = ["not reported", "Generation: n/a", "Completed requests", "PID:"]
        func paired(_ label: String, chatDecode: Int, embedDecode: Int, input: [String] = []) throws {
            guard shows == openCount, shownPopover === popover, popover.contentViewController?.view === dropdownContent,
                  views(dropdownContent, NSTextView.self).first === dropdownReadout else {
                throw Failure(message: "\(label): dropdown reopened or changed views")
            }
            let chatLine = "Backend Decode Calls: \(chatDecode)"
            let embedLine = "Backend Decode Calls: \(embedDecode)"
            try compactGeometry(dropdownReadout, popover, label: label,
                                required: chatBase + embedLines + [chatLine, embedLine] + input,
                                forbidden: placeholders)
            if !captureBaseline {
                let text = dropdownReadout.string
                func decodeRows(_ section: Substring) -> [String] {
                    section.split(separator: "\n").map(String.init).filter { $0.hasPrefix("Backend Decode Calls:") }
                }
                guard let chat = text.range(of: chatBase[0]), let embed = text.range(of: embedLines[0]),
                      chat.lowerBound < embed.lowerBound,
                      decodeRows(text[chat.lowerBound..<embed.lowerBound]) == [chatLine],
                      decodeRows(text[embed.lowerBound...]) == [embedLine] else {
                    throw Failure(message: "\(label): expected only Chat \(chatDecode) and Embeddings \(embedDecode) in their respective sections:\n\(text)")
                }
                if input.isEmpty && text[embed.lowerBound...].contains("Input") {
                    throw Failure(message: "\(label): legacy embeddings input zeros were not suppressed")
                }
            }
        }
        if !captureBaseline {
            var regressions: [String] = []
            for (surface, view, text) in [("dropdown", dropdownContent, dropdownReadout.string),
                                          ("inspection", content, readout.string)] {
                if let banner = webBanner(view) { regressions.append("\(surface) repeats verified Chat: \(banner)") }
                for value in ["127.0.0.1:\(chatPort)", "127.0.0.1:\(embedPort)",
                              "fixture/chat:current", "fixture/embeddings:v1.5"]
                    where occurrences(value, in: text) != 1 {
                    regressions.append("\(surface) should show \(value) exactly once")
                }
                let states = text.split(separator: "\n").filter { $0.contains(" · Ready · ") || $0.hasSuffix(" — ready") }
                if states.count != 2 { regressions.append("\(surface) should show two readiness summaries: \(states)") }
                if text.contains("Decodes:") || text.contains("Completed requests") ||
                    text.split(separator: "\n").contains(where: { $0.hasPrefix("Embeddings · ") && ($0.contains("n/a") || $0.contains("not reported")) }) {
                    regressions.append("\(surface) shows inaccurate decode or unsupported embedding rows")
                }
                if text.contains("chat.gguf") || text.contains("nomic-embed-text-v1.5.Q4_K_M.gguf") {
                    regressions.append("\(surface) repeats an advertised model under its launch filename")
                }
            }
            if !dropdownReadout.string.contains(chatBase[3]) || !readout.string.contains("Generated: 1 token\n") {
                regressions.append("missing singular count or compact Generated/Input copy")
            }
            if !readout.string.contains("Embeddings · Backend Decode Calls: 0") ||
                !readout.string.contains("Embeddings · Processing now: 0") {
                regressions.append("missing measured b8500 decode/processing zero")
            }
            if readout.string.contains("Embeddings · Input tokens:") ||
                readout.string.contains("Embeddings · Input throughput:") {
                regressions.append("legacy b8500 embedding input zeros were not suppressed in inspection")
            }
            guard regressions.isEmpty else { throw Failure(message: regressions.joined(separator: "\n")) }
        }
        try paired("initial paired b8500", chatDecode: 31, embedDecode: 0)
        try awaitViewport(.secondary, .embeddings, .visible, decode: 0)
        if memory {
            func require(_ condition: Bool, _ message: String) throws {
                guard condition else { throw Failure(message: "\(message)\n\(dropdownReadout.string)") }
            }
            func rssRows() -> [[String]] {
                let fields = memoryLines(dropdownReadout).filter { $0.hasPrefix("RAM: ") }.flatMap {
                    $0.components(separatedBy: " · ")[0].dropFirst(5).components(separatedBy: " / ")
                }
                return ["Chat ", "Emb "].map { role in
                    fields.filter { $0.hasPrefix(role) }.map { String($0.dropFirst(role.count)) }
                }
            }
            func pairedRow(_ chat: String?, _ embed: String?, _ mac: String?) -> [String] {
                let roles = [chat.map { "Chat \($0)" }, embed.map { "Emb \($0)" }].compactMap { $0 }
                let ram = roles.isEmpty ? nil : "RAM: " + roles.joined(separator: " / ")
                let parts = [ram, mac].compactMap { $0 }
                return parts.isEmpty ? [] : [parts.joined(separator: " · ")]
            }
            func runtime(_ port: String) throws -> RuntimeID {
                let requests = try String(contentsOf: home.appending(path: "requests"), encoding: .utf8)
                let target = Substring(port)
                guard let line = requests.split(separator: "\n").last(where: { $0.split(separator: " ").dropFirst().first == target }),
                      let pid = line.split(separator: " ").first.flatMap({ pid_t($0) }),
                      let id = RuntimeID.readLive(pid) else { throw Failure(message: "no live fixture PID for \(port)") }
                return id
            }
            let native = rssRows()
            guard native.count == 2, native.allSatisfy({ $0.count == 1 && $0[0] != "0 B" }) else {
                throw Failure(message: "default paired dropdown missing two nonzero owned fixture RSS rows")
            }
            try compactGeometry(dropdownReadout, popover, label: "native paired RSS",
                                required: memoryLines(dropdownReadout), capture: false)
            let chatID = try runtime(chatPort), embedID = try runtime(embedPort)
            try writeEmbeddingsMetrics(b13735Modern)
            menu.checkHealth()
            try require(wait({ dropdownReadout.string.contains("Input tokens: 34 tokens") }), "missing modern counters")

            var chatSample: MemoryTelemetry.ProcessSample? = .init(runtime: chatID, rss: 1536)
            var embedSample: MemoryTelemetry.ProcessSample? = .init(runtime: embedID, rss: 0)
            var swap: UInt64? = 2 * 1024 * 1024
            var pressure: Int32? = 2
            var processReads: [pid_t] = []
            var macReads = 0
            menu.readProcessMemory = { pid in
                processReads.append(pid)
                if pid == chatID.pid { return chatSample }
                if pid == embedID.pid { return embedSample }
                return nil
            }
            menu.readMacMemory = {
                macReads += 1
                return .init(swap: swap, pressure: pressure)
            }
            func memoryRows(_ chat: String?, _ embed: String?, _ mac: String? = nil) -> Bool {
                shows == openCount && shownPopover === popover &&
                    memoryLines(dropdownReadout) == pairedRow(chat, embed, mac) &&
                    dropdownReadout.string.contains(pressureAdvice) == (mac?.contains("Warning") == true || mac?.contains("Critical") == true)
            }
            menu.holdDetailsAt = .init(host: "127.0.0.1", port: UInt16(chatPort)!)
            menu.holdDetails = true
            func releaseDetails() {
                menu.holdDetails = false
                menu.heldDetails?.resume()
                menu.heldDetails = nil
            }
            defer { releaseDetails() }
            menu.checkHealth()
            try require(wait({ menu.heldDetails != nil }), "Chat details did not suspend")
            let warning = pressureRow("Warning", swap: "2 MiB")
            let normal = pressureRow("Normal", swap: "2 MiB")
            let pairedTelemetry = chatBase + embedLines + [
                "Backend Decode Calls: 31", "Backend Decode Calls: 3", "Input: 1354 tok/s",
                "Input tokens: 34 tokens", "Processing: 0 · Queued: 0"
            ]
            try require(memoryRows("1.5 KiB", "0 B", warning), "missing Warning advice or independent nonzero/zero memory")
            try compactGeometry(dropdownReadout, popover, label: "all paired telemetry at Warning",
                                required: pairedTelemetry + pairedRow("1.5 KiB", "0 B", warning) + [pressureAdvice])
            try checkPressureDot(dropdownReadout, "Warning", color: .systemOrange)
            pressure = 1
            try require(wait({ memoryRows("1.5 KiB", "0 B", normal) }, seconds: 7),
                        "same-open stock tick did not clear Warning while swap stayed nonzero")
            try compactGeometry(dropdownReadout, popover, label: "all paired telemetry back at Normal",
                                required: pairedTelemetry + pairedRow("1.5 KiB", "0 B", normal), forbidden: [pressureAdvice, "Warning"], capture: false)
            try checkPressureDot(dropdownReadout, "Normal", color: .systemGreen)
            try require(RuntimeID.readLive(chatID.pid) == chatID && RuntimeID.readLive(embedID.pid) == embedID,
                        "pressure transition automatically stopped/replaced a paired child")
            processReads.removeAll()
            macReads = 0
            _ = menu.makeDropdownMenu()
            menu.updateMenu()
            try require(processReads.isEmpty && macReads == 0, "materializing dropdown read the kernel")

            let wide: UInt64 = (1023 * 1024 + 512) * 1024
            chatSample = .init(runtime: chatID, rss: wide)
            embedSample = .init(runtime: embedID, rss: wide)
            swap = wide
            pressure = 2
            menu.checkHealth()
            let large = pairedRow("1023.5 MiB", "1023.5 MiB", pressureRow("Warning", swap: "1023.5 MiB"))
            try compactGeometry(dropdownReadout, popover, label: "wide paired readings", required: large + [pressureAdvice])
            try checkPressureDot(dropdownReadout, "Warning", color: .systemOrange)

            chatSample = .init(runtime: RuntimeID(pid: chatID.pid, seconds: chatID.seconds,
                                                  micros: chatID.micros + 1), rss: 999)
            embedSample = .init(runtime: embedID, rss: 4096)
            swap = 0
            pressure = 0
            try require(wait({ memoryRows(nil, "4 KiB", "Swap: 0 B") }, seconds: 7),
                        "stock tick did not clear mismatched RSS and update independent zero swap in the open dropdown")
            try require(menu.heldDetails != nil, "memory update depended on HTTP details completion")
            try checkCopies(chatPort, embedPort)
            releaseDetails()

            chatSample = .init(runtime: chatID, rss: 8192)
            embedSample = nil
            swap = nil
            pressure = 2
            menu.checkHealth()
            try require(memoryRows("8 KiB", nil, pressureRow("Warning")), "failed RSS/swap read hid independent samples")
            pressure = 4
            menu.checkHealth()
            let critical = pressureRow("Critical")
            try require(memoryRows("8 KiB", nil, critical), "critical pressure mapping and advice")
            try compactGeometry(dropdownReadout, popover, label: "paired Critical without swap",
                                required: pairedRow("8 KiB", nil, critical) + [pressureAdvice], capture: false)
            try checkPressureDot(dropdownReadout, "Critical", color: .systemRed)
            pressure = nil
            menu.checkHealth()
            try require(memoryRows("8 KiB", nil), "missing Mac readings left a row")
            pressure = 3
            menu.checkHealth()
            try require(memoryRows("8 KiB", nil), "unrecognized pressure left a row")

            // Restore native reads, then let the real owned fixture exit itself.
            menu.readProcessMemory = MemoryTelemetry.readProcess
            menu.checkHealth()
            try require(rssRows().allSatisfy({ $0.count == 1 && $0[0] != "0 B" }), "native RSS did not recover")
            let exit = home.appending(path: "exit-embed")
            try Data().write(to: exit)
            try require(wait({ RuntimeID.readLive(embedID.pid) != embedID }), "Embeddings fixture did not exit")
            menu.checkHealth()
            try require(wait({ dropdownReadout.string.contains("Embeddings · Stopped") && rssRows().last == [] }),
                        "exited child left RSS in the open dropdown")
            try FileManager.default.removeItem(at: exit)
            guard let startEmbed = button("Start Embeddings"), startEmbed.isEnabled else {
                throw Failure(message: "could not start replacement Embeddings")
            }
            // A miss at launch must not bind on a later successful PID read.
            menu.readProcessMemory = { pid in
                pid == chatID.pid ? MemoryTelemetry.readProcess(pid) : nil
            }
            startEmbed.performClick(nil)
            try checkCopies(chatPort, embedPort)
            let unbound = try runtime(embedPort)
            try require(unbound != embedID && rssRows().last == [], "new child inherited exited child's RSS")
            menu.readProcessMemory = MemoryTelemetry.readProcess
            menu.checkHealth()
            try require(rssRows().last == [], "missing launch identity rebound on a later read")

            var replacement: RuntimeID?
            menu.readProcessMemory = { pid in
                guard let sample = MemoryTelemetry.readProcess(pid) else { return nil }
                if sample.runtime == chatID { return sample }
                replacement = sample.runtime
                return .init(runtime: sample.runtime, rss: 16 * 1024)
            }
            guard let restart = button("Restart Embeddings"), restart.isEnabled else {
                throw Failure(message: "could not restart Embeddings")
            }
            restart.performClick(nil)
            try require(wait({ rssRows().last == ["16 KiB"] }),
                        "restart did not display the replacement's own RSS")
            try require(replacement != nil && replacement != unbound && replacement != embedID, "restart did not replace identity")
            try checkCopies(chatPort, embedPort)
            guard let stop = button("Stop Embeddings"), stop.isEnabled else {
                throw Failure(message: "could not stop Embeddings")
            }
            stop.performClick(nil)
            try require(rssRows().last == [] && wait({ dropdownReadout.string.contains("Embeddings · Stopped") }),
                        "stop retained replacement RSS")
            var stopped = false
            try require(menu.prepareToQuit(reply: { stopped = $0 }) == .terminateLater && wait({ stopped }),
                        "could not stop remaining owned child")
            try require(rssRows() == [[], []], "stopped roles retained RSS")

            let bind = Bind(host: "127.0.0.1", port: UInt16(env["COLLISION_PORT"]!)!)
            guard let external = RuntimeID.readLive(pid_t(env["COLLISION_PID"]!)!) else {
                throw Failure(message: "outside fixture listener exited")
            }
            menu.externalFixture = (.init(runtime: external, destination: bind,
                                          sockets: [.init(bind: bind, generation: 1)]), .success(Metrics(decodes: 9)))
            processReads.removeAll()
            menu.readProcessMemory = { pid in
                processReads.append(pid)
                return .init(runtime: external, rss: 32 * 1024)
            }
            swap = 4096
            pressure = nil
            menu.checkHealth()
            try require(wait({ dropdownReadout.string.contains("Endpoint: \(bind) · Ready") }), "outside listener not shown")
            try require(processReads.isEmpty && memoryRows(nil, nil, "Swap: 4 KiB"),
                        "outside listener got an RSS read/row or affected Mac telemetry")
            popover.close()
            menu.externalFixture = nil
            menu.readProcessMemory = MemoryTelemetry.readProcess
            try require(choose("Single Server", in: profile), "could not choose Single Server for memory transition")
            guard let singleRole = popup("Server Role"), choose("Chat", in: singleRole),
                  let model = menu.makeMenu().items.first(where: { $0.title.hasPrefix("chat.gguf (") }),
                  model.isEnabled, let launch = model.action,
                  app.sendAction(launch, to: model.target, from: model),
                  app.sendAction(#selector(AppDelegate.startServer), to: menu, from: nil),
                  wait({ button("Copy API Endpoint (/v1)")?.isEnabled == true &&
                         readout.string.contains("Chat · Model: fixture/chat:current") }) else {
                throw Failure(message: "could not launch a verified single Chat fixture")
            }
            let singleID = try runtime(chatPort)
            swap = 2 * 1024 * 1024
            pressure = 2
            menu.checkHealth()
            let (single, singleContent, singleText) = try showCompact()
            let singleOpenCount = shows
            func singleRow(_ suffix: String) -> [String] {
                memoryLines(singleText).filter { $0.hasPrefix("RAM: ") && !$0.hasPrefix("RAM: 0 B") && $0.hasSuffix(" · " + suffix) }
            }
            try require(singleRow(warning).count == 1, "missing single native RSS")
            let singleTelemetry = chatBase + ["Backend Decode Calls: 31"]
            try compactGeometry(singleText, single, label: "all single telemetry at Warning",
                                required: singleTelemetry + singleRow(warning) + [pressureAdvice])
            try checkPressureDot(singleText, "Warning", color: .systemOrange)
            pressure = 1
            try require(wait({ singleText.string.contains(normal) }, seconds: 7), "single stock tick did not publish Normal")
            try require(shows == singleOpenCount && shownPopover === single &&
                        single.contentViewController?.view === singleContent &&
                        views(singleContent, NSTextView.self).first === singleText &&
                        RuntimeID.readLive(singleID.pid) == singleID &&
                        button("Copy API Endpoint (/v1)")?.isEnabled == true,
                        "single pressure transition reopened the view or stopped/replaced the child")
            try require(singleRow(normal).count == 1, "Normal lost real single Server RAM")
            try compactGeometry(singleText, single, label: "all single telemetry back at Normal",
                                required: singleTelemetry + singleRow(normal),
                                forbidden: [pressureAdvice, "Warning"], capture: false)
            try checkPressureDot(singleText, "Normal", color: .systemGreen)
            print("PASS: starting/live Server RAM, zero/absent readings, identity, outside exclusion, and single/paired Warning→Normal in the same dropdown with unchanged swap, visible advice and no automatic stops")
            return
        }

        func automatic(_ text: String, in readout: NSTextView) throws {
            let deadline = ContinuousClock.now + .seconds(8)
            while !readout.string.contains(text) && ContinuousClock.now < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            }
            guard readout.string.contains(text) else {
                throw Failure(message: "automatic poll did not show \(text):\n\(readout.string)")
            }
        }
        func requests() throws -> [String] {
            try String(contentsOf: home.appending(path: "requests"), encoding: .utf8)
                .split(separator: "\n").map { line in
                    let fields = line.split(separator: " ")
                    guard fields.count >= 5, Int(fields[0]) != nil, UInt16(fields[1]) != nil,
                          fields[fields.count - 2].hasPrefix("/"), fields.last.flatMap({ Int($0) }) != nil else {
                        throw Failure(message: "malformed fixture request record: \(line)")
                    }
                    return "\(fields[1]) \(fields[fields.count - 2]) \(fields[fields.count - 1])"
                }
        }
        // The viewport can still show the previous sample halfway through a
        // timer tick. Cut each boundary on the main actor with both lanes done,
        // before geometry or passive readback pumps the run loop again.
        func awaitPair(_ chat: Int, _ embed: Int) throws {
            guard wait({
                menu.completedDecodes[UInt16(chatPort)!] == chat &&
                    menu.completedDecodes[UInt16(embedPort)!] == embed
            }) else {
                throw Failure(message: "unfinished paired sample \(chat)/\(embed): \(menu.completedDecodes)")
            }
        }
        try awaitPair(31, 0)
        let beforeAutomatic = try requests().count
        // No refresh calls or actions between this write and the second automatic update.
        try writeChatMetrics(decode: 37)
        try writeEmbeddingsMetrics(b8500After)
        try automatic(captureBaseline ? "Chat · Backend decode calls: 37" : "Backend Decode Calls: 37\n", in: dropdownReadout)
        try automatic(captureBaseline ? "Embeddings · Backend decode calls: 3" : "Backend Decode Calls: 3\n", in: dropdownReadout)
        try awaitPair(37, 3)
        try writeChatMetrics(decode: 42)
        try writeEmbeddingsMetrics(modernWithDistinctDecode)
        try paired("first automatic paired b8500", chatDecode: 37, embedDecode: 3)
        try awaitViewport(.secondary, .embeddings, .visible, decode: 3)
        try automatic(captureBaseline ? "Chat · Backend decode calls: 42" : "Backend Decode Calls: 42\n", in: dropdownReadout)
        try automatic(captureBaseline ? "Embeddings · Backend decode calls: 4" : "Backend Decode Calls: 4\n", in: dropdownReadout)
        try awaitPair(42, 4)
        let afterAutomatic = try requests()
        try paired("second automatic paired modern", chatDecode: 42, embedDecode: 4,
                   input: ["Input: 1354 tok/s", "Input tokens: 34 tokens"])
        if !captureBaseline {
            guard wait({ readout.string.contains("Embeddings · Input tokens: 34 tokens") &&
                         readout.string.contains("Embeddings · Input throughput: 1354 tok/s") }) else {
                throw Failure(message: "modern embedding totals or rates missing from inspection")
            }
        }
        let chatLines = chatBase + ["Backend Decode Calls: 42"]
        try awaitViewport(.secondary, .embeddings, .visible, decode: 4)
        if !captureBaseline {
            let delta = Dictionary(afterAutomatic.dropFirst(beforeAutomatic).map { ($0, 1) }, uniquingKeysWith: +)
            var expected: [String: Int] = [:]
            for port in [chatPort, embedPort] {
                expected["\(port) /health 200"] = 2
                expected["\(port) /props 401"] = 4
                expected["\(port) /props 200"] = 2
                expected["\(port) /metrics 200"] = 2
                expected["\(port) /v1/models 200"] = 2
            }
            guard delta == expected else {
                throw Failure(message: "unexpected complete request delta for two automatic ticks: \(delta); expected \(expected)")
            }
            print("AUTOMATIC requests per role: /health 200=2 /props 401=4 /props 200=2 /metrics 200=2 /v1/models 200=2 other=0")
            guard let clip = dropdownReadout.enclosingScrollView?.contentView else {
                throw Failure(message: "no real compact viewport to clip")
            }
            let original = clip.bounds
            let row = (range: (dropdownReadout.string as NSString).range(of: "Backend Decode Calls: 42"), value: 42)
            do {
                defer { clip.bounds = original }
                // Test only: move the viewport edge through the first decode line;
                // the caret and the backing text still exist but cannot prove visibility.
                clip.bounds.size.height = 46
                let clipped = AppDelegate.decodeViewport(in: dropdownReadout, row: row, shown: true)
                guard clipped.0 == .clipped, clipped.1 == nil else {
                    throw Failure(message: "partially clipped decode was reported as \(clipped); viewport \(dropdownReadout.visibleRect)")
                }
                menu.updateMenu()
                try awaitViewport(.primary, .chat, .clipped)
            }
            let hidden = AppDelegate.decodeViewport(in: dropdownReadout, row: row, shown: false)
            guard hidden.0 == .hidden, hidden.1 == nil else { throw Failure(message: "hidden decode was reported as visible") }
            if let layout = dropdownReadout.textLayoutManager, let storage = layout.textContentManager {
                layout.invalidateLayout(for: storage.documentRange)
            } else {
                dropdownReadout.layoutManager?.invalidateLayout(forCharacterRange: row.range, actualCharacterRange: nil)
            }
            let unlaid = AppDelegate.decodeViewport(in: dropdownReadout, row: row, shown: true)
            guard unlaid.0 == .noLayout && unlaid.1 == nil else {
                throw Failure(message: "invalidated layout reported \(unlaid)")
            }
        }
        let pairedSize = popover.contentSize
        if !captureBaseline {
            func sample(_ raw: String, label: String, need: [String], omit: [String] = [],
                        detailed: [String] = []) throws {
                try writeEmbeddingsMetrics(raw)
                menu.checkHealth()
                menu.checkHealth() // Explicit in-flight skip coverage, outside the stock cadence measurement.
                guard wait({
                    need.allSatisfy(dropdownReadout.string.contains) && detailed.allSatisfy(readout.string.contains)
                }) else { throw Failure(message: "\(label): sample not shown:\n\(dropdownReadout.string)") }
                try compactGeometry(dropdownReadout, popover, label: label,
                                    required: embedLines + need, forbidden: placeholders + omit, capture: false)
            }
            try writeChatMetrics(decode: 43, generated: 0, input: 0)
            try sample("""
                llamacpp:n_decode_total 5
                llamacpp:prompt_tokens_total 34
                llamacpp:prompt_tokens_seconds 0
                llamacpp:requests_processing 0
                """, label: "genuine zero", need: ["Backend Decode Calls: 5", "Input: 0 tok/s", "Input tokens: 34 tokens", "Processing: 0"],
                       detailed: ["Embeddings · Input throughput: 0 tok/s"])
            try automatic("Generated: 0 tokens · Input: 0 tokens", in: dropdownReadout)
            try compactGeometry(dropdownReadout, popover, label: "zero Chat counts",
                                required: ["Generated: 0 tokens · Input: 0 tokens", "Backend Decode Calls: 43"],
                                forbidden: ["Generation: 19 tok/s"], capture: false)
            guard readout.string.contains("Generated: 0 tokens\n"),
                  readout.string.contains("Prompt total: 0 tokens\n") else {
                throw Failure(message: "inspection lost measured zero Chat counts after reset")
            }
            try writeChatMetrics(decode: 44, generated: 17)
            try sample("""
                llamacpp:n_decode_total 6
                llamacpp:prompt_tokens_seconds 42
                llamacpp:requests_deferred 0
                """, label: "no total but independent rate and queue", need: ["Backend Decode Calls: 6", "Input: 42 tok/s", "Queued: 0"],
                       omit: ["Input tokens: 34 tokens"], detailed: ["Embeddings · Input throughput: 42 tok/s"])
            guard !readout.string.contains("Embeddings · Input tokens:") else {
                throw Failure(message: "missing input total left an inspection row")
            }
            try automatic("Generated: 17 tokens · Input: 36 tokens", in: dropdownReadout)
            try compactGeometry(dropdownReadout, popover, label: "plural Chat counts",
                                required: ["Generated: 17 tokens · Input: 36 tokens", "Backend Decode Calls: 44",
                                           "Generation: 19 tok/s · Input: 64 tok/s"], capture: false)
            guard readout.string.contains("Generated: 17 tokens\n") else {
                throw Failure(message: "inspection lost plural Chat generation")
            }
            try writeChatMetrics(decode: 42)
            try sample("""
                llamacpp:n_decode_total 7
                llamacpp:prompt_tokens_total 35
                """, label: "no rate but independent total", need: ["Backend Decode Calls: 7", "Input tokens: 35 tokens"],
                       omit: ["Input: 42 tok/s", "Input: 0 tok/s"],
                       detailed: ["Embeddings · Input tokens: 35 tokens"])
            guard !readout.string.contains("Embeddings · Input throughput:") else {
                throw Failure(message: "missing input rate left an inspection row")
            }
            try sample("""
                llamacpp:n_decode_total 1
                llamacpp:prompt_tokens_total 3
                llamacpp:prompt_tokens_seconds 999
                """, label: "reset", need: ["Backend Decode Calls: 1", "Input tokens: 3 tokens", "Metrics: rates checking after reset"],
                       omit: ["999 tok/s", "35 tokens"],
                       detailed: ["Embeddings · Input tokens: 3 tokens", "Embeddings · Metrics: rates checking after reset"])
            try sample("stale", label: "stale", need: ["Metrics: stale"],
                       omit: ["Backend Decode Calls: 1", "Input tokens: 3 tokens", "999 tok/s"],
                       detailed: ["Embeddings · Metrics: stale", "Prompt total: 36 tokens"])
            try writeEmbeddingsMetrics("disabled")
            menu.checkHealth()
            guard wait({ readout.string.contains("Embeddings · Metrics: not supported") })
            else { throw Failure(message: "disabled sample did not reach inspection") }
            try compactGeometry(dropdownReadout, popover, label: "disabled", required: chatLines + embedLines,
                                forbidden: placeholders + ["stale", "not supported", "not available"], capture: false)
        }
        popover.close()
        for (name, size) in [("Single Server", NSSize(width: 490, height: 624)), ("Chat + Embeddings", pairedSize)] {
            shownPopover = nil
            guard choose(name, in: profile), app.sendAction(action, to: primary.target, from: primary),
                  wait({ shownPopover != nil }), shownPopover === popover, popover.contentSize == size else {
                throw Failure(message: "\(name) did not restore the expected size \(size) on the reused dropdown: \(popover.contentSize)")
            }
            if name == "Single Server" {
                guard let table = views(dropdownContent, NSTableView.self).first,
                      menu.makeMenu().item(withTitle: "Apply Single")?.isEnabled == false else {
                    throw Failure(message: "pair inferred a Single target without selection")
                }
                table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            }
            let enabled = name == "Single Server" ? ["Apply Single", "Stop Pair", "Stop Chat", "Stop Embeddings"] :
                ["Start Pair", "Stop Pair", "Stop Chat", "Restart Chat", "Stop Embeddings", "Restart Embeddings"]
            let disabled = name == "Single Server" ? ["Start Server", "Stop Server", "Restart Server", "Unload Model"] :
                ["Start Chat", "Start Embeddings"]
            for view in [dropdownContent, content] {
                view.layoutSubtreeIfNeeded()
                for title in enabled + disabled {
                    guard let control = views(view, NSButton.self).first(where: { $0.title == title }),
                          !control.isHiddenOrHasHiddenAncestor, !control.visibleRect.isEmpty,
                          control.visibleRect.contains(control.bounds),
                          control.bounds.width >= control.intrinsicContentSize.width - 1 else {
                        throw Failure(message: "\(name): clipped or missing \(title)")
                    }
                    guard control.isEnabled == enabled.contains(title) else {
                        throw Failure(message: "\(name): visible \(title) has wrong enabled state")
                    }
                }
            }
            try compactGeometry(dropdownReadout, popover, label: "live pair under \(name)",
                                required: chatLines + embedLines, capture: false)
            popover.close()
        }

        func singleCaptures() throws {
            var done = false
            guard menu.prepareToQuit(reply: { done = $0 }) == .terminateLater, wait({ done }),
                  choose("Single Server", in: profile), let singleRole = popup("Server Role") else {
                throw Failure(message: "could not switch to single profile for compact captures")
            }
            for (roleName, file, advertised, requiredMetrics) in [
                ("Chat", "chat.gguf", "fixture/chat:current", Array(chatLines.dropFirst(2))),
                ("Embeddings", "nomic-embed-text-v1.5.Q4_K_M.gguf", "fixture/embeddings:v1.5",
                 ["Backend Decode Calls: 4", "Input: 1354 tok/s", "Input tokens: 34 tokens", "Processing: 0 · Queued: 0"])
            ] {
                let isChat = roleName == "Chat"
                let checkStoppedTrace = traceLog != nil && !isChat
                try writeEmbeddingsMetrics(checkStoppedTrace ? b13735Modern : modernWithDistinctDecode)
                guard choose(roleName, in: singleRole),
                      let item = menu.makeMenu().items.first(where: { $0.title.hasPrefix(file + " (") }),
                      let select = item.action, item.isEnabled,
                      app.sendAction(select, to: item.target, from: item),
                      app.sendAction(#selector(AppDelegate.startServer), to: menu, from: nil),
                      wait({ menu.modelLoaded && menu.makeMenu().item(withTitle: "Copy Advertised Model ID")?.isEnabled == true })
                else { throw Failure(message: "could not start single \(roleName)") }
                if checkStoppedTrace {
                    // Align the stop/reopen segment just after a real poll so
                    // the next stock tick cannot claim the stopped viewport.
                    try writeEmbeddingsMetrics(modernWithDistinctDecode)
                    try automatic("Backend Decode Calls: 4\n", in: readout)
                }
                if !captureBaseline {
                    let advanced = menu.makeMenu().item(withTitle: "Advanced Settings")?.submenu?
                        .item(withTitle: "📊 Metrics")?.submenu?.items.map(\.title) ?? []
                    let decode = isChat ? 42 : 4
                    guard advanced.contains("Backend Decode Calls: \(decode)"),
                          !advanced.contains(where: { $0.hasPrefix("Decodes:") }) else {
                        throw Failure(message: "Advanced Metrics does not label backend decode calls: \(advanced)")
                    }
                    if !isChat {
                        guard advanced.contains("Input tokens: 34 tokens"),
                              advanced.contains("Input throughput: 1354 tok/s"),
                              !advanced.contains(where: { line in placeholders.contains(where: line.contains) }) else {
                            throw Failure(message: "Advanced Metrics lost supported inputs or showed embedding placeholders: \(advanced)")
                        }
                    }
                }
                shownPopover = nil
                guard app.sendAction(action, to: primary.target, from: primary), wait({ shownPopover === popover }),
                      popover.contentSize == NSSize(width: 490, height: 454) else {
                    throw Failure(message: "could not show single \(roleName) at stock size")
                }
                // Settle before sampling live RSS. Do not run another timer tick
                // between reading the expected text and measuring its glyphs.
                RunLoop.current.run(until: Date().addingTimeInterval(0.2))
                var required = ["\(roleName) · Ready · 127.0.0.1:\(chatPort)", "Model: \(advertised)"] + requiredMetrics
                if !captureBaseline {
                    let text = dropdownReadout.string
                    let mac = pressureRow("Normal", swap: "2 MiB")
                    let rss = memoryLines(dropdownReadout)
                    guard rss.count == 1, rss[0].hasPrefix("RAM: "), !rss[0].hasPrefix("RAM: 0 B"), rss[0].hasSuffix(" · " + mac) else {
                        throw Failure(message: "single \(roleName): expected exactly one nonzero owned fixture RSS backing line\n\(text)")
                    }
                    required += rss
                }
                try compactGeometry(dropdownReadout, popover, label: "single \(roleName)",
                                    required: required,
                                    forbidden: placeholders + [isChat ? "Embeddings ·" : "Chat ·"], settled: true)
                if checkStoppedTrace { try awaitViewport(.primary, .embeddings, .visible, decode: 4) }
                popover.close()
                done = false
                guard menu.prepareToQuit(reply: { done = $0 }) == .terminateLater, wait({ done }) else {
                    throw Failure(message: "could not stop single \(roleName)")
                }
            }
        }
        if captureBaseline {
            try singleCaptures()
            return
        }
        try checkReopen(chatPort, embedPort)
        // Populate the pre-upgrade keys directly, independent of what the current edit actions write.
        defaults.set(embedPort, forKey: "serverPort")
        defaults.set(chatPort, forKey: "embeddingsPort")
        try checkReopen(embedPort, chatPort)
        guard !FileManager.default.fileExists(atPath: env["AUTH_VIOLATION"]!) else {
            throw Failure(message: "paired launch sent a key on public health or accessed protected routes before authentication")
        }
        defaults.set(chatPort, forKey: "serverPort")
        defaults.set(embedPort, forKey: "embeddingsPort")
        try singleCaptures()

        let (singlePopover, singleContent, singleReadout) = try showCompact()
        try checkWeb(content, nil)
        try checkWeb(singleContent, nil)
        try compactGeometry(singleReadout, singlePopover, label: "stopped", required: ["Stopped"], forbidden: ["Backend Decode Calls"])
        guard singleReadout.visibleRect.height < 95 else { throw Failure(message: "idle single retained empty rows") }
        try awaitViewport(.primary, .unknown, .absent)
        // Rendering-only external input. Inventory/socket and auth policy have
        // their own fixtures; no request to this controlled collision child.
        let externalBind = Bind(host: "127.0.0.1", port: UInt16(env["COLLISION_PORT"]!)!)
        guard let runtime = RuntimeID.readLive(pid_t(env["COLLISION_PID"]!)!) else {
            throw Failure(message: "controlled external fixture child exited")
        }
        let listener = Observation(runtime: runtime, destination: externalBind, sockets: [Listener(bind: externalBind, generation: 1)])
        let externalLines = ["Started outside llama-menu · read-only", "Endpoint: \(externalBind) · Ready"]
        let externalStates: [(Result<Metrics, ProbeError>, [String], [String])] = [
            (.success(Metrics(decodes: 0)), ["Backend Decode Calls: 0"], []),
            (.failure(.authentication), ["Metrics: authentication required (no key reused)",
                                         "Model ID: authentication required (no key reused)"], ["Backend Decode Calls"]),
            (.failure(.offline), ["Metrics: stale"], ["Backend Decode Calls"]),
            (.failure(.unsupported), ["Enable --metrics on the next manual launch"], ["Backend Decode Calls"])
        ]
        for (reply, warnings, omitted) in externalStates {
            menu.externalFixture = (listener, reply)
            menu.checkHealth()
            guard wait({ warnings.allSatisfy(singleReadout.string.contains) }) else {
                throw Failure(message: "selected external state was not shown: \(singleReadout.string)")
            }
            try compactGeometry(singleReadout, singlePopover, label: "selected external",
                                required: externalLines + warnings, forbidden: omitted + ["Chat ·", "Embeddings ·"], capture: false)
        }
        // Same listener, now on the configured endpoint. Selection must remain local.
        menu.launchEnvironment.env["LLAMA_SERVER_PORT"] = String(externalBind.port)
        menu.checkHealth()
        guard let dropdownTable = views(singleContent, NSTableView.self).first,
              let settingsTable = views(content, NSTableView.self).first,
              let settings = views(singleContent, NSButton.self).first(where: { $0.title == "Settings…" }),
              let context = views(content, NSSegmentedControl.self).first(where: { $0.accessibilityLabel() == "Context Size" })
        else { throw Failure(message: "missing occupied selection fixture") }
        func click(_ table: NSTableView, _ row: Int) {
            let rect = table.rect(ofRow: row)
            let point = table.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                    windowNumber: table.window!.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
                if type == .leftMouseDown { table.mouseDown(with: event) } else { table.mouseUp(with: event) }
            }
        }
        func key(_ table: NSTableView, _ character: String, _ code: UInt16) {
            table.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: table.window!.windowNumber, context: nil, characters: character,
                charactersIgnoringModifiers: character, isARepeat: false, keyCode: code)!)
        }
        let launches = menu.modelLaunches
        click(dropdownTable, 0)
        key(dropdownTable, "\u{f701}", 125)
        key(dropdownTable, "\r", 36)
        let selected = menu.selectedModel
        guard dropdownTable.selectedRow == 1, !selected.isEmpty,
              views(singleContent, NSTextField.self).contains(where: { $0.stringValue == "Models" && visible($0) })
        else { throw Failure(message: "dropdown selection or Models heading missing") }
        settings.performClick(nil)
        guard wait({ panel.isVisible && !singlePopover.isShown && settingsTable.selectedRow == 1 }),
              context.isEnabled, visible(context), button("Start Server")?.isEnabled == true,
              views(content, NSTextField.self).contains(where: { $0.stringValue == "Models" && visible($0) })
        else { throw Failure(message: "occupied handoff lost target or disabled tuning") }
        click(settingsTable, 0)
        guard menu.selectedModel != selected && context.isEnabled else { throw Failure(message: "Settings click ignored") }
        key(settingsTable, "\u{f701}", 125)
        key(settingsTable, "\u{3}", 76)
        panel.makeFirstResponder(context)
        app.sendAction(NSSelectorFromString("openInspection"), to: menu, from: nil)
        guard panel.firstResponder === settingsTable, settingsTable.selectedRow == 1, context.isEnabled,
              menu.selectedModel == selected, !menu.isRunning, menu.modelLaunches == launches else {
            throw Failure(message: "Settings refocus, selection or launch isolation failed")
        }
        print("PASS: occupied dropdown and Settings click, arrows, Return/Enter, handoff and refocus")
        menu.launchEnvironment.env.removeValue(forKey: "LLAMA_SERVER_PORT")
        menu.externalFixture = nil

        print("PASS: native pair/default ports, verified copies, automatic decode updates in one dropdown, paired and single compact glyph extents, independent readiness and metrics")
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
            try send("Start Server")
            try require(wait { menu.titles.contains(where: { $0.contains("/v1/chat/completions") && $0.contains("unsupported") }) },
                        "healthy wrong-role model never reported /v1/chat/completions rejection")
            try require(!menu.modelLoaded && item(api)?.isEnabled == false, "wrong-role model was ready or copyable")
            let compact = menu.makeDropdownMenu().items.prefix { !$0.isSeparatorItem }.map(\.title)
            try require(compact.contains("Chat · Not ready · 127.0.0.1:\(chatPort)") &&
                        compact.contains(where: { $0.contains("/v1/chat/completions") && $0.contains("unsupported") }),
                        "compact wrong-role status lost the actionable route error")
            let healthChecks = logs().filter { $0.contains("/health ") }.count
            try require(item("Retry Chat Check") == nil, "permanent wrong-role rejection exposed a retry")
            try require(wait { menu.checkHealth(); return logs().filter { $0.contains("/health ") }.count >= healthChecks + 2 },
                        "wrong-role checks did not finish")
            try require(logs().filter { $0.hasSuffix("/v1/chat/completions 501") }.count == 1,
                        "polling replayed permanent wrong-role evidence or the initial probe was missing")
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
            try send("Apply Model")
            try require(wait { ready(chatPort) && item(model)?.isEnabled == true } && item("Open Web Chat")?.isEnabled == false,
                        "single Auto embeddings was not ready, or offered web chat")
            let embeddingMeasurements = menu.measurements
            try require(Set(embeddingMeasurements) == ["Backend Decode Calls: 1", "Processing now: 0", "Queued now: 0"] &&
                        !(menu.titles.first?.contains("tok/s") ?? false),
                        "single Auto embeddings still showed generation metrics or hid decode/input semantics")
            try copy(model, "fixture/embeddings:v1.5")
            try require(logs().filter { $0.contains(" \(embedding) /v1/") && $0.hasSuffix("/v1/embeddings 200") }.count == 1,
                        "single Auto model did not make exactly one actual embeddings probe")
            print("PASS: HTTP-healthy generation rejection withheld readiness; single Auto embeddings verified its route and did not offer web chat")
            defaults.set(true, forKey: "combinedProfile")
            menu.updateMenu()
            try require(item("Stop Chat")?.isEnabled != true && item("Stop Embeddings")?.isEnabled == true,
                        "profile selection mislabeled single Embeddings as Chat")
            try send("Stop Embeddings")
            try require(wait { !menu.isRunning }, "named action missed single Embeddings")
            defaults.set("chat.gguf", forKey: "chatModel")
            defaults.set(embedding, forKey: "embeddingsModel")
            defaults.set(embedPort, forKey: "embeddingsPort")
            let delay = home.appending(path: "delay-stop")
            defer { try? FileManager.default.removeItem(at: delay) }
            func spawns() throws -> Set<String> {
                Set(try FileManager.default.contentsOfDirectory(atPath: home.path).filter { $0.hasPrefix("spawn-") })
            }
            menu.readMacMemory = { .init(swap: nil, pressure: 1) }
            let advanced = menu.rendered?.item(withTitle: "Advanced Settings")?.submenu
            try require(advanced?.item(withTitle: "Memory Protection: OFF") != nil, "expected default-off control")
            for protection in [false, true] {
                if protection {
                    let toggle = menu.rendered!.item(withTitle: "Advanced Settings")!.submenu!.item(withTitle: "Memory Protection: OFF")!
                    app.sendAction(toggle.action!, to: toggle.target, from: toggle)
                    try require(defaults.bool(forKey: "memoryProtection"), "preference not saved")
                }
                for scenario in ["timeout", "lost", "success"] {
                    if scenario != "success" { try Data().write(to: delay) }
                    defaults.set(false, forKey: "combinedProfile")
                    menu.updateMenu()
                    try send(embedding)
                    try send("Start Server")
                    try require(wait { ready(chatPort) && item(model)?.isEnabled == true }, "single not ready")
                    let single = pid(chatPort, embedding)!
                    let before = try spawns()
                    defaults.set(true, forKey: "combinedProfile")
                    menu.updateMenu()
                    if scenario == "lost" {
                        try FileManager.default.removeItem(at: delay)
                        var status: Int32 = 0
                        try require(waitpid(pid_t(single)!, &status, 0) == pid_t(single)!, "fixture wait failed")
                    }
                    try send("Start Pair")
                    if scenario == "success" {
                        try require(wait { ready(chatPort) && ready(embedPort) } && stopped(single), "transition failed")
                        try require(try spawns().subtracting(before).count == 2, "unexpected pair spawn count")
                        try send("Stop Pair")
                        try require(wait { !menu.isRunning && item("Start Pair")?.isEnabled == true }, "pair cleanup")
                    } else {
                        if scenario == "timeout" {
                            try require(wait { menu.titles.contains { $0.contains("Stop timed out") } } && !stopped(single), "expected timeout")
                            let unchanged = try spawns() == before && !ready(embedPort)
                            try FileManager.default.removeItem(at: delay)
                            try require(unchanged, "spawn before verified Single exit; protection=\(protection)")
                        }
                        try require(wait { menu.checkHealth(); return !menu.isRunning && item("Start Pair")?.isEnabled == true }, "missing reap")
                        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
                        try require(try spawns() == before && !ready(embedPort), "spawn after failed stop or late reap")
                    }
                    print("PASS Single Embeddings → Pair: \(scenario), protection=\(protection)")
                }
            }
            // Exercise the full menu path against a disposable loopback fixture,
            // never the system pressure source, default preferences or real models.
            let hold = home.appending(path: "hold-chat")
            try Data().write(to: hold)
            let idle = "llamacpp:requests_processing 0\nllamacpp:requests_deferred 0\n"
            let activity = home.appending(path: "chat-metrics")
            for evidence in ["llamacpp:requests_processing 1\nllamacpp:requests_deferred 0",
                             "llamacpp:requests_processing 0\nllamacpp:requests_deferred 2",
                             "llamacpp:requests_processing 0", "disabled", "stale",
                             "llamacpp:requests_processing 1\n" + idle] {
                try Data(evidence.utf8).write(to: activity, options: .atomic)
                menu.readMacMemory = { .init(swap: nil, pressure: 1) }
                try send("Start Pair")
                try require(wait { menu.titles.contains { $0.contains(":\(chatPort) — loading") } &&
                    logs().last?.hasSuffix("/health 503") == true }, "missing protected load")
                let original = pid(chatPort, "chat.gguf")!
                menu.readMacMemory = { .init(swap: nil, pressure: 4) }
                for second in 0...3 { menu.testPressureTick(at: Double(second)) }
                try require(menu.testCheckingLoad && wait { !menu.testCheckingLoad } && !menu.testStoppingChat &&
                    !stopped(original) && pid(chatPort, "chat.gguf") == original &&
                    logs().contains { $0.hasPrefix(original + " ") && $0.contains(" /metrics ") },
                    "active or ambiguous child not protected: \(evidence)")
                try send("Stop Pair")
                try require(wait { !menu.isRunning && item("Start Pair")?.isEnabled == true }, "manual cleanup")
            }
            print("PASS: processing, queued, incomplete, unavailable and contradictory activity vetoed cancellation")
            try Data(idle.utf8).write(to: activity, options: .atomic)
            try Data(idle.utf8).write(to: home.appending(path: "embed-metrics"), options: .atomic)
            menu.readMacMemory = { .init(swap: nil, pressure: 1) }
            let beforeCancel = try spawns()
            try send("Start Pair")
            try require(wait { menu.titles.contains { $0.contains(":\(chatPort) — loading") } &&
                logs().last?.hasSuffix("/health 503") == true }, "missing loading fixture")
            let interruptions: [Int32?] = [2, nil]
            for (index, level) in interruptions.enumerated() {
                let start = index * 3
                menu.readMacMemory = { .init(swap: nil, pressure: 4) }
                for second in start...start+2 { menu.testPressureTick(at: Double(second)) }
                menu.readMacMemory = { .init(swap: nil, pressure: level) }
                menu.checkHealth()
                menu.readMacMemory = { .init(swap: nil, pressure: 4) }
                menu.testPressureTick(at: Double(start+3))
                try require(!menu.testCheckingLoad && !menu.testStoppingChat, "display reading failed to interrupt Critical")
            }
            for second in 7...9 { menu.testPressureTick(at: Double(second)) }
            try require(wait { !menu.isRunning && menu.titles.contains { $0.contains("load canceled") } }, "no verified cancellation")
            try FileManager.default.removeItem(at: hold)
            menu.readMacMemory = { .init(swap: nil, pressure: 1) }
            for (index, level) in interruptions.enumerated() {
                let start = 10 + index * 5
                for second in start...start+4 { menu.testPressureTick(at: Double(second)) }
                menu.readMacMemory = { .init(swap: nil, pressure: level) }
                menu.checkHealth()
                menu.readMacMemory = { .init(swap: nil, pressure: 1) }
                menu.testPressureTick(at: Double(start+5))
                try send("Start Pair")
                try require(wait { menu.titles.contains { $0.contains("Wait for 5 seconds") } &&
                    item("Start Pair")?.isEnabled == true }, "display reading failed to interrupt recovery")
            }
            for second in 21...25 { menu.testPressureTick(at: Double(second)) }
            print("PASS: Warning and unknown via checkHealth interrupted Critical and Normal windows")
            try require(try spawns().subtracting(beforeCancel).count == 1, "queued role survived cancellation")
            print("PASS: strict owned Loading verified, cancellation reaped, queued role dropped")
            try Data().write(to: delay)
            try FileManager.default.removeItem(at: home.appending(path: "embed-ready"))
            try send("Start Pair")
            try require(wait { ready(chatPort) && menu.titles.contains { $0.contains(":\(embedPort) — loading") } },
                        "partial pair not loading")
            let peer = pid(chatPort, "chat.gguf")!, loading = pid(embedPort, embedding)!
            menu.readMacMemory = { .init(swap: nil, pressure: 4) }
            for second in 26...29 { menu.testPressureTick(at: Double(second)) }
            try require(wait { menu.titles.contains { $0.contains("stop timed out · Critical") } } &&
                        !stopped(peer) && !stopped(loading) && !menu.titles.contains { $0.contains("load canceled") },
                        "guard timeout claimed success, escalated or disturbed peer")
            try FileManager.default.removeItem(at: delay)
            try require(wait { menu.checkHealth(); return stopped(loading) && ready(chatPort) &&
                menu.titles.contains { $0.contains("exit confirmed after timeout") } }, "late guarded exit")
            try send("Stop Chat")
            try require(wait { stopped(peer) && item("Start Pair")?.isEnabled == true }, "survivor stop failed")
            try Data().write(to: home.appending(path: "embed-ready"))
            menu.readMacMemory = { .init(swap: nil, pressure: 1) }
            for second in 30...35 { menu.testPressureTick(at: Double(second)) }
            print("PASS: timeout did not escalate, claim cancellation or stop the ready peer")
            let beforePair = try spawns()
            menu.readMacMemory = { [weak menu] in .init(swap: UInt64.max, pressure: menu?.modelLoaded == true ? 4 : 2) }
            try send("Start Pair")
            try require(wait { ready(chatPort) && menu.titles.contains { $0.contains("Embeddings skipped: Critical") } },
                        "second preflight missing")
            try require(try spawns().subtracting(beforePair).count == 1 && !ready(embedPort), "unexpected second spawn")
            let survivor = pid(chatPort, "chat.gguf")!
            try send("Restart Chat")
            try require(wait { menu.titles.contains { $0.contains("Chat skipped: Critical") } } && !stopped(survivor),
                        "critical restart stopped ready child")
            defaults.set(false, forKey: "combinedProfile")
            menu.allowReplacement = true
            menu.updateMenu()
            try send(embedding)
            try send("Apply Single")
            try require(wait { menu.titles.contains { $0.contains("Embeddings skipped: Critical") } } &&
                        !stopped(survivor) && ready(chatPort), "Single switch bypassed pressure preflight")
            defaults.set(true, forKey: "combinedProfile")
            menu.updateMenu()
            try send("Stop Chat")
            try require(wait { stopped(survivor) && item("Start Pair")?.isEnabled == true }, "manual stop failed")
            let initial = try spawns()
            menu.readMacMemory = { .init(swap: nil, pressure: nil) }
            try send("Start Pair")
            try require(wait { menu.titles.contains { $0.contains("Cannot verify memory pressure") } }, "missing telemetry accepted")
            menu.readMacMemory = { .init(swap: nil, pressure: 4) }
            try send("Start Pair")
            try require(wait { menu.titles.contains { $0.contains("Critical memory pressure") } }, "critical accepted")
            try require(try spawns() == initial, "pressure refusal spawned a child")
            menu.resetAll()
            try require(!defaults.bool(forKey: "memoryProtection"), "reset did not disable protection")
            print("PASS: second preflight preserved Chat; critical switch and unavailable startup refused")
            return
        }
        let chatGate = home.appending(path: "hold-chat-route")
        try Data().write(to: chatGate)
        try send("chat.gguf")
        try send("Start Server")
        try require(wait { menu.titles.contains { $0.contains("/v1/chat/completions") && $0.contains("HTTP 503") } }
                    && !ready(chatPort) && item(api)?.isEnabled == false, "transient chat failure did not withhold readiness and copies")
        let original = pid(chatPort, "chat.gguf")!
        try FileManager.default.removeItem(at: chatGate)
        let polls = menu.inventoryCalls
        try require(wait { menu.checkHealth(); return menu.inventoryCalls >= polls + 2 },
                    "periodic chat poll did not finish")
        try require(logs().filter { $0.contains("/v1/chat/completions ") }.count == 1 && !ready(chatPort),
                    "periodic poll replayed failed chat evidence")
        try send("Retry Chat Check")
        try require(wait { ready(chatPort) && item(api)?.isEnabled == true } && pid(chatPort, "chat.gguf") == original,
                    "explicit retry did not recover chat on the original listener")
        defaults.set(true, forKey: "combinedProfile")
        defaults.set("chat.gguf", forKey: "chatModel")
        defaults.set(embedding, forKey: "embeddingsModel")
        for (port, diagnostic) in [(chatPort, "different ports"), (env["COLLISION_PORT"]!, "occupied")] {
            defaults.set(port, forKey: "embeddingsPort")
            menu.failure = nil
            menu.updateMenu()
            try send("Start Pair")
            try require(wait {
                diagnostic == "occupied" ? menu.failure?.contains(diagnostic) == true :
                    menu.titles.contains(where: { $0.contains(diagnostic) })
            },
                        "did not report pair preflight failure: \(diagnostic)")
            try require(!stopped(original) && ready(chatPort) && !stopped(env["COLLISION_PID"]!),
                        "pair preflight disturbed original chat or unrelated listener")
        }
        defaults.set(embedPort, forKey: "embeddingsPort")
        menu.updateMenu()
        try send("Start Pair")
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
        try send("Retry Embeddings Check")
        try require(wait { ready(embedPort) && ready(chatPort) } && pid(embedPort, embedding) == firstEmbed,
                    "explicit retry did not recover embeddings on the original listener")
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
        let samples = menu.completedDetails
        try require(item("Retry Chat Check") == nil && item("Retry Embeddings Check") == nil, "ready roles exposed a retry")
        menu.checkHealth()
        try require(wait { menu.completedDetails >= samples + 2 }, "health check did not resample both roles")
        try require(logs().filter { $0.contains("/v1/\(chatPath) ") || $0.contains("/v1/\(embedPath) ") }.count == 4,
                    "health check replayed successful role evidence")
        print("PASS: explicit retries recovered transient role failures on the same listeners; polling did not replay inference")
        let chatBody = #"{"model":"fixture/chat:current","messages":[{"role":"user","content":"fixture request"}]}"#
        let embedBody = #"{"model":"fixture/embeddings:v1.5","input":"fixture request"}"#
        func post(_ port: String, _ path: String, _ body: String, expected: Int) throws {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/\(path)")!, timeoutInterval: 2)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(body.utf8)
            var status: Int?
            let client = URLSession(configuration: .ephemeral)
            Task { status = (try? await client.data(for: request).1 as? HTTPURLResponse)?.statusCode ?? 0 }
            try require(wait { status != nil } && status == expected, "wrong route isolation on \(port)/v1/\(path): \(status ?? 0)")
        }
        try post(chatPort, chatPath, chatBody, expected: 200)
        try post(embedPort, embedPath, embedBody, expected: 200)
        try post(chatPort, embedPath, embedBody, expected: 501)
        try post(embedPort, chatPath, chatBody, expected: 501)

        try send("Restart Chat")
        try require(wait { stopped(original) && ready(chatPort) && pid(chatPort, "chat.gguf") != original } &&
                    !stopped(firstEmbed) && ready(embedPort), "chat restart affected embeddings")
        let restartedChat = pid(chatPort, "chat.gguf")!
        try send("Restart Embeddings")
        try require(wait { stopped(firstEmbed) && ready(embedPort) && pid(embedPort, embedding) != firstEmbed } &&
                    !stopped(restartedChat) && ready(chatPort), "embeddings restart affected chat")
        let restartedEmbed = pid(embedPort, embedding)!

        // Close each actual listener without killing the child. The sibling
        // must serve its own route, publish a fresh sample and keep its copies.
        func failAndRecover(embeddings: Bool, failedPID: String, healthyPID: String) throws -> String {
            let role = embeddings ? "Embeddings" : "Chat"
            let failedPort = embeddings ? embedPort : chatPort
            let healthyPort = embeddings ? chatPort : embedPort
            let failedFile = embeddings ? embedding : "chat.gguf"
            let healthyFile = embeddings ? "chat.gguf" : embedding
            let embedAPI = "Copy Embeddings Endpoint (/v1)", embedModel = "Copy Embeddings Model ID"
            let failedCopies = embeddings ? [embedAPI, embedModel] : [api, model]
            let retained = failedCopies.map { item($0)! }
            try require(retained.allSatisfy(\.isEnabled), "\(role) had no proven copies before disconnect")
            let marker = home.appending(path: embeddings ? "close-embed" : "close-chat")
            try Data().write(to: marker)
            defer { try? FileManager.default.removeItem(at: marker) }
            let client = ProbeClient(baseURL: URL(string: "http://127.0.0.1:\(failedPort)")!)
            var observed: Health?
            Task {
                // The first request triggers the fixture close (or finds it
                // already closed); the next must fail to connect.
                _ = await client.health()
                observed = await client.health()
            }
            try require(wait { observed != nil } && observed == .failed(.refused),
                        "\(role) endpoint did not refuse a real connection: \(String(describing: observed))")
            let newTotal = embeddings ? "53" : "97"
            try Data(newTotal.utf8).write(to: home.appending(path: embeddings ? "chat-metrics" : "embed-metrics"), options: .atomic)
            menu.checkHealth()
            try require(wait {
                failedCopies.allSatisfy { item($0)?.isEnabled == false } &&
                    menu.titles.contains(embeddings
                        ? "Embeddings · This app PID: \(failedPID) · 127.0.0.1:\(failedPort) — checking readiness"
                        : "This app  Chat · PID: \(failedPID)  127.0.0.1:\(failedPort) — checking readiness") &&
                    (embeddings ? menu.measurements.contains("Prompt total: 53 tokens") :
                        menu.titles.contains("Embeddings · Input tokens: 97 tokens"))
            } && !ready(failedPort) && ready(healthyPort) && !stopped(failedPID) &&
                !stopped(healthyPID) && pid(healthyPort, healthyFile) == healthyPID,
                "\(role) refusal kept a stale ready/copy or prevented a fresh healthy sibling sample")
            let compact = menu.makeDropdownMenu().items.prefix { !$0.isSeparatorItem }.map(\.title)
            try require(compact.contains("\(role) · Starting · 127.0.0.1:\(failedPort)") &&
                        !compact.contains(where: { $0.hasPrefix("\(role) · Ready") }),
                        "\(role) refusal retained a ready compact readout")
            let before = copied.count
            for stale in retained { app.sendAction(stale.action!, to: stale.target, from: stale) }
            try copy(embeddings ? api : embedAPI, "http://127.0.0.1:\(healthyPort)/v1")
            try copy(embeddings ? model : embedModel, embeddings ? "fixture/chat:current" : "fixture/embeddings:v1.5")
            try require(copied.count == before + 2, "\(role) refused endpoint still copied via a retained action")
            try post(healthyPort, embeddings ? chatPath : embedPath, embeddings ? chatBody : embedBody, expected: 200)
            // Same-bind Restart requires the old child to still prove ownership
            // of the listener. With no socket, recover via explicit Stop/Start.
            menu.failure = nil
            try send(embeddings ? "Restart Embeddings" : "Restart Chat")
            try require(wait {
                menu.failure?.contains("\(role) · endpoint 127.0.0.1:\(failedPort)") == true &&
                    menu.failure?.contains("could not be verified as an exclusive app-owned listener") == true
            } && !stopped(failedPID) && !stopped(healthyPID), "\(role) lost-listener Restart did not fail closed")
            try send(embeddings ? "Stop Embeddings" : "Stop Chat")
            let start = embeddings ? "Start Embeddings" : "Start Chat"
            try require(wait { stopped(failedPID) && item(start)?.isEnabled == true }, "\(role) Stop did not reap child")
            try FileManager.default.removeItem(at: marker)
            try send(start)
            try require(wait { ready(failedPort) && pid(failedPort, failedFile) != failedPID } &&
                        ready(healthyPort) && pid(healthyPort, healthyFile) == healthyPID && !stopped(healthyPID),
                        "\(role) explicit Stop/Start failed to recover independently")
            print("PASS: \(role) real connection refusal cleared ready and retained copies; unchanged sibling served and updated its own metric/copies; explicit Stop/Start recovered")
            return pid(failedPort, failedFile)!
        }
        let secondChat = try failAndRecover(embeddings: false, failedPID: restartedChat, healthyPID: restartedEmbed)
        let secondEmbed = try failAndRecover(embeddings: true, failedPID: restartedEmbed, healthyPID: secondChat)
        try send("Stop Chat")
        try require(wait { stopped(secondChat) && !ready(chatPort) && item("Start Chat")?.isEnabled == true } &&
                    ready(embedPort) && !stopped(secondEmbed),
                    "chat stop affected embeddings")
        let compactAfterChatStop = menu.makeDropdownMenu().items.prefix { !$0.isSeparatorItem }.map(\.title)
        try require(compactAfterChatStop.contains("Chat · Stopped") &&
                    compactAfterChatStop.contains(where: { $0.hasPrefix("Embeddings · Ready") }) &&
                    !compactAfterChatStop.contains(where: { $0.hasPrefix("Generation:") || $0.hasPrefix("Generated:") }),
                    "compact dropdown showed phantom chat metrics after stopping chat with embeddings still running")
        try send("Start Chat")
        try require(wait { ready(chatPort) }, "chat did not restart beside live embeddings")
        let beforeOccupiedRestart = pid(chatPort, "chat.gguf")!
        try send("Stop Embeddings")
        try require(wait { stopped(secondEmbed) && !ready(embedPort) && item("Start Pair")?.isEnabled == true } &&
                    ready(chatPort) && !stopped(beforeOccupiedRestart),
                    "embeddings stop affected chat")

        let collisionPort = env["COLLISION_PORT"]!, collisionPID = env["COLLISION_PID"]!
        let embedRequests = logs().filter { $0.contains(" \(embedding) ") }
        defaults.set(collisionPort, forKey: "embeddingsPort")
        menu.updateMenu()
        try send("Restart Chat")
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
        try send("Start Pair")
        try require(wait { ready(embedPort) && ready(chatPort) }, "pair did not recover after independent stops")
        let beforeMissingStart = pid(chatPort, "chat.gguf")!, retainedEmbed = pid(embedPort, embedding)!
        try send("Stop Chat")
        try require(wait { stopped(beforeMissingStart) && item("Start Chat")?.isEnabled == true },
                    "Chat did not stop before the individual start")
        defaults.set("missing-embeddings.gguf", forKey: "embeddingsModel")
        menu.updateMenu()
        try send("Start Chat")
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
            menu.failure = nil
            menu.updateMenu()
            try send("Restart Embeddings")
            try require(wait {
                diagnostic == "occupied" ? menu.failure?.contains(diagnostic) == true :
                    menu.titles.contains(where: { $0.contains(diagnostic) })
            } &&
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
        defaults.set(embedding, forKey: "embeddingsModel")
        defaults.set(embedPort, forKey: "embeddingsPort")
        func startBoth() throws -> (String, String) {
            defaults.set(true, forKey: "combinedProfile")
            menu.updateMenu()
            try send("Start Pair")
            try require(wait { ready(chatPort) && ready(embedPort) }, "pair failed to restart")
            return (pid(chatPort, "chat.gguf")!, pid(embedPort, embedding)!)
        }
        let (chat, embed) = try startBoth()
        try send("Stop Pair")
        menu.startServer() // A restart during the stop must not spawn a replacement.
        defaults.set(false, forKey: "combinedProfile")
        menu.updateMenu()
        try require(wait { stopped(chat) && stopped(embed) && item("Start Server")?.isEnabled == true }
                    && !stopped(collisionPID), "pair stop then Single left a child or disturbed external listener")
        let (nextChat, nextEmbed) = try startBoth()
        try send("Stop Chat")
        try require(wait { stopped(nextChat) && item("Stop Pair")?.isEnabled == true }, "partial pair not stoppable")
        defaults.set(false, forKey: "combinedProfile")
        menu.updateMenu()
        try require(!stopped(nextEmbed) && ready(embedPort) && menu.makeDropdownMenu().items.contains {
            $0.title.hasPrefix("Embeddings · Ready")
        }, "Single hid or killed remaining role")
        try send("Stop Pair")
        try require(wait { stopped(nextEmbed) && item("Start Server")?.isEnabled == true }, "partial pair survived")
        print("PASS: Stop Pair reaped both, then remaining Embeddings under Single; unrelated listener survived")
        let (oldChat, oldEmbed) = try startBoth()
        defaults.set(false, forKey: "combinedProfile")
        menu.updateMenu()
        try require(ready(chatPort) && ready(embedPort) && !stopped(oldChat) && !stopped(oldEmbed),
                    "selection alone changed running pair")
        try send("chat.gguf")
        try require(menu.confirmations == 0, "selection requested replacement")
        try send("Apply Single")
        try require(wait { menu.confirmations == 1 } && !stopped(oldChat) && !stopped(oldEmbed),
                    "model switch bypassed confirmation or Cancel disturbed pair")
        menu.allowReplacement = true
        try send("Apply Single")
        try require(wait { stopped(oldChat) && stopped(oldEmbed) && ready(chatPort) && item("Stop Server") != nil }
                    && menu.confirmations == 2 && !stopped(collisionPID), "confirmed Single did not replace exactly the pair")
        try send("Stop Server")
        try require(wait { !menu.isRunning }, "single failed to stop")
        print("PASS: selecting Single and cancelling preserved both identities; explicit confirmation replaced both")
        let delay = home.appending(path: "delay-stop")
        try Data().write(to: delay)
        let (fast, slow) = try startBoth()
        defaults.set(false, forKey: "combinedProfile")
        menu.updateMenu()
        try send("Apply Single")
        try require(wait { menu.titles.contains { $0.contains("Embeddings · Stop timed out") } }
                    && stopped(fast) && !stopped(slow) && !menu.isRunning && !stopped(collisionPID),
                    "partial stop did not identify survivor or started a replacement")
        try FileManager.default.removeItem(at: delay)
        try require(wait { menu.checkHealth(); return stopped(slow) && item("Start Server") != nil } && !menu.isRunning,
                    "late exit left stale pair controls or restarted a child")
        print("PASS: partial stop reported exact surviving role, cancelled replacement and verified late exit")
        // Steal the wait for a fixture child only. ECHILD must not mean success.
        try Data().write(to: delay)
        defaults.set(true, forKey: "combinedProfile")
        menu.updateMenu()
        try send("Start Embeddings")
        try require(wait { ready(embedPort) }, "ownership-loss fixture not ready")
        let lost = pid_t(pid(embedPort, embedding)!)!
        try FileManager.default.removeItem(at: delay)
        var status: Int32 = 0
        try require(Darwin.waitpid(lost, &status, 0) == lost, "fixture wait failed")
        try send("Stop Pair")
        let rows = menu.makeDropdownMenu().items.map(\.title)
        try require(rows.contains { $0.contains("exit not verified") } && !rows.contains("Embeddings · Stopped")
                    && !stopped(collisionPID), "lost wait falsely reported Stopped")
        print("PASS: stolen wait revoked authority without claiming a verified exit")
    }

    @MainActor private static func runHostPort(_ env: [String: String], lifecycleUI: Bool = false) throws {
        let suite = "llama-menu-host-port.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        let home = URL(fileURLWithPath: env["HOST_PORT_FIXTURE"]!, isDirectory: true)
        let old = Bind(host: "127.0.0.1", port: UInt16(env["OLD_PORT"]!)!)
        let early = Bind(host: "127.0.0.1", port: UInt16(env["EARLY_PORT"]!)!)
        let late = Bind(host: "127.0.0.1", port: UInt16(env["LATE_PORT"]!)!)
        let v6 = Bind(host: "::1", port: UInt16(env["V6_PORT"]!)!)
        defaults.set(String(old.port), forKey: "serverPort")
        var copied: [String] = []
        let menu = FixtureMenu(preferences: defaults, clipboard: { copied.append($0) })
        let app = NSApplication.shared
        let api = "Copy API Endpoint (/v1)", model = "Copy Advertised Model ID"
        func wait(_ seconds: Int = 4, _ condition: () -> Bool) -> Bool {
            let deadline = ContinuousClock.now + .seconds(seconds)
            while !condition(), ContinuousClock.now < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            return condition()
        }
        func require(_ condition: Bool, _ message: String) throws {
            guard condition else {
                throw Failure(message: "\(message); \(menu.failure ?? "no alert"); \(menu.makeMenu().items.map(\.title))")
            }
        }
        func item(_ title: String) -> NSMenuItem? { menu.makeMenu().item(withTitle: title) }
        func send(_ item: NSMenuItem?) throws {
            guard let item, item.isEnabled, let action = item.action,
                  app.sendAction(action, to: item.target, from: item) else {
                throw Failure(message: "missing or disabled action: \(item?.title ?? "(missing)")")
            }
        }
        func copy(_ exact: String) throws {
            let count = copied.count
            try send(item(api))
            try require(wait { copied.count == count + 1 } && copied.last == exact, "wrong live copy, expected \(exact)")
        }
        func checkNoCopy(_ retained: [NSMenuItem], _ label: String) throws {
            try require(item(api)?.isEnabled == false && item(model)?.isEnabled == false, "\(label): fresh copies enabled")
            let count = copied.count
            for action in retained { try send(action) }
            var dispatched = false
            Task { dispatched = true }
            try require(wait { dispatched } && copied.count == count, "\(label): retained copy wrote")
        }
        func health(_ bind: Bind) throws -> Health {
            var result: Health?
            Task { result = await ProbeClient(baseURL: URL(string: "http://\(bind)")!).health() }
            try require(wait { result != nil }, "no HTTP result from \(bind)")
            return result!
        }
        func owned(_ bind: Bind) -> Observation? {
            guard menu.modelLoaded, let listener = menu.ownedListener, listener.isBound(to: bind) else { return nil }
            return listener
        }
        func launches() throws -> Set<String> {
            Set(try FileManager.default.contentsOfDirectory(atPath: home.path).filter { $0.hasSuffix(".argv") })
        }
        func argv(_ id: RuntimeID) throws -> [String] {
            try JSONDecoder().decode([String].self, from: Data(contentsOf: home.appending(path: "\(id.pid).argv")))
        }
        func sentinel(_ bind: Bind) throws -> Process {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            try require(fd >= 0, "sentinel socket")
            let socketHandle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? socketHandle.close() }
            var reuse: Int32 = 1
            try require(setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size)) == 0,
                        "sentinel reuse")
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = bind.port.bigEndian
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            try require(result == 0 && listen(fd, 4) == 0, "sentinel could not listen at \(bind)")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: env["SENTINEL_BIN"]!)
            process.arguments = ["0"]
            process.standardInput = socketHandle
            try process.run()
            return process
        }
        func stopSentinel(_ process: Process?) {
            if let process, process.isRunning {
                process.terminate()
                _ = wait { !process.isRunning }
            }
        }
        var beforeStop: Process?, afterStop: Process?
        menu.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        defer {
            menu.afterAvailability = nil
            var quit = false
            if menu.prepareToQuit(reply: { quit = $0 }) == .terminateLater { _ = wait { quit } }
            NSStatusBar.system.removeStatusItem(menu.statusItem)
            stopSentinel(afterStop)
            stopSentinel(beforeStop)
            defaults.removePersistentDomain(forName: suite)
        }
        app.sendAction(NSSelectorFromString("openInspection"), to: menu, from: nil)
        guard let panel = app.windows.first(where: { $0.title == "Settings & Inspection" && $0.isVisible }),
              let content = panel.contentView else { throw Failure(message: "settings panel did not open") }
        defer { panel.close() }
        func button(_ title: String, in view: NSView) -> NSButton? {
            if let b = view as? NSButton, !b.isHiddenOrHasHiddenAncestor, !b.visibleRect.isEmpty,
               b.title == title || b.accessibilityLabel() == title { return b }
            return view.subviews.lazy.compactMap { button(title, in: $0) }.first
        }
        func edit(_ label: String, _ old: String, _ new: String, rejection: String? = nil) throws {
            try editBindControl(button("Edit \(label)", in: content), label: label, from: old, to: new,
                                in: panel, rejection: rejection)
        }

        if lifecycleUI {
            panel.setContentSize(NSSize(width: 490, height: 702))
            guard let status = menu.statusItem.button, let parent = status.superview else {
                throw Failure(message: "no status button anchor")
            }
            let frame = status.frame
            let anchor = NSPanel(contentRect: NSRect(x: 80, y: 560, width: 60, height: 36),
                                 styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            status.removeFromSuperview()
            status.frame.origin = .zero
            anchor.contentView?.addSubview(status)
            anchor.orderFront(nil)
            defer {
                anchor.close()
                status.removeFromSuperview()
                status.frame = frame
                parent.addSubview(status)
            }
            var shown: NSPopover?
            let observer = NotificationCenter.default.addObserver(forName: NSPopover.didShowNotification,
                                                                  object: nil, queue: nil) { notification in
                MainActor.assumeIsolated { shown = notification.object as? NSPopover }
            }
            defer { NotificationCenter.default.removeObserver(observer) }
            func dropdown() throws -> NSView {
                if shown?.isShown != true { status.performClick(nil) }
                guard wait(4, { shown?.isShown == true }), let view = shown?.contentViewController?.view else {
                    throw Failure(message: "no rendered dropdown")
                }
                return view
            }
            defer { shown?.close() }
            func descendants<T: NSView>(_ view: NSView, _ type: T.Type) -> [T] {
                ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { descendants($0, type) }
            }
            func visibleButton(_ title: String, in view: NSView) -> NSButton? {
                view.layoutSubtreeIfNeeded()
                return button(title, in: view).flatMap { b in
                    b.window?.isVisible == true && b.visibleRect.contains(b.bounds) &&
                        b.bounds.width >= b.intrinsicContentSize.width - 1 ? b : nil
                }
            }
            func expectActions(in view: NSView, _ surface: String, pair: Bool = false,
                               applying: String? = nil, retry: String? = nil) throws {
                view.layoutSubtreeIfNeeded()
                let buttons = descendants(view, NSButton.self)
                try require(view.bounds.width == 490 && !buttons.contains { $0.title.hasPrefix("Refresh ") },
                            "\(surface): expected width 490 and no obsolete refresh action, got \(view.bounds.width)")
                let top = (pair ? ["Start Pair", "Stop Pair"] : ["Start Server", "Stop Server"]) + ["Open Web Chat", "Quit"]
                let rows = descendants(view, NSStackView.self).filter {
                    !$0.isHiddenOrHasHiddenAncestor && $0.arrangedSubviews.allSatisfy {
                        ($0 as? NSButton).map { !($0 is NSPopUpButton) } ?? false
                    }
                }
                let groups = rows.map { row in
                    row.arrangedSubviews.compactMap { $0 as? NSButton }.filter { !$0.isHidden }.map(\.title)
                }
                let titles = groups.flatMap { $0 }
                try require(groups.contains(top) && groups.allSatisfy { !$0.isEmpty } &&
                            Set(titles).count == titles.count &&
                            buttons.filter { $0.title == "Quit" }.count == 1 &&
                            titles.filter { $0.hasPrefix("Retry ") } == (retry.map { [$0] } ?? []),
                            "\(surface): wrong action rows \(groups)")
                let isDropdown = view !== content
                let settings = buttons.filter { $0.title == "Settings…" || $0.title == "Settings & Inspection…" }
                try require(settings.count == (isDropdown ? 1 : 0), "\(surface): missing or duplicate Settings shortcut")
                if isDropdown {
                    let row = (pair ? [api, model] : ["Restart Server", "Unload Model"] +
                               (applying == "Apply Model" ? ["Apply Model"] : [])) + ["Settings…"]
                    try require(groups.contains(row) && settings.first?.isEnabled == true,
                                "\(surface): Settings should be enabled inline in \(row), got \(groups)")
                }
                try require(titles.filter { $0.hasPrefix("Apply ") } == (applying.map { [$0] } ?? []),
                            "\(surface): misplaced or missing Apply action")
                for title in titles {
                    try require(visibleButton(title, in: view) != nil, "\(surface): \(title) is clipped")
                }
                let topRow = rows[groups.firstIndex(of: top)!]
                let bounds = topRow.convert(topRow.bounds, to: view)
                let readout = descendants(view, NSTextView.self).first!
                try require(view.bounds.maxY - bounds.maxY <= 16 &&
                            top.map { visibleButton($0, in: view)!.convert(.zero, to: view).x }
                                .elementsEqual(topRow.arrangedSubviews.filter { !$0.isHidden }
                                    .map { $0.convert(.zero, to: view).x }.sorted()) &&
                            bounds.minY >= readout.convert(readout.visibleRect, to: view).maxY,
                            "\(surface): top actions are not first and left to right")

                let visibleActions = rows.sorted { $0.convert($0.bounds, to: view).midY > $1.convert($1.bounds, to: view).midY }
                    .flatMap { $0.arrangedSubviews.filter { !$0.isHidden } }
                let actionIDs = Set(visibleActions.map(ObjectIdentifier.init))
                let first = visibleActions[0]
                var keyOrder = [first]
                var visited: Set<ObjectIdentifier> = [ObjectIdentifier(first)]
                var key = first.nextKeyView
                while let current = key, visited.insert(ObjectIdentifier(current)).inserted {
                    if actionIDs.contains(ObjectIdentifier(current)) { keyOrder.append(current) }
                    key = current.nextKeyView
                }
                func labels(_ views: [NSView]) -> [String] { views.compactMap { ($0 as? NSButton)?.title } }
                try require(key === first && keyOrder.elementsEqual(visibleActions, by: { $0 === $1 }),
                            "\(surface): key order \(labels(keyOrder)) doesn't follow visual action order \(labels(visibleActions))")
            }
            func expect(_ title: String, enabled: Bool, in view: NSView, _ surface: String) throws {
                guard let control = visibleButton(title, in: view) else {
                    throw Failure(message: "\(surface): \(title) missing, hidden or clipped")
                }
                try require(control.isEnabled == enabled, "\(surface): visible \(title) should be \(enabled ? "enabled" : "disabled")")
            }
            var failures: [String] = []
            @discardableResult
            func click(_ title: String, in view: NSView, _ surface: String) -> Bool {
                let control = visibleButton(title, in: view)
                guard let control, control.isEnabled else {
                    let failure = "\(surface): \(title) \(control == nil ? "missing from visible controls" : "visible but disabled")"
                    print("CONTROL FAILURE: \(failure)")
                    failures.append(failure)
                    return false
                }
                control.performClick(nil)
                return true
            }
            func select(_ file: String, in view: NSView) throws {
                guard let table = descendants(view, NSTableView.self).first,
                      !table.isHiddenOrHasHiddenAncestor, !table.visibleRect.isEmpty,
                      let row = (0..<table.numberOfRows).first(where: {
                          (table.view(atColumn: 0, row: $0, makeIfNecessary: true) as? NSTextField)?
                              .stringValue.hasPrefix("\(file) (") == true
                      }) else { throw Failure(message: "no rendered model row for \(file)") }
                table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                try require(menu.selectedModel == file, "selection did not reach the tuning target")
            }

            func assertNoOccupied(_ view: NSView, _ surface: String) throws {
                try require(descendants(view, NSTextView.self).first?.string.localizedCaseInsensitiveContains("occupied") == false,
                            "\(surface) rendered a persistent occupied status")
            }
            func changeSetting<T: NSControl>(_ type: T.Type, _ label: String, change: (T) -> Void) throws {
                guard panel.isVisible, let control = descendants(content, type).first(where: {
                    $0.accessibilityLabel() == label && !$0.isHiddenOrHasHiddenAncestor && !$0.visibleRect.isEmpty
                }), control.isEnabled, let action = control.action else {
                    throw Failure(message: "no visible enabled \(label) in Settings")
                }
                change(control)
                try require(app.sendAction(action, to: control.target, from: control), "\(label) did not dispatch")
            }
            func choose(_ label: String, _ value: String) throws {
                try changeSetting(NSPopUpButton.self, label) { $0.selectItem(withTitle: value) }
            }
            func stopSingle(in view: NSView, _ surface: String, _ bind: Bind) throws {
                guard let prior = owned(bind)?.runtime else { throw Failure(message: "\(surface): no ready child to stop") }
                try require(click("Stop Server", in: view, surface) && wait { !menu.isRunning } &&
                            RuntimeID.readLive(prior.pid) == nil, "\(surface) did not reap the exact child")
            }

            func requests(_ route: String) -> [Substring] {
                let log = (try? String(contentsOf: home.appending(path: "requests"), encoding: .utf8)) ?? ""
                return log.split(separator: "\n").filter { $0.contains(" \(route) ") }
            }
            let compact = try dropdown()
            for view in [compact, content] {
                try expect("Start Server", enabled: false, in: view, "no selected model")
            }
            try select("fixture.gguf", in: compact)
            try changeSetting(NSSegmentedControl.self, "Context Size") { control in
                control.selectedSegment = (0..<control.segmentCount).first { control.label(forSegment: $0) == "4K" }!
            }
            try require(!menu.isRunning && (try launches()).isEmpty, "selection or tuning launched a child")
            for (surface, view) in [("Dropdown", compact), ("Settings", content)] {
                try expectActions(in: view, "\(surface) (Single Server)")
                try expect("Start Server", enabled: true, in: view, surface)
                for title in ["Stop Server", "Restart Server", "Unload Model"] {
                    try expect(title, enabled: false, in: view, surface)
                }
            }
            let roleGate = home.appending(path: "hold-chat-route")
            try Data().write(to: roleGate)
            try require(click("Start Server", in: compact, "Dropdown") && wait {
                [compact, content].allSatisfy { visibleButton("Retry Chat Check", in: $0)?.isEnabled == true }
            }, "transient single-server failure did not offer a visible retry in both views")
            try expectActions(in: compact, "Dropdown (Chat check failed)", retry: "Retry Chat Check")
            try expectActions(in: content, "Settings (Chat check failed)", retry: "Retry Chat Check")
            let started = try launches()
            let healthBeforeRetry = requests("/health").count
            try FileManager.default.removeItem(at: roleGate)
            try require(wait(7) { requests("/health").count > healthBeforeRetry } &&
                        requests("/v1/chat/completions").count == 1 && owned(old) == nil,
                        "automatic polling retried a failed role check")
            try require(click("Retry Chat Check", in: compact, "Dropdown") && wait { owned(old) != nil } &&
                        (try launches()) == started && requests("/v1/chat/completions").count == 2 &&
                        [compact, content].allSatisfy { button("Retry Chat Check", in: $0) == nil },
                        "explicit Chat check did not recover in place and remove the retry")
            // Ready Single Server at stock dropdown size is the documented screenshot layout.
            try require(shown?.contentSize == NSSize(width: 490, height: 454), "ready dropdown is not at stock size")
            try expectActions(in: compact, "Dropdown (ready single screenshot state)")
            try expectActions(in: content, "Settings (ready single)")
            let tuned = try argv(owned(old)!.runtime)
            try require(tuned.firstIndex(of: "--ctx-size").map { tuned[$0 + 1] } == "4096", "Start ignored saved context")
            let arrival = home.appending(path: "newly-discovered.gguf")
            let holdHealth = home.appending(path: "hold-chat")
            let original = owned(old)!.runtime
            try Data().write(to: arrival)
            try Data().write(to: holdHealth)
            try require(wait(7) {
                [compact, content].allSatisfy { view in
                    descendants(view, NSTableView.self).first?.numberOfRows == 4 &&
                        button(api, in: view)?.isEnabled == false
                }
            }, "timer did not discover the new model and withhold copies in both open views")
            try FileManager.default.removeItem(at: holdHealth)
            try FileManager.default.removeItem(at: arrival)
            try Data("llamacpp:n_decode_total 47\n".utf8).write(to: home.appending(path: "chat-metrics"), options: .atomic)
            try require(wait(7) {
                [compact, content].allSatisfy { view in
                    descendants(view, NSTableView.self).first?.numberOfRows == 3 &&
                        button(api, in: view)?.isEnabled == true &&
                        descendants(view, NSTextView.self).first?.string.contains("Backend Decode Calls: 47") == true
                }
            } && owned(old)?.runtime == original && requests("/v1/chat/completions").count == 2,
                        "timer did not recover health, remove the model and update telemetry without inference")
            for (surface, view) in [("Dropdown", compact), ("Settings", content)] {
                let prior = owned(old)!.runtime
                let file = (try argv(prior))[1].hasSuffix("/fixture.gguf") ? "alternate.gguf" : "fixture.gguf"
                let spawns = try launches()
                try select(file, in: view)
                try require(owned(old)?.runtime == prior && (try launches()) == spawns, "\(surface) selection replaced the child")
                try expectActions(in: view, "\(surface) (Apply Model)", applying: "Apply Model")
                try expect("Start Server", enabled: false, in: view, surface)
                for title in ["Stop Server", "Restart Server", "Unload Model", "Apply Model"] {
                    try expect(title, enabled: true, in: view, surface)
                }
                // Exercise both distinct actions across the two surfaces.
                let action = surface == "Dropdown" ? "Apply Model" : "Restart Server"
                try require(click(action, in: view, surface) &&
                            wait { owned(old).map { $0.runtime != prior } ?? false } &&
                            RuntimeID.readLive(prior.pid) == nil &&
                            (try argv(owned(old)!.runtime))[1] == home.appending(path: file).path,
                            "\(surface) \(action) failed to apply the selected model")
            }
            // Simulate an address that was assigned when saved but is now gone.
            // Never bind or probe the non-loopback address in this fixture.
            let unavailable = "192.0.2.1"
            let nativeAvailability = menu.launchEnvironment.bindAddressAvailability
            menu.launchEnvironment.bindAddressAvailability = {
                $0.text == unavailable ? .assigned : nativeAvailability($0)
            }
            shown?.close()
            try edit("Server Host", old.host, unavailable)
            menu.launchEnvironment.bindAddressAvailability = {
                $0.text == unavailable ? .unassigned : nativeAvailability($0)
            }
            let prior = owned(old)!.runtime, configuredSpawns = try launches()
            let disconnected = try dropdown()
            for (surface, view) in [("Dropdown", disconnected), ("Settings", content)] {
                menu.failure = nil
                try require(click("Restart Server", in: view, surface) &&
                            wait { menu.failure?.contains("not assigned to an active local interface") == true &&
                                menu.failure?.contains("Choose an assigned Server Host in Settings & Inspection") == true } &&
                            owned(old)?.runtime == prior && (try launches()) == configuredSpawns,
                            "\(surface) lost saved host check or stopped the existing server")
            }
            try stopSingle(in: content, "Settings", old)
            for (surface, view) in [("Dropdown", disconnected), ("Settings", content)] {
                menu.failure = nil
                try require(click("Start Server", in: view, surface) &&
                            wait { menu.failure?.contains("not assigned to an active local interface") == true &&
                                menu.failure?.contains("Choose an assigned Server Host in Settings & Inspection") == true } &&
                            !menu.isRunning && (try launches()) == configuredSpawns, "\(surface) Start accepted a vanished address")
            }
            shown?.close()
            try edit("Server Host", unavailable, old.host)
            menu.launchEnvironment.bindAddressAvailability = nativeAvailability

            var saved = old
            for (surface, bind) in [("Dropdown", early), ("Settings", late)] {
                let initialView = surface == "Dropdown" ? try dropdown() : content
                try require(click("Start Server", in: initialView, surface) && wait { owned(saved) != nil },
                            "\(surface) could not start on the saved endpoint")
                let retained = owned(saved)!.runtime
                shown?.close()
                let outside = try sentinel(bind)
                beforeStop = outside
                let runtime = RuntimeID.readLive(outside.processIdentifier)!
                try require(try health(bind) == .ready, "busy fixture not listening")
                try edit("Server Port", String(saved.port), String(bind.port))
                let view = surface == "Dropdown" ? try dropdown() : content
                let beforeRestart = try launches()
                menu.failure = nil
                try require(click("Restart Server", in: view, surface) &&
                            wait { menu.failure?.contains("Endpoint \(bind) is occupied") == true &&
                                menu.failure?.contains("a free Server Port") == true } &&
                            owned(saved)?.runtime == retained && (try launches()) == beforeRestart &&
                            RuntimeID.readLive(runtime.pid) == runtime && (try health(bind)) == .ready,
                            "\(surface) busy Restart did not retain both listeners")
                try stopSingle(in: view, surface, saved)
                saved = bind
                menu.externalFixture = (.init(runtime: runtime, destination: bind,
                                              sockets: [.init(bind: bind, generation: 1)]), .success(Metrics()))
                menu.checkHealth()
                try require(wait {
                    descendants(view, NSTextView.self).first?.string.contains(bind.description) == true
                }, "\(surface) did not publish the external observation")
                try assertNoOccupied(view, surface)
                let beforeBusy = try launches()
                menu.failure = nil
                try require(click("Start Server", in: view, surface) &&
                            wait { menu.failure?.contains("Endpoint \(bind) is occupied") == true &&
                                menu.failure?.contains("a free Server Port") == true } &&
                            !menu.isRunning && RuntimeID.readLive(runtime.pid) == runtime &&
                            (try health(bind)) == .ready && (try launches()) == beforeBusy,
                            "\(surface) busy Start did not protect the unrelated listener")
                try assertNoOccupied(view, surface)
                stopSentinel(outside)
                // Retry with the old inventory still injected.
                try require(click("Start Server", in: view, surface) && wait { owned(bind) != nil } &&
                            (try health(bind)) == .ready, "\(surface) Start did not recover the freed port")
                menu.externalFixture = nil
                try stopSingle(in: view, surface, bind)
                try require(try health(bind) == .failed(.refused), "\(surface) Stop left a listener")
            }
            try require(failures.isEmpty, failures.joined(separator: "; "))
            print("PASS: visible dropdown and Settings Start/Restart/Stop, save-only selection and context, vanished saved host, busy Restart and Start, and retry without refresh")

            let embedding = "nomic-embed-text-v1.5.Q4_K_M.gguf"
            try edit("Server Port", String(saved.port), String(old.port))
            func readyRuntime(copyTitle: String, port: UInt16) -> RuntimeID? {
                guard item(copyTitle)?.isEnabled == true, let files = try? launches() else { return nil }
                for file in files {
                    if let pid = pid_t(file.dropLast(".argv".count)), let id = RuntimeID.readLive(pid),
                       let args = try? argv(id), args[5] == String(port) {
                        return id
                    }
                }
                return nil
            }
            func chatRuntime() -> RuntimeID? { readyRuntime(copyTitle: api, port: old.port) }
            func embedRuntime() -> RuntimeID? { readyRuntime(copyTitle: "Copy Embeddings Endpoint (/v1)", port: late.port) }
            for surface in ["Dropdown", "Settings"] {
                try choose("Server Profile", "Chat + Embeddings")
                try edit("Embeddings Port", defaults.string(forKey: "embeddingsPort") ?? "8081", String(late.port))
                let view = surface == "Dropdown" ? try dropdown() : content
                try expectActions(in: view, "\(surface) (stopped pair)", pair: true)
                if surface == "Dropdown" {
                    menu.failure = nil
                    let before = try launches()
                    try require(click("Start Pair", in: view, surface) &&
                                wait { descendants(view, NSTextView.self).first?.string.contains("Select both") == true } &&
                                (try launches()) == before,
                                "pair launch inferred model selections")
                }
                try choose("Chat Model", "fixture.gguf")
                try choose("Embeddings Model", embedding)
                for role in ["Chat", "Embeddings"] {
                    try expect("Start \(role)", enabled: true, in: view, surface)
                    try expect("Stop \(role)", enabled: false, in: view, surface)
                    try expect("Restart \(role)", enabled: false, in: view, surface)
                }
                let gate = home.appending(path: "hold-embed-route")
                let embedProbes = requests("/v1/embeddings").count
                let chatProbes = requests("/v1/chat/completions").count
                try Data().write(to: gate)
                try require(click("Start Pair", in: view, surface) &&
                            wait { chatRuntime() != nil && visibleButton("Retry Embeddings Check", in: view)?.isEnabled == true },
                            "\(surface) did not start pair with a contextual retry")
                try expectActions(in: view, "\(surface) (paired failure)", pair: true, retry: "Retry Embeddings Check")
                let beforeRetry = try launches()
                try FileManager.default.removeItem(at: gate)
                try require(click("Retry Embeddings Check", in: view, surface) && wait { embedRuntime() != nil } &&
                            (try launches()) == beforeRetry &&
                            requests("/v1/embeddings").count == embedProbes + 2 &&
                            requests("/v1/chat/completions").count == chatProbes + 1,
                            "\(surface) role retry relaunched or replayed the sibling probe")
                try expectActions(in: view, "\(surface) (ready pair)", pair: true)
                let stoppedChat = chatRuntime()!, stoppedEmbed = embedRuntime()!
                try require(click("Stop Pair", in: view, surface) &&
                            wait { RuntimeID.readLive(stoppedChat.pid) == nil && RuntimeID.readLive(stoppedEmbed.pid) == nil &&
                                visibleButton("Start Pair", in: view)?.isEnabled == true } &&
                            click("Start Pair", in: view, surface) && wait { chatRuntime() != nil && embedRuntime() != nil },
                            "\(surface) pair stop and start did not reap and replace both fixture children")
                for (role, identity) in [("Chat", chatRuntime), ("Embeddings", embedRuntime)] {
                    try expect("Start \(role)", enabled: false, in: view, surface)
                    try expect("Stop \(role)", enabled: true, in: view, surface)
                    try expect("Restart \(role)", enabled: true, in: view, surface)
                    guard let original = identity() else { throw Failure(message: "\(surface): \(role) not ready") }
                    try require(click("Restart \(role)", in: view, surface) &&
                                wait { identity().map { $0 != original } ?? false } &&
                                RuntimeID.readLive(original.pid) == nil,
                                "\(surface) did not restart \(role)")
                    let replacement = identity()!
                    try require(click("Stop \(role)", in: view, surface) &&
                                wait { RuntimeID.readLive(replacement.pid) == nil && item("Start \(role)")?.isEnabled == true } &&
                                click("Start \(role)", in: view, surface) && wait { identity() != nil },
                                "\(surface) did not stop and then start \(role)")
                }
                guard let chat = chatRuntime(), let embed = embedRuntime() else {
                    throw Failure(message: "\(surface): pair was not ready to replace")
                }
                let confirmations = menu.confirmations
                try choose("Server Profile", "Single Server")
                let singleView = surface == "Dropdown" ? try dropdown() : content
                try select("alternate.gguf", in: singleView)
                try expectActions(in: singleView, "\(surface) (pair under Single Server)", applying: "Apply Single")
                try require(chatRuntime() == chat && embedRuntime() == embed && menu.confirmations == confirmations,
                            "\(surface) profile or model selection touched the pair")
                menu.allowReplacement = false
                try expect("Restart Server", enabled: false, in: singleView, surface)
                try require(click("Apply Single", in: singleView, surface) &&
                            wait { menu.confirmations == confirmations + 1 } &&
                            chatRuntime() == chat && embedRuntime() == embed,
                            "\(surface) Cancel changed the pair")
                menu.allowReplacement = true
                try require(click("Apply Single", in: singleView, surface) &&
                            wait { owned(old).map { $0.runtime != chat } ?? false } &&
                            RuntimeID.readLive(chat.pid) == nil && RuntimeID.readLive(embed.pid) == nil &&
                            (try argv(owned(old)!.runtime))[1] == home.appending(path: "alternate.gguf").path &&
                            (try health(late)) == .failed(.refused), "\(surface) failed to replace the exact pair with Single")
                try stopSingle(in: singleView, surface, old)
                shown?.close()
            }
            print("PASS: both 490pt views show ordered, unique, unclipped actions; pair and role controls, contextual retry, automatic refresh, and confirmed Single replacement")
            return
        }

        try send(menu.makeMenu().items.first(where: { $0.title.hasPrefix("fixture.gguf (") }))
        try send(item("Start Server"))
        try require(wait { owned(old) != nil && item(model)?.isEnabled == true }, "saved IPv4 launch did not become ready")
        let original = owned(old)!.runtime
        let originalArgs = try argv(original)
        try require(originalArgs.prefix(6).elementsEqual(
            ["-m", home.appending(path: "fixture.gguf").path, "--host", "127.0.0.1", "--port", String(old.port)]),
            "initial generated argv did not use the saved endpoint")
        try require(try health(old) == .ready, "old fixture did not serve HTTP")
        try copy("http://127.0.0.1:\(old.port)/v1")

        beforeStop = try sentinel(early)
        try require(try health(early) == .ready, "early sentinel did not serve HTTP")
        try edit("Server Port", String(old.port), String(early.port))
        try send(item("Restart Server"))
        try require(wait { menu.failure != nil } &&
                    menu.failure!.contains("Endpoint \(early) is occupied") && menu.failure!.contains("was not stopped"),
                    "pre-stop contention: missing occupied/retained diagnostic")
        try require(owned(old)?.runtime == original && RuntimeID.readLive(original.pid) == original &&
                    beforeStop!.isRunning && (try launches()) == ["\(original.pid).argv"],
                    "pre-stop contention disturbed the original child, sentinel, or spawned a replacement")
        try require(try health(old) == .ready && health(early) == .ready, "pre-stop listeners no longer serve")
        try copy("http://127.0.0.1:\(old.port)/v1")
        print("PASS: single-server pre-stop contention retained exact old PID, HTTP and copy; sentinel still serves")

        try edit("Server Port", String(early.port), String(late.port))
        let retained = [item(api)!, item(model)!]
        menu.failure = nil
        var checks: [Health] = []
        var ownershipAtCheck: [RuntimeID?] = []
        var sentinelError: Error?
        menu.afterAvailability = { bind, health in
            guard bind == late else { return }
            checks.append(health)
            ownershipAtCheck.append(RuntimeID.read(original.pid))
            if checks.count == 1, health == .failed(.refused) {
                do { afterStop = try sentinel(late) }
                catch { sentinelError = error }
            }
        }
        try send(item("Restart Server"))
        try require(wait { menu.failure != nil || sentinelError != nil } &&
                    menu.failure?.contains("Endpoint \(late) is occupied") == true &&
                    menu.failure?.contains("was not stopped") == false,
                    "post-stop contention: missing second-check occupied diagnostic (checks: \(checks), sentinel: \(String(describing: sentinelError)))")
        menu.afterAvailability = nil
        try require(checks == [.failed(.refused), .failed(.occupied)] && ownershipAtCheck == [original, nil] &&
                    RuntimeID.read(original.pid) == nil && !menu.isRunning &&
                    (try launches()) == ["\(original.pid).argv"], "post-stop contention did not reap the old PID without a replacement spawn")
        try require(try health(old) == .failed(.refused) && health(late) == .ready && afterStop!.isRunning &&
                    beforeStop!.isRunning && health(early) == .ready,
                    "post-stop contention lost a sentinel or left the old endpoint serving")
        try checkNoCopy(retained, "post-stop contention")
        print("PASS: single-server post-stop recheck refused a real racing listener; old PID reaped, no replacement or stale copy; both sentinels still serve")

        stopSentinel(afterStop)
        try require(!afterStop!.isRunning && (try health(late)) == .failed(.refused), "late sentinel did not release the port")
        try send(item("Start Server"))
        try require(wait { owned(late) != nil && item(model)?.isEnabled == true }, "explicit Start did not recover the freed port")
        let recovered = owned(late)!.runtime
        try require(recovered != original && (try health(late)) == .ready && beforeStop!.isRunning &&
                    (try health(early)) == .ready, "recovery did not serve or disturbed the remaining sentinel")
        try copy("http://127.0.0.1:\(late.port)/v1")
        print("PASS: explicit Start Server recovered the freed IPv4 endpoint without refresh")

        let prior = GUISettings.load(from: defaults).serverHost
        try edit("Server Host", "127.0.0.1", "not-an-ip", rejection: "numeric unicast IP")
        try require(GUISettings.load(from: defaults).serverHost == prior, "invalid Host was saved")
        try edit("Server Host", "127.0.0.1", "::1")
        try edit("Server Port", String(late.port), String(v6.port))
        let saved = GUISettings.load(from: UserDefaults(suiteName: suite)!)
        try require(saved.serverHost == "::1" && saved.serverPort == v6.port &&
                    owned(late)?.runtime == recovered && RuntimeID.readLive(recovered.pid) == recovered &&
                    (try health(late)) == .ready && (try health(v6)) == .failed(.refused) &&
                    (try launches()) == ["\(original.pid).argv", "\(recovered.pid).argv"],
                    "native Host/Port saves did not persist or replaced the running IPv4 server before Restart")
        try copy("http://127.0.0.1:\(late.port)/v1")

        try send(item("Restart Server"))
        try require(wait { owned(v6) != nil && item(model)?.isEnabled == true }, "saved IPv6 endpoint did not become ready on Restart")
        let replacement = owned(v6)!.runtime
        var expected = originalArgs
        expected[3] = "::1"
        expected[5] = String(v6.port)
        try require(replacement != recovered && (try argv(replacement)) == expected &&
                    RuntimeID.read(recovered.pid) == nil && (try health(late)) == .failed(.refused) &&
                    (try health(v6)) == .ready &&
                    (try health(Bind(host: "127.0.0.1", port: v6.port))) == .failed(.refused),
                    "Restart did not use exact saved IPv6 argv/HTTP, allowed IPv4 fallback, or left old PID/endpoint")
        try copy("http://[::1]:\(v6.port)/v1")
        let v6Copies = [item(api)!, item(model)!]
        try send(item("Stop Server"))
        try require(wait { !menu.isRunning && RuntimeID.read(replacement.pid) == nil } &&
                    (try health(v6)) == .failed(.refused), "Stop left IPv6 child or HTTP endpoint alive")
        try checkNoCopy(v6Copies, "IPv6 Stop")
        print("PASS: invalid Host rejected, native IPv4→IPv6 save applied only on Restart; exact argv, HTTP and [::1]/v1 copy, no IPv4 fallback, Stop reaped and invalidated copy")
    }

    @MainActor private static func runServerLogs(_ env: [String: String]) throws {
        let suite = "llama-menu-server-logs.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        let home = URL(fileURLWithPath: env["SERVER_LOG_FIXTURE"]!)
        defaults.set("chat.gguf", forKey: "chatModel")
        defaults.set("nomic-embed-text-v1.5.Q4_K_M.gguf", forKey: "embeddingsModel")
        defaults.set(env["EMBEDDINGS_PORT"]!, forKey: "embeddingsPort")
        let app = NSApplication.shared
        let menu = FixtureMenu(preferences: defaults, clipboard: { _ in fatalError("view wrote to clipboard") })
        let single = "Server Log · Single Server (Chat)"
        let chat = "Server Log · Chat + Embeddings (Chat)"
        let embed = "Server Log · Chat + Embeddings (Embeddings)"
        func require(_ condition: Bool, _ message: String) throws {
            if !condition { throw Failure(message: message) }
        }
        func wait(_ message: String, _ condition: () throws -> Bool) throws {
            let end = ContinuousClock.now + .seconds(4)
            while ContinuousClock.now < end {
                if try condition() { return }
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            try require(condition(), message)
        }
        func mark(_ name: String) throws { try Data().write(to: home.appending(path: name)) }
        func marked(_ name: String) -> Bool { FileManager.default.fileExists(atPath: home.appending(path: name).path) }
        func item(_ title: String) -> NSMenuItem? { menu.makeMenu().item(withTitle: title) }
        func send(_ item: NSMenuItem?, _ title: String) throws {
            guard let item, item.isEnabled, let action = item.action,
                  app.sendAction(action, to: item.target, from: item) else {
                throw Failure(message: "missing enabled \(title) action")
            }
        }
        func views<T: NSView>(_ view: NSView, _ type: T.Type) -> [T] {
            (view as? T).map { [$0] } ?? view.subviews.flatMap { views($0, type) }
        }
        func snapshot(_ title: String, from action: NSMenuItem? = nil) throws -> String {
            try send(action ?? item(title + "…"), title)
            guard let panel = app.windows.first(where: { $0.title == title && $0.isVisible }),
                  let content = panel.contentView,
                  let text = views(content, NSTextView.self).first else {
                throw Failure(message: "no visible AppKit log snapshot for \(title)")
            }
            defer { panel.close() }
            try require(!text.isEditable && !text.isRichText && text.enclosingScrollView?.hasVerticalScroller == true,
                        "log snapshot is not scrollable read-only plain text")
            return text.string
        }
        func requests() -> Data { (try? Data(contentsOf: home.appending(path: "requests"))) ?? Data() }
        defer {
            try? mark("late")
            var quit = false
            if menu.prepareToQuit(reply: { quit = $0 }) == .terminateLater {
                try? wait("fixture cleanup") { quit }
            }
            defaults.removePersistentDomain(forName: suite)
        }
        guard let external = RuntimeID.readLive(pid_t(env["COLLISION_PID"]!)!) else {
            throw Failure(message: "external fixture is not alive")
        }
        let bind = Bind(host: "127.0.0.1", port: UInt16(env["COLLISION_PORT"]!)!)
        menu.externalFixture = (Observation(runtime: external, destination: bind, sockets: [Listener(bind: bind, generation: 1)]),
                                .success(Metrics()))
        menu.checkHealth()
        try wait("external listener not shown") { menu.makeDropdownMenu().item(withTitle: "Started outside llama-menu · read-only") != nil }
        try require(menu.makeMenu().items.allSatisfy { !$0.title.hasPrefix("Server Log") },
                    "external listener offered a managed log action")
        menu.externalFixture = nil
        try send(menu.makeMenu().items.first { $0.title.hasPrefix("chat.gguf (") }, "single model")
        menu.startServer()
        try wait("single server not ready or initial fixture writes blocked") { menu.modelLoaded && marked("initial-written") }
        // Readiness is published before the startup details fetch completes.
        // Baseline request counts only after those results have been applied.
        try wait("initial details not applied before log snapshot") {
            item("Copy Advertised Model ID")?.isEnabled == true
        }
        let initialAction = item(single + "…")
        let before = requests(), inventory = menu.inventoryCalls
        try wait("both streams and post-overlong recovery did not reach the log") {
            try snapshot(single).contains("Model loaded.")
        }
        let initial = try snapshot(single)
        let lines = initial.split(separator: "\n")
        try require(lines.count == 4 && lines.dropFirst().contains("Server loop starting.") &&
                    lines.filter { $0 != "Server loop starting." } == ["Server process started.", "Model loading started.", "Model loaded."],
                    "unexpected initial categories or private output")
        try require(requests() == before && menu.inventoryCalls == inventory,
                    "viewing the log caused a request or a new poll")
        try require(app.sendAction(NSSelectorFromString("openInspection"), to: menu, from: nil),
                    "could not open Settings & Inspection")
        guard let inspection = app.windows.first(where: { $0.title == "Settings & Inspection" && $0.isVisible }),
              let content = inspection.contentView,
              let more = views(content, NSPopUpButton.self).first(where: { $0.title == "More Settings" }),
              let nativeMenu = more.menu else { throw Failure(message: "missing native inspection menu") }
        menu.menuNeedsUpdate(nativeMenu)
        guard let nativeAction = nativeMenu.item(withTitle: single + "…") else {
            throw Failure(message: "missing log action in native inspection")
        }
        _ = try snapshot(single, from: nativeAction)
        inspection.close()

        defaults.set(true, forKey: "combinedProfile")
        let secret = "fake-log-fixture-key-01234567890123456789"
        menu.launchEnvironment.env["LLAMA_SERVER_ALLOW_REMOTE"] = "1"
        menu.launchEnvironment.readBackendKey = { Data(secret.utf8) }
        try mark("embed-ready")
        try send(item("Start Embeddings"), "Start Embeddings")
        try wait("authenticated sibling not ready") { item("Copy Embeddings Model ID")?.isEnabled == true }
        try wait("sibling diagnostic missing") { try snapshot(embed).contains("Server loop starting.") }
        let sibling = try snapshot(embed)
        try require(sibling == "Server process started.\nServer loop starting." && item(chat + "…") == nil,
                    "sibling leaked data or profile setting relabeled the single launch")
        try mark("flood")
        try wait("flood did not fill the bounded newest history") {
            guard marked("flood-active") else { return false }
            let lines = try snapshot(single).split(separator: "\n")
            return lines.count == 128 && lines.allSatisfy { $0 == "Server loop starting." }
        }
        var turns = 0
        let timer = Timer(timeInterval: 0.01, repeats: true) { _ in MainActor.assumeIsolated { turns += 1 } }
        RunLoop.main.add(timer, forMode: .common)
        defer { timer.invalidate() }
        try wait("main run loop did not progress during continuous writes") { turns >= 5 }
        let tickSample = turns
        _ = try snapshot(single)
        try send(item("Stop Chat"), "Stop Chat")
        try wait("stop could not reap the flooded child and retain history") {
            if menu.isRunning { return false }
            return try snapshot(single).hasSuffix("Server stopped.")
        }
        let stopped = try snapshot(single)

        menu.launchEnvironment.env["LLAMA_SERVER_BIN"] = env["UNSPAWNABLE_SERVER"]!
        try send(item("Start Chat"), "Start Chat")
        try wait("fixture did not reach failed spawn") {
            menu.makeMenu().items.contains { $0.title == "Chat · Startup: could not start · Check server executable" }
        }
        try require(try snapshot(single) == stopped, "failed spawn erased or relabeled ended history")
        menu.launchEnvironment.env["LLAMA_SERVER_BIN"] = env["LLAMA_SERVER_BIN"]!
        try mark("replacement")
        try send(item("Start Chat"), "Start Chat")
        try wait("replacement did not get a fresh Chat history") {
            guard item(chat + "…") != nil, menu.modelLoaded else { return false }
            return try snapshot(chat) == "Server process started.\nModel loaded."
        }
        try require(item(single + "…") == nil, "old single history survived replacement")
        if let initialAction, let action = initialAction.action {
            _ = app.sendAction(action, to: initialAction.target, from: initialAction)
        }
        try require(!app.windows.contains { $0.title == single && $0.isVisible }, "stale action reopened old history")
        try mark("late")
        try wait("late old-generation write not attempted") { marked("late-attempted") }
        try require(marked("late-closed"), "old capture still had a reader after replacement")
        try require(try snapshot(chat) == "Server process started.\nModel loaded." && snapshot(embed) == sibling,
                    "late pipe output or replacement contaminated another history")
        let priorPID = menu.ownedListener?.runtime.pid
        try mark("restart")
        try send(item("Restart Chat"), "Restart Chat")
        try wait("same-role Restart retained prior history or PID") {
            guard menu.modelLoaded, let pid = menu.ownedListener?.runtime.pid, pid != priorPID else { return false }
            return try snapshot(chat) == "Server process started.\nModel loading failed."
        }
        defaults.set(false, forKey: "combinedProfile")
        try mark("exit-embed")
        menu.checkHealth()
        try wait("sibling unexpected exit lost its final diagnostic or launch-mode label") {
            menu.checkHealth()
            return try snapshot(embed).hasSuffix("Server cleanup started.\nServer process exited.")
        }
        try require(item(single + "…") == nil && (try snapshot(chat)) == "Server process started.\nModel loading failed." &&
                    !marked("auth-violation"),
                    "mode switch or sibling exit contaminated Chat, or a protected request violated auth")
        print("PASS: both streams, exact categories, privacy, 128 newest lines, read-only inspection, no view requests, stop/exit, failed spawn, sibling and stale-generation isolation; \(tickSample) main run-loop timer turns sampled during flood")
    }

    @MainActor static func run() throws {
        let env = ProcessInfo.processInfo.environment
        if CommandLine.arguments[1] == "direct" { try runDirect(env); return }
        if ["host-port", "lifecycle-ui"].contains(CommandLine.arguments[1]) {
            try runHostPort(env, lifecycleUI: CommandLine.arguments[1] == "lifecycle-ui")
            return
        }
        if CommandLine.arguments[1] == "server-logs" { try runServerLogs(env); return }
        if CommandLine.arguments[1] == "profile-ui" { try runProfileUI(env); return }
        if CommandLine.arguments[1] == "profile-canary" { try runProfileUI(env, canaryOnly: true); return }
        if CommandLine.arguments[1] == "server-memory" { try runProfileUI(env, memory: true); return }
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
            menu.startServer()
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
            let pid = env["FIXTURE_PIDS"]!
            guard menu.titles.contains("External (read-only)  PID: \(pid)  127.0.0.1:\(env["LLAMA_SERVER_PORT"]!) — ready"),
                  !menu.isRunning, !menu.modelLoaded, !item("Stop Server").isEnabled, !item("Restart Server").isEnabled,
                  !item("Unload Model").isEnabled, !item("Start Server").isEnabled,
                  menu.rendered?.items.first(where: { $0.title.hasPrefix("fixture.gguf (") })?.isEnabled == true,
                  menu.rendered?.item(withTitle: "Copy Embeddings Endpoint (/v1)") == nil,
                  menu.rendered?.item(withTitle: "Copy Embeddings Model ID") == nil else {
                throw Failure(message: "verified external PID acquired managed launch/stop or role-copy controls: \(menu.titles)")
            }
            let compact = menu.makeDropdownMenu().items.prefix { !$0.isSeparatorItem }.map(\.title)
            guard compact.first == "Started outside llama-menu · read-only",
                  compact.contains("Generation: 19 tok/s · Input: 64 tok/s"),
                  !compact.contains(where: { $0.hasPrefix("External (read-only)") || $0.hasPrefix("RSS: ") }) else {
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
        // The trigger request can fail mid-connection. A separate connection
        // must now be refused, while the fixture process itself is still alive.
        health = nil
        Task { health = await ProbeClient(baseURL: URL(string: endpoint)!).health() }
        try wait("old endpoint no longer accepts connections") { health == .failed(.refused) }
        try verifyNoCopy(formerAPI, formerModel) // Deliberately before the next inventory poll.
        menu.checkHealth()
        try wait("disabled copy actions after listener disappeared") { !item(api).isEnabled && !item(model).isEnabled }
        if gui {
            try assertNoAuthViolation()
        } else {
            let compact = menu.makeDropdownMenu().items.prefix { !$0.isSeparatorItem }.map(\.title)
            guard compact.filter({ !$0.hasPrefix("Swap:") && !$0.hasPrefix("Pressure:") && $0 != "Try a smaller model" }) ==
                    ["Stopped"],
                  RuntimeID.readLive(pid_t(env["FIXTURE_PIDS"]!)!) != nil,
                  !menu.titles.contains(where: { $0.contains("127.0.0.1:\(env["LLAMA_SERVER_PORT"]!) — ready") }),
                  !item("Stop Server").isEnabled, !item("Restart Server").isEnabled, !item("Unload Model").isEnabled else {
                throw Failure(message: "external listener disappeared but kept a live endpoint or managed claim: \(compact)")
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
        menu.readMacMemory = { .init(swap: 0, pressure: 1) }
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
              let settings = button("Settings…", in: dropdownContent),
              dropdown.frame.height < 520, dropdown.frame.width < 600 else {
            throw Failure(message: "\(target): no compact native dropdown with a Settings button (anchor visible: \(anchorWindow.isVisible), rect: \(primary.visibleRect), popover: \(shownPopover != nil), new visible windows: \(otherVisibleWindows.map(\.frame)))")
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
              let table = controls(content, NSTableView.self).first,
              let browser = button("Open Web Chat", in: content),
              var endpoint = button("Copy API Endpoint (/v1)", in: content),
              var model = button("Copy Advertised Model ID", in: content) else {
            throw Failure(message: "native primary controls missing")
        }
        func visible(_ view: NSView) -> Bool {
            panel.isVisible && view.window === panel && !view.isHiddenOrHasHiddenAncestor && !view.visibleRect.isEmpty
        }
        func sameSurface(allowing modal: NSWindow? = nil) -> Bool {
            [readout, endpoint, model].allSatisfy(visible) && menu.webOpens == 0 &&
                otherVisibleWindows.allSatisfy { $0 === panel || $0 === modal } &&
                (panel === dropdown
                    ? popover.isShown && settingsWindow() == nil && [table, browser, settings].allSatisfy(visible)
                    : settingsWindow() === panel && !popover.isShown)
        }
        func require(_ condition: Bool, _ reason: String) throws {
            if !condition {
                throw Failure(message: "\(target) \(reason); \(menu.failure ?? ""); \n\(readout.string)")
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
            for prefix in [panel === dropdown ? "Generation: " : "Gen: ", "Generated: "] {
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
            let generation = panel === dropdown ? "Generation: " : "Gen: "
            guard let gen = lines.first(where: { $0.hasPrefix(generation) }),
                  let value = Int(gen.dropFirst(generation.count).prefix(while: \.isNumber)),
                  lines.contains(where: { $0.hasPrefix("Generated: \(100 * value) tokens") }),
                  (panel === dropdown
                   ? lines.contains("Chat · Ready · \(target)") && menu.modelLoaded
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
        try require(wait { table.numberOfRows == 1 && cell(0).map(visible) == true } &&
                    sameSurface() && panel.makeFirstResponder(table),
                    "primary panel, model table or focus missing")
        guard let originalCell = cell(0) else { throw Failure(message: "initial model row missing") }
        try require(readout.string.components(separatedBy: "\n").first == "Stopped", "idle dropdown showed more than its stopped status")
        sendKey("\r", code: 36)
        try require(table.selectedRow == -1 && menu.modelLaunches == 0, "Return launched with no selected model")
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        sendKey("\r", code: 36)
        guard let start = button("Start Server", in: content), menu.modelLaunches == 0,
              menu.selectedModel == "fixture.gguf", invoke(start) else { throw Failure(message: "selection or explicit start failed") }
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
        try require(panel.makeFirstResponder(browser) &&
                    wait { table.numberOfRows == 2 && cell(1).map(visible) == true } &&
                    sameSurface() && table.selectedRow == 1 && panel.firstResponder === browser,
                    "automatic model discovery lost focus or selection")
        guard let refreshedCell = cell(1) else { throw Failure(message: "model row missing after rescan") }
        let file = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try file.truncate(atOffset: 2_000_000)
        try file.close()
        try require(panel.makeFirstResponder(table) && wait { refreshedCell.stringValue.contains("(2 MB) ✓") } &&
                    sameSurface() && cell(1) === refreshedCell &&
                    panel.firstResponder === table && table.selectedRow == 1,
                    "a model label change replaced its cell or lost focus")

        menu.holdDetails = true
        try require(panel.makeFirstResponder(browser) && wait { menu.heldDetails != nil } &&
                    sameSurface() && panel.firstResponder === browser && table.selectedRow == 1 &&
                    readout.string.contains("Chat · Ready · \(target)"),
                    "polling did not recheck the current address in place")
        let inventoryCount = menu.inventoryCalls
        menu.checkHealth()
        menu.checkHealth()
        try require(!wait(.default, 1) { menu.inventoryCalls != inventoryCount } &&
                    sameSurface() && panel.firstResponder === browser && table.selectedRow == 1,
                    "overlapping checks started a second poll or reset focus")
        let beforeRelease = menu.completedDetails
        menu.holdDetails = false
        menu.heldDetails?.resume()
        menu.heldDetails = nil
        try require(wait(.default, 2) { menu.completedDetails > beforeRelease }, "held refresh did not complete")

        let readyGate = URL(fileURLWithPath: env["READY_GATE"]!)
        try FileManager.default.removeItem(at: readyGate)
        menu.checkHealth()
        try require(wait(.default, 2) { readout.string.contains("Chat · Starting · \(target)") } &&
                    sameSurface() && panel.firstResponder === browser && table.selectedRow == 1 &&
                    !endpoint.isEnabled && !model.isEnabled,
                    "health check did not render loading or withhold copies at the same address")
        let launches = menu.modelLaunches
        try require(panel.makeFirstResponder(table), "could not focus the disabled model row")
        sendKey("\r", code: 36)
        try require(menu.modelLaunches == launches, "Return dispatched a disabled model launch")
        try Data().write(to: readyGate)
        menu.checkHealth()
        try require(panel.makeFirstResponder(browser) &&
                    wait(.default, 2) { rate() > 0 && endpoint.isEnabled && model.isEnabled } &&
                    sameSurface() && panel.firstResponder === browser && table.selectedRow == 1,
                    "health check did not render recovered readiness without losing focus")

        try require(panel.makeFirstResponder(table), "model list lost keyboard access")
        sendKey("\u{f700}", code: 126)
        try require(table.selectedRow == 0 && menu.modelLaunches == launches, "Up did not select without launching")
        sendKey("\u{f701}", code: 125)
        try require(table.selectedRow == 1 && menu.modelLaunches == launches, "Down did not select without launching")
        sendKey("\u{f700}", code: 126)
        guard let alternateCell = cell(0) else { throw Failure(message: "alternate model cell missing") }
        sendKey("\r", code: 36, repeatKey: true)
        try require(menu.modelLaunches == launches, "autorepeated Return dispatched a model launch")
        let owner = menu.ownedListener?.runtime
        sendKey("\r", code: 36)
        sendKey("\u{3}", code: 76)
        guard let restart = button("Restart Server", in: content), visible(restart), restart.isEnabled,
              let apply = button("Apply Model", in: content), visible(apply), apply.isEnabled,
              menu.modelLaunches == launches, menu.selectedModel == "alternate.gguf", refreshedCell.stringValue.hasSuffix(" ✓") else {
            throw Failure(message: "keyboard selection launched or lost Apply Model or Restart Server")
        }
        apply.performClick(nil)
        try require(menu.modelLaunches == launches + 1 &&
                    wait { rate() > 0 && menu.ownedListener?.runtime != owner } &&
                    sameSurface() && panel.firstResponder === table && table.selectedRow == 0 &&
                    cell(0) === alternateCell && alternateCell.stringValue.hasSuffix(" ✓") &&
                    cell(1) === refreshedCell && !refreshedCell.stringValue.hasSuffix(" ✓"),
                    "explicit switch did not retain surface, cells and selection")
        let clicked = table.rect(ofRow: 1)
        let point = table.convert(NSPoint(x: clicked.midX, y: clicked.midY), to: nil)
        func mouseEvent(_ type: NSEvent.EventType) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: dropdown.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        table.mouseDown(with: mouseEvent(.leftMouseDown))
        table.mouseUp(with: mouseEvent(.leftMouseUp))
        try require(menu.modelLaunches == launches + 1 && menu.selectedModel == "fixture.gguf" &&
                    alternateCell.stringValue.hasSuffix(" ✓") && sameSurface() && table.selectedRow == 1 &&
                    panel.firstResponder === table, "model click launched or lost selection")
        print("PASS: \(target) automatic model rescan and non-overlapping health checks; Tab, Up/Down, Return, keypad Enter and click worked on one dropdown")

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
              let settingsEndpoint = button("Copy API Endpoint (/v1)", in: content),
              let settingsModel = button("Copy Advertised Model ID", in: content) else {
            throw Failure(message: "explicit panel lost directly reachable settings or readout controls")
        }
        readout = settingsReadout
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
        guard wait(.default, 7, { readout.string.contains("Metrics: stale") && !readout.string.contains("tok/s") }) else {
            throw Failure(message: "panel kept the previous live rate after HTTP 503: \(readout.string)")
        }
        try Data("404".utf8).write(to: status, options: .atomic)
        try Data(#"{"data":[{"id":"a"},{"id":"b"}]}"#.utf8)
            .write(to: URL(fileURLWithPath: env["MODELS_FILE"]!), options: .atomic)
        guard wait(.default, 7, { readout.string.contains("Metrics: not supported") && !model.isEnabled }),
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
