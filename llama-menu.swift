// llama-menu.swift — menu bar app (build with bash build.sh)

import Cocoa
import Foundation

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSPopoverDelegate {
    var statusItem: NSStatusItem!
    private var inspection: StatusSurface?
    private var dropdown: StatusSurface?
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
    private var child: OwnedChild?
    private var changing = false
    private var blockedEndpoint: Bind?
    private var externalRows: [String] = []
    private var ownedRows: [String] = []
    private var idleFallback: (target: Bind, health: Health)?
    private var preflight: Task<Void, Never>?
    var currentModel: String = ""
    var isRunning: Bool { child != nil }
    private var lastHealth: Health?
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

    private var observation = MenuObservation()
    private var polling: Task<Void, Never>?

    var launchEnvironment = LaunchEnvironment()
    var modelsDir: String { launchEnvironment.modelsDirectory }
    private var ownedEndpoint: Bind?
    private var appliedSettings: GUISettings?
    private var ownedCredential: BackendKey?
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

    func formatSize(_ bytes: Int64) -> String {
        let gb = Double(bytes) / 1_000_000_000
        if gb >= 1 { return String(format: "%.1f GB", gb) }
        let mb = Double(bytes) / 1_000_000
        return String(format: "%.0f MB", mb)
    }

    func ctx(_ v: Int) -> String { v >= 1024 ? "\(v/1024)K" : "\(v)" }

    private var modelTuningEditable: Bool { !currentModel.isEmpty && customFlags.isEmpty }

    private func loadedModelTuning(for model: String) -> ModelTuning {
        GUISettings.load(for: launchEnvironment.modelPath(model), defaults: preferences).modelTuning()
    }

    private func displayedModelTuning() -> ModelTuning {
        guard modelTuningEditable else { return settings.modelTuning() }
        return loadedModelTuning(for: currentModel)
    }

    private func saveModelTuning(_ tuning: ModelTuning) {
        guard modelTuningEditable, let tuning = tuning.validated else { return }
        GUISettings.saveModelTuning(tuning, for: launchEnvironment.modelPath(currentModel), defaults: preferences)
        settings.applyModelTuning(tuning)
        updateMenu()
    }

    private func modelTuningSummary(_ tuning: ModelTuning) -> String {
        return "Model tuning: Context \(ctx(tuning.contextSize)), Batch \(tuning.batchSize), KV \(tuning.kvCacheType.uppercased()), Parallel \(tuning.parallelLabel) — saved for next generated launch/restart"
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
            MainActor.assumeIsolated { self?.checkHealth() }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    // ─── MENU ────────────────────────────────────────────────────────────────────

    @objc func updateMenu() {
        let visibleDropdown = dropdown != nil && statusPopover.isShown ? dropdown : nil
        let visibleInspection = inspection?.panel?.isVisible == true ? inspection : nil
        guard visibleDropdown != nil || visibleInspection != nil else { return }
        let status = chatStatus
        visibleDropdown?.update(from: makeDropdownMenu(), chatStatus: status)
        visibleInspection?.update(from: makeMenu(), chatStatus: status)
    }

    private var chatStatus: String {
        guard let serverURL else { return "Web chat: no valid address configured" }
        let state: String
        if child?.stopping == true { state = "server stopping" }
        else if child == nil { state = "configured address; no managed server" }
        else if modelLoaded {
            state = observation.choice.selection?.ownedEndpoint == ownedEndpoint
                ? "server ready" : "server ready; listener not uniquely verified"
        } else { state = lastHealth?.message ?? "checking server readiness" }
        return "Web chat: \(serverURL) — \(state)"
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
            statusPopover.contentSize = surface.content.frame.size
        }
        modelFiles = scanModelFiles()
        surface.update(from: makeDropdownMenu(), chatStatus: chatStatus)
        statusPopover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        if statusPopover.isShown {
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
        modelFiles = scanModelFiles()
        surface.update(from: makeMenu(), chatStatus: chatStatus)
        if NSApp.isRunning { NSApp.activate() }
        surface.panel?.makeKeyAndOrderFront(nil)
    }

    func applicationDidResignActive(_ notification: Notification) {
        if dropdown != nil { statusPopover.close() }
        inspection?.dismissUnlessEditing()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === inspection?.more.menu else { return }
        let advanced = makeAdvancedMenu(configured: configuredEndpoint, metrics: nil, drafts: modelFiles?.drafts ?? [])
        let actions = advanced.items.filter { item in
            if let submenu = item.submenu { return !StatusSurface.directGroups.contains(submenu.title) }
            return item.action != nil && item.action != #selector(revertModelTuning)
        }
        advanced.removeAllItems()
        menu.items = [NSMenuItem(title: StatusSurface.moreTitle, action: nil, keyEquivalent: "")] + actions
    }

    @objc private func chooseInspectionSetting(_ control: NSSegmentedControl) {
        guard let item = inspection?.settingItem(for: control), let action = item.action else { return }
        NSApp.sendAction(action, to: item.target, from: item)
    }

    private func dispatch(_ item: NSMenuItem) {
        guard item.isEnabled, let action = item.action else { return }
        NSApp.sendAction(action, to: item.target, from: item)
    }

    private var canReplace: Bool { !changing && (!isRunning || (modelLoaded && child?.stopping == false)) }
    private func canLaunch(to endpoint: Bind?) -> Bool {
        guard let endpoint else { return false }
        return canReplace && (isRunning || blockedEndpoint != endpoint)
    }

    func makeDropdownMenu() -> NSMenu { makeMenu(compact: true) }

    func makeMenu() -> NSMenu { makeMenu(compact: false) }

    private func makeMenu(compact: Bool) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let files = modelFiles ?? scanModelFiles()
        let configured = configuredEndpoint
        let next = try? configured.get()
        let canLaunch = self.canLaunch(to: next?.endpoint)
        let switchSettings = settingsForLaunch(applyPending: false)
        let canSwitchModel = customFlags.isEmpty && !isRunning ? canLaunch :
            self.canLaunch(to: try? LaunchCore.guiEndpoint(switchSettings, environment: launchEnvironment).endpoint)
        let metrics = observation.metrics()
        let externalStatus = externalRows.isEmpty ? nil : "Started outside llama-menu · read-only"
        let fallback = !isRunning && idleFallback?.target == next?.endpoint ? idleFallback : nil
        let fallbackStatus: String?
        if let fallback, fallback.health.endpoint != .unavailable {
            if compact {
                let state = fallback.health.endpoint == .occupied ? "occupied" : "status unknown"
                fallbackStatus = "Endpoint \(fallback.target) \(state)"
            } else {
                fallbackStatus = Inventory(fallback: fallback.health).fallbackTitle(at: fallback.target)
            }
        } else {
            fallbackStatus = nil
        }
        let endpointStatus = compact ? externalStatus ?? fallbackStatus : externalRows.first ?? fallbackStatus

        // Status — concise, fits in menu bar
        let statusTitle: String
        if child?.stopping == true {
            statusTitle = "Stopping..."
        } else if changing {
            statusTitle = "Checking endpoint..."
        } else if !isRunning, case .failure(let error) = configured {
            statusTitle = error.localizedDescription
        } else if !isRunning, let endpointStatus {
            statusTitle = endpointStatus
        } else if modelLoaded {
            if let rate = metrics.live?.generationRate, rate > 0 {
                statusTitle = String(format: "● %@ ~%.0f tok/s", currentModel, rate)
            } else if let rate = metrics.live?.promptRate, rate > 0 {
                statusTitle = "● \(currentModel) reading..."
            } else {
                let idleMin = Int(Date().timeIntervalSince(lastActivity) / 60)
                let idleStr = idleMin > 0 ? " idle \(idleMin)m" : ""
                statusTitle = "● \(currentModel)\(idleStr)"
            }
        } else if isRunning {
            let status = lastHealth?.message ??
                (ownedCredential == nil ? "checking readiness" : ProbeError.backendAuthenticationNotVerified.message)
            statusTitle = "● \(currentModel) \(status)..."
        } else if !compact && polling != nil && idleFallback?.target != next?.endpoint {
            statusTitle = "Checking endpoint..."
        } else {
            statusTitle = "○ Stopped"
        }
        func addStatus(_ title: String) {
            menu.addItem(withTitle: title, action: nil, keyEquivalent: "").isEnabled = false
        }
        addStatus(statusTitle)
        let inspectingExternal = !isRunning && !changing && externalStatus != nil
        let selection = inspectingExternal ? observation.choice.selection : nil
        let legacyExternalReadout = !isRunning && !changing && (externalStatus != nil || fallbackStatus != nil)
        if compact {
            if let ownedEndpoint {
                addStatus("This app · \(ownedEndpoint)")
                addMeasurements(metrics, to: menu)
            }
            if let externalStatus {
                if externalStatus != statusTitle { addStatus(externalStatus) }
                if let selection {
                    addStatus("\(selection.observation.address) — \(observation.health?.message ?? "unknown")")
                    addExternalTelemetry(metrics, to: menu)
                } else if inspectingExternal {
                    addStatus(observation.choice == .ambiguous
                              ? "Multiple or overlapping listeners" : "No verified loopback listener")
                }
            }
            if let fallbackStatus, fallbackStatus != statusTitle { addStatus(fallbackStatus) }
        } else {
            if ownedCredential != nil && modelLoaded { addStatus("Auth: authenticated backend") }
            let selectedRow = selection.map {
                Inventory.Row(observation: $0.observation, health: observation.health).externalTitle
            }
            for title in externalRows {
                if title != statusTitle { addStatus(title) }
                if title == selectedRow { addExternalTelemetry(metrics, to: menu) }
            }
            for title in ownedRows { addStatus(title) }
            if let fallbackStatus, fallbackStatus != statusTitle { addStatus(fallbackStatus) }
            if let child, ownedRows.isEmpty, let ownedEndpoint {
                let status = child.stopping ? "stopping" : "checking readiness"
                addStatus("This app  PID: \(child.pid)  \(ownedEndpoint) — \(status)")
            }
            if legacyExternalReadout && selectedRow == nil {
                let reason = observation.choice == .ambiguous
                    ? "ambiguous listeners (multiple or overlapping sockets)" : "no verified loopback listener"
                addStatus("Telemetry: \(reason)")
            }
        }
        menu.addItem(NSMenuItem.separator())

        // Model list with sizes
        for m in files.models {
            let check = (isRunning && modelLoaded && currentModel == m.file) ? " ✓" : ""
            let item = NSMenuItem(title: "\(m.file) (\(formatSize(m.size)))\(check)", action: #selector(switchModel(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = m.file; item.isEnabled = canSwitchModel; menu.addItem(item)
        }
        if files.models.isEmpty {
            let i = NSMenuItem(title: "No .gguf files in \(modelsDir)", action: nil, keyEquivalent: "")
            i.isEnabled = false; menu.addItem(i)
        }

        menu.addItem(NSMenuItem.separator())

        if !compact {
            let ai = NSMenuItem(title: Self.advancedTitle, action: nil, keyEquivalent: "")
            ai.submenu = makeAdvancedMenu(configured: configured, metrics: legacyExternalReadout ? nil : metrics, drafts: files.drafts)
            menu.addItem(ai)
            menu.addItem(NSMenuItem.separator())
        }

        // Server control
        let ul = NSMenuItem(title: "Unload Model", action: #selector(unload), keyEquivalent: "u"); ul.target = self; menu.addItem(ul)
        menu.addItem(NSMenuItem.separator())
        let s = NSMenuItem(title: "Start Server", action: #selector(startServer), keyEquivalent: "s"); s.target = self; menu.addItem(s)
        let x = NSMenuItem(title: "Stop Server", action: #selector(stopServer), keyEquivalent: "x"); x.target = self; menu.addItem(x)
        let r = NSMenuItem(title: "Restart Server", action: #selector(restartServer), keyEquivalent: "r"); r.target = self; menu.addItem(r)
        menu.addItem(NSMenuItem.separator())
        let gateway = copyAssociation()
        addCopyItem(.apiEndpoint, gateway: gateway, to: menu)
        addCopyItem(.modelID, gateway: gateway, to: menu)
        let wl = NSMenuItem(title: "Open Web Chat", action: #selector(openWeb), keyEquivalent: "w"); wl.target = self; menu.addItem(wl)
        menu.addItem(withTitle: "Refresh Server", action: #selector(refreshServer), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Refresh Chat", action: #selector(checkHealth), keyEquivalent: "").target = self
        let q = NSMenuItem(title: "Quit", action: #selector(quitApp), keyEquivalent: "q"); q.target = self; menu.addItem(q)

        s.isEnabled = canLaunch && !isRunning
        x.isEnabled = !changing && child?.stopping == false
        ul.isEnabled = x.isEnabled
        r.isEnabled = canLaunch && isRunning
        wl.isEnabled = (ownedEndpoint ?? next?.endpoint)?.directURL != nil
        return menu
    }

    private func makeAdvancedMenu(configured: Result<(endpoint: Bind, hostSource: String, portSource: String), Error>,
                                  metrics: MenuObservation.Readout?, drafts: [ModelFile]) -> NSMenu {
        let next = try? configured.get()
        let displayedTuning = displayedModelTuning()
        let adv = NSMenu(title: Self.advancedTitle)
        adv.autoenablesItems = false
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

        if modelTuningEditable {
            adv.addItem(withTitle: modelTuningSummary(displayedTuning), action: nil, keyEquivalent: "").isEnabled = false
        } else {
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
        let portMenu = bindMenu("Server Port", value: String(settings.serverPort), defaultValue: String(Bind.standard.port),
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
        bindNote("Binding is not authentication; HTTP is not TLS.", in: adv)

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
            if let selected = observation.choice.selection {
                let source = selected.observation
                metricsMenu.addItem(withTitle: "PID: \(source.runtime.pid)  \(source.address)", action: nil, keyEquivalent: "")
            }
            addMeasurements(metrics, to: metricsMenu)
            let metricsItem = NSMenuItem(title: Self.metricsTitle, action: nil, keyEquivalent: "")
            metricsItem.submenu = metricsMenu; adv.addItem(metricsItem)
        }

        adv.addItem(NSMenuItem.separator())
        let cf = NSMenuItem(title: "Custom Flags...", action: #selector(customCmd), keyEquivalent: "e"); cf.target = self; adv.addItem(cf)
        cf.isEnabled = (try? launchEnvironment.backendMode()) == .local
        let rd = NSMenuItem(title: "Reset to Defaults", action: #selector(resetAll), keyEquivalent: ""); rd.target = self; adv.addItem(rd)
        return adv
    }

    func toggleItem(_ t: String, on: Bool, action: Selector) -> NSMenuItem {
        let i = NSMenuItem(title: "\(t): \(on ? "ON" : "OFF")", action: action, keyEquivalent: ""); i.target = self; return i
    }

    // ─── TOGGLES ─────────────────────────────────────────────────────────────────

    @objc func tMlock() { settings.useMlock.toggle(); applyLaunchTuning() }
    @objc func tPrio() { settings.useHighPrio.toggle(); applyLaunchTuning() }
    @objc func tFA() { settings.useFlashAttn.toggle(); applyLaunchTuning() }
    @objc func toggleSpec() { useSpeculative.toggle(); applyLaunchTuning() }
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
        let modelPath = launchEnvironment.modelPath(currentModel)
        GUISettings.removeModelTuning(for: modelPath, defaults: preferences)
        settings.applyModelTuning(GUISettings.load(for: modelPath, defaults: preferences).modelTuning())
        updateMenu()
    }
    @objc func setSamplingPreset(_ s: NSMenuItem) {
        if let p = s.representedObject as? String, let preset = SamplingPreset(rawValue: p) { settings.sampling = preset }
        applyLaunchTuning()
    }

    private func applyLaunchTuning() {
        if isRunning { launch(model: currentModel, flags: customFlags, applyPending: false) } else { updateMenu() }
    }

    @objc private func editServerHost() {
        editBindField("Server Host", value: settings.serverHost, help: "Enter a numeric IP assigned to this Mac.") {
            try settings.selectServerHost($0, defaults: preferences, check: launchEnvironment.bindAddressAvailability)
        }
    }

    @objc private func editServerPort() {
        editBindField("Server Port", value: String(settings.serverPort), help: "Enter a port from 1 to 65535.") {
            try settings.selectServerPort($0, defaults: preferences)
        }
    }

    private func editBindField(_ name: String, value: String, help: String, save: (String) throws -> Void) {
        let alert = NSAlert()
        alert.messageText = name
        alert.informativeText = "\(help) Use Restart Server to apply changes to a running server."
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
        updateMenu()
    }

    @objc func resetAll() {
        settings.reset(defaults: preferences)
        useSpeculative = false; draftModel = ""; customFlags = []
        updateMenu()
    }

    func editorArguments() throws -> [String] {
        var seed = settingsForLaunch(applyPending: false)
        if customFlags.isEmpty && !currentModel.isEmpty {
            seed.applyModelTuning(loadedModelTuning(for: currentModel))
        }
        return try LaunchCore.guiArguments(seed, modelPath: launchEnvironment.modelPath(currentModel),
                                           draftPath: selectedDraft.map(launchEnvironment.modelPath),
                                           custom: customFlags, environment: launchEnvironment)
    }

    @objc func customCmd() {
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
                launch(model: currentModel, flags: try ArgumentText.parse(i.stringValue), applyPending: false)
            } catch { sa("Invalid flags", error.localizedDescription) }
        }
    }

    // ─── MODEL SWITCHING ─────────────────────────────────────────────────────────

    @objc func switchModel(_ s: NSMenuItem) {
        guard let f = s.representedObject as? String else { return }
        launch(model: f, flags: [], applyPending: false)
    }

    // ─── SERVER CONTROL ─────────────────────────────────────────────────────────

    var selectedDraft: String? { useSpeculative && !draftModel.isEmpty ? draftModel : nil }

    @objc func startServer() {
        guard !isRunning else { return }
        launch(model: currentModel, flags: customFlags, applyPending: true)
    }

    @objc func restartServer() {
        guard isRunning else { return }
        launch(model: currentModel, flags: customFlags, applyPending: true)
    }

    private struct PreparedLaunch {
        let plan: LaunchPlan
        let settings: GUISettings
        let model: String
        let flags: [String]
    }

    private func launch(model: String, flags: [String], applyPending: Bool) {
        guard canReplace else { return }
        var launchSettings = settingsForLaunch(applyPending: applyPending)
        if flags.isEmpty && !model.isEmpty {
            launchSettings.applyModelTuning(loadedModelTuning(for: model))
        }
        let environment = launchEnvironment, draft = selectedDraft, staged = launchSettings
        let makePlan = {
            try LaunchCore.plan(.gui(staged), model: model, draft: draft, custom: flags, environment: environment)
        }
        func apply(_ result: Result<LaunchPlan, Error>) {
            do {
                let plan = try result.get()
                checkAndStart(PreparedLaunch(plan: plan, settings: staged, model: model, flags: flags))
            } catch { updateMenu(); sa("Failed", error.localizedDescription) }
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

    private func checkAndStart(_ prepared: PreparedLaunch) {
        // Keep the current child's observation alive while checking its replacement.
        let plan = prepared.plan
        if child == nil {
            polling?.cancel()
            polling = nil
        }
        changing = true
        updateMenu()
        preflight = Task { [self] in
            let sameBind = child != nil && plan.endpoint == ownedEndpoint
            let problem: String?
            if sameBind, let child {
                // A bind here would collide with our own child. Exempt only an
                // observed exact owned bind without a competing listener.
                let exclusive = await observesOwnedBind(child.pid, at: plan.endpoint)
                problem = exclusive ? nil : "could not be verified as an exclusive app-owned listener"
            } else {
                let initial = await health(at: plan.endpoint)
                guard !Task.isCancelled else { return }
                switch initial.endpoint {
                case .unavailable: problem = nil
                case .occupied, .uncertain:
                    if child == nil {
                        if initial.endpoint == .occupied { blockedEndpoint = plan.endpoint }
                        idleFallback = (plan.endpoint, initial)
                        externalRows = []
                    }
                    let reason = initial.endpoint == .occupied ? "is occupied" : "could not be verified as free"
                    problem = "\(reason): \(initial.message)"
                }
            }
            guard !Task.isCancelled else { return }
            changing = false
            preflight = nil
            if let problem {
                updateMenu()
                let retained = child == nil ? "" : " The current managed server was not stopped."
                sa("Not starting", "Endpoint \(plan.endpoint) \(problem).\(retained)")
                return
            }
            if child != nil {
                stop { [weak self] stopped in
                    if stopped { self?.checkAndStart(prepared) }
                }
                return
            }
            if sameBind {
                // The owner exited while its sockets were being inspected.
                checkAndStart(prepared)
                return
            }
            cancelPolling()
            blockedEndpoint = nil
            do {
                child = try OwnedChild(plan)
                ownedEndpoint = plan.endpoint
                ownedCredential = plan.credential
                appliedSettings = prepared.settings
                currentModel = prepared.model
                customFlags = prepared.flags
                if prepared.flags.isEmpty, !prepared.model.isEmpty {
                    settings.applyModelTuning(loadedModelTuning(for: prepared.model))
                }
                lastActivity = Date()
                updateMenu()
                schedulePoll(attempts: 60)
            } catch {
                updateMenu()
                sa("Failed", error.localizedDescription)
            }
        }
    }

    private func cancelPolling() {
        polling?.cancel()
        polling = nil
        lastHealth = nil
        idleFallback = nil
        externalRows = []
        ownedRows = []
        observation = MenuObservation()
    }

    private func clearChild() {
        cancelPolling()
        child = nil
        appliedSettings = nil
        ownedEndpoint = nil
        ownedCredential = nil
        updateMenu()
    }

    private func stop(completion: @escaping (Bool) -> Void) {
        guard !changing, let owned = child, !owned.stopping else { completion(false); return }
        do { try owned.requestStop() }
        catch {
            if !owned.running { clearChild() }
            sa("Not stopped", error.localizedDescription)
            completion(false)
            return
        }
        changing = true
        cancelPolling()
        updateMenu()
        let deadline = DispatchTime.now() + 3
        @MainActor func waitForExit() {
            guard child === owned else { return }
            if !owned.running {
                changing = false
                clearChild()
                completion(owned.reaped)
            } else if DispatchTime.now() >= deadline {
                changing = false
                sa("Stop timed out", "The server is still stopping.")
                completion(false)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { waitForExit() }
            }
        }
        DispatchQueue.main.async { waitForExit() }
    }

    @objc func stopServer() { stop { _ in } }
    @objc func unload() { stopServer() }
    @objc func openWeb() {
        if let serverURL, let url = URL(string: serverURL) { NSWorkspace.shared.open(url) }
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
        if !isRunning {
            preflight?.cancel()
            preflight = nil
            cancelPolling()
            changing = false
            return .terminateNow
        }
        guard !changing, child?.stopping != true else { return .terminateCancel }
        stop { stopped in
            // A successful stop already completes asynchronously. Reply before
            // a new menu action can launch another child.
            if stopped { reply(true) }
            else { DispatchQueue.main.async { reply(false) } }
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
    }

    private func copyValue(_ kind: CopyKind, gateway: GatewayAssociation?) -> CopyValue? {
        guard !changing, child?.stopping != true, observation.canCopy,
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
        return text.map { CopyValue(kind: kind, source: source, gateway: gateway, text: $0) }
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

    private func addExternalTelemetry(_ metrics: MenuObservation.Readout, to menu: NSMenu) {
        if let preview = observation.modelID.flatMap(modelPreview) {
            menu.addItem(withTitle: "Model: \(preview)",
                         action: nil, keyEquivalent: "").isEnabled = false
        } else if observation.modelRequiresAuthentication {
            menu.addItem(withTitle: "Model ID: authentication required (no key reused)",
                         action: nil, keyEquivalent: "").isEnabled = false
        }
        let status: String
        switch metrics {
        case .live:
            addMeasurements(metrics, to: menu)
            return
        case .unsupported: status = "/metrics disabled or missing (use --metrics on your next manual launch)"
        case .authentication: status = "authentication required (no key reused)"
        case .notReported: status = "no llama.cpp measurements reported"
        case .unavailable: status = "unavailable (request failed or response invalid)"
        default: status = metrics.emptyLabel
        }
        menu.addItem(withTitle: "Metrics: \(status)", action: nil, keyEquivalent: "").isEnabled = false
    }

    private func addMeasurements(_ metrics: MenuObservation.Readout, to menu: NSMenu) {
        for title in measurementLines(metrics) {
            menu.addItem(withTitle: title, action: nil, keyEquivalent: "").isEnabled = false
        }
    }

    private func measurementLines(_ metrics: MenuObservation.Readout) -> [String] {
        func measurement(_ label: String, _ value: String?, empty: String? = nil) -> String {
            "\(label): \(value ?? empty ?? metrics.emptyLabel)"
        }
        let rateStatus: String?
        if case .live(_, reset: true) = metrics { rateStatus = "checking after reset" } else { rateStatus = nil }
        return [
            measurement("Gen", metrics.live?.generationRate.map { String(format: "%.0f tok/s", $0) }, empty: rateStatus),
            measurement("Prompt", metrics.live?.promptRate.map { String(format: "%.0f tok/s", $0) }, empty: rateStatus),
            measurement("Generated", metrics.live?.generated.map { "\($0) tokens" }),
            measurement("Prompt total", metrics.live?.promptTokens.map { "\($0) tokens" }),
            measurement("Processing", metrics.live?.processing.map(String.init)),
            measurement("Queued", metrics.live?.deferred.map(String.init)),
            measurement("Decodes", metrics.live?.decodes.map(String.init)),
        ]
    }

    private func addCopyItem(_ kind: CopyKind, gateway: GatewayAssociation?, to menu: NSMenu) {
        let item = menu.addItem(withTitle: kind.title, action: #selector(copyObservedValue(_:)), keyEquivalent: "")
        let value = copyValue(kind, gateway: gateway)
        item.target = self
        item.representedObject = value
        item.isEnabled = value != nil
    }

    #if MENU_TEST
    var copyListenerIsCurrent: @MainActor (ObservationSelection) async -> Bool = { await $0.isCurrent() }
    #endif

    @objc private func copyObservedValue(_ item: NSMenuItem) {
        guard item.isEnabled, let value = item.representedObject as? CopyValue,
              copyValue(value.kind, gateway: copyAssociation()) == value else { return }
        Task {
            #if MENU_TEST
            let current = await copyListenerIsCurrent(value.source)
            #else
            let current = await value.source.isCurrent()
            #endif
            guard current, copyValue(value.kind, gateway: copyAssociation()) == value else { return }
            clipboard(value.text)
        }
    }

    @objc private func refreshServer() {
        modelFiles = scanModelFiles()
        checkHealth()
        updateMenu()
    }

    @objc func checkHealth() {
        guard !changing else { return }
        if let owned = child, !owned.running { clearChild() }
        guard child?.stopping != true, polling == nil else { return }
        schedulePoll(attempts: 1)
    }

    private func schedulePoll(attempts: Int) {
        polling = Task { [child, fallbackTarget] in
            // A cancelled generation must never release its successor's reservation.
            defer { if !Task.isCancelled { polling = nil } }
            for attempt in 1...attempts {
                let (owner, report) = await inventory(childPID: child?.pid, target: fallbackTarget)
                guard !Task.isCancelled, self.child === child else { return }
                var titles = report.externalTitles(excluding: owner)
                if child?.running == false { clearChild(); return }
                let launched = child == nil ? nil : fallbackTarget
                if child == nil, self.fallbackTarget == fallbackTarget {
                    if let fallbackTarget {
                        idleFallback = report.fallback.map { (fallbackTarget, $0) }
                        let occupied = report.rows.contains { $0.observation.claims(fallbackTarget) }
                        if occupied || report.fallback?.endpoint != .uncertain {
                            blockedEndpoint = (occupied || report.fallback?.endpoint == .occupied) ? fallbackTarget : nil
                        }
                    } else {
                        idleFallback = nil
                        blockedEndpoint = nil
                    }
                }
                let key = ownedCredential
                let choice = ObservationChoice(report.observations, owner: owner, ownedEndpoint: launched)
                let selection = choice.selection
                // Local readiness can cover grouped sockets; sampling and authenticated
                // readiness both require a single, unchanged listener.
                let row = report.rows.first { row in
                    if let launched {
                        return row.observation.runtime == owner && row.observation.isBound(to: launched)
                    }
                    return row.observation == selection?.observation
                }
                let notVerified = Health.failed(.backendAuthenticationNotVerified)
                @MainActor func publish(_ result: Health?) {
                    let authenticated = key != nil
                    let selected = authenticated && result != .ready ? .none : choice
                    let starting = child != nil && attempts > 1 && (result == nil || row?.health == .loading)
                    observation.observe(selected, health: result, starting: starting)
                    externalRows = titles
                    ownedRows = report.rows.compactMap {
                        guard $0.observation.runtime == owner else { return nil }
                        let health = authenticated ? ($0.observation == row?.observation ? result : nil) : $0.health
                        return "This app  \(Inventory.Row(observation: $0.observation, health: health).title)"
                    }
                    lastHealth = result
                    updateMenu()
                }

                var result = row?.health
                if let key {
                    result = notVerified
                    if let owner, let launched, let row, let selection,
                       selection.observation == row.observation, row.health == .ready {
                        // Keep a previous proof and sample only while rechecking the same listener.
                        if observation.choice != choice { publish(notVerified) }
                        let proof = await proveAuthentication(for: row.observation, owner: owner,
                                                              endpoint: launched, key: key)
                        guard !Task.isCancelled, self.child === child else { return }
                        if child?.running == false { clearChild(); return }
                        if proof == .verified { result = .ready }
                        if proof == .unverified {
                            publish(notVerified)
                            return // Keep Stop available; retry on the next periodic poll.
                        }
                    }
                }
                publish(result)
                if let selection, child == nil || result == .ready {
                    let details = await fetchDetails(for: selection, key: key)
                    guard !Task.isCancelled, self.child === child else { return }
                    if child?.running == false { clearChild(); return }
                    if let details {
                        observation.receive(details)
                    } else {
                        // Identity changed during the probes; neither readiness nor copy
                        // may inherit the result for the old listener.
                        observation.observe(.none, health: nil, starting: true)
                        if child == nil, let row, let index = titles.firstIndex(of: row.externalTitle) {
                            titles[index] = Inventory.Row(observation: row.observation, health: nil).externalTitle
                        }
                        externalRows = titles
                        ownedRows = []
                        lastHealth = key == nil ? nil : notVerified
                    }
                    updateMenu()
                    if details != nil || key != nil || attempt == attempts { return }
                } else if child == nil || result == .ready {
                    return
                }
                if attempt < attempts {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                } else if attempts > 1 {
                    sa("Timeout", "Server not ready: \(result?.message ?? "unknown").")
                }
            }
        }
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
        var returnAction: Selector?
        var isDropdown = false
        private var pressedRow = -1

        override func mouseDown(with event: NSEvent) {
            guard isDropdown else { super.mouseDown(with: event); return }
            pressedRow = -1
            let row = row(at: convert(event.locationInWindow, from: nil))
            guard event.clickCount == 1, row >= 0, delegate?.tableView?(self, shouldSelectRow: row) == true else { return }
            window?.makeFirstResponder(self)
            selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            pressedRow = row
        }

        override func mouseUp(with event: NSEvent) {
            guard isDropdown else { super.mouseUp(with: event); return }
            defer { pressedRow = -1 }
            if pressedRow >= 0, pressedRow == selectedRow, pressedRow == row(at: convert(event.locationInWindow, from: nil)) {
                sendAction(returnAction, to: target)
            }
        }

        override func keyDown(with event: NSEvent) {
            if isDropdown && AppDelegate.handleDropdownKey(from: self, event: event) { return }
            switch event.charactersIgnoringModifiers {
            case "\r", "\u{3}":
                if !event.isARepeat { sendAction(returnAction, to: target) }
            default:
                super.keyDown(with: event)
            }
        }
    }

    @MainActor private final class StatusSurface: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
        private static let hostTitle = "Server Host"
        private static let portTitle = "Server Port"
        private static let tuningGroups = ["Context Size", "KV Cache", "Batch Size", "Parallel Slots", "Workload Presets"]
        static let directGroups = [hostTitle, portTitle] + tuningGroups
        static let moreTitle = "More Settings"

        let content: NSView
        let panel: NSPanel?
        var editing = false
        private weak var target: AppDelegate?
        lazy var more = NSPopUpButton(frame: .zero, pullsDown: true)
        private lazy var host = NSTextField(labelWithString: "")
        private lazy var port = NSTextField(labelWithString: "")
        private lazy var revert = NSButton(title: "Revert Model Tuning to Fallback", target: nil, action: nil)
        private var pickers: [NSSegmentedControl] = []
        private let readout = NSTextView.scrollableTextView()
        private let chat = NSTextField(wrappingLabelWithString: "")
        private let modelList = ModelTable()
        private var modelItems: [NSMenuItem] = []
        private var actionButtons: [NSButton] = []
        private var snapshot: NSMenu?
        private var advanced: NSMenu? { snapshot?.item(withTitle: AppDelegate.advancedTitle)?.submenu }

        private func settingsControls(target: AppDelegate) -> (NSStackView, [NSView]) {
            pickers = Self.tuningGroups.map { title in
                let control = NSSegmentedControl(frame: .zero)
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
            let editPort = button("Edit…", "Edit Server Port", #selector(editServerPort))
            let resetPort = button("Reset", "Reset Server Port", #selector(resetServerPort))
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
            let settings = NSStackView(views: [binds, tuning, extras])
            settings.orientation = .vertical
            settings.alignment = .leading
            settings.spacing = 8
            let keys: [NSView] = [editHost, resetHost, editPort, resetPort] + pickers + [revert, more]
            return (settings, keys)
        }

        init(target: AppDelegate, isInspection: Bool) {
            self.target = target
            let frame = NSRect(x: 0, y: 0, width: isInspection ? 660 : 490, height: isInspection ? 708 : 438)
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
            let refresh = actionRow(["Refresh Server", "Refresh Chat", "Open Web Chat"])
            let server = actionRow(["Start Server", "Stop Server", "Restart Server", "Unload Model"])
            let footer = actionRow([CopyKind.apiEndpoint.title, CopyKind.modelID.title, "Quit"])
            let extra: NSView
            let extraKeys: [NSView]
            if let panel {
                panel.contentView = content
                panel.title = "Settings & Inspection"
                panel.isReleasedWhenClosed = false
                panel.hidesOnDeactivate = false
                panel.delegate = self
                panel.minSize = NSSize(width: 610, height: 610)
                panel.center()
                let close = NSButton(title: "Close", target: panel, action: #selector(NSWindow.close))
                close.keyEquivalent = "\u{1b}"
                close.keyEquivalentModifierMask = []
                footer.addArrangedSubview(close)
                (extra, extraKeys) = settingsControls(target: target)
            } else {
                let settings = DropdownButton(title: "Settings & Inspection…", target: target, action: #selector(openInspection))
                extra = settings
                extraKeys = [settings]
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
            modelList.target = self
            modelList.action = #selector(launchClickedModel(_:))
            modelList.returnAction = #selector(launchSelectedModel(_:))
            modelList.setAccessibilityLabel("Models")
            let modelScroll = NSScrollView()
            modelScroll.borderType = .bezelBorder
            modelScroll.hasVerticalScroller = true
            modelScroll.documentView = modelList
            let modelHelp = NSTextField(labelWithString: "Models — click or press Return to launch")
            let bottom = NSStackView(views: [modelHelp, modelScroll, server] + (isInspection ? [extra, footer] : [footer, extra]))
            bottom.orientation = .vertical
            bottom.alignment = .leading
            bottom.spacing = 8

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
            for view in [chat, refresh, readout, bottom] {
                view.translatesAutoresizingMaskIntoConstraints = false
                content.addSubview(view)
            }
            NSLayoutConstraint.activate([
                chat.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
                chat.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
                chat.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
                refresh.topAnchor.constraint(equalTo: chat.bottomAnchor, constant: 8),
                refresh.leadingAnchor.constraint(equalTo: chat.leadingAnchor),
                readout.topAnchor.constraint(equalTo: refresh.bottomAnchor, constant: 8),
                readout.leadingAnchor.constraint(equalTo: chat.leadingAnchor),
                readout.trailingAnchor.constraint(equalTo: chat.trailingAnchor),
                readout.bottomAnchor.constraint(equalTo: bottom.topAnchor, constant: -8),
                bottom.leadingAnchor.constraint(equalTo: chat.leadingAnchor),
                bottom.trailingAnchor.constraint(equalTo: chat.trailingAnchor),
                bottom.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
                modelScroll.widthAnchor.constraint(equalTo: bottom.widthAnchor),
                modelScroll.heightAnchor.constraint(equalToConstant: 96),
            ])
            let quickKeys = refresh.arrangedSubviews + [modelList] + server.arrangedSubviews
            let keyViews = quickKeys + (isInspection ? extraKeys + footer.arrangedSubviews : footer.arrangedSubviews + extraKeys)
            for (view, next) in zip(keyViews, keyViews.dropFirst()) { view.nextKeyView = next }
            keyViews.last?.nextKeyView = keyViews.first
            panel?.initialFirstResponder = modelList
        }

        func focusModels() {
            guard let window = content.window else { return }
            window.makeKey()
            window.makeFirstResponder(modelList)
        }

        @objc private func performAction(_ sender: NSButton) {
            if let item = actionItem(named: sender.title) { target?.dispatch(item) }
        }

        @objc private func launchClickedModel(_ sender: NSTableView) {
            if let item = modelItem(at: sender.clickedRow) { target?.dispatch(item) }
        }

        @objc private func launchSelectedModel(_ sender: NSTableView) {
            if let item = modelItem(at: sender.selectedRow) { target?.dispatch(item) }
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
                let selectedFile = modelItem(at: modelList.selectedRow).flatMap(modelFile)
                modelItems = Array(items)
                modelList.reloadData()
                if let selectedFile, let row = modelItems.firstIndex(where: { modelFile($0) == selectedFile }) {
                    if modelList.selectedRow != row {
                        modelList.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                    }
                } else { modelList.deselectAll(nil) }
            }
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

        func update(from snapshot: NSMenu, chatStatus: String) {
            self.snapshot = snapshot
            if chat.stringValue != chatStatus { chat.stringValue = chatStatus }
            updateModels(from: snapshot)
            let hostItem = group(Self.hostTitle), portItem = group(Self.portTitle)
            if panel != nil {
                if let title = hostItem?.title, host.stringValue != title { host.stringValue = title }
                if let title = portItem?.title, port.stringValue != title { port.stringValue = title }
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
                        picker.setLabel(label, forSegment: index)
                    }
                }
                let selected = items.firstIndex { $0.title.hasSuffix(" ✓") } ?? -1
                if picker.selectedSegment != selected { picker.selectedSegment = selected }
                if picker.isEnabled != group.isEnabled { picker.isEnabled = group.isEnabled }
            }

            if let text = readout.documentView as? NSTextView {
                var lines = snapshot.items.prefix { !$0.isSeparatorItem }.map(\.title)
                if let advanced {
                    if let metrics = advanced.item(withTitle: AppDelegate.metricsTitle)?.submenu {
                        lines += metrics.items.map(\.title)
                    }
                    lines.append("")
                    for item in [hostItem, portItem] {
                        if let items = item?.submenu?.items { lines += items.filter { $0.action == nil }.map(\.title) }
                    }
                    lines += advanced.items.filter {
                        !$0.isSeparatorItem && $0.action == nil && $0.submenu == nil
                    }.map(\.title)
                }
                let value = lines.joined(separator: "\n")
                if text.string != value { text.string = value }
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
