// llama-menu.swift — menu bar app (build with bash build.sh)

import Cocoa
import Foundation

enum MemoryTelemetry {
    struct ProcessSample {
        let runtime: RuntimeID
        let rss: UInt64
    }

    struct PressureDot {
        let offset: Int
        let color: NSColor
    }

    struct MacSample: Equatable {
        let swap: UInt64?
        private let pressure: Pressure?
        var level: Int32? { pressure?.rawValue }
        var pressureLabel: String? { pressure?.label }

        private enum Pressure: Int32 {
            case normal = 1, warning = 2, critical = 4

            var label: String {
                switch self {
                case .normal: return "Normal"
                case .warning: return "Warning"
                case .critical: return "Critical"
                }
            }

            var color: NSColor {
                switch self {
                case .normal: return .systemGreen
                case .warning: return .systemOrange
                case .critical: return .systemRed
                }
            }
        }

        init(swap: UInt64?, pressure: Int32?) {
            self.swap = swap
            self.pressure = pressure.flatMap(Pressure.init(rawValue:))
        }

        var needsAdvice: Bool { pressure == .warning || pressure == .critical }

        func row(ram: [String]) -> (text: String, dot: PressureDot?)? {
            guard !ram.isEmpty || swap != nil || pressure != nil else { return nil }
            var fields: [String] = []
            if !ram.isEmpty { fields.append("RAM: " + ram.joined(separator: " / ")) }
            if let swap { fields.append("Swap: \(MemoryTelemetry.bytes(swap))") }
            var text = fields.joined(separator: " · ")
            guard let pressure else { return (text, nil) }
            if !text.isEmpty { text += " · " }
            text += "Pressure: "
            let dot = PressureDot(offset: text.utf16.count, color: pressure.color)
            text += "● \(pressure.label)"
            return (text, dot)
        }
    }

    static func readProcess(_ pid: pid_t) -> ProcessSample? {
        var info = proc_taskallinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        // SZOMB is an exited process awaiting collection. Take identity and
        // RSS from the same snapshot, not separate PID-indexed reads.
        guard pid > 0, proc_pidinfo(pid, PROC_PIDTASKALLINFO, 0, &info, size) == size,
              info.pbsd.pbi_pid == UInt32(pid), info.pbsd.pbi_ppid == UInt32(getpid()),
              info.pbsd.pbi_uid == geteuid(), info.pbsd.pbi_status != 5 else { return nil }
        return ProcessSample(runtime: RuntimeID(pid: pid, seconds: info.pbsd.pbi_start_tvsec,
                                                micros: info.pbsd.pbi_start_tvusec),
                             rss: info.ptinfo.pti_resident_size)
    }

    private static func readSysctl<Value>(_ name: String, into value: inout Value) -> Bool {
        let size = MemoryLayout<Value>.size
        var length = size
        return withUnsafeMutableBytes(of: &value) {
            sysctlbyname(name, $0.baseAddress, &length, nil, 0) == 0 && length == size
        }
    }

    static func readMac() -> MacSample {
        var swap = xsw_usage()
        var pressure: Int32 = 0
        return MacSample(swap: readSysctl("vm.swapusage", into: &swap) ? swap.xsu_used : nil,
                         pressure: readSysctl("kern.memorystatus_vm_pressure_level", into: &pressure) ? pressure : nil)
    }

    private static let units = ["KiB", "MiB", "GiB", "TiB", "PiB", "EiB"]

    static func bytes(_ bytes: UInt64) -> String {
        guard bytes >= 1024 else { return "\(bytes) B" }
        let unit = (63 - bytes.leadingZeroBitCount) / 10
        let divisor: UInt64 = 1 << (unit * 10)
        let amount = bytes.isMultiple(of: divisor) ? String(bytes / divisor) :
            String(format: "%.1f", Double(bytes) / Double(divisor))
        return "\(amount) \(units[unit - 1])"
    }
}

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSPopoverDelegate {
    var statusItem: NSStatusItem!
    private var inspection: StatusSurface?
    private var logPanel: NSPanel?
    private var dropdown: StatusSurface?
    private let refreshTrace = RefreshTrace.launch
    private var traceSurface: RefreshTrace.Surface?
    private var traceReadbackPending = false
    private lazy var statusPopover: NSPopover = {
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self
        return popover
    }()
    private typealias ModelFile = (file: String, size: Int64)
    private var modelFiles: (models: [ModelFile], drafts: [ModelFile])?
    private static let advancedTitle = "Advanced Settings"
    private static let metricsTitle = "📊 Metrics"
    @MainActor private final class Managed {
        var generation: UInt64 = 0
        var loadSocket: Observation?
        var pastStartup = false
        var currentFailure: Failure?
        var pressureTimeout = false
        var child: OwnedChild?
        var memoryIdentity: RuntimeID?
        var rss: UInt64?
        var log: (title: String, history: ServerLogHistory)?
        var plan: LaunchPlan?
        var model = ""
        var health: Health?
        var observation = MenuObservation()
        var polling: Task<Void, Never>?
        var proof: (ObservationSelection, Result<String, ProbeError>)?
        var retryRole: ObservationSelection?
        var canRetryRole: Bool {
            guard child?.stopping == false, showingRoleBlocker, case .failure(let error) = proof?.1 else { return false }
            switch error {
            case .timeout, .offline, .refused, .http(408), .http(429), .http(500...599),
                 .allocation(408), .allocation(429), .allocation(500...599): return true
            default: return false
            }
        }
        var rows: [String] = []
        var error: String? { didSet { startupTimedOut = false } }
        var startupTimedOut = false
        // A cached role rejection still gates readiness and replacement. It
        // isn't the result of a subsequent health probe or loading phase.
        var showingRoleBlocker = false
        var visibleError: String? {
            guard child?.stopping == false, !showingRoleBlocker else { return error }
            if let failure = currentFailure, failure.stage == .health,
               case .failed(let probe) = health, probe.message == failure.reason {
                return failure.summary
            }
            if case .failure = proof?.1 { return nil }
            // The timeout still gates replacement, but its probe is not live.
            if startupTimedOut, let plan {
                if health == .loading { return nil }
                return "\(plan.role.title) · \(plan.endpoint): not ready (\(health?.message ?? "no verified listener"))"
            }
            return error
        }
        var exitUnverified = false
        var traceInFlight: Int?
        var traceDisplayedPoll: Int?
    }

    // One in-memory snapshot per role, independent of the slot it ran in.
    private struct Failure {
        let launch: UInt64
        let time = Date()
        let role: ServerRole
        let port: UInt16
        let memory: MemoryTelemetry.MacSample
        enum Stage: String { case startup = "Startup", server = "Server", health = "Health", role = "API" }
        let stage: Stage
        var reason: String
        var advice: String

        var summary: String { "\(role.title) · \(stage.rawValue): \(reason) · \(advice)" }
        var report: String {
            var lines = [summary, ISO8601DateFormatter().string(from: time), "Port: \(port)"]
            if let label = memory.pressureLabel { lines.append("System pressure: \(label)") }
            if let swap = memory.swap { lines.append("System swap used: \(MemoryTelemetry.bytes(swap))") }
            return lines.joined(separator: "\n")
        }
    }
    private var lastFailure: [ServerRole: Failure] = [:]

    private func recordProbe(_ error: ProbeError, stage: Failure.Stage, server: Managed, plan: LaunchPlan) {
        let advice: String
        switch error {
        case .allocation: advice = "Try a smaller model"
        case .http: advice = "Check Server Log"
        case .authentication: advice = "Check API key"
        case .unsupported: advice = "Check server support"
        case .timeout, .offline, .refused, .invalidPayload: advice = "Check Server Log"
        default: return
        }
        if stage == .health, let prior = server.currentFailure, prior.stage == stage, prior.reason == error.message { return }
        let record = Failure(launch: server.generation, role: plan.role, port: plan.endpoint.port,
                             memory: failureMemory(), stage: stage, reason: error.message, advice: advice)
        server.currentFailure = record
        lastFailure[plan.role] = record
    }

    private func recordExit(_ server: Managed, plan: LaunchPlan) -> String {
        let role = plan.role, launch = server.generation
        let failure = Failure(launch: launch, role: role, port: plan.endpoint.port, memory: failureMemory(),
                              stage: server.pastStartup ? .server : .startup,
                              reason: "exited on port \(plan.endpoint.port)", advice: "Check Server Log")
        // Keep the probe snapshot unless drained startup output confirms a cause.
        let summary: String
        if let prior = server.currentFailure, prior.launch == launch {
            summary = "\(role.title) · exited · \(prior.stage.rawValue): \(prior.reason)"
        } else {
            lastFailure[role] = failure
            summary = failure.summary
        }
        if !server.pastStartup {
            server.log?.history.afterExit { [weak self, weak server] event in
                DispatchQueue.main.async { [weak self, weak server] in
                    guard let self, let server, server.generation == launch,
                          self.lastFailure[role]?.launch == launch else { return }
                    var record = failure
                    if event == .allocationFailed {
                        record.reason = "allocation failed"
                        record.advice = "Try a smaller model"
                    } else {
                        record.reason = "model load failed"
                        record.advice = "Check model file"
                    }
                    self.lastFailure[role] = record
                    if server.error == summary { server.error = record.summary }
                    self.updateMenu()
                }
            }
        }
        return summary
    }

    private func failureMemory() -> MemoryTelemetry.MacSample {
        let sample = readMacMemory()
        protection.invalidateInterruptedWindows(sample.level, at: uptime)
        return sample
    }

    private let primary = Managed()
    private let embeddings = Managed()
    private var macMemory = MemoryTelemetry.MacSample(swap: nil, pressure: nil)
    #if MENU_TEST
    var readProcessMemory = MemoryTelemetry.readProcess
    var readMacMemory = MemoryTelemetry.readMac
    #else
    private let readProcessMemory = MemoryTelemetry.readProcess
    private let readMacMemory = MemoryTelemetry.readMac
    #endif
    private var child: OwnedChild? { primary.child }
    private var changing = false
    private var externalRows: [Observation] = []
    private var ownedRows: [String] { primary.rows }
    private var preflight: Task<Void, Never>?
    private var pairIssue: String?
    private var protection = MemoryProtection()
    private var memoryNotice: String?
    private var generation: UInt64 = 0
    private var pendingPair: Task<Void, Never>?
    private var checkingLoad = false
    private var protectionEnabled: Bool { preferences.bool(forKey: "memoryProtection") }
    private let clockOrigin = ContinuousClock.now
    #if MENU_TEST
    private var testTime: Double?
    var testFastStartup = false
    var testStartupTimedOut: Bool { primary.polling == nil && primary.startupTimedOut && primary.error != nil }
    var testCheckingLoad: Bool { checkingLoad }
    var testStoppingChat: Bool { primary.child?.stopping == true }
    func testPressureTick(at time: Double) {
        testTime = time
        sampleProtection()
    }
    #endif
    private var uptime: Double {
        #if MENU_TEST
        if let testTime { return testTime }
        #endif
        let elapsed = clockOrigin.duration(to: .now).components
        return Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
    }
    private(set) var selectedModel = "" // Single selection; primary.model belongs to the child.
    var isRunning: Bool { child != nil }
    private var lastHealth: Health? { primary.health }
    var modelLoaded: Bool { isRunning && lastHealth == .ready }
    var lastActivity: Date = Date()
    var customFlags: [String] = []

    var settings: GUISettings
    private let preferences: UserDefaults
    private let clipboard: (String) -> Void
    private let gatewayClock: () -> UInt64

    init(preferences: UserDefaults = .standard, gatewayClock: @escaping () -> UInt64 = GatewayPublication.uptime,
         clipboard: @escaping (String) -> Void = { value in
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }) {
        self.preferences = preferences
        self.clipboard = clipboard
        self.gatewayClock = gatewayClock
        settings = GUISettings.load(from: preferences)
        super.init()
    }
    var useSpeculative: Bool = false
    var draftModel: String = ""

    private var observation: MenuObservation { primary.observation }
    private var idleLayout: Bool {
        !isRunning && embeddings.child == nil && !changing && observation.choice.selection == nil
    }
    private var combined: Bool { preferences.bool(forKey: "combinedProfile") }
    // Selection is next-launch intent. A retained, unchanged Chat child
    // also belongs to the pair, even after its sibling exits.
    private var pairedPrimary = false
    private var livePair: Bool { pairedPrimary || embeddings.child != nil }
    private var pairControls: Bool { combined || livePair }
    private var primaryPortTitle: String { combined ? "Chat Port" : "Server Port" }
    private var chatModel: String { preferences.string(forKey: "chatModel") ?? "" }
    private var embeddingsModel: String { preferences.string(forKey: "embeddingsModel") ?? "" }
    private static let defaultEmbeddingsPort: UInt16 = 8081
    private var embeddingsPortText: String {
        preferences.string(forKey: "embeddingsPort") ?? String(Self.defaultEmbeddingsPort)
    }
    private var roleChoice: RoleChoice {
        preferences.string(forKey: "serverRole").flatMap(RoleChoice.init(rawValue:)) ?? .auto
    }

    var launchEnvironment = LaunchEnvironment()
    var modelsDir: String { launchEnvironment.modelsDirectory }
    private var ownedEndpoint: Bind? { primary.plan?.endpoint }
    private var appliedSettings: GUISettings?
    private var ownedCredential: BackendKey? { primary.plan?.credential }
    private var configuredEndpoint: Result<(endpoint: Bind, hostSource: String, portSource: String), Error> {
        Result { try LaunchCore.guiEndpoint(settings, custom: customFlags, environment: launchEnvironment) }
    }
    private var fallbackTarget: Bind? { ownedEndpoint ?? (try? configuredEndpoint.get().endpoint) }
    var serverURL: String? { fallbackTarget?.directURL?.absoluteString }

    private func settingsForLaunch(applyPending: Bool) -> GUISettings {
        var staged = settings
        if !applyPending, let appliedSettings { staged.useEndpointPreferences(from: appliedSettings) }
        return staged
    }

    // ─── SCAN ────────────────────────────────────────────────────────────────────

    private func scanModelFiles() -> (models: [ModelFile], drafts: [ModelFile]) {
        let fm = FileManager.default
        let directory = modelsDir
        var models: [ModelFile] = [], drafts: [ModelFile] = []
        for file in (try? fm.contentsOfDirectory(atPath: directory)) ?? [] {
            guard file == LaunchCore.defaultDraft || (file.hasSuffix(".gguf") && !file.hasPrefix(".cache")),
                  let size = (try? fm.attributesOfItem(atPath: "\(directory)/\(file)"))?[.size] as? Int64 else { continue }
            if file == LaunchCore.defaultDraft { drafts.append((file, size)) }
            else { models.append((file, size)) }
        }
        models.sort { $0.file < $1.file }
        return (models, drafts)
    }

    @discardableResult private func refreshModels() -> Bool {
        let files = scanModelFiles()
        if let modelFiles, modelFiles.models.elementsEqual(files.models, by: ==),
           modelFiles.drafts.elementsEqual(files.drafts, by: ==) { return false }
        modelFiles = files
        if !files.models.contains(where: { $0.file == selectedModel }) { selectedModel = "" }
        return true
    }

    func formatSize(_ bytes: Int64) -> String {
        let gb = Double(bytes) / 1_000_000_000
        if gb >= 1 { return String(format: "%.1f GB", gb) }
        let mb = Double(bytes) / 1_000_000
        return String(format: "%.0f MB", mb)
    }

    func ctx(_ v: Int) -> String { v >= 1024 ? "\(v/1024)K" : "\(v)" }

    private var tuningModel: String { combined ? chatModel : selectedModel }
    private var modelTuningEditable: Bool { !tuningModel.isEmpty && customFlags.isEmpty }

    private func loadedModelTuning(for model: String) -> ModelTuning {
        GUISettings.load(for: launchEnvironment.modelPath(model), defaults: preferences).modelTuning()
    }

    private func displayedModelTuning() -> ModelTuning {
        guard modelTuningEditable else { return settings.modelTuning() }
        return loadedModelTuning(for: tuningModel)
    }

    private func saveModelTuning(_ tuning: ModelTuning) {
        guard modelTuningEditable, let tuning = tuning.validated else { return }
        GUISettings.saveModelTuning(tuning, for: launchEnvironment.modelPath(tuningModel), defaults: preferences)
        settings.applyModelTuning(tuning)
        updateMenu()
    }

    // ─── LIFECYCLE ───────────────────────────────────────────────────────────────

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "🤖"
        statusItem.button?.font = NSFont.systemFont(ofSize: 14)
        statusItem.button?.setAccessibilityLabel("llama-menu")
        statusItem.button?.target = self
        statusItem.button?.action = #selector(toggleDropdown)
        checkHealth()
        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.statusPopover.isShown || self.inspection?.panel?.isVisible == true {
                    if self.refreshModels() { self.updateMenu() }
                }
                self.checkHealth(origin: .timer)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        let memoryTimer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sampleProtection() }
        }
        RunLoop.main.add(memoryTimer, forMode: .common)
    }

    // ─── MENU ────────────────────────────────────────────────────────────────────

    @objc func updateMenu() {
        let visibleDropdown = dropdown != nil && statusPopover.isShown ? dropdown : nil
        let visibleInspection = inspection?.panel?.isVisible == true ? inspection : nil
        guard visibleDropdown != nil || visibleInspection != nil else { return }
        let status = chatStatus
        if let visibleDropdown {
            updateDropdown(visibleDropdown, chatStatus: status)
        }
        visibleInspection?.update(from: makeMenu(), chatStatus: status)
    }

    private var chatStatus: String? {
        guard child != nil || embeddings.child != nil else { return nil }
        guard serverURL != nil else { return "Web chat: no valid address configured" }
        if primary.plan?.role == .embeddings { return "Web chat: Embeddings only — no chat server" }
        if child == nil, embeddings.child != nil { return "Web chat: Embeddings only — no chat server" }
        guard let child else { return nil }
        // The managed Chat readout already shows the address used by Open Web Chat.
        if child.stopping { return nil }
        switch lastHealth {
        case .ready:
            return observation.choice.selection?.ownedEndpoint == ownedEndpoint
                ? nil : "Web chat: listener not uniquely verified"
        case nil, .loading, .failed(.backendAuthenticationNotVerified):
            return pairControls ? "Web chat: waiting for Chat readiness" : nil
        case .failed: return pairControls ? "Web chat: Chat is not ready" : nil
        }
    }

    private func updateDropdown(_ surface: StatusSurface, chatStatus: String?) {
        var size = StatusSurface.compactSize
        // Keep both roles' compact measurement highlights visible without scrolling.
        if pairControls { size.height = combined ? 494 : 624 }
        let capture = refreshTrace?.canCapturePresentation == true
        surface.update(from: makeMenu(compact: true, traceRows: capture), chatStatus: chatStatus, traceRows: capture)
        if idleLayout { size.height = surface.fittedIdleHeight(limit: size.height) }
        if statusPopover.contentSize != size { statusPopover.contentSize = size }
        if capture { queueTraceReadback() }
    }

    @objc private func toggleDropdown() {
        if statusPopover.isShown {
            statusPopover.close()
            return
        }
        guard let button = statusItem.button, let anchor = button.window else { return }
        let surface: StatusSurface
        if let dropdown {
            surface = dropdown
        } else {
            surface = StatusSurface(target: self, isInspection: false)
            dropdown = surface
            let controller = DropdownController()
            controller.popover = statusPopover
            controller.view = surface.content
            statusPopover.contentViewController = controller
        }
        refreshModels()
        updateDropdown(surface, chatStatus: chatStatus)
        statusPopover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        if statusPopover.isShown {
            if let refreshTrace {
                let ids = traceSurface ?? .init(popover: refreshTrace.nextID(), view: refreshTrace.nextID())
                traceSurface = ids
                refreshTrace.record(.shown(surface: ids, state: .open))
                queueTraceReadback()
            }
            NotificationCenter.default.addObserver(self, selector: #selector(dropdownAnchorWillClose(_:)),
                                                   name: NSWindow.willCloseNotification, object: anchor)
            surface.focusModels()
        }
    }

    @objc private func dropdownAnchorWillClose(_ notification: Notification) {
        statusPopover.close()
    }

    func popoverDidClose(_ notification: Notification) {
        NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
        if let refreshTrace, let traceSurface {
            refreshTrace.record(.shown(surface: traceSurface, state: .closed))
            traceReadback(.publication)
        }
    }

    private func queueTraceReadback() {
        guard refreshTrace?.active == true, !traceReadbackPending else { return }
        traceReadbackPending = true
        // Observe a later run-loop turn; neither this nor the close readback
        // requests a layout/display pass or feeds into polling.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(150)) { [weak self] in
            guard let self else { return }
            self.traceReadbackPending = false
            self.traceReadback(.cooldown)
        }
    }

    private func traceReadback(_ phase: RefreshTrace.Observation) {
        guard let refreshTrace, refreshTrace.active, let traceSurface, let dropdown else { return }
        let visible = statusPopover.isShown
        let primaryRole = primary.plan.map { traceRole($0.role) } ?? (combined ? .chat : .unknown)
        func read(_ server: Managed, _ role: RefreshTrace.Role, _ lane: RefreshTrace.Lane) {
            let (state, decode) = dropdown.decodeViewport(lane: lane, shown: visible)
            refreshTrace.record(.viewport(poll: server.traceDisplayedPoll, surface: traceSurface, lane: lane,
                                          role: role, state: state, decode: decode, observation: phase))
        }
        if combined || primary.plan != nil || externalRows.isEmpty { read(primary, primaryRole, .primary) }
        if pairControls || embeddings.error != nil {
            read(embeddings, .embeddings, .secondary)
        }
        if !externalRows.isEmpty { read(primary, .external, .external) }
    }

    func popoverShouldClose(_ popover: NSPopover) -> Bool {
        // Let the status button's own action close it. If the transient
        // popover consumes this as an outside click first, mouse-up reopens it.
        guard let event = NSApp.currentEvent,
              event.type == .leftMouseDown || event.type == .leftMouseUp,
              let button = statusItem.button, let window = button.window else { return true }
        let point = event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
        return !button.bounds.contains(button.convert(window.convertPoint(fromScreen: point), from: nil))
    }

    @objc private func openInspection() {
        statusPopover.close()
        let surface = inspection ?? StatusSurface(target: self, isInspection: true)
        inspection = surface
        refreshModels()
        surface.update(from: makeMenu(), chatStatus: chatStatus)
        if NSApp.isRunning { NSApp.activate() }
        surface.panel?.makeKeyAndOrderFront(nil)
        surface.focusModels()
    }

    func applicationDidResignActive(_ notification: Notification) {
        if dropdown != nil { statusPopover.close() }
        inspection?.dismissUnlessEditing()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === inspection?.more.menu else { return }
        let advanced = makeAdvancedMenu(configured: configuredEndpoint, metrics: nil, drafts: modelFiles?.drafts ?? [])
        let actions = advanced.items.filter { item in
            if let submenu = item.submenu {
                return submenu.title != primaryPortTitle && !StatusSurface.directGroups.contains(submenu.title)
            }
            return item.action != nil && item.action != #selector(revertModelTuning)
        }
        advanced.removeAllItems()
        menu.items = [NSMenuItem(title: StatusSurface.moreTitle, action: nil, keyEquivalent: "")] + actions + logItems()
    }

    private func logItems() -> [NSMenuItem] {
        let failures = [ServerRole.chat, .embeddings].compactMap { role -> NSMenuItem? in
            guard let record = lastFailure[role] else { return nil }
            let item = NSMenuItem(title: "Copy Last Failure · " + role.title,
                                  action: #selector(copyFailure(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = record
            return item
        }
        return failures + [primary.log, embeddings.log].compactMap { log in
            guard let log else { return nil }
            let item = NSMenuItem(title: log.title + "…", action: #selector(openServerLog(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = log.history.id
            return item
        }
    }

    @objc private func copyFailure(_ item: NSMenuItem) {
        guard let record = item.representedObject as? Failure else { return }
        clipboard(record.report)
    }

    @objc private func openServerLog(_ item: NSMenuItem) {
        guard let id = item.representedObject as? UUID,
              let log = [primary.log, embeddings.log].compactMap({ $0 }).first(where: { $0.history.id == id }) else { return }
        let panel: NSPanel
        if let logPanel {
            panel = logPanel
        } else {
            panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 460, height: 260),
                            styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
                            backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            panel.hidesOnDeactivate = false
            panel.subtitle = "Read-only snapshot · Reopen to update"
            panel.center()
            let scroll = NSTextView.scrollableTextView()
            scroll.hasVerticalScroller = true
            if let text = scroll.documentView as? NSTextView {
                text.isEditable = false
                text.isRichText = false
                text.isSelectable = false
                text.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
                text.textContainerInset = NSSize(width: 8, height: 8)
                text.setAccessibilityLabel("Managed server log snapshot")
            }
            panel.contentView = scroll
            logPanel = panel
        }
        panel.title = log.title
        if let scroll = panel.contentView as? NSScrollView, let text = scroll.documentView as? NSTextView {
            text.string = log.history.snapshot()
            text.scrollToEndOfDocument(nil)
        }
        panel.orderFront(nil)
    }

    @objc private func chooseInspectionSetting(_ control: NSSegmentedControl) {
        guard let item = inspection?.settingItem(for: control), let action = item.action else { return }
        NSApp.sendAction(action, to: item.target, from: item)
    }

    private func dispatch(_ item: NSMenuItem) {
        guard item.isEnabled, let action = item.action else { return }
        NSApp.sendAction(action, to: item.target, from: item)
    }

    private var canReplace: Bool {
        !changing && (!isRunning || (child?.stopping == false && (modelLoaded || primary.error != nil)))
    }

    func makeDropdownMenu() -> NSMenu { makeMenu(compact: true) }

    func makeMenu() -> NSMenu { makeMenu(compact: false) }

    private func makeMenu(compact: Bool, traceRows: Bool = false) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let files = modelFiles ?? scanModelFiles()
        let configured = configuredEndpoint
        let next = try? configured.get()
        let hasTarget = !customFlags.isEmpty || files.models.contains { $0.file == selectedModel }
        // Inventory and endpoint previews are readouts. Only the attempt can
        // check the saved endpoint and current bind/ownership evidence.
        let canLaunch = hasTarget && canReplace
        let metrics = observation.metrics()
        let primaryRole = primary.plan?.role
        let advancedMetrics = !compact && isRunning ? measurementDisplay(metrics, role: primaryRole) : nil
        let showEmbeddings = (pairControls && primaryRole != .embeddings) || embeddings.child != nil || embeddings.error != nil
        let stoppedPair = pairControls && !isRunning && embeddings.child == nil &&
            !primary.exitUnverified && !embeddings.exitUnverified
        // Only the current unique selection earns an external identity. Other
        // sockets can establish a conflict, never ownership or a probe target.
        let inspecting = !isRunning && !changing && !externalRows.isEmpty
        let selection = inspecting ? observation.choice.selection : nil
        func addStatus(_ title: String) {
            menu.addItem(withTitle: title, action: nil, keyEquivalent: "").isEnabled = false
        }
        func idlePrimary() {
            if stoppedPair && !changing { addStatus("Chat + Embeddings · Stopped") }
            else if pairControls && !changing && !primary.exitUnverified { addStatus("Chat · Stopped") }
            if changing && embeddings.child?.stopping != true { addStatus("Checking endpoint...") }
            if case .failure(let error) = configured { addStatus(error.localizedDescription) }
            else if !changing && !pairControls && !primary.exitUnverified && selection == nil {
                addStatus(compact ? "Stopped" : "○ Stopped")
            }
            if let error = primary.visibleError { addStatus(error) }
        }
        func idleEmbeddings() {
            if !stoppedPair && pairControls && !changing && !embeddings.exitUnverified { addStatus("Embeddings · Stopped") }
            if let error = embeddings.visibleError { addStatus(error) }
        }
        if compact {
            func addDecode(_ value: Int, lane: RefreshTrace.Lane) {
                let row = menu.addItem(withTitle: "\(Self.decodeLabel)\(value)", action: nil, keyEquivalent: "")
                row.isEnabled = false
                if traceRows { row.representedObject = TraceDecode(lane: lane, value: value) }
            }
            if isRunning {
                addCompactRole(primaryRole ?? .chat, server: primary, metrics: metrics, add: addStatus) {
                    addDecode($0, lane: .primary)
                }
            } else { idlePrimary() }
            if showEmbeddings {
                if embeddings.child != nil {
                    addCompactRole(.embeddings, server: embeddings, metrics: embeddings.observation.metrics(), add: addStatus) {
                        addDecode($0, lane: .secondary)
                    }
                } else { idleEmbeddings() }
            }
            if let selection {
                addStatus("Started outside llama-menu · read-only")
                let state = observation.health.map { Self.compactState($0, stopping: false) } ?? "Status unknown"
                addStatus("Endpoint: \(selection.observation.address) · \(state)")
                addExternalTelemetry(metrics, to: menu) { addDecode($0, lane: .external) }
            } else if inspecting && observation.choice == .ambiguous { addStatus("Multiple or overlapping listeners") }
            var ram: [String] = []
            func appendRAM(_ server: Managed) {
                guard let child = server.child, !child.stopping, let plan = server.plan, let rss = server.rss else { return }
                let prefix = showEmbeddings ? (plan.role == .embeddings ? "Emb " : "Chat ") : ""
                ram.append(prefix + MemoryTelemetry.bytes(rss))
            }
            appendRAM(primary)
            if showEmbeddings { appendRAM(embeddings) }
            if let row = macMemory.row(ram: ram) {
                let item = menu.addItem(withTitle: row.text, action: nil, keyEquivalent: "")
                item.isEnabled = false
                if let dot = row.dot { item.representedObject = dot }
                if macMemory.needsAdvice { addStatus("Try a smaller model") }
            }
        } else {
            if let child, let plan = primary.plan {
                let activity = idleText(primary, metrics: metrics)
                let state = inspectionState(primary, child: child, plan: plan)
                addStatus("This app  \(plan.role.title) · PID: \(child.pid)  \(plan.endpoint)\(activity) — \(state)")
                if let model = displayedModel(primary) { addStatus("\(plan.role.title) · Model: \(model)") }
                if ownedCredential != nil && modelLoaded { addStatus("Auth: authenticated backend") }
                if let error = primary.visibleError { addStatus(error) }
                for line in inspectionMetrics(primary) { addStatus(line) }
            } else { idlePrimary() }
            for title in ownedRows { addStatus(title) }
            if showEmbeddings {
                if let plan = embeddings.plan, let child = embeddings.child {
                    if let error = embeddings.visibleError { addStatus(error) }
                    let state = inspectionState(embeddings, child: child, plan: plan)
                    addStatus("Embeddings · This app PID: \(child.pid) · \(plan.endpoint) — \(state)")
                    if let model = displayedModel(embeddings) { addStatus("Embeddings · Model: \(model)") }
                    if plan.credential != nil && embeddings.health == .ready {
                        addStatus("Embeddings · Authenticated backend")
                    }
                    for line in inspectionMetrics(embeddings) {
                        addStatus("Embeddings · \(line)")
                    }
                } else { idleEmbeddings() }
            }
            if let selection {
                addStatus(Inventory.Row(observation: selection.observation, health: observation.health).externalTitle)
                addExternalTelemetry(metrics, to: menu)
            } else if inspecting && observation.choice == .ambiguous { addStatus("Multiple or overlapping listeners") }
        }
        if let pairIssue { addStatus(pairIssue) }
        if let memoryNotice, protectionEnabled { addStatus(memoryNotice) }
        menu.addItem(NSMenuItem.separator())

        // Model list with sizes
        for m in files.models {
            let check = (isRunning && modelLoaded && primary.model == m.file) ? " ✓" : ""
            let item = NSMenuItem(title: "\(m.file) (\(formatSize(m.size)))\(check)", action: #selector(selectModel(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = m.file; item.isEnabled = !combined; menu.addItem(item)
        }
        if files.models.isEmpty {
            let i = NSMenuItem(title: "No .gguf files in \(modelsDir)", action: nil, keyEquivalent: "")
            i.isEnabled = false; menu.addItem(i)
        }

        menu.addItem(NSMenuItem.separator())

        if !compact {
            for item in logItems() { menu.addItem(item) }
            let ai = NSMenuItem(title: Self.advancedTitle, action: nil, keyEquivalent: "")
            ai.submenu = makeAdvancedMenu(configured: configured, metrics: advancedMetrics, drafts: files.drafts)
            menu.addItem(ai)
            menu.addItem(NSMenuItem.separator())
        }

        func control(_ title: String, _ action: Selector, _ enabled: Bool, key: String = "") {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            item.target = self
            item.isEnabled = !changing && enabled
        }
        let canStop = child?.stopping == false
        if combined {
            control("Start Pair", #selector(startPair), true, key: "s")
            control("Stop Pair", #selector(stopServer), isRunning || embeddings.child != nil, key: "x")
        } else {
            control("Start Server", #selector(startServer), canLaunch && !isRunning && !livePair, key: "s")
            control("Stop Server", #selector(stopServer), canStop && !livePair, key: "x")
        }
        let web = menu.addItem(withTitle: "Open Web Chat", action: #selector(openWeb), keyEquivalent: "w")
        web.target = self
        web.isEnabled = primaryRole != .embeddings && (!combined || modelLoaded) &&
            (ownedEndpoint ?? next?.endpoint)?.directURL != nil
        if !combined {
            control("Restart Server", #selector(restartServer), canLaunch && isRunning && !livePair, key: "r")
            control("Unload Model", #selector(unload), canStop && !livePair, key: "u")
            if switchingModel { control("Apply Model", #selector(applyModel), canLaunch) }
        }
        if pairControls {
            if !combined {
                control("Apply Single", #selector(applySingle), canLaunch, key: "s")
                control("Stop Pair", #selector(stopServer), isRunning || embeddings.child != nil, key: "x")
            }
            if primaryRole == .embeddings {
                // A Single Embeddings process still occupies the primary slot.
                control("Stop Embeddings", #selector(stopEmbeddings), canStop)
            } else {
                control("Stop Chat", #selector(stopChat), canStop)
                control("Stop Embeddings", #selector(stopEmbeddings), embeddings.child?.stopping == false)
            }
            if combined && primaryRole != .embeddings {
                control("Start Chat", #selector(startServer), !isRunning)
                control("Restart Chat", #selector(restartServer), canStop, key: "r")
                control("Start Embeddings", #selector(startEmbeddings), embeddings.child == nil)
                control("Restart Embeddings", #selector(restartEmbeddings), embeddings.child?.stopping == false)
            }
        }
        for server in [primary, embeddings] where server.canRetryRole {
            guard let role = server.plan?.role else { continue }
            let action = server === primary ? #selector(retryPrimaryRole) : #selector(retryEmbeddingsRole)
            control("Retry \(role.title) Check", action, true)
        }
        menu.addItem(NSMenuItem.separator())
        let gateway = copyAssociation()
        addCopyItem(.apiEndpoint, gateway: gateway, to: menu)
        addCopyItem(.modelID, gateway: gateway, to: menu)
        if pairControls {
            addCopyItem(.apiEndpoint, gateway: nil, to: menu, forEmbeddings: true)
            addCopyItem(.modelID, gateway: nil, to: menu, forEmbeddings: true)
        }
        let q = NSMenuItem(title: "Quit", action: #selector(quitApp), keyEquivalent: "q"); q.target = self; menu.addItem(q)
        return menu
    }

    private func makeAdvancedMenu(configured: Result<(endpoint: Bind, hostSource: String, portSource: String), Error>,
                                  metrics: [String]?, drafts: [ModelFile]) -> NSMenu {
        let next = try? configured.get()
        let displayedTuning = displayedModelTuning()
        let adv = NSMenu(title: Self.advancedTitle)
        adv.autoenablesItems = false
        adv.addItem(toggleItem("Memory Protection", on: protectionEnabled, action: #selector(toggleProtection)))
        adv.addItem(toggleItem("Memory Lock", on: settings.useMlock, action: #selector(tMlock)))
        adv.addItem(toggleItem("High Priority", on: settings.useHighPrio, action: #selector(tPrio)))
        adv.addItem(toggleItem("Flash Attention", on: settings.useFlashAttn, action: #selector(tFA)))
        adv.addItem(NSMenuItem.separator())

        // Context Size submenu
        let ctxMenu = NSMenu(title: "Context Size")
        ctxMenu.autoenablesItems = false
        for val in ModelTuning.contextSizes {
            let item = NSMenuItem(title: "\(ctx(val))" + (displayedTuning.contextSize == val ? " ✓" : ""),
                                  action: #selector(setCtx(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = val; item.isEnabled = modelTuningEditable
            ctxMenu.addItem(item)
        }
        let ctxItem = NSMenuItem(title: "Context: \(ctx(displayedTuning.contextSize))", action: nil, keyEquivalent: "")
        ctxItem.submenu = ctxMenu; ctxItem.isEnabled = modelTuningEditable; adv.addItem(ctxItem)

        // KV Cache
        let kvMenu = NSMenu(title: "KV Cache")
        kvMenu.autoenablesItems = false
        for val in ModelTuning.kvCacheTypes {
            let item = NSMenuItem(title: val.uppercased() + (displayedTuning.kvCacheType == val ? " ✓" : ""),
                                  action: #selector(setKV(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = val; item.isEnabled = modelTuningEditable
            kvMenu.addItem(item)
        }
        let kvItem = NSMenuItem(title: "KV Cache: \(displayedTuning.kvCacheType.uppercased())", action: nil, keyEquivalent: "")
        kvItem.submenu = kvMenu; kvItem.isEnabled = modelTuningEditable; adv.addItem(kvItem)

        // Batch Size
        let batchMenu = NSMenu(title: "Batch Size")
        batchMenu.autoenablesItems = false
        for val in GUISettings.batchSizes {
            let item = NSMenuItem(title: "\(val)" + (displayedTuning.batchSize == val ? " ✓" : ""),
                                  action: #selector(setBatch(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = val; item.isEnabled = modelTuningEditable
            batchMenu.addItem(item)
        }
        let batchItem = NSMenuItem(title: "Batch Size: \(displayedTuning.batchSize)", action: nil, keyEquivalent: "")
        batchItem.submenu = batchMenu; batchItem.isEnabled = modelTuningEditable; adv.addItem(batchItem)

        // Parallel slots preserve llama-server's automatic default unless explicitly set.
        let parallelMenu = NSMenu(title: "Parallel Slots")
        parallelMenu.autoenablesItems = false
        let automatic = NSMenuItem(title: "Automatic (native)" + (displayedTuning.parallelSlots == nil ? " ✓" : ""),
                                   action: #selector(setParallel(_:)), keyEquivalent: "")
        automatic.target = self; automatic.representedObject = "automatic"; automatic.isEnabled = modelTuningEditable
        parallelMenu.addItem(automatic)
        for slots in ModelTuning.parallelChoices {
            let item = NSMenuItem(title: "\(slots) slot\(slots == 1 ? "" : "s")" +
                                  (displayedTuning.parallelSlots == slots ? " ✓" : ""),
                                  action: #selector(setParallel(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = slots; item.isEnabled = modelTuningEditable
            parallelMenu.addItem(item)
        }
        let parallelItem = NSMenuItem(title: "Parallel: \(displayedTuning.parallelSlots.map { "\($0)" } ?? "Automatic (native)")",
                                      action: nil, keyEquivalent: "")
        parallelItem.submenu = parallelMenu; parallelItem.isEnabled = modelTuningEditable; adv.addItem(parallelItem)

        if !modelTuningEditable {
            let hint = !customFlags.isEmpty ? "Custom Flags supersede generated model tuning" :
                "Choose a model before editing model tuning"
            adv.addItem(withTitle: "Model tuning unavailable — \(hint)", action: nil, keyEquivalent: "").isEnabled = false
        }

        let workloadMenu = NSMenu(title: "Workload Presets")
        workloadMenu.autoenablesItems = false
        for preset in WorkloadPreset.allCases {
            let item = NSMenuItem(title: preset.title, action: #selector(setWorkloadPreset(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = preset.rawValue; item.isEnabled = modelTuningEditable
            workloadMenu.addItem(item)
        }
        let workloadItem = NSMenuItem(title: "Workload Presets", action: nil, keyEquivalent: "")
        workloadItem.submenu = workloadMenu; workloadItem.isEnabled = modelTuningEditable
        adv.addItem(workloadItem)
        let revert = NSMenuItem(title: "Revert Model Tuning to Fallback", action: #selector(revertModelTuning), keyEquivalent: "")
        revert.target = self; revert.isEnabled = modelTuningEditable
        adv.addItem(revert)

        func bindMenu(_ name: String, value: String, defaultValue: String, edit: Selector, reset: Selector) -> NSMenu {
            let submenu = NSMenu(title: name)
            submenu.autoenablesItems = false
            submenu.addItem(withTitle: "Edit \(name)…", action: edit, keyEquivalent: "").target = self
            submenu.addItem(withTitle: "Reset \(name) to \(defaultValue)", action: reset, keyEquivalent: "").target = self
            let item = adv.addItem(withTitle: "\(name): \(value)", action: nil, keyEquivalent: "")
            item.submenu = submenu
            return submenu
        }
        func bindNote(_ title: String, in menu: NSMenu) {
            menu.addItem(withTitle: title, action: nil, keyEquivalent: "").isEnabled = false
        }
        let savedHost = (try? LocalBindAddress(settings.serverHost, setting: "Server Host"))?.text ?? "(invalid)"
        let hostMenu = bindMenu("Server Host", value: savedHost, defaultValue: Bind.standard.host,
                                edit: #selector(editServerHost), reset: #selector(resetServerHost))
        let portMenu = bindMenu(primaryPortTitle, value: String(settings.serverPort), defaultValue: String(Bind.standard.port),
                                edit: #selector(editServerPort), reset: #selector(resetServerPort))
        if let next {
            if next.hostSource != "Server Host" {
                bindNote("Next launch host: \(next.endpoint.host) (\(next.hostSource))", in: hostMenu)
            }
            if next.portSource != "Server Port" {
                bindNote("Next launch port: \(next.endpoint.port) (\(next.portSource))", in: portMenu)
            }
            if let ownedEndpoint, ownedEndpoint.host != next.endpoint.host {
                bindNote("Active managed host: \(ownedEndpoint.host) — use Restart Server to apply \(next.endpoint.host)", in: hostMenu)
            }
            if let ownedEndpoint, ownedEndpoint.port != next.endpoint.port {
                bindNote("Active managed port: \(ownedEndpoint.port) — use Restart Server to apply port \(next.endpoint.port)", in: portMenu)
            }
        } else if case .failure(let error) = configured {
            bindNote("Next launch unavailable: \(error.localizedDescription)", in: adv)
        }

        // Speculative decoding
        if !drafts.isEmpty {
            adv.addItem(NSMenuItem.separator())
            let specMenu = NSMenu(title: "Speculative Decoding")
            let specToggle = NSMenuItem(title: "Enable", action: #selector(toggleSpec), keyEquivalent: "")
            specToggle.target = self; specMenu.addItem(specToggle)
            for d in drafts {
                let dItem = NSMenuItem(title: "\(d.file) (\(formatSize(d.size)))", action: #selector(pickDraft(_:)), keyEquivalent: "")
                dItem.target = self; dItem.representedObject = d.file; specMenu.addItem(dItem)
            }
            let specItem = NSMenuItem(title: "Speculative Decoding", action: nil, keyEquivalent: "")
            specItem.submenu = specMenu; adv.addItem(specItem)
        }

        // Sampling presets
        adv.addItem(NSMenuItem.separator())
        let samplingMenu = NSMenu(title: "Sampling Presets")
        for preset in SamplingPreset.allCases {
            let check = (settings.sampling == preset) ? " ✓" : ""
            let item = NSMenuItem(title: preset.rawValue.capitalized + check, action: #selector(setSamplingPreset(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = preset.rawValue; samplingMenu.addItem(item)
        }
        samplingMenu.addItem(NSMenuItem.separator())
        let sampling = settings.sampling.values
        samplingMenu.addItem(NSMenuItem(title: "Temperature: \(sampling.temperature)", action: nil, keyEquivalent: ""))
        samplingMenu.addItem(NSMenuItem(title: "Top-P: \(sampling.topP)", action: nil, keyEquivalent: ""))
        samplingMenu.addItem(NSMenuItem(title: "Min-P: \(sampling.minP)", action: nil, keyEquivalent: ""))
        samplingMenu.addItem(NSMenuItem(title: "Repeat Penalty: \(sampling.repeatPenalty)", action: nil, keyEquivalent: ""))
        let samplingTitle = "Sampling: " + settings.sampling.rawValue.capitalized
        let samplingItem = NSMenuItem(title: samplingTitle, action: nil, keyEquivalent: "")
        samplingItem.submenu = samplingMenu; adv.addItem(samplingItem)

        if let metrics {
            let metricsMenu = NSMenu(title: "Metrics")
            for line in metrics {
                metricsMenu.addItem(withTitle: line, action: nil, keyEquivalent: "").isEnabled = false
            }
            let metricsItem = NSMenuItem(title: Self.metricsTitle, action: nil, keyEquivalent: "")
            metricsItem.submenu = metricsMenu; adv.addItem(metricsItem)
        }

        adv.addItem(NSMenuItem.separator())
        let cf = NSMenuItem(title: "Custom Flags...", action: #selector(customCmd), keyEquivalent: "e"); cf.target = self; adv.addItem(cf)
        cf.isEnabled = !combined && (try? launchEnvironment.backendMode()) == .local
        if !customFlags.isEmpty {
            adv.addItem(withTitle: "Clear Custom Flags", action: #selector(clearCustomFlags), keyEquivalent: "").target = self
        }
        if combined && !customFlags.isEmpty {
            bindNote("Clear Custom Flags in More Settings before starting the pair.", in: adv)
        }
        let rd = NSMenuItem(title: "Reset to Defaults", action: #selector(resetAll), keyEquivalent: ""); rd.target = self; adv.addItem(rd)
        return adv
    }

    func toggleItem(_ t: String, on: Bool, action: Selector) -> NSMenuItem {
        let i = NSMenuItem(title: "\(t): \(on ? "ON" : "OFF")", action: action, keyEquivalent: ""); i.target = self; return i
    }

    // ─── TOGGLES ─────────────────────────────────────────────────────────────────

    @objc private func toggleProtection() {
        setProtection(!protectionEnabled)
        updateMenu()
    }

    private func setProtection(_ enabled: Bool) {
        preferences.set(enabled, forKey: "memoryProtection")
        protection.enabled = enabled
        pendingPair?.cancel()
        pendingPair = nil
        memoryNotice = nil
    }

    private func permits(_ launch: PreparedLaunch) -> Bool {
        guard protectionEnabled else { return true }
        protection.enabled = true
        let level = readMacMemory().level
        if let reason = protection.refusal(level, at: uptime) {
            memoryNotice = "\(launch.plan.role.title) skipped: \(reason) · \(launch.model)"
            updateMenu()
            return false
        }
        memoryNotice = nil
        return true
    }

    @objc func tMlock() { settings.useMlock.toggle(); updateMenu() }
    @objc func tPrio() { settings.useHighPrio.toggle(); updateMenu() }
    @objc func tFA() { settings.useFlashAttn.toggle(); updateMenu() }
    @objc func toggleSpec() { useSpeculative.toggle(); updateMenu() }
    @objc func pickDraft(_ s: NSMenuItem) { if let f = s.representedObject as? String { draftModel = f; updateMenu() } }
    @objc func setCtx(_ s: NSMenuItem) {
        guard let value = s.representedObject as? Int else { return }
        var tuning = displayedModelTuning(); tuning.contextSize = value; saveModelTuning(tuning)
    }
    @objc func setKV(_ s: NSMenuItem) {
        guard let value = s.representedObject as? String else { return }
        var tuning = displayedModelTuning(); tuning.kvCacheType = value; saveModelTuning(tuning)
    }
    @objc func setBatch(_ s: NSMenuItem) {
        guard let value = s.representedObject as? Int else { return }
        var tuning = displayedModelTuning(); tuning.batchSize = value; saveModelTuning(tuning)
    }
    @objc func setParallel(_ s: NSMenuItem) {
        guard modelTuningEditable else { return }
        var tuning = displayedModelTuning()
        if let value = s.representedObject as? Int { tuning.parallelSlots = value }
        else if (s.representedObject as? String) == "automatic" { tuning.parallelSlots = nil }
        saveModelTuning(tuning)
    }
    @objc func setWorkloadPreset(_ s: NSMenuItem) {
        guard let raw = s.representedObject as? String, let preset = WorkloadPreset(rawValue: raw) else { return }
        saveModelTuning(preset.tuning)
    }
    @objc func revertModelTuning() {
        guard modelTuningEditable else { return }
        let modelPath = launchEnvironment.modelPath(tuningModel)
        GUISettings.removeModelTuning(for: modelPath, defaults: preferences)
        settings.applyModelTuning(GUISettings.load(for: modelPath, defaults: preferences).modelTuning())
        updateMenu()
    }
    @objc func setSamplingPreset(_ s: NSMenuItem) {
        if let p = s.representedObject as? String, let preset = SamplingPreset(rawValue: p) { settings.sampling = preset }
        updateMenu()
    }

    @objc private func editServerHost() {
        editBindField("Server Host", value: settings.serverHost, help: "Enter a numeric IP assigned to this Mac.") {
            try settings.selectServerHost($0, defaults: preferences, check: launchEnvironment.bindAddressAvailability)
        }
    }

    @objc private func editServerPort() {
        let title = primaryPortTitle
        editBindField(title, value: String(settings.serverPort), help: "Enter a port from 1 to 65535.") {
            try settings.selectServerPort($0, defaults: preferences, setting: title)
            pairIssue = nil
        }
    }

    @objc private func selectProfile(_ control: NSPopUpButton) {
        pendingPair?.cancel()
        pendingPair = nil
        preferences.set(control.indexOfSelectedItem == 1, forKey: "combinedProfile")
        pairIssue = nil
        updateMenu()
    }

    @objc private func selectSingleRole(_ control: NSPopUpButton) {
        guard let selected = control.selectedItem?.representedObject as? String else { return }
        preferences.set(selected, forKey: "serverRole")
        updateMenu()
    }

    @objc private func selectPairModel(_ control: NSPopUpButton) {
        guard let key = control.identifier?.rawValue else { return }
        preferences.set(control.selectedItem?.representedObject as? String, forKey: key)
        pairIssue = nil
        updateMenu()
    }

    @objc private func editEmbeddingsPort() {
        editBindField("Embeddings Port", value: embeddingsPortText, help: "Enter a port from 1 to 65535.") {
            let port = try Bind.tcpPort($0, setting: "Embeddings Port")
            preferences.set(String(port), forKey: "embeddingsPort")
            pairIssue = nil
        }
    }

    @objc private func resetEmbeddingsPort() {
        preferences.removeObject(forKey: "embeddingsPort")
        pairIssue = nil
        updateMenu()
    }

    @objc private func clearCustomFlags() {
        customFlags = []
        pairIssue = nil
        updateMenu()
    }

    private func editBindField(_ name: String, value: String, help: String, save: (String) throws -> Void) {
        let alert = NSAlert()
        alert.messageText = name
        alert.informativeText = "\(help) \(combined ? "Use Start Pair to apply changes." : "Use Restart Server to apply changes to a running server.")"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.stringValue = value
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        while runAlert(alert) == .alertFirstButtonReturn {
            do {
                try save(field.stringValue)
                updateMenu()
                return
            } catch {
                alert.informativeText = error.localizedDescription
            }
        }
    }

    @objc private func resetServerHost() {
        settings.resetServerHost(defaults: preferences)
        updateMenu()
    }

    @objc private func resetServerPort() {
        settings.resetServerPort(defaults: preferences)
        pairIssue = nil
        updateMenu()
    }

    @objc func resetAll() {
        settings.reset(defaults: preferences)
        setProtection(false)
        for key in ["combinedProfile", "chatModel", "embeddingsModel", "embeddingsPort", "serverRole"] {
            preferences.removeObject(forKey: key)
        }
        pairIssue = nil
        useSpeculative = false; draftModel = ""; customFlags = []
        updateMenu()
    }

    func editorArguments() throws -> [String] {
        var seed = settingsForLaunch(applyPending: false)
        if customFlags.isEmpty && !selectedModel.isEmpty {
            seed.applyModelTuning(loadedModelTuning(for: selectedModel))
        }
        return try LaunchCore.guiArguments(seed, modelPath: launchEnvironment.modelPath(selectedModel),
                                           draftPath: selectedDraft.map(launchEnvironment.modelPath),
                                           custom: customFlags, role: roleChoice, environment: launchEnvironment)
    }

    @objc func customCmd() {
        guard !combined else { return }
        let seed: [String]
        do { seed = try editorArguments() }
        catch { sa("Invalid launch endpoint", error.localizedDescription); return }
        let a = NSAlert(); a.messageText = "Custom Flags"
        a.informativeText = "Enter replacement arguments, including -m path. Omit --host or --port to use the corresponding environment override or Server Host/Port setting. Quote paths containing spaces."
        let i = NSTextField(frame: NSRect(x:0,y:0,width:500,height:60))
        i.stringValue = ArgumentText.render(seed)
        a.accessoryView = i; a.addButton(withTitle: "Start"); a.addButton(withTitle: "Cancel")
        if runAlert(a) == .alertFirstButtonReturn {
            do {
                launch(model: selectedModel, flags: try ArgumentText.parse(i.stringValue), applyPending: false)
            } catch { sa("Invalid flags", error.localizedDescription) }
        }
    }

    // ─── MODEL SWITCHING ─────────────────────────────────────────────────────────

    @objc func selectModel(_ s: NSMenuItem) {
        guard !combined, let f = s.representedObject as? String else { return }
        selectedModel = f
        updateMenu()
    }

    private var switchingModel: Bool {
        !pairControls && isRunning && customFlags.isEmpty && !selectedModel.isEmpty && selectedModel != primary.model
    }

    @objc func applyModel() {
        guard switchingModel, let endpoint = ownedEndpoint else { return }
        launch(model: selectedModel, flags: [], applyPending: false, keeping: endpoint)
    }

    // ─── SERVER CONTROL ─────────────────────────────────────────────────────────

    var selectedDraft: String? { useSpeculative && !draftModel.isEmpty ? draftModel : nil }

    @objc func startServer() {
        guard !isRunning, combined || !livePair else { return }
        if combined { applyPair(.chat) }
        else { launch(model: selectedModel, flags: customFlags, applyPending: true) }
    }

    @objc func restartServer() {
        guard isRunning, combined || !livePair else { return }
        if combined { applyPair(.chat) }
        else { launch(model: selectedModel, flags: customFlags, applyPending: true) }
    }

    @objc private func applySingle() {
        guard !combined, livePair else { return }
        launch(model: selectedModel, flags: customFlags, applyPending: true)
    }
    @objc private func stopChat() {
        guard primary.plan?.role == .chat else { return }
        stop([primary]) { _ in }
    }
    @objc private func startPair() { applyPair(nil) }
    @objc private func startEmbeddings() {
        if embeddings.child == nil { applyPair(.embeddings) }
    }
    @objc private func restartEmbeddings() {
        if embeddings.child != nil { applyPair(.embeddings) }
    }
    @objc private func stopEmbeddings() {
        stop([primary.plan?.role == .embeddings ? primary : embeddings]) { _ in }
    }

    private struct BindConflict: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    private struct PreparedLaunch {
        let plan: LaunchPlan
        let settings: GUISettings
        let model: String
        let flags: [String]
        var keepsEndpoint = false
        let paired: Bool

        var bindRemedy: String {
            let port = paired ? (plan.role == .chat ? "Chat Port" : "Embeddings Port") : "Server Port"
            let settings = " In Settings & Inspection, choose an assigned Server Host and a free \(port), or correct the corresponding override if set."
            return settings + (keepsEndpoint ? " Use Restart Server to apply the new endpoint." : " Then retry.")
        }
    }

    // Single Embeddings owns the future Chat slot. Both pair starts depend
    // on its exit. A vanished slot alone is not evidence of a successful wait.
    private func vacateSingleEmbeddings(_ original: OwnedChild) async throws {
        if primary.child === original {
            let verified = await withCheckedContinuation { continuation in
                stopOwned(primary) { continuation.resume(returning: $0) }
            }
            if !verified { throw LaunchFailure("Pair skipped: Embeddings exit not verified") }
        }
        guard original.reaped, primary.child == nil else {
            throw LaunchFailure("Pair skipped: Embeddings exit not verified")
        }
    }

    private func applyPair(_ only: ServerRole?) {
        guard combined, !changing, only == nil || primary.plan?.role != .embeddings else { return }
        pendingPair?.cancel()
        pendingPair = nil
        guard customFlags.isEmpty else {
            pairIssue = "Clear Custom Flags or switch to Single Server."
            updateMenu()
            return
        }
        let chat = chatModel, embed = embeddingsModel, port = embeddingsPortText
        let singleEmbeddings = primary.plan?.role == .embeddings ? primary.child : nil
        var chatSettings = settings
        let embedSettings = settings, environment = launchEnvironment, draft = selectedDraft
        if only != .embeddings, !chat.isEmpty { chatSettings.applyModelTuning(loadedModelTuning(for: chat)) }
        let stagedChat = chatSettings
        pairIssue = nil
        changing = true
        updateMenu()
        preflight = Task {
            let plans = await Task.detached { Result {
                guard only != nil || (!chat.isEmpty && !embed.isEmpty) else {
                    throw LaunchFailure("Select both a Chat Model and an Embeddings Model in Settings & Inspection.")
                }
                func prepare(_ role: ServerRole, _ model: String, _ settings: GUISettings) throws -> PreparedLaunch {
                    guard !model.isEmpty else {
                        throw LaunchFailure("Select a \(role.title) Model in Settings & Inspection.")
                    }
                    do {
                        let portOverride = role == .embeddings ? try Bind.tcpPort(port, setting: "Embeddings Port") : nil
                        let plan = try LaunchCore.plan(.gui(settings), model: model, draft: role == .chat ? draft : nil,
                                                       role: role == .chat ? .chat : .embeddings,
                                                       portOverride: portOverride, environment: environment)
                        return PreparedLaunch(plan: plan, settings: settings, model: model, flags: [], paired: true)
                    } catch { throw LaunchFailure("\(role.title) · \(Self.launchMessage(error))") }
                }
                let chatPlan = only == .embeddings ? nil : try prepare(.chat, chat, stagedChat)
                let embedPlan = only == .chat ? nil : try prepare(.embeddings, embed, embedSettings)
                // Check saved port inequality without planning the retained role.
                let chatPort = try chatPlan?.plan.endpoint.port
                    ?? environment.env["LLAMA_SERVER_PORT"].map { try Bind.tcpPort($0, setting: "LLAMA_SERVER_PORT") }
                    ?? stagedChat.serverPort
                let embedPort = try embedPlan?.plan.endpoint.port ?? Bind.tcpPort(port, setting: "Embeddings Port")
                guard chatPort != embedPort else {
                    throw LaunchFailure("Chat and Embeddings must use different ports.")
                }
                return (chatPlan, embedPlan)
            }}.value
            guard !Task.isCancelled else { return }
            do {
                let (chatPlan, embedPlan) = try plans.get()
                func checkBind(_ prepared: PreparedLaunch, in server: Managed) async throws {
                    let plan = prepared.plan
                    if let problem = await bindProblem(plan.endpoint, allowing: server) {
                        throw BindConflict("\(plan.role.title) · endpoint \(plan.endpoint) \(problem)." + prepared.bindRemedy)
                    }
                }
                if let chatPlan, let embedPlan {
                    try await checkBind(chatPlan, in: primary)
                    guard !Task.isCancelled else { return }
                    try await checkBind(embedPlan, in: embeddings)
                    guard !Task.isCancelled else { return }
                    preflight = nil
                    guard permits(chatPlan) else { changing = false; updateMenu(); return }
                    if let singleEmbeddings { try await vacateSingleEmbeddings(singleEmbeddings) }
                    if protectionEnabled {
                        if await applyPrepared(chatPlan, in: primary, replaceUnchanged: false) {
                            queueEmbeddings(embedPlan)
                        }
                    } else {
                        async let chatStarted = applyPrepared(chatPlan, in: primary, replaceUnchanged: false)
                        async let embedStarted = applyPrepared(embedPlan, in: embeddings, replaceUnchanged: false)
                        _ = await (chatStarted, embedStarted)
                    }
                } else if let prepared = chatPlan ?? embedPlan {
                    let server = prepared.plan.role == .chat ? primary : embeddings
                    let sibling = server === primary ? embeddings : primary
                    let endpoint = prepared.plan.endpoint
                    if sibling.child?.running == true, let active = sibling.plan?.endpoint {
                        guard active.host == endpoint.host else {
                            throw LaunchFailure("Use Start Pair to change the shared Host while both roles are running.")
                        }
                        guard active.port != endpoint.port else {
                            throw BindConflict("\(prepared.plan.role.title) · endpoint \(endpoint) is occupied by the other running role." + prepared.bindRemedy)
                        }
                    }
                    try await checkBind(prepared, in: server)
                    guard !Task.isCancelled else { return }
                    preflight = nil
                    await applyPrepared(prepared, in: server, replaceUnchanged: true)
                }
            } catch let conflict as BindConflict {
                guard !Task.isCancelled else { return }
                sa("Not starting", conflict.message)
            } catch {
                guard !Task.isCancelled else { return }
                pairIssue = error.localizedDescription
            }
            preflight = nil
            changing = false
            updateMenu()
        }
    }

    private func bindProblem(_ endpoint: Bind, allowing server: Managed?) async -> String? {
        if let server, server.plan?.endpoint == endpoint, let child = server.child, child.running {
            let pid = child.pid
            let exclusive = await observesOwnedBind(pid, at: endpoint)
            if child.running { return exclusive ? nil : "could not be verified as an exclusive app-owned listener" }
        }
        let initial = await health(at: endpoint)
        switch initial.endpoint {
        case .unavailable: return nil
        case .occupied: return "is occupied (\(initial.message))"
        case .uncertain: return "could not be verified as free (\(initial.message))"
        }
    }

    // Do not hold the menu's changing flag across model loading: manual
    // stops and new explicit requests must be able to discard the queue.
    private func queueEmbeddings(_ prepared: PreparedLaunch) {
        guard let chat = primary.child else { return }
        pendingPair = Task { [weak self] in
            while let self, !Task.isCancelled, self.protectionEnabled, self.combined,
                  self.primary.child === chat, !chat.stopping, chat.running, self.primary.error == nil {
                if self.modelLoaded {
                    self.pendingPair = nil
                    self.changing = true
                    defer { self.changing = false; self.updateMenu() }
                    if let reason = await self.bindProblem(prepared.plan.endpoint, allowing: self.embeddings) {
                        self.sa("Not starting", "Embeddings · endpoint \(prepared.plan.endpoint) \(reason)." + prepared.bindRemedy)
                        return
                    }
                    guard self.primary.child === chat, chat.running, self.modelLoaded, self.combined,
                          self.protectionEnabled, self.permits(prepared) else { return }
                    await self.applyPrepared(prepared, in: self.embeddings, replaceUnchanged: false)
                    return
                }
                guard self.primary.polling != nil else { break }
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
            if !Task.isCancelled {
                self?.pendingPair = nil
                self?.pairIssue = "Embeddings skipped: Chat not ready"
                self?.updateMenu()
            }
        }
    }

    @discardableResult
    private func applyPrepared(_ prepared: PreparedLaunch, in server: Managed, replaceUnchanged: Bool) async -> Bool {
        let plan = prepared.plan
        if !replaceUnchanged, server.child?.running == true, server.child?.stopping == false, server.error == nil,
           server.plan?.arguments == plan.arguments, server.plan?.executable == plan.executable,
           server.plan?.credential?.value == plan.credential?.value {
            if server === primary { pairedPrimary = true }
            return true
        }
        let sibling = server === primary ? embeddings : primary
        if protectionEnabled, sibling.child != nil, sibling.health != .ready {
            pairIssue = "\(plan.role.title) skipped: other role not ready"
            return false
        }
        guard permits(prepared) else { return false }
        if server.child != nil {
            let stopped = await withCheckedContinuation { continuation in
                stopOwned(server) { continuation.resume(returning: $0) }
            }
            guard stopped else { return false }
        }
        if let problem = await bindProblem(plan.endpoint, allowing: nil) {
            sa("Not starting", "\(plan.role.title) · endpoint \(plan.endpoint) \(problem)." + prepared.bindRemedy)
            return false
        }
        do { try spawn(prepared, in: server) }
        catch { server.error = error.localizedDescription }
        updateMenu()
        return server.child != nil && server.error == nil
    }

    // LaunchCore includes paths for CLI users. Do not echo those values
    // (or arbitrary Foundation errors) in single or paired launch alerts.
    nonisolated private static func launchMessage(_ error: Error) -> String {
        guard let error = error as? LaunchFailure else { return "Check launch settings" }
        let message = error.message
        if message.hasPrefix("Model not found:") { return "Model not found. Check the selected GGUF." }
        if message.hasPrefix("Draft model not found:") { return "Draft model not found. Check the selected draft." }
        if message.hasPrefix("LLAMA_SERVER_BIN is not") { return "Check the LLAMA_SERVER_BIN executable." }
        if message.contains("not assigned to an active local interface") {
            return message + " Choose an assigned Server Host in Settings & Inspection, or correct the Host override if set."
        }
        return message
    }

    private func launch(model: String, flags: [String], applyPending: Bool, keeping endpoint: Bind? = nil) {
        guard !combined, canReplace, !model.isEmpty || !flags.isEmpty else { return }
        pendingPair?.cancel()
        pendingPair = nil
        var launchSettings = settingsForLaunch(applyPending: applyPending)
        if flags.isEmpty && !model.isEmpty {
            launchSettings.applyModelTuning(loadedModelTuning(for: model))
        }
        var stagedEnvironment = launchEnvironment
        if let endpoint {
            // Pin the effective bind, not just the saved preferences: the
            // running endpoint may have come from an override.
            stagedEnvironment.env["LLAMA_SERVER_HOST"] = endpoint.host
            stagedEnvironment.env["LLAMA_SERVER_PORT"] = String(endpoint.port)
        }
        let environment = stagedEnvironment, draft = selectedDraft, staged = launchSettings, role = roleChoice
        let makePlan = {
            try LaunchCore.plan(.gui(staged), model: model, draft: draft, custom: flags, role: role, environment: environment)
        }
        func apply(_ result: Result<LaunchPlan, Error>) {
            do {
                let plan = try result.get()
                checkAndStart(PreparedLaunch(plan: plan, settings: staged, model: flags.isEmpty ? model : "",
                                             flags: flags, keepsEndpoint: endpoint != nil, paired: false))
            } catch { updateMenu(); sa("Failed", Self.launchMessage(error)) }
        }
        if (try? environment.backendMode()) == .authenticated {
            // Keychain can ask for consent. Leave the menu and any existing
            // server responsive while preparing an explicitly requested launch.
            changing = true
            updateMenu()
            preflight = Task {
                let result = await Task.detached { Result(catching: makePlan) }.value
                guard !Task.isCancelled else { return }
                changing = false
                preflight = nil
                apply(result)
            }
        } else {
            apply(Result(catching: makePlan))
        }
    }

    func confirmSingleReplacement() -> Bool {
        let roles = [primary, embeddings].compactMap { $0.plan?.role.title }.joined(separator: " and ")
        let alert = NSAlert()
        alert.messageText = "Replace running pair with Single Server?"
        alert.informativeText = "This stops the app-owned \(roles) before starting one server. Cancel keeps the current processes running."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Stop and Replace")
        return runAlert(alert) == .alertSecondButtonReturn
    }

    private func checkAndStart(_ prepared: PreparedLaunch) {
        // Keep the current child's observation alive while checking its replacement.
        let plan = prepared.plan
        if child == nil {
            primary.polling?.cancel()
            primary.polling = nil
        }
        changing = true
        updateMenu()
        preflight = Task { [self] in
            let owner = [primary, embeddings].first { $0.plan?.endpoint == plan.endpoint }?.child
            let problem: String?
            if let child = owner {
                // A bind here would collide with our own child. Exempt only an
                // observed exact owned bind without a competing listener.
                let exclusive = await observesOwnedBind(child.pid, at: plan.endpoint)
                problem = exclusive ? nil : "could not be verified as an exclusive app-owned listener"
            } else {
                problem = await bindProblem(plan.endpoint, allowing: nil)
            }
            guard !Task.isCancelled else { return }
            changing = false
            preflight = nil
            if let problem {
                updateMenu()
                let retained = child == nil && !livePair ? "" : " The current managed server was not stopped."
                sa("Not starting", "Endpoint \(plan.endpoint) \(problem).\(retained)" + prepared.bindRemedy)
                return
            }
            if livePair {
                changing = true
                let confirmed = confirmSingleReplacement()
                changing = false
                guard confirmed, !combined else { updateMenu(); return }
            }
            guard permits(prepared) else { return }
            if child != nil || livePair {
                stop([primary, embeddings]) { [weak self] stopped in
                    if stopped { self?.checkAndStart(prepared) }
                }
                return
            }
            if owner != nil {
                // The owner exited while its sockets were being inspected.
                checkAndStart(prepared)
                return
            }
            do {
                try spawn(prepared, in: primary)
            } catch {
                updateMenu()
                sa("Failed", error.localizedDescription)
            }
        }
    }

    private func spawn(_ prepared: PreparedLaunch, in server: Managed) throws {
        guard permits(prepared) else { return }
        let history = ServerLogHistory()
        let owned: OwnedChild
        do { owned = try OwnedChild(prepared.plan, log: history) }
        catch {
            let plan = prepared.plan
            let failure = Failure(launch: 0, role: plan.role, port: plan.endpoint.port, memory: failureMemory(),
                                  stage: .startup, reason: "could not start", advice: "Check server executable")
            lastFailure[plan.role] = failure
            throw LaunchFailure(failure.summary)
        }
        // Bind this launch once, while the exact child is still ours to wait
        // on. Even an already-exited child cannot have its PID recycled yet.
        let memory = readProcessMemory(owned.pid)
        // A successful spawn alone replaces this slot's history. Pipe
        // callbacks own their original history and never look up a slot.
        let profile = prepared.paired ? "Chat + Embeddings" : "Single Server"
        server.log = ("Server Log · \(profile) (\(prepared.plan.role.title))", history)
        cancelPolling(server)
        generation += 1
        server.generation = generation
        server.pastStartup = false
        server.currentFailure = nil
        server.loadSocket = nil
        server.child = owned
        server.exitUnverified = false
        server.memoryIdentity = memory?.runtime
        server.rss = memory?.rss
        server.plan = prepared.plan
        server.model = prepared.model
        server.error = nil
        server.proof = nil
        if server === primary {
            pairedPrimary = prepared.paired
            appliedSettings = prepared.settings
            customFlags = prepared.flags
            if prepared.flags.isEmpty, !prepared.model.isEmpty {
                settings.applyModelTuning(loadedModelTuning(for: prepared.model))
            }
            lastActivity = Date()
        }
        updateMenu()
        schedulePoll(server, attempts: 60)
    }

    private func loadingIdentity(_ server: Managed) -> MemoryProtection.Load? {
        guard !changing, let plan = server.plan, let owned = server.child,
              let runtime = server.memoryIdentity, let socket = server.loadSocket,
              socket.runtime == runtime, socket.isBound(to: plan.endpoint),
              owned.pid == runtime.pid, server.error == nil, server.proof == nil,
              server.observation.metrics().live == nil else { return nil }
        let load = MemoryProtection.Load(generation: server.generation, role: plan.role, runtime: runtime)
        return load.verified(latest: generation, live: readProcessMemory(owned.pid)?.runtime,
                             owned: !owned.stopping && owned.running,
                             uniqueSocket: !socket.contested && socket.sockets.count == 1,
                             health: server.health, pastStartup: server.pastStartup)
    }

    private func sampleProtection() {
        guard protectionEnabled else {
            if protection.enabled { protection.enabled = false }
            return
        }
        protection.enabled = true
        // Never fall back to an older launch, even after the newest exits.
        let newest = [primary, embeddings].filter { $0.generation == generation }
        let server = newest.count == 1 ? newest.first : nil
        let level = readMacMemory().level
        let current = level == 4 ? server.flatMap(loadingIdentity) : nil
        guard let ticket = protection.tick(level, at: uptime, loading: current), !checkingLoad,
              let server, let owned = server.child, let socket = server.loadSocket,
              let endpoint = server.plan?.endpoint, let history = server.log?.history else { return }
        checkingLoad = true
        Task {
            defer { checkingLoad = false }
            let response = await Self.verifyStartup(socket, at: endpoint)
            guard server.child === owned else { return }
            if response == .veto { server.pastStartup = true }
            // The final read and signal below are synchronous on the menu actor.
            // Reject replies delayed by a busy main queue or a slow inventory.
            guard response == .loading, uptime - ticket.issued <= 1, server.loadSocket == socket, protectionEnabled,
                  let current = loadingIdentity(server), current == ticket.load else { return }
            let label = "\(current.role.title) · \(server.model)"
            let reason = "Critical memory pressure"
            do {
                try history.whileStarting {
                    let final = readMacMemory().level
                    guard protection.authorize(ticket, level: final, at: uptime, loading: current) else { return }
                    pendingPair?.cancel()
                    pendingPair = nil
                    server.pastStartup = true // consume guard authority even if SIGTERM fails
                    try owned.requestStop()
                }
            } catch {
                memoryNotice = "\(label): stop not confirmed · \(reason)"
                updateMenu()
                return
            }
            guard owned.stopping else { return }
            // Reuse the bounded waiter. requestStop set stopping, so the
            // manual stop path cannot send a second signal or escalate.
            changing = true
            memoryNotice = "\(label): stopping load · \(reason)"
            stopOwned(server) { [self] verified in
                changing = false
                server.pressureTimeout = !verified && owned.pid > 0
                let result = verified ? "load canceled" : (owned.pid > 0 ? "stop timed out" : "exit not verified")
                memoryNotice = "\(label): \(result) · \(reason)"
                updateMenu()
            }
        }
    }

    // Never use a stale display row, a generic 503 or an unsuccessful
    // connection as authorization. Require the same exclusive socket on
    // both sides of fresh public activity and health probes. A veto sticks
    // even if a subsequent poll reports idle or loading again.
    private enum StartupEvidence { case veto, loading }
    nonisolated private static func verifyStartup(_ socket: Observation, at endpoint: Bind) async -> StartupEvidence? {
        let owner = socket.runtime
        func exclusive() -> Bool {
            let rows = Inventory.Snapshot.capture(owner: owner).observations
            return Inventory.ownsBind(endpoint, owner: owner, in: rows) &&
                ObservationChoice(rows, owner: owner, ownedEndpoint: endpoint).selection?.observation == socket
        }
        guard let url = socket.probeURL(owner: owner, ownedEndpoint: endpoint), exclusive() else { return nil }
        let client = ProbeClient(baseURL: url, timeout: 0.75)
        guard let metrics = try? await client.startupMetrics() else { return nil }
        guard MemoryProtection.confirmsIdle(metrics) else { return .veto }
        guard exclusive(), let (status, body) = try? await client.startupResponse() else { return nil }
        if status == 200 { return .veto }
        guard MemoryProtection.isLoading(status, body), exclusive() else { return nil }
        return .loading
    }

    private func cancelPolling(_ server: Managed) {
        server.polling?.cancel()
        server.polling = nil
        server.retryRole = nil
        server.health = nil
        server.memoryIdentity = nil
        server.rss = nil
        server.rows = []
        server.observation = MenuObservation()
        server.traceDisplayedPoll = nil
        if server === primary { externalRows = [] }
    }

    private func clearChild(_ server: Managed, error: String? = nil) {
        cancelPolling(server)
        server.exitUnverified = server.child?.reaped == false
        let role = server.plan?.role.title ?? "Server"
        if server.pressureTimeout {
            server.pressureTimeout = false
            if protectionEnabled && !server.exitUnverified {
                memoryNotice = "\(role) · \(server.model): exit confirmed after timeout · Critical memory pressure"
            }
        }
        server.child = nil
        server.plan = nil
        server.proof = nil
        server.error = server.exitUnverified ? "\(role) · Ownership lost; exit not verified" : error
        if server === primary { appliedSettings = nil; pairedPrimary = false }
        updateMenu()
    }

    private func stop(_ servers: [Managed], completion: @escaping (Bool) -> Void) {
        guard !changing else { completion(false); return }
        pendingPair?.cancel()
        pendingPair = nil
        changing = true
        pairIssue = nil
        var pending = servers.count
        var complete = true
        for server in servers {
            stopOwned(server) { [self] stopped in
                complete = complete && stopped
                pending -= 1
                guard pending == 0 else { return }
                changing = false
                updateMenu()
                completion(complete)
            }
        }
    }

    private func stopOwned(_ server: Managed, completion: @escaping (Bool) -> Void) {
        guard let owned = server.child else { completion(true); return }
        let role = server.plan?.role.title ?? "Server"
        func finish() {
            clearChild(server)
            completion(owned.reaped)
        }
        if !owned.stopping {
            do { try owned.requestStop() }
            catch {
                if !owned.running {
                    finish()
                } else {
                    server.error = "\(role) · Cannot stop owned server"
                    completion(false)
                }
                return
            }
        }
        cancelPolling(server)
        updateMenu()
        let deadline = DispatchTime.now() + 3
        @MainActor func waitForExit() {
            guard server.child === owned else { completion(false); return }
            if !owned.running {
                finish()
            } else if DispatchTime.now() >= deadline {
                server.error = "\(role) · Stop timed out; server is still stopping"
                completion(false)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { waitForExit() }
            }
        }
        DispatchQueue.main.async { waitForExit() }
    }

    @objc func stopServer() { stop([primary, embeddings]) { _ in } }
    @objc func unload() { stopServer() }
    @objc func openWeb() {
        if primary.plan?.role != .embeddings, (!combined || modelLoaded),
           let serverURL, let url = URL(string: serverURL) { NSWorkspace.shared.open(url) }
    }
    @objc func quitApp() {
        if dropdown != nil { statusPopover.close() }
        inspection?.panel?.close()
        NSApp.terminate(nil)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        prepareToQuit { sender.reply(toApplicationShouldTerminate: $0) }
    }

    func prepareToQuit(reply: @escaping (Bool) -> Void) -> NSApplication.TerminateReply {
        preflight?.cancel()
        if preflight != nil { preflight = nil; changing = false }
        guard !changing else { return .terminateCancel }
        let owned = [primary, embeddings].filter { $0.child != nil }
        if owned.isEmpty {
            cancelPolling(primary)
            return .terminateNow
        }
        stop(owned) { complete in
            DispatchQueue.main.async { reply(complete) }
        }
        return .terminateLater
    }

    func health(at endpoint: Bind) async -> Health { await endpoint.launchAvailability(explicitGUIBind: true) }
    func observesOwnedBind(_ pid: pid_t, at endpoint: Bind) async -> Bool {
        await Task.detached {
            guard let owner = RuntimeID.readLive(pid) else { return false }
            return Inventory.ownsBind(endpoint, owner: owner, in: Inventory.Snapshot.capture(owner: owner).observations)
                && RuntimeID.readLive(pid) == owner
        }.value
    }

    func inventory(childPID: pid_t?, target: Bind?) async -> (RuntimeID?, Inventory) {
        await Inventory.poll(childPID: childPID, target: target)
    }

    func proveAuthentication(for observation: Observation, owner: RuntimeID, endpoint: Bind,
                             key: BackendKey) async -> Inventory.AuthenticationProof {
        await Inventory.proveAuthentication(for: observation, owner: owner, endpoint: endpoint, key: key,
                                            explicitGUIBind: true)
    }

    func proveRole(_ selection: ObservationSelection, role: ServerRole, key: BackendKey?) async throws -> String {
        try await selection.proveRole(role, key: key)
    }

    func fetchDetails(for selection: ObservationSelection, key: BackendKey?) async -> ObservationSelection.Details? {
        await selection.details(key: key)
    }

    // Only a read-only listener can have a CLI association. Neither this
    // lookup nor the resulting URL is ever used by launch or probe code.
    private func copyAssociation() -> GatewayAssociation? {
        guard !changing, child == nil, observation.canCopy,
              let source = observation.choice.selection, source.ownedEndpoint == nil else { return nil }
        return GatewayPublication.association(for: source.observation, home: launchEnvironment.env["HOME"] ?? launchEnvironment.home,
                                              now: gatewayClock)
    }

    private enum CopyKind: Equatable {
        case apiEndpoint, modelID

        var title: String {
            switch self {
            case .apiEndpoint: return "Copy API Endpoint (/v1)"
            case .modelID: return "Copy Advertised Model ID"
            }
        }
    }

    private struct CopyValue: Equatable {
        let kind: CopyKind
        let source: ObservationSelection
        let gateway: GatewayAssociation?
        let text: String
        let forEmbeddings: Bool
    }

    private func copyValue(_ kind: CopyKind, gateway: GatewayAssociation?, forEmbeddings: Bool = false) -> CopyValue? {
        let server = forEmbeddings ? embeddings : primary
        let observation = server.observation
        guard !changing, server.child?.stopping != true, observation.canCopy,
              let source = observation.choice.selection else { return nil }
        let text: String?
        switch kind {
        case .apiEndpoint:
            if let gateway { text = gateway.url.hasSuffix("/v1") ? gateway.url : gateway.url + "/v1" }
            else { text = source.url?.appending(path: "v1").absoluteString }
        case .modelID:
            if let gateway { text = gateway.modelID }
            else { text = observation.copyableModelID }
        }
        return text.map { CopyValue(kind: kind, source: source, gateway: gateway, text: $0, forEmbeddings: forEmbeddings) }
    }

    private func modelPreview(_ id: String) -> String? {
        guard id.unicodeScalars.allSatisfy({
            switch $0.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: return false
            default: return true
            }
        }) else { return nil }

        let text = id.trimmingCharacters(in: .whitespaces)
        let limit = 80
        guard text.utf8.prefix(limit + 1).count > limit else { return text }
        let ellipsis = "…"
        let cutoff = text.utf8.index(text.utf8.startIndex, offsetBy: limit - ellipsis.utf8.count)
        var end = text.startIndex
        for boundary in text.indices {
            guard boundary <= cutoff else { break }
            end = boundary
        }
        return text[..<end] + ellipsis
    }

    private static func compactState(_ health: Health?, stopping: Bool) -> String {
        if stopping { return "Stopping" }
        switch health {
        case .ready: return "Ready"
        case .loading, nil, .failed(.backendAuthenticationNotVerified): return "Starting"
        case .failed: return "Not ready"
        }
    }

    private func displayedModel(_ server: Managed) -> String? {
        guard let model = server.observation.modelID.flatMap(modelPreview) ?? modelPreview(server.model),
              !model.isEmpty else { return nil }
        return model
    }

    private func inspectionState(_ server: Managed, child: OwnedChild, plan: LaunchPlan) -> String {
        if child.stopping { return "stopping" }
        if server.visibleError != nil, case .failed = server.health { return "not ready" }
        return server.health?.message ??
            (plan.credential == nil ? "checking readiness" : ProbeError.backendAuthenticationNotVerified.message)
    }

    private func idleText(_ server: Managed, metrics: MenuObservation.Readout) -> String {
        guard server === primary, server.health == .ready, server.child?.stopping == false else { return "" }
        let minutes = Int(Date().timeIntervalSince(lastActivity) / 60)
        let busy = metrics.live.map { ($0.generationRate ?? 0) > 0 || ($0.promptRate ?? 0) > 0 } == true
        return minutes > 0 && !busy ? " · idle \(minutes)m" : ""
    }

    private func addCompactRole(_ role: ServerRole, server: Managed, metrics: MenuObservation.Readout,
                                add: (String) -> Void, decode: (Int) -> Void) {
        guard let child = server.child, let plan = server.plan else {
            if !server.exitUnverified { add("\(role.title) · Stopped") }
            if let error = server.error { add(error) }
            return
        }
        let idle = idleText(server, metrics: metrics)
        add("\(role.title) · \(Self.compactState(server.health, stopping: child.stopping)) · \(plan.endpoint)\(idle)")
        if let model = displayedModel(server) { add("Model: \(model)") }
        if let error = server.visibleError { add(error) }
        else if case .failed(let error) = server.health { add(error.message) }
        if !child.stopping {
            addCompactMeasurements(metrics, role: role, add: add, decode: decode)
        }
    }

    private static let decodeLabel = "Backend Decode Calls: "

    private struct TraceDecode {
        let lane: RefreshTrace.Lane
        let value: Int
    }

    private func addCompactMeasurements(_ metrics: MenuObservation.Readout, role: ServerRole? = nil,
                                        add: (String) -> Void, decode: (Int) -> Void) {
        switch metrics {
        case .stale: add("Metrics: stale")
        case .authentication: add("Metrics: authentication required (no key reused)")
        case .live(let sample, let reset):
            func group(_ first: String, _ a: String?, _ second: String, _ b: String?) {
                if let a, let b { add("\(first): \(a) · \(second): \(b)") }
                else if let a { add("\(first): \(a)") }
                else if let b { add("\(second): \(b)") }
            }
            if let value = sample.decodes { decode(value) }
            let embedding = role == .embeddings
            let input = embedding ? Self.embeddingsInput(sample) :
                (sample.promptTokens.map(Self.tokenText), sample.promptRate.map(Self.rateText))
            group("Generation", embedding ? nil : sample.generationRate.map(Self.rateText), "Input", input.1)
            group("Generated", embedding ? nil : sample.generated.map(Self.tokenText),
                  embedding || sample.generated == nil ? "Input tokens" : "Input", input.0)
            group("Processing", sample.processing.map(String.init), "Queued", sample.deferred.map(String.init))
            if reset { add("Metrics: rates checking after reset") }
        default: break
        }
    }

    private func addExternalTelemetry(_ metrics: MenuObservation.Readout, to menu: NSMenu, decode: ((Int) -> Void)? = nil) {
        if let preview = observation.modelID.flatMap(modelPreview) {
            menu.addItem(withTitle: "Model: \(preview)",
                         action: nil, keyEquivalent: "").isEnabled = false
        } else if observation.modelRequiresAuthentication {
            menu.addItem(withTitle: "Model ID: authentication required (no key reused)",
                         action: nil, keyEquivalent: "").isEnabled = false
        }
        if let decode {
            if case .failed(let error) = observation.health {
                menu.addItem(withTitle: error.message, action: nil, keyEquivalent: "").isEnabled = false
            }
            if case .unsupported = metrics {
                menu.addItem(withTitle: "Enable --metrics on the next manual launch",
                             action: nil, keyEquivalent: "").isEnabled = false
            } else {
                addCompactMeasurements(metrics, add: {
                    menu.addItem(withTitle: $0, action: nil, keyEquivalent: "").isEnabled = false
                }, decode: decode)
            }
            return
        }
        let status: String
        switch metrics {
        case .live:
            for line in standardMeasurementDisplay(metrics) {
                menu.addItem(withTitle: line, action: nil, keyEquivalent: "").isEnabled = false
            }
            return
        case .unsupported: status = "/metrics disabled or missing (use --metrics on your next manual launch)"
        case .authentication: status = "authentication required (no key reused)"
        case .notReported: status = "no llama.cpp measurements reported"
        case .unavailable: status = "unavailable (request failed or response invalid)"
        default: status = metrics.emptyLabel
        }
        menu.addItem(withTitle: "Metrics: \(status)", action: nil, keyEquivalent: "").isEnabled = false
    }

    // Keep the complete field-by-field diagnostics in More Settings → Metrics.
    private func inspectionMetrics(_ server: Managed) -> [String] {
        guard server.child?.stopping == false else { return [] }
        let metrics = server.observation.metrics()
        switch metrics {
        case .checking, .notReported: return []
        case .live:
            return measurementDisplay(metrics, role: server.plan?.role).filter { !$0.hasSuffix(": not reported") }
        default: return ["Metrics: \(metrics.emptyLabel)"]
        }
    }

    private func measurementDisplay(_ metrics: MenuObservation.Readout, role: ServerRole?) -> [String] {
        role == .embeddings ? embeddingsMeasurementDisplay(metrics) : standardMeasurementDisplay(metrics)
    }

    private static func rateText(_ value: Double) -> String { String(format: "%.0f tok/s", value) }
    private static func tokenText(_ value: Int) -> String { "\(value) \(value == 1 ? "token" : "tokens")" }

    private func standardMeasurementDisplay(_ metrics: MenuObservation.Readout) -> [String] {
        func measurement(_ label: String, _ value: String?, empty: String? = nil) -> String {
            "\(label): \(value ?? empty ?? metrics.emptyLabel)"
        }
        let rateStatus: String?
        if case .live(_, reset: true) = metrics { rateStatus = "checking after reset" } else { rateStatus = nil }
        return [
            measurement("Gen", metrics.live?.generationRate.map(Self.rateText), empty: rateStatus),
            measurement("Prompt", metrics.live?.promptRate.map(Self.rateText), empty: rateStatus),
            measurement("Generated", metrics.live?.generated.map(Self.tokenText)),
            measurement("Prompt total", metrics.live?.promptTokens.map(Self.tokenText)),
            measurement("Processing", metrics.live?.processing.map(String.init)),
            measurement("Queued", metrics.live?.deferred.map(String.init)),
            "\(Self.decodeLabel)\(metrics.live?.decodes.map(String.init) ?? metrics.emptyLabel)",
        ]
    }

    private static func embeddingsInput(_ sample: Metrics) -> (String?, String?) {
        let tokens = sample.promptTokens.flatMap { $0 > 0 ? tokenText($0) : nil }
        let rate = sample.promptRate.flatMap { rate in
            if rate > 0 { return rateText(rate) }
            if rate == 0, tokens != nil { return "0 tok/s" }
            return nil
        }
        return (tokens, rate)
    }

    private func embeddingsMeasurementDisplay(_ metrics: MenuObservation.Readout) -> [String] {
        guard case .live(let sample, let reset) = metrics else {
            if case .notReported = metrics { return [] }
            return ["Metrics: \(metrics.emptyLabel)"]
        }
        let (inputTokens, inputThroughput) = Self.embeddingsInput(sample)
        var lines: [String] = []
        if let value = sample.decodes { lines.append("\(Self.decodeLabel)\(value)") }
        if let inputTokens { lines.append("Input tokens: \(inputTokens)") }
        if let inputThroughput { lines.append("Input throughput: \(inputThroughput)") }
        if let processing = sample.processing { lines.append("Processing now: \(processing)") }
        if let deferred = sample.deferred { lines.append("Queued now: \(deferred)") }
        if reset { lines.append("Metrics: rates checking after reset") }
        return lines
    }

    private func addCopyItem(_ kind: CopyKind, gateway: GatewayAssociation?, to menu: NSMenu, forEmbeddings: Bool = false) {
        let title = forEmbeddings ? (kind == .apiEndpoint ? "Copy Embeddings Endpoint (/v1)" : "Copy Embeddings Model ID") : kind.title
        let item = menu.addItem(withTitle: title, action: #selector(copyObservedValue(_:)), keyEquivalent: "")
        let value = copyValue(kind, gateway: gateway, forEmbeddings: forEmbeddings)
        item.target = self
        item.representedObject = value
        item.isEnabled = value != nil
    }

    #if MENU_TEST
    var copyListenerIsCurrent: @MainActor (ObservationSelection) async -> Bool = { await $0.isCurrent() }
    #endif

    @objc private func copyObservedValue(_ item: NSMenuItem) {
        guard item.isEnabled, let value = item.representedObject as? CopyValue else { return }
        func currentValue() -> CopyValue? {
            copyValue(value.kind, gateway: value.forEmbeddings ? nil : copyAssociation(), forEmbeddings: value.forEmbeddings)
        }
        guard currentValue() == value else { return }
        Task {
            #if MENU_TEST
            let current = await copyListenerIsCurrent(value.source)
            #else
            let current = await value.source.isCurrent()
            #endif
            guard current, currentValue() == value else { return }
            clipboard(value.text)
        }
    }

    @objc private func retryPrimaryRole() { retryRole(primary) }
    @objc private func retryEmbeddingsRole() { retryRole(embeddings) }

    private func retryRole(_ server: Managed) {
        guard !changing, server.canRetryRole, let selection = server.proof?.0 else { return }
        server.retryRole = selection
        if server.polling == nil { schedulePoll(server, attempts: 1, origin: .manual) }
    }

    @objc func checkHealth() { checkHealth(origin: .check) }

    private func traceRole(_ role: ServerRole) -> RefreshTrace.Role {
        role == .chat ? .chat : .embeddings
    }

    private func traceSkip(_ server: Managed, origin: RefreshTrace.Origin, state: RefreshTrace.Tick) {
        guard let refreshTrace, refreshTrace.active else { return }
        let primarySlot = server === primary
        refreshTrace.record(.tick(poll: server.polling == nil ? nil : server.traceInFlight, origin: origin,
                                  lane: primarySlot ? .primary : .secondary,
                                  role: server.plan.map { traceRole($0.role) } ?? (primarySlot ? .unknown : .embeddings),
                                  state: state))
    }

    private func checkHealth(origin: RefreshTrace.Origin) {
        // Sample even when the HTTP poll is still in flight. These bounded,
        // synchronous reads never publish an asynchronous result to a new child.
        let mac = readMacMemory()
        protection.invalidateInterruptedWindows(mac.level, at: uptime)
        var memoryChanged = macMemory != mac
        macMemory = mac
        for server in [primary, embeddings] {
            if let owned = server.child, !owned.stopping {
                let sample = server.memoryIdentity.flatMap { identity -> UInt64? in
                    guard owned.pid == identity.pid, let current = readProcessMemory(owned.pid),
                          current.runtime == identity else { return nil }
                    return current.rss
                }
                if server.rss != sample {
                    server.rss = sample
                    memoryChanged = true
                }
            }
            guard server === primary || server.child != nil else {
                traceSkip(server, origin: origin, state: .inactive)
                continue
            }
            if let owned = server.child, owned.stopping {
                traceSkip(server, origin: origin, state: .stopping)
                if !changing && !owned.running {
                    clearChild(server)
                }
                continue
            }
            guard !changing || server.child != nil else {
                traceSkip(server, origin: origin, state: .changing)
                continue
            }
            guard server.polling == nil else {
                traceSkip(server, origin: origin, state: .inFlight)
                continue
            }
            schedulePoll(server, attempts: 1, origin: origin)
        }
        if memoryChanged, let dropdown, statusPopover.isShown {
            updateDropdown(dropdown, chatStatus: chatStatus)
        }
    }

    private func schedulePoll(_ server: Managed, attempts: Int, origin: RefreshTrace.Origin = .launch) {
        let owned = server.child, plan = server.plan
        let target = plan?.endpoint ?? fallbackTarget
        let sibling = server === primary ? embeddings : primary
        let primarySlot = server === primary
        let trace = refreshTrace.flatMap { $0.active ? $0 : nil }
        let poll = trace?.nextID()
        if let trace, let poll {
            server.traceInFlight = poll
            trace.record(.tick(poll: poll, origin: origin, lane: primarySlot ? .primary : .secondary,
                               role: plan.map { traceRole($0.role) } ?? .unknown, state: .scheduled))
        }
        server.polling = Task {
            defer {
                if !Task.isCancelled {
                    server.retryRole = nil
                    server.polling = nil
                }
            }
            @MainActor func stillRunning() -> Bool {
                guard !Task.isCancelled, server.child === owned else { return false }
                if owned?.running == false {
                    let error = owned?.reaped == true && owned?.stopping == false
                        ? plan.map { recordExit(server, plan: $0) } : nil
                    clearChild(server, error: error)
                    return false
                }
                return true
            }
            for attempt in 1...attempts {
                guard stillRunning() else { return }
                let (owner, report) = await inventory(childPID: owned?.pid, target: target)
                guard stillRunning() else { return }
                let launched = plan?.endpoint
                let key = plan?.credential
                let rows = report.rows.filter { $0.observation.runtime.pid != sibling.child?.pid }
                let otherListeners = rows.filter { $0.observation.runtime != owner }.map(\.observation)
                let choice = ObservationChoice(launched == nil ? rows.map(\.observation) : report.observations,
                                               owner: owner, ownedEndpoint: launched)
                let selection = choice.selection
                let row = rows.first { row in
                    if let launched {
                        return row.observation.runtime == owner && row.observation.isBound(to: launched)
                    }
                    return row.observation == selection?.observation
                }
                if let trace, let poll {
                    let state: RefreshTrace.InventoryState = owner != nil ? .owned : (owned == nil ? .unowned : .ownerMissing)
                    let selected: RefreshTrace.Selection
                    switch choice {
                    case .none: selected = .none
                    case .ambiguous: selected = .ambiguous
                    case .selected(let candidate): selected = candidate.ownedEndpoint == nil ? .external : .owned
                    }
                    let readiness: RefreshTrace.Readiness
                    switch row?.health {
                    case nil: readiness = .unknown
                    case .ready: readiness = .ready
                    case .loading: readiness = .loading
                    case .failed: readiness = .failed
                    }
                    trace.record(.inventory(poll: poll, state: state, selection: selected, readiness: readiness))
                }
                let notVerified = Health.failed(.backendAuthenticationNotVerified)
                @MainActor func publish(_ result: Health?, roleBlocker: Bool = false) {
                    let selected = key != nil && result != .ready ? .none : choice
                    let starting = owned != nil && attempts > 1 && (result == nil || row?.health == .loading)
                    server.observation.observe(selected, health: result, starting: starting)
                    if let poll, server.observation.metrics().live == nil { server.traceDisplayedPoll = poll }
                    if primarySlot {
                        externalRows = otherListeners
                        server.rows = rows.compactMap {
                            guard $0.observation.runtime == owner else { return nil }
                            if $0.observation.destination == nil { return "This app · No observed listener" }
                            let address = $0.observation.address
                            guard address != launched?.description else { return nil }
                            return "This app · Other observed listener: \(address)"
                        }
                    }
                    server.health = result
                    server.showingRoleBlocker = roleBlocker
                    if result == .ready { server.currentFailure = nil }
                    updateMenu()
                }

                // Public Ready is terminal for cancellation, before auth, role
                // proof (which publishes a synthetic Loading), or metrics I/O.
                if owned != nil {
                    if row?.health == .ready { server.pastStartup = true }
                    server.loadSocket = row?.health == .loading && row?.observation == selection?.observation
                        ? selection?.observation : nil
                }
                if let plan, key == nil, case .failed(let error) = row?.health,
                   selection?.observation == row?.observation {
                    switch error {
                    case .http, .allocation, .authentication, .unsupported:
                        recordProbe(error, stage: .health, server: server, plan: plan)
                    default: break
                    }
                }
                var result = row?.health
                var verifiedID: String?
                if let trace, let poll, key == nil {
                    trace.record(.auth(poll: poll, state: owned == nil ? .publicOnly : .notConfigured))
                }
                if let plan {
                    if result == .ready, let owner, let row, let selection, selection.observation == row.observation {
                        if let key {
                            if server.observation.choice != choice { publish(notVerified) }
                            let proof = await proveAuthentication(for: row.observation, owner: owner, endpoint: plan.endpoint, key: key)
                            if let trace, let poll {
                                let auth: RefreshTrace.Auth
                                switch proof {
                                case .verified: auth = .verified
                                case .unverified: auth = .unverified
                                case .changed: auth = .changed
                                }
                                trace.record(.auth(poll: poll, state: auth))
                            }
                            guard stillRunning() else { return }
                            if proof != .verified {
                                publish(notVerified)
                                if proof == .unverified || attempt == attempts { return }
                                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                                continue
                            }
                        }
                        let retry = server.retryRole == selection
                        server.retryRole = nil
                        if server.proof?.0 != selection || retry {
                            // Never keep the previous listener's ready/copy state while proving a new one.
                            publish(.loading)
                            let proof: Result<String, ProbeError>
                            do { proof = .success(try await proveRole(selection, role: plan.role, key: key)) }
                            catch let error as ProbeError { proof = .failure(error) }
                            catch { proof = .failure(.invalidPayload) }
                            guard stillRunning() else { return }
                            if proof == .failure(.cancelled) {
                                if let trace, let poll { trace.record(.roleProof(poll: poll, state: .cancelled)) }
                                publish(nil)
                                return
                            }
                            server.proof = (selection, proof)
                            if case .failure(let error) = proof {
                                recordProbe(error, stage: .role, server: server, plan: plan)
                                switch error {
                                case .allocation, .http(500): server.error = server.currentFailure?.summary
                                default: server.error = "\(plan.role.title) · /\(plan.role.path): \(error.message)"
                                }
                            }
                        }
                        switch server.proof?.1 {
                        case .success(let id):
                            if let trace, let poll { trace.record(.roleProof(poll: poll, state: .verified)) }
                            verifiedID = id
                            server.error = nil
                        case .failure(let error):
                            if let trace, let poll { trace.record(.roleProof(poll: poll, state: .failed)) }
                            if server.currentFailure?.stage == .health {
                                server.error = "\(plan.role.title) · Previous API check failed"
                            }
                            publish(.failed(error), roleBlocker: true)
                            return
                        case nil: break
                        }
                    } else if key != nil {
                        if let trace, let poll { trace.record(.auth(poll: poll, state: .notEligible)) }
                        result = notVerified
                    } else if result == .ready {
                        // Public health can't prove the role on grouped or contested sockets.
                        publish(nil)
                        return
                    }
                }
                publish(result)
                if let selection, owned == nil || result == .ready {
                    let details: ObservationSelection.Details?
                    if let trace, let poll, trace.active {
                        details = await ObservationSelection.$metricsTrace.withValue({ trace.scrape(poll, $0) }) {
                            await fetchDetails(for: selection, key: key)
                        }
                    } else {
                        details = await fetchDetails(for: selection, key: key)
                    }
                    guard stillRunning() else {
                        if let trace, let poll { trace.record(.apply(poll: poll, state: .discarded)) }
                        return
                    }
                    if var details {
                        if owned != nil, details.modelID != verifiedID { details = .init(metrics: details.metrics, modelID: nil) }
                        if primarySlot, owned != nil, case .success(let metrics) = details.metrics {
                            let previous = server.observation.metrics().live
                            if let previous, (metrics.promptTokens != previous.promptTokens || metrics.generated != previous.generated ||
                                              metrics.decodes != previous.decodes || (metrics.processing ?? 0) > 0) { lastActivity = Date() }
                        }
                        server.observation.receive(details)
                    } else {
                        // Identity changed during sampling; don't lend readiness or copies to the successor.
                        server.observation.observe(.none, health: nil, starting: true)
                        if primarySlot {
                            externalRows = []
                            server.rows = []
                        }
                        server.health = key == nil ? nil : notVerified
                    }
                    if let trace, let poll {
                        server.traceDisplayedPoll = poll
                        trace.record(.apply(poll: poll, state: details == nil ? .discarded : server.observation.metrics().traceState))
                    }
                    updateMenu()
                    if details != nil || key != nil || attempt == attempts { return }
                } else if owned == nil {
                    return
                }
                if attempt < attempts {
                    #if MENU_TEST
                    if testFastStartup { continue }
                    #endif
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                } else if attempts > 1, let plan {
                    server.error = "\(plan.role.title) · \(plan.endpoint): not ready"
                    server.startupTimedOut = true
                    updateMenu()
                }
            }
        }
    }

    // Read an actual tagged render row, not text that happens to look like one
    // in a model or error message. No caret rects or layout/paint forcing.
    static func decodeViewport(in text: NSTextView, row: (range: NSRange, value: Int)?,
                               shown: Bool) -> (RefreshTrace.Viewport, Int?) {
        guard shown, text.window?.isVisible == true, !text.isHiddenOrHasHiddenAncestor,
              !text.visibleRect.isEmpty else { return (.hidden, nil) }
        guard let row else { return (.absent, nil) }
        guard let bounds = laidOutLine(in: text, characters: row.range) else { return (.noLayout, nil) }
        return text.visibleRect.contains(bounds) ? (.visible, row.value) : (.clipped, nil)
    }

    private static func laidOutLine(in text: NSTextView, characters: NSRange) -> NSRect? {
        let origin = text.textContainerOrigin
        if let layout = text.textLayoutManager {
            guard let content = layout.textContentManager,
                  let location = content.location(content.documentRange.location, offsetBy: characters.location) else { return nil }
            var rect = NSRect.null
            var covered = 0
            layout.enumerateTextLayoutFragments(from: location, options: []) { fragment in
                guard fragment.state == .layoutAvailable,
                      fragment.rangeInElement.location.compare(location) == .orderedSame else { return false }
                for line in fragment.textLineFragments where !line.typographicBounds.isEmpty {
                    covered += NSIntersectionRange(line.characterRange, NSRange(location: 0, length: characters.length)).length
                    rect = rect.union(line.typographicBounds.offsetBy(dx: fragment.layoutFragmentFrame.minX + origin.x,
                                                                     dy: fragment.layoutFragmentFrame.minY + origin.y))
                }
                return false
            }
            return covered == characters.length && !rect.isEmpty ? rect : nil
        }
        guard let layout = text.layoutManager,
              NSMaxRange(characters) <= layout.firstUnlaidCharacterIndex() else { return nil }
        // This range is already laid out, including its glyph mapping.
        let glyphs = layout.glyphRange(forCharacterRange: characters, actualCharacterRange: nil)
        guard glyphs.length > 0, NSMaxRange(glyphs) <= layout.firstUnlaidGlyphIndex() else { return nil }
        var glyph = glyphs.location, rect = NSRect.null
        while glyph < NSMaxRange(glyphs) {
            var line = NSRange()
            let used = layout.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: &line, withoutAdditionalLayout: true)
            guard !used.isEmpty, NSMaxRange(line) > glyph else { return nil }
            rect = rect.union(used)
            glyph = NSMaxRange(line)
        }
        return rect.offsetBy(dx: origin.x, dy: origin.y)
    }

    private final class DropdownController: NSViewController {
        weak var popover: NSPopover?

        override func cancelOperation(_ sender: Any?) { popover?.close() }
    }

    private static func handleDropdownKey(from view: NSView, event: NSEvent) -> Bool {
        switch event.charactersIgnoringModifiers {
        case "\u{1b}":
            return view.tryToPerform(#selector(NSResponder.cancelOperation(_:)), with: view)
        case "\t", "\u{19}":
            let next = event.modifierFlags.contains(.shift) ? view.previousValidKeyView : view.nextValidKeyView
            if let next { view.window?.makeFirstResponder(next) }
            return true
        default:
            return false
        }
    }

    private final class DropdownButton: NSButton {
        // The dropdown has no text fields; keep its actions reachable by Tab
        // even when system keyboard navigation is limited to text and lists.
        override var canBecomeKeyView: Bool { isEnabled && !isHiddenOrHasHiddenAncestor }
        override func keyDown(with event: NSEvent) {
            if !AppDelegate.handleDropdownKey(from: self, event: event) { super.keyDown(with: event) }
        }
    }

    private final class ModelTable: NSTableView {
        var isDropdown = false

        override func mouseDown(with event: NSEvent) {
            let row = row(at: convert(event.locationInWindow, from: nil))
            guard row >= 0, delegate?.tableView?(self, shouldSelectRow: row) == true else { return }
            window?.makeFirstResponder(self)
            selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }

        override func keyDown(with event: NSEvent) {
            if isDropdown && AppDelegate.handleDropdownKey(from: self, event: event) { return }
            switch event.charactersIgnoringModifiers {
            case "\r", "\u{3}":
                return
            default:
                super.keyDown(with: event)
            }
        }
    }

    @MainActor private final class StatusSurface: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
        private static let hostTitle = "Server Host"
        private static let tuningGroups = ["Context Size", "KV Cache", "Batch Size", "Parallel Slots", "Workload Presets"]
        static let directGroups = [hostTitle] + tuningGroups
        static let moreTitle = "More Settings"
        // Leave room for the Mac memory row in the single-server readout.
        static let compactSize = NSSize(width: 490, height: 454)

        let content: NSView
        let panel: NSPanel?
        var editing = false
        private weak var target: AppDelegate?
        lazy var more = NSPopUpButton(frame: .zero, pullsDown: true)
        private lazy var host = NSTextField(labelWithString: "")
        private lazy var port = NSTextField(labelWithString: "")
        private lazy var editPort = NSButton(title: "Edit…", target: target, action: #selector(editServerPort))
        private lazy var resetPort = NSButton(title: "Reset", target: target, action: #selector(resetServerPort))
        private let profile = NSPopUpButton()
        private let singleRole = NSPopUpButton()
        private let chatModel = NSPopUpButton()
        private let embeddingsModel = NSPopUpButton()
        private lazy var embeddingsPort = NSTextField(labelWithString: "")
        private var singleRoleRow: NSView?
        private var pairSettings: NSView?
        private var lifecycleRows: [NSStackView] = []
        private var pairCopies: NSView?
        private var modelViews: [NSView] = []
        private var modelChoices: [String] = []
        private lazy var revert = NSButton(title: "Revert Model Tuning to Fallback", target: nil, action: nil)
        private var pickers: [NSSegmentedControl] = []
        private let readout = NSTextView.scrollableTextView()
        private let chat = NSTextField(wrappingLabelWithString: "")
        private var readoutBelowBanner: NSLayoutConstraint!
        private var readoutBelowActions: NSLayoutConstraint!
        private var topActions: NSStackView!
        private var serverActions: NSStackView!
        private var transitionActions: NSStackView!
        private var footerActions: NSStackView!
        private var stopPairButton: NSButton!
        private var settingsButton: NSButton?
        private var trailingKeys: [NSView] = []
        private let modelList = ModelTable()
        private var modelItems: [NSMenuItem] = []
        private var actionButtons: [NSButton] = []
        private var snapshot: NSMenu?
        private var decodeRows: [RefreshTrace.Lane: (range: NSRange, value: Int)] = [:]
        private var styledPressure = false
        private var automaticHeight: CGFloat = 702
        private var advanced: NSMenu? { snapshot?.item(withTitle: AppDelegate.advancedTitle)?.submenu }

        private func settingsControls(target: AppDelegate) -> (NSStackView, [NSView]) {
            pickers = Self.tuningGroups.map { title in
                let control = NSSegmentedControl(frame: .zero)
                control.controlSize = .small
                control.segmentDistribution = .fit
                control.setAccessibilityLabel(title)
                control.target = target
                control.action = #selector(chooseInspectionSetting(_:))
                return control
            }
            func button(_ title: String, _ label: String, _ action: Selector) -> NSButton {
                let button = NSButton(title: title, target: target, action: action)
                button.setAccessibilityLabel(label)
                return button
            }
            let editHost = button("Edit…", "Edit Server Host", #selector(editServerHost))
            let resetHost = button("Reset", "Reset Server Host", #selector(resetServerHost))
            let binds = NSGridView(views: [[host, editHost, resetHost], [port, editPort, resetPort]])
            binds.xPlacement = .leading
            let tuning = NSGridView(views: zip(Self.tuningGroups, pickers).map { title, picker in
                [NSTextField(labelWithString: title), picker]
            })
            tuning.xPlacement = .leading
            tuning.rowSpacing = 4
            revert.target = target
            revert.action = #selector(revertModelTuning)
            more.addItem(withTitle: Self.moreTitle)
            more.setAccessibilityLabel(Self.moreTitle)
            more.menu?.delegate = target
            more.menu?.autoenablesItems = false
            let extras = NSStackView(views: [revert, more])
            extras.spacing = 8
            func popupRow(_ label: String, _ popup: NSPopUpButton, _ action: Selector) -> NSStackView {
                popup.setAccessibilityLabel(label)
                popup.target = target
                popup.action = action
                return NSStackView(views: [NSTextField(labelWithString: label), popup])
            }
            profile.addItems(withTitles: ["Single Server", "Chat + Embeddings"])
            let profileRow = popupRow("Server Profile", profile, #selector(selectProfile(_:)))
            singleRole.menu?.autoenablesItems = false
            for choice in RoleChoice.allCases {
                singleRole.addItem(withTitle: choice.rawValue.capitalized)
                singleRole.lastItem?.representedObject = choice.rawValue
            }
            let roleRow = popupRow("Server Role", singleRole, #selector(selectSingleRole(_:)))
            singleRoleRow = roleRow
            chatModel.identifier = NSUserInterfaceItemIdentifier("chatModel")
            embeddingsModel.identifier = NSUserInterfaceItemIdentifier("embeddingsModel")
            for control in [chatModel, embeddingsModel] {
                control.widthAnchor.constraint(lessThanOrEqualToConstant: 330).isActive = true
                control.cell?.lineBreakMode = .byTruncatingMiddle
                control.menu?.autoenablesItems = false
            }
            let chat = popupRow("Chat Model", chatModel, #selector(selectPairModel(_:)))
            let embed = popupRow("Embeddings Model", embeddingsModel, #selector(selectPairModel(_:)))
            let editEmbeddings = button("Edit…", "Edit Embeddings Port", #selector(editEmbeddingsPort))
            let resetEmbeddings = button("Reset", "Reset Embeddings Port", #selector(resetEmbeddingsPort))
            let embedPort = NSStackView(views: [embeddingsPort, editEmbeddings, resetEmbeddings])
            let pair = NSStackView(views: [chat, embed, embedPort])
            pair.orientation = .vertical
            pair.alignment = .leading
            pair.spacing = 4
            pairSettings = pair
            let settings = NSStackView(views: [profileRow, roleRow, pair, binds, tuning, extras])
            settings.orientation = .vertical
            settings.alignment = .leading
            settings.spacing = 8
            let keys: [NSView] = [profile, singleRole, chatModel, embeddingsModel, editEmbeddings, resetEmbeddings,
                                  editHost, resetHost, editPort, resetPort] + pickers + [revert, more]
            return (settings, keys)
        }

        init(target: AppDelegate, isInspection: Bool) {
            self.target = target
            let frame = NSRect(origin: .zero, size: isInspection ? NSSize(width: 660, height: 702) : Self.compactSize)
            content = NSView(frame: frame)
            panel = isInspection ? NSPanel(contentRect: frame, styleMask: [.titled, .closable, .resizable],
                                           backing: .buffered, defer: false) : nil
            super.init()

            func actionRow(_ titles: [String]) -> NSStackView {
                let buttons = titles.map { title in
                    let action = #selector(performAction(_:))
                    return isInspection ? NSButton(title: title, target: self, action: action)
                        : DropdownButton(title: title, target: self, action: action)
                }
                actionButtons += buttons
                let row = NSStackView(views: buttons)
                row.spacing = 8
                return row
            }
            let top = actionRow(["Start Server", "Start Pair", "Stop Server", "Stop Pair", "Open Web Chat", "Quit"])
            topActions = top
            stopPairButton = actionButtons.first { $0.title == "Stop Pair" }
            serverActions = actionRow(["Restart Server", "Unload Model", "Apply Model"])
            transitionActions = actionRow(["Apply Single"])
            lifecycleRows = [
                serverActions,
                transitionActions,
                actionRow(["Start Chat", "Stop Chat", "Restart Chat"]),
                actionRow(["Start Embeddings", "Stop Embeddings", "Restart Embeddings"]),
                actionRow(["Retry Chat Check", "Retry Embeddings Check"]),
            ]
            let footer = actionRow([CopyKind.apiEndpoint.title, CopyKind.modelID.title])
            footerActions = footer
            let embeddingsCopies = actionRow(["Copy Embeddings Endpoint (/v1)", "Copy Embeddings Model ID"])
            pairCopies = embeddingsCopies
            var settingsViews: [NSView] = []
            trailingKeys = embeddingsCopies.arrangedSubviews
            if let panel {
                panel.contentView = content
                panel.title = "Settings & Inspection"
                panel.isReleasedWhenClosed = false
                panel.hidesOnDeactivate = false
                panel.delegate = self
                panel.minSize = NSSize(width: Self.compactSize.width, height: 540)
                panel.center()
                let close = NSButton(title: "Close", target: panel, action: #selector(NSWindow.close))
                close.keyEquivalent = "\u{1b}"
                close.keyEquivalentModifierMask = []
                footer.spacing = 2
                footer.addArrangedSubview(close)
                let (settings, keys) = settingsControls(target: target)
                settingsViews = [settings]
                trailingKeys += keys
            } else {
                let settings = DropdownButton(title: "Settings…", target: target, action: #selector(openInspection))
                settings.setAccessibilityLabel("Settings & Inspection")
                serverActions.addArrangedSubview(settings)
                settingsButton = settings
            }

            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("model"))
            column.resizingMask = .autoresizingMask
            modelList.addTableColumn(column)
            modelList.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
            modelList.headerView = nil
            modelList.usesAlternatingRowBackgroundColors = true
            modelList.dataSource = self
            modelList.delegate = self
            modelList.isDropdown = !isInspection
            modelList.setAccessibilityLabel("Models")
            let modelScroll = NSScrollView()
            modelScroll.borderType = .bezelBorder
            modelScroll.hasVerticalScroller = true
            modelScroll.documentView = modelList
            let modelHelp = NSTextField(labelWithString: "Models")
            modelViews = [modelHelp, modelScroll]
            let bottom = NSStackView(views: modelViews + lifecycleRows + [embeddingsCopies] + settingsViews + [footer])
            bottom.orientation = .vertical
            bottom.alignment = .leading
            bottom.spacing = 4

            if let text = readout.documentView as? NSTextView {
                text.isEditable = false
                text.isSelectable = false
                text.drawsBackground = false
                text.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
                text.textContainerInset = NSSize(width: 6, height: 6)
                text.setAccessibilityLabel("Listener and metrics")
            }
            readout.hasVerticalScroller = true
            readout.borderType = .bezelBorder
            for view in [top, chat, readout, bottom] {
                view.translatesAutoresizingMaskIntoConstraints = false
                content.addSubview(view)
            }
            readoutBelowBanner = readout.topAnchor.constraint(equalTo: chat.bottomAnchor, constant: 8)
            readoutBelowActions = readout.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 8)
            NSLayoutConstraint.activate([
                top.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
                top.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
                top.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -12),
                chat.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 4),
                chat.leadingAnchor.constraint(equalTo: top.leadingAnchor),
                chat.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
                readoutBelowBanner,
                readout.leadingAnchor.constraint(equalTo: chat.leadingAnchor),
                readout.trailingAnchor.constraint(equalTo: chat.trailingAnchor),
                readout.bottomAnchor.constraint(equalTo: bottom.topAnchor, constant: -8),
                bottom.leadingAnchor.constraint(equalTo: chat.leadingAnchor),
                bottom.trailingAnchor.constraint(equalTo: chat.trailingAnchor),
                bottom.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
                modelScroll.widthAnchor.constraint(equalTo: bottom.widthAnchor),
                modelScroll.heightAnchor.constraint(equalToConstant: 96),
            ])
            linkKeys()
            panel?.initialFirstResponder = modelList
        }

        private func linkKeys() {
            let keyViews = (topActions.arrangedSubviews + [modelList] + lifecycleRows.flatMap(\.arrangedSubviews) +
                trailingKeys + footerActions.arrangedSubviews).filter { !$0.isHiddenOrHasHiddenAncestor && $0.isDescendant(of: content) }
            for (view, next) in zip(keyViews, keyViews.dropFirst()) { view.nextKeyView = next }
            keyViews.last?.nextKeyView = keyViews.first
        }

        func decodeViewport(lane: RefreshTrace.Lane, shown: Bool) -> (RefreshTrace.Viewport, Int?) {
            guard let text = readout.documentView as? NSTextView else { return (.noLayout, nil) }
            return AppDelegate.decodeViewport(in: text, row: decodeRows[lane], shown: shown)
        }

        func focusModels() {
            guard let window = content.window else { return }
            window.makeKey()
            let first = modelList.isHiddenOrHasHiddenAncestor
                ? topActions.arrangedSubviews.first { !$0.isHidden } : modelList
            window.makeFirstResponder(first)
        }

        @objc private func performAction(_ sender: NSButton) {
            if let item = actionItem(named: sender.title) { target?.dispatch(item) }
        }

        private var syncingSelection = false

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !syncingSelection, let item = modelItem(at: modelList.selectedRow) else { return }
            target?.dispatch(item)
        }

        func windowDidResignKey(_ notification: Notification) { dismissUnlessEditing() }

        func dismissUnlessEditing() {
            if !editing { panel?.orderOut(nil) }
        }

        func numberOfRows(in tableView: NSTableView) -> Int { modelItems.count }

        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
            modelItem(at: row)?.action != nil
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            let cell = NSTextField(labelWithString: "")
            cell.lineBreakMode = .byTruncatingMiddle
            updateModelCell(cell, from: modelItems[row])
            return cell
        }

        private func updateModelCell(_ cell: NSTextField, from item: NSMenuItem) {
            if cell.stringValue != item.title { cell.stringValue = item.title }
            cell.textColor = item.isEnabled ? .labelColor : .secondaryLabelColor
        }

        private func modelFile(_ item: NSMenuItem) -> String? { item.representedObject as? String }

        func modelItem(at row: Int) -> NSMenuItem? {
            modelItems.indices.contains(row) ? modelItems[row] : nil
        }

        private func updateModels(from snapshot: NSMenu) {
            let items = snapshot.items.drop(while: { !$0.isSeparatorItem }).dropFirst().prefix { !$0.isSeparatorItem }
            syncingSelection = true
            defer { syncingSelection = false }
            // Labels, checkmarks and enabled state are not structural changes.
            // In particular do not reload the table or reselect on poll publication.
            if items.count == modelItems.count &&
                zip(items, modelItems).allSatisfy({ modelFile($0.0) == modelFile($0.1) }) {
                for (row, item) in items.enumerated()
                    where item.title != modelItems[row].title || item.isEnabled != modelItems[row].isEnabled {
                    modelItems[row] = item
                    if let cell = modelList.view(atColumn: 0, row: row, makeIfNecessary: false) as? NSTextField {
                        updateModelCell(cell, from: item)
                    }
                }
            } else {
                modelItems = Array(items)
                modelList.reloadData()
            }
            if let file = target?.selectedModel, !file.isEmpty,
               let row = modelItems.firstIndex(where: { modelFile($0) == file }) {
                if modelList.selectedRow != row {
                    modelList.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                    modelList.scrollRowToVisible(row)
                }
            } else if modelList.selectedRow != -1 { modelList.deselectAll(nil) }
        }

        private func group(_ title: String) -> NSMenuItem? {
            advanced?.items.first { $0.submenu?.title == title }
        }

        func settingItem(for control: NSSegmentedControl) -> NSMenuItem? {
            guard control.isEnabled, control.selectedSegment >= 0, let index = pickers.firstIndex(of: control),
                  let choices = group(Self.tuningGroups[index])?.submenu,
                  let item = choices.item(at: control.selectedSegment), item.isEnabled else { return nil }
            return item
        }

        private func updateProfile() {
            guard let target else { return }
            let combined = target.combined
            pairCopies?.isHidden = !target.pairControls
            for view in modelViews { view.isHidden = combined }
            var keyLayoutChanged = false
            for button in actionButtons {
                let hidden = actionItem(named: button.title) == nil
                if button.isHidden != hidden {
                    button.isHidden = hidden
                    keyLayoutChanged = true
                }
            }
            let stopPairRow = combined ? topActions! : transitionActions!
            if !stopPairRow.arrangedSubviews.contains(stopPairButton) {
                // Reuse the action when the saved profile and live pair differ.
                if combined {
                    transitionActions.removeView(stopPairButton)
                    topActions.insertArrangedSubview(stopPairButton, at: 3)
                } else {
                    topActions.removeView(stopPairButton)
                    transitionActions.addArrangedSubview(stopPairButton)
                }
                if let settingsButton {
                    // Paired mode has no Single Server lifecycle row.
                    let (source, destination) = combined ? (serverActions!, footerActions!) : (footerActions!, serverActions!)
                    if source.arrangedSubviews.contains(settingsButton) {
                        source.removeView(settingsButton)
                        destination.addArrangedSubview(settingsButton)
                    }
                }
                keyLayoutChanged = true
            }
            for row in lifecycleRows { row.isHidden = row.arrangedSubviews.allSatisfy(\.isHidden) }
            singleRoleRow?.isHidden = combined
            pairSettings?.isHidden = !combined
            if keyLayoutChanged { linkKeys() }
            guard panel != nil else { return }
            profile.selectItem(at: combined ? 1 : 0)
            singleRole.selectItem(withTitle: target.roleChoice.rawValue.capitalized)
            guard combined else { return }
            let available = modelItems.compactMap(modelFile)
            for (picker, saved) in [(chatModel, target.chatModel), (embeddingsModel, target.embeddingsModel)] {
                if available != modelChoices || picker.numberOfItems == 0 ||
                    (!saved.isEmpty && picker.item(withTitle: saved) == nil) {
                    picker.removeAllItems()
                    picker.addItem(withTitle: "Choose a model…")
                    for file in available { picker.addItem(withTitle: file); picker.lastItem?.representedObject = file }
                    if !saved.isEmpty && !available.contains(saved) {
                        picker.addItem(withTitle: saved)
                        picker.lastItem?.representedObject = saved
                        picker.lastItem?.isEnabled = false
                    }
                }
                picker.selectItem(withTitle: saved)
                if saved.isEmpty { picker.selectItem(at: 0) }
            }
            modelChoices = available
            embeddingsPort.stringValue = "Embeddings Port: \(target.embeddingsPortText)"
        }

        func update(from snapshot: NSMenu, chatStatus: String?, traceRows: Bool = false) {
            self.snapshot = snapshot
            let banner = chatStatus ?? ""
            if chat.stringValue != banner { chat.stringValue = banner }
            let hideBanner = chatStatus == nil
            if chat.isHidden != hideBanner {
                (hideBanner ? readoutBelowBanner : readoutBelowActions).isActive = false
                (hideBanner ? readoutBelowActions : readoutBelowBanner).isActive = true
                chat.isHidden = hideBanner
            }
            updateModels(from: snapshot)
            updateProfile()
            let label = target?.primaryPortTitle ?? "Server Port"
            let hostItem = group(Self.hostTitle), portItem = group(label)
            if panel != nil {
                if let title = hostItem?.title, host.stringValue != title { host.stringValue = title }
                if let title = portItem?.title, port.stringValue != title {
                    port.stringValue = title
                    editPort.setAccessibilityLabel("Edit \(label)")
                    resetPort.setAccessibilityLabel("Reset \(label)")
                }
                let canRevert = advanced?.items.first { $0.action == #selector(revertModelTuning) }?.isEnabled == true
                if revert.isEnabled != canRevert { revert.isEnabled = canRevert }
            }
            for (title, picker) in zip(Self.tuningGroups, pickers) {
                guard let group = group(title), let choices = group.submenu else { continue }
                let items = choices.items
                if picker.segmentCount != items.count {
                    picker.segmentCount = items.count
                    for (index, item) in items.enumerated() {
                        let label = item.title.hasSuffix(" ✓") ? String(item.title.dropLast(2)) : item.title
                        if title == "KV Cache" {
                            picker.setLabel(label, forSegment: index)
                            picker.setWidth(46, forSegment: index)
                        } else if title == "Workload Presets", let details = label.range(of: " (") {
                            picker.setLabel(String(label[..<details.lowerBound]), forSegment: index)
                            (picker.cell as? NSSegmentedCell)?.setToolTip(label, forSegment: index)
                        } else {
                            picker.setLabel(label, forSegment: index)
                        }
                    }
                }
                let selected = items.firstIndex { $0.title.hasSuffix(" ✓") } ?? -1
                if picker.selectedSegment != selected { picker.selectedSegment = selected }
                if picker.isEnabled != group.isEnabled { picker.isEnabled = group.isEnabled }
            }

            if let text = readout.documentView as? NSTextView {
                let status = snapshot.items.prefix { !$0.isSeparatorItem }
                var lines: [String] = []
                var pressure: (range: NSRange, color: NSColor, line: NSRange)?
                var start = 0
                if !decodeRows.isEmpty { decodeRows.removeAll(keepingCapacity: traceRows) }
                lines.reserveCapacity(status.count)
                // Only generated telemetry items carry tags. Untrusted status
                // text contributes length, never a decode or pressure marker.
                for item in status {
                    let line = item.title
                    let length = line.utf16.count
                    lines.append(line)
                    if traceRows, let decode = item.representedObject as? TraceDecode {
                        decodeRows[decode.lane] = (NSRange(location: start, length: length), decode.value)
                    } else if let dot = item.representedObject as? MemoryTelemetry.PressureDot {
                        pressure = (NSRange(location: start + dot.offset, length: 1), dot.color,
                                    NSRange(location: start, length: length))
                    }
                    start += length + 1 // The separator used by joined(separator:) below.
                }
                if let advanced {
                    for item in [hostItem, portItem] {
                        if let items = item?.submenu?.items { lines += items.filter { $0.action == nil }.map(\.title) }
                    }
                    lines += advanced.items.filter {
                        !$0.isSeparatorItem && $0.action == nil && $0.submenu == nil
                    }.map(\.title)
                }
                let value = lines.joined(separator: "\n")
                if text.string != value {
                    if pressure != nil || styledPressure {
                        let replacement = NSMutableAttributedString(string: value, attributes: [
                            .font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular),
                            .foregroundColor: NSColor.labelColor,
                        ])
                        if let pressure {
                            // The 490 pt dropdown leaves 425 pt after scroll chrome and text insets.
                            // Fit only the generated row, even before the popover has laid out.
                            let line = (value as NSString).substring(with: pressure.line) as NSString
                            for size in stride(from: NSFont.systemFontSize, through: 10, by: -0.5) {
                                let font = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .regular)
                                if line.size(withAttributes: [.font: font]).width <= 422 || size == 10 {
                                    replacement.addAttribute(.font, value: font, range: pressure.line)
                                    break
                                }
                            }
                            replacement.addAttribute(.foregroundColor, value: pressure.color, range: pressure.range)
                        }
                        if let storage = text.textLayoutManager?.textContentManager as? NSTextContentStorage {
                            storage.performEditingTransaction { storage.textStorage?.setAttributedString(replacement) }
                        } else {
                            text.textStorage?.setAttributedString(replacement)
                        }
                    } else {
                        text.string = value
                    }
                    styledPressure = pressure != nil
                }
            }
            // Keep the top edge fixed and respect a manually resized panel.
            if let panel, abs(content.bounds.height - automaticHeight) < 1 {
                let height: CGFloat = target?.idleLayout == true ? fittedIdleHeight(limit: 702) : 702
                let delta = height - content.bounds.height
                if abs(delta) >= 1 {
                    var frame = panel.frame
                    frame.origin.y -= delta
                    frame.size.height += delta
                    panel.setFrame(frame, display: true)
                    automaticHeight = content.bounds.height
                }
            }
            for button in actionButtons {
                guard let item = actionItem(named: button.title) else { continue }
                if button.isEnabled != item.isEnabled { button.isEnabled = item.isEnabled }
                if button.keyEquivalent != item.keyEquivalent {
                    button.keyEquivalent = item.keyEquivalent
                    button.keyEquivalentModifierMask = item.keyEquivalentModifierMask
                }
            }
        }

        // Size only the idle readout; keep room for active telemetry and let
        // unusually long diagnostics scroll at the normal maximum height.
        func fittedIdleHeight(limit: CGFloat) -> CGFloat {
            guard let text = readout.documentView as? NSTextView else { return limit }
            content.layoutSubtreeIfNeeded()
            let width = max(1, readout.bounds.width - 42)
            let bounds = text.attributedString().boundingRect(with: NSSize(width: width, height: .greatestFiniteMagnitude),
                                                              options: [.usesLineFragmentOrigin, .usesFontLeading])
            let chrome = content.bounds.height - readout.bounds.height
            return min(limit, ceil(chrome + max(18, bounds.height) + 20))
        }

        func actionItem(named title: String) -> NSMenuItem? { snapshot?.item(withTitle: title) }
    }

    private func runAlert(_ alert: NSAlert) -> NSApplication.ModalResponse {
        let surface = inspection
        let wasEditing = surface?.editing == true
        surface?.editing = true
        defer { surface?.editing = wasEditing }
        return alert.runModal()
    }

    func sa(_ t: String, _ m: String) {
        DispatchQueue.main.async {
            let a = NSAlert(); a.messageText = t; a.informativeText = m
            _ = self.runAlert(a)
        }
    }
}

#if !MENU_TEST
@main
struct MenuBarApp {
    static func main() {
        let app = NSApplication.shared
        let d = AppDelegate(); app.delegate = d; app.setActivationPolicy(.accessory); app.run()
    }
}
#endif
