// llama-menu.swift — menu bar app (build with bash build.sh)

import Cocoa
import Foundation

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem!
    private var child: OwnedChild?
    private var changing = false
    private var blockedEndpoint: Bind?
    private var endpointRows: [String] = []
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
    private var useAuthenticatedLaunch = false
    private var guiLaunchEnvironment: LaunchEnvironment {
        var environment = launchEnvironment
        if useAuthenticatedLaunch && environment.env["LLAMA_SERVER_ALLOW_REMOTE"] == nil {
            environment.env["LLAMA_SERVER_ALLOW_REMOTE"] = "1"
        }
        return environment
    }

    var networkTools: () -> MenuGateway.IO = MenuGateway.IO.live
    private var networkRun: MenuNetworkRun?
    private var networkURL: String?
    private var networkNote: String?
    private var networkChecking = false
    private var networkStopRequested = false
    private var networkCleanup = false
    private var networkCopyPending = false
    private var networkQuit: ((Bool) -> Void)?
    private var networkHome: String { launchEnvironment.home }
    var modelsDir: String { launchEnvironment.modelsDirectory }
    private var ownedEndpoint: Bind?
    private var ownedCredential: BackendKey?
    private var configuredEndpoint: Result<(endpoint: Bind, source: LaunchCore.PortSource), Error> {
        Result { try LaunchCore.guiEndpoint(settings, custom: customFlags, environment: guiLaunchEnvironment) }
    }
    private var fallbackTarget: Bind? { ownedEndpoint ?? (try? configuredEndpoint.get().endpoint) }
    var serverURL: String? { fallbackTarget?.url?.absoluteString }

    // ─── SCAN ────────────────────────────────────────────────────────────────────

    func scanModels() -> [(file: String, size: Int64)] {
        var result: [(String, Int64)] = []
        let fm = FileManager.default
        if let files = try? fm.contentsOfDirectory(atPath: modelsDir) {
            for f in files {
                if f.hasSuffix(".gguf") && !f.hasPrefix(".cache") && f != LaunchCore.defaultDraft {
                    let path = "\(modelsDir)/\(f)"
                    if let attr = try? fm.attributesOfItem(atPath: path),
                       let size = attr[.size] as? Int64 {
                        result.append((f, size))
                    }
                }
            }
        }
        return result.sorted(by: { $0.0 < $1.0 })
    }

    func scanDrafts() -> [(file: String, size: Int64)] {
        var result: [(String, Int64)] = []
        let fm = FileManager.default
        if let files = try? fm.contentsOfDirectory(atPath: modelsDir) {
            for f in files {
                if f == LaunchCore.defaultDraft {
                    let path = "\(modelsDir)/\(f)"
                    if let attr = try? fm.attributesOfItem(atPath: path),
                       let size = attr[.size] as? Int64 {
                        result.append((f, size))
                    }
                }
            }
        }
        return result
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
        inspectNetworkRecovery()
        checkHealth()
        updateMenu()
        Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkHealth() }
        }
    }

    // ─── MENU ────────────────────────────────────────────────────────────────────

    @objc func updateMenu() { statusItem.menu = makeMenu() }

    private var canReplace: Bool { networkQuit == nil && !changing && (!isRunning || (modelLoaded && child?.stopping == false)) }
    private func canLaunch(to endpoint: Bind?) -> Bool {
        guard let endpoint else { return false }
        return canReplace && (isRunning || blockedEndpoint != endpoint)
    }

    func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let models = scanModels()
        let configured = configuredEndpoint
        let next = try? configured.get()
        let canLaunch = self.canLaunch(to: next?.endpoint)
        let canSwitchModel = self.canLaunch(to: try? LaunchCore.guiEndpoint(settings, environment: guiLaunchEnvironment).endpoint)
        let displayedTuning = displayedModelTuning()
        let metrics = observation.metrics()
        var endpointRows = self.endpointRows
        if !isRunning, let idleFallback, idleFallback.target == next?.endpoint,
           let title = Inventory(fallback: idleFallback.health).fallbackTitle(at: idleFallback.target) {
            endpointRows.append(title)
        }

        // Status — concise, fits in menu bar
        let statusTitle: String
        if child?.stopping == true {
            statusTitle = "Stopping..."
        } else if changing {
            statusTitle = "Checking endpoint..."
        } else if !isRunning, case .failure(let error) = configured {
            statusTitle = error.localizedDescription
        } else if !isRunning && !endpointRows.isEmpty {
            statusTitle = endpointRows[0]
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
        } else if polling != nil && idleFallback?.target != next?.endpoint {
            statusTitle = "Checking endpoint..."
        } else {
            statusTitle = "○ Stopped"
        }
        menu.addItem(NSMenuItem(title: statusTitle, action: nil, keyEquivalent: ""))
        menu.items.first?.isEnabled = false
        if ownedCredential != nil && modelLoaded {
            menu.addItem(withTitle: "Auth: authenticated loopback backend", action: nil, keyEquivalent: "").isEnabled = false
        }
        let showingExternal = child == nil && !changing && !endpointRows.isEmpty
        let selectedRow = showingExternal ? observation.choice.selection.map {
            Inventory.Row(observation: $0.observation, health: observation.health).externalTitle
        } : nil
        for title in endpointRows {
            if title != statusTitle {
                menu.addItem(withTitle: title, action: nil, keyEquivalent: "").isEnabled = false
            }
            if title == selectedRow { addExternalTelemetry(metrics, to: menu) }
        }
        if let child, !endpointRows.contains(where: { $0.hasPrefix("This app  ") }), let ownedEndpoint {
            let status = child.stopping ? "stopping" : "checking readiness"
            menu.addItem(withTitle: "This app  PID: \(child.pid)  \(ownedEndpoint) — \(status)",
                         action: nil, keyEquivalent: "").isEnabled = false
        }
        if showingExternal && selectedRow == nil {
            let reason = observation.choice == .ambiguous
                ? "ambiguous listeners (multiple or overlapping sockets)" : "no verified loopback listener"
            menu.addItem(withTitle: "Telemetry: \(reason)", action: nil, keyEquivalent: "").isEnabled = false
        }
        menu.addItem(NSMenuItem.separator())

        // Model list with sizes
        for m in models {
            let check = (isRunning && modelLoaded && currentModel == m.file) ? " ✓" : ""
            let item = NSMenuItem(title: "\(m.file) (\(formatSize(m.size)))\(check)", action: #selector(switchModel(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = m.file; item.isEnabled = canSwitchModel; menu.addItem(item)
        }
        if models.isEmpty {
            let i = NSMenuItem(title: "No .gguf files in \(modelsDir)", action: nil, keyEquivalent: "")
            i.isEnabled = false; menu.addItem(i)
        }

        menu.addItem(NSMenuItem.separator())

        // Advanced submenu
        let adv = NSMenu(title: "Advanced Settings")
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

        let portMenu = NSMenu(title: "Server Port")
        portMenu.autoenablesItems = false
        let editPort = portMenu.addItem(withTitle: "Edit Server Port…", action: #selector(editServerPort), keyEquivalent: "")
        editPort.target = self
        let resetPort = portMenu.addItem(withTitle: "Reset Server Port to \(Bind.standard.port)",
                                         action: #selector(resetServerPort), keyEquivalent: "")
        resetPort.target = self
        func portNote(_ title: String) {
            portMenu.addItem(withTitle: title, action: nil, keyEquivalent: "").isEnabled = false
        }
        if let next {
            if next.endpoint.port != settings.serverPort {
                portNote("Next launch port: \(next.endpoint.port) (\(next.source.rawValue))")
            }
            if let ownedEndpoint, ownedEndpoint.port != next.endpoint.port {
                portNote("Active managed port: \(ownedEndpoint.port) — use Restart Server to apply port \(next.endpoint.port)")
            }
        } else if case .failure(let error) = configured {
            portNote("Next launch unavailable: \(error.localizedDescription)")
        }
        let portItem = NSMenuItem(title: "Server Port: \(settings.serverPort)", action: nil, keyEquivalent: "")
        portItem.submenu = portMenu
        adv.addItem(portItem)

        // Speculative decoding
        let drafts = scanDrafts()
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

        if !showingExternal {
            let metricsMenu = NSMenu(title: "Metrics")
            if let selected = observation.choice.selection {
                let source = selected.observation
                metricsMenu.addItem(withTitle: "PID: \(source.runtime.pid)  \(source.address)", action: nil, keyEquivalent: "")
            }
            addMeasurements(metrics, to: metricsMenu)
            let metricsItem = NSMenuItem(title: "📊 Metrics", action: nil, keyEquivalent: "")
            metricsItem.submenu = metricsMenu; adv.addItem(metricsItem)
        }

        adv.addItem(NSMenuItem.separator())
        let cf = NSMenuItem(title: "Custom Flags...", action: #selector(customCmd), keyEquivalent: "e"); cf.target = self; adv.addItem(cf)
        cf.isEnabled = (try? guiLaunchEnvironment.backendMode()) == .local
        let rd = NSMenuItem(title: "Reset to Defaults", action: #selector(resetAll), keyEquivalent: ""); rd.target = self; adv.addItem(rd)

        let ai = NSMenuItem(title: "Advanced Settings", action: nil, keyEquivalent: "")
        ai.submenu = adv; menu.addItem(ai)
        let network = NSMenuItem(title: "Network", action: nil, keyEquivalent: "")
        network.submenu = makeNetworkMenu()
        menu.addItem(network)

        // Server control
        menu.addItem(NSMenuItem.separator())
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
        let ref = NSMenuItem(title: "Refresh", action: #selector(refresh), keyEquivalent: ""); ref.target = self; menu.addItem(ref)
        let q = NSMenuItem(title: "Quit", action: #selector(quitApp), keyEquivalent: "q"); q.target = self; menu.addItem(q)

        s.isEnabled = canLaunch && !isRunning
        x.isEnabled = !changing && child?.stopping == false
        ul.isEnabled = x.isEnabled
        r.isEnabled = canLaunch && isRunning
        wl.isEnabled = serverURL != nil
        return menu
    }

    func toggleItem(_ t: String, on: Bool, action: Selector) -> NSMenuItem {
        let i = NSMenuItem(title: "\(t): \(on ? "ON" : "OFF")", action: action, keyEquivalent: ""); i.target = self; return i
    }

    // ─── TOGGLES ─────────────────────────────────────────────────────────────────

    @objc func tMlock() { settings.useMlock.toggle(); if isRunning { restartServer() } else { updateMenu() } }
    @objc func tPrio() { settings.useHighPrio.toggle(); if isRunning { restartServer() } else { updateMenu() } }
    @objc func tFA() { settings.useFlashAttn.toggle(); if isRunning { restartServer() } else { updateMenu() } }
    @objc func toggleSpec() { useSpeculative.toggle(); if isRunning { restartServer() } else { updateMenu() } }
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
        if isRunning { restartServer() } else { updateMenu() }
    }

    @objc private func editServerPort() {
        let alert = NSAlert()
        alert.messageText = "Server Port"
        alert.informativeText = "Enter a port from 1 to 65535. Changes apply on the next launch."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 180, height: 24))
        field.stringValue = String(settings.serverPort)
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        while alert.runModal() == .alertFirstButtonReturn {
            do {
                try settings.selectServerPort(field.stringValue, defaults: preferences)
                updateMenu()
                return
            } catch {
                alert.informativeText = error.localizedDescription
            }
        }
    }

    @objc private func resetServerPort() {
        settings.resetServerPort(defaults: preferences)
        updateMenu()
    }

    @objc func resetAll() {
        settings.reset(defaults: preferences)
        useSpeculative = false; draftModel = ""; customFlags = []
        useAuthenticatedLaunch = false
        updateMenu()
    }

    func editorArguments() throws -> [String] {
        var seed = settings
        if customFlags.isEmpty && !currentModel.isEmpty {
            seed.applyModelTuning(loadedModelTuning(for: currentModel))
        }
        return try LaunchCore.guiArguments(seed, modelPath: launchEnvironment.modelPath(currentModel),
                                           draftPath: selectedDraft.map(launchEnvironment.modelPath),
                                           custom: customFlags, environment: guiLaunchEnvironment)
    }

    @objc func customCmd() {
        let seed: [String]
        do { seed = try editorArguments() }
        catch { sa("Invalid launch endpoint", error.localizedDescription); return }
        let a = NSAlert(); a.messageText = "Custom Flags"
        a.informativeText = "Enter replacement arguments, including -m path. Only loopback TCP endpoints are allowed. Omit --port to use LLAMA_SERVER_PORT or the saved Server Port. Quote paths containing spaces."
        let i = NSTextField(frame: NSRect(x:0,y:0,width:500,height:60))
        i.stringValue = ArgumentText.render(seed)
        a.accessoryView = i; a.addButton(withTitle: "Start"); a.addButton(withTitle: "Cancel")
        if a.runModal() == .alertFirstButtonReturn {
            do {
                launch(model: currentModel, flags: try ArgumentText.parse(i.stringValue))
            } catch { sa("Invalid flags", error.localizedDescription) }
        }
    }

    // ─── MODEL SWITCHING ─────────────────────────────────────────────────────────

    @objc func switchModel(_ s: NSMenuItem) {
        guard let f = s.representedObject as? String else { return }
        launch(model: f, flags: [])
    }

    // ─── SERVER CONTROL ─────────────────────────────────────────────────────────

    var selectedDraft: String? { useSpeculative && !draftModel.isEmpty ? draftModel : nil }

    @objc func startServer() {
        guard !isRunning else { return }
        launch(model: currentModel, flags: customFlags)
    }

    @objc func restartServer() {
        guard isRunning else { return }
        launch(model: currentModel, flags: customFlags)
    }

    private func launch(model: String, flags: [String]) {
        guard canReplace else { return }
        var launchSettings = settings
        if flags.isEmpty && !model.isEmpty {
            launchSettings.applyModelTuning(loadedModelTuning(for: model))
        }
        let environment = guiLaunchEnvironment, draft = selectedDraft, staged = launchSettings
        let makePlan = {
            try LaunchCore.plan(.gui(staged), model: model, draft: draft, custom: flags, environment: environment)
        }
        func apply(_ result: Result<LaunchPlan, Error>) {
            do {
                let plan = try result.get()
                if plan.endpoint == ownedEndpoint { replace(plan, model: model, flags: flags) }
                else { checkAndStart(plan, model: model, flags: flags) }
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

    private func replace(_ plan: LaunchPlan, model: String, flags: [String]) {
        stop { [weak self] stopped in
            if stopped { self?.checkAndStart(plan, model: model, flags: flags) }
        }
    }

    private func checkAndStart(_ plan: LaunchPlan, model: String, flags: [String]) {
        // Keep the current child's observation alive while checking a different port.
        if child == nil {
            polling?.cancel()
            polling = nil
        }
        changing = true
        updateMenu()
        preflight = Task {
            let initial = await health(at: plan.endpoint)
            guard !Task.isCancelled else { return }
            changing = false
            preflight = nil
            guard initial.endpoint == .unavailable else {
                if child == nil {
                    if initial.endpoint == .occupied { blockedEndpoint = plan.endpoint }
                    idleFallback = (plan.endpoint, initial)
                    endpointRows = []
                }
                updateMenu()
                let reason = initial.endpoint == .occupied ? "is occupied" : "could not be verified as free"
                let retained = child == nil ? "" : " The current managed server was not stopped."
                sa("Not starting", "Endpoint \(plan.endpoint) \(reason): \(initial.message).\(retained)")
                return
            }
            if child != nil {
                replace(plan, model: model, flags: flags)
                return
            }
            cancelPolling()
            blockedEndpoint = nil
            do {
                child = try OwnedChild(plan)
                ownedEndpoint = plan.endpoint
                ownedCredential = plan.credential
                currentModel = model
                customFlags = flags
                if flags.isEmpty, !model.isEmpty { settings.applyModelTuning(loadedModelTuning(for: model)) }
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
        endpointRows = []
        observation = MenuObservation()
    }

    private func clearChild() {
        disableNetwork()
        cancelPolling()
        child = nil
        ownedEndpoint = nil
        ownedCredential = nil
        updateMenu()
    }

    private func stop(completion: @escaping (Bool) -> Void) {
        guard !changing, let owned = child, !owned.stopping else { completion(false); return }
        disableNetwork()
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

    @objc func stopServer() {
        if networkQuit == nil { stop { _ in } }
    }
    @objc func unload() { stopServer() }
    @objc func openWeb() {
        if let serverURL, let url = URL(string: serverURL) { NSWorkspace.shared.open(url) }
    }
    @objc func quitApp() { NSApp.terminate(nil) }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        prepareToQuit { sender.reply(toApplicationShouldTerminate: $0) }
    }

    func prepareToQuit(reply: @escaping (Bool) -> Void) -> NSApplication.TerminateReply {
        if networkRun != nil {
            guard networkQuit == nil else { return .terminateCancel }
            networkQuit = reply
            disableNetwork()
            return .terminateLater
        }
        return quitBackend(reply: reply)
    }

    private func quitBackend(reply: @escaping (Bool) -> Void) -> NSApplication.TerminateReply {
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

    func health(at endpoint: Bind) async -> Health { await endpoint.launchAvailability() }
    func inventory(childPID: pid_t?, target: Bind?) async -> (RuntimeID?, Inventory) {
        await Inventory.poll(childPID: childPID, target: target)
    }

    func proveAuthentication(for observation: Observation, owner: RuntimeID, endpoint: Bind,
                             key: BackendKey) async -> Inventory.AuthenticationProof {
        await Inventory.proveAuthentication(for: observation, owner: owner, endpoint: endpoint, key: key)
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
            else { text = source.observation.destination?.url?.appending(path: "v1").absoluteString }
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
        func measurement(_ label: String, _ value: String?, empty: String? = nil) {
            menu.addItem(withTitle: "\(label): \(value ?? empty ?? metrics.emptyLabel)",
                         action: nil, keyEquivalent: "").isEnabled = false
        }
        let rateStatus: String?
        if case .live(_, reset: true) = metrics { rateStatus = "checking after reset" } else { rateStatus = nil }
        measurement("Gen", metrics.live?.generationRate.map { String(format: "%.0f tok/s", $0) }, empty: rateStatus)
        measurement("Prompt", metrics.live?.promptRate.map { String(format: "%.0f tok/s", $0) }, empty: rateStatus)
        measurement("Generated", metrics.live?.generated.map { "\($0) tokens" })
        measurement("Prompt total", metrics.live?.promptTokens.map { "\($0) tokens" })
        measurement("Processing", metrics.live?.processing.map(String.init))
        measurement("Queued", metrics.live?.deferred.map(String.init))
        measurement("Decodes", metrics.live?.decodes.map(String.init))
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

    @objc private func refresh() {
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
                        return row.observation.runtime == owner && (key == nil
                            ? row.observation.destination == launched : row.observation.isBound(to: launched))
                    }
                    return row.observation == selection?.observation
                }
                let notVerified = Health.failed(.backendAuthenticationNotVerified)
                @MainActor func publish(_ result: Health?) {
                    let authenticated = key != nil
                    let selected = authenticated && result != .ready ? .none : choice
                    let starting = child != nil && attempts > 1 && (result == nil || row?.health == .loading)
                    observation.observe(selected, health: result, starting: starting)
                    endpointRows = titles + report.rows.filter { $0.observation.runtime == owner }.map {
                        let health = authenticated ? ($0.observation == row?.observation ? result : nil) : $0.health
                        return "This app  \(Inventory.Row(observation: $0.observation, health: health).title)"
                    }
                    lastHealth = result
                    if let run = networkRun, networkBackend?.listener != run.listener { disableNetwork() }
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
                        endpointRows = titles
                        lastHealth = key == nil ? nil : notVerified
                        disableNetwork()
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

    // ─── NETWORK ────────────────────────────────────────────────────────────────

    private var networkBackend: (listener: Observation, endpoint: Bind, key: BackendKey)? {
        guard customFlags.isEmpty, modelLoaded, let child, !child.stopping,
              let endpoint = ownedEndpoint, let key = ownedCredential,
              let selection = observation.choice.selection, selection.ownedEndpoint == endpoint,
              selection.observation.runtime.pid == child.pid,
              selection.observation.isBound(to: endpoint), selection.observation.sockets.count == 1 else { return nil }
        return (selection.observation, endpoint, key)
    }

    private func makeNetworkMenu() -> NSMenu {
        let menu = NSMenu(title: "Network")
        menu.autoenablesItems = false
        @discardableResult func item(_ title: String, _ action: Selector? = nil, enabled: Bool = true) -> NSMenuItem {
            let row = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            row.target = self
            row.isEnabled = action != nil && enabled
            return row
        }
        let activeURL = networkRun?.lease.forwards == true && networkBackend?.listener == networkRun?.listener
            ? networkURL : nil
        let phase: String
        if networkCleanup { phase = "Cleanup Required" }
        else if activeURL != nil { phase = "Tailnet HTTPS On" }
        else if let run = networkRun {
            phase = run.lease.running && networkURL == nil ? "Verifying Tailnet HTTPS…" : "Stopping Tailnet HTTPS…"
        } else { phase = "Local Only" }
        item(phase)
        if let networkNote { item(networkNote) }
        item("Set Up Tailscale…", #selector(checkNetworkSetup), enabled: !networkChecking && networkRun == nil)
        item("Open Tailscale App", #selector(openTailscaleApp))
        item("Tailscale Download", #selector(openTailscaleDownload))
        item("MagicDNS and HTTPS Admin Docs", #selector(openHTTPSDocs))
        item("Tailscale Serve Help", #selector(openServeDocs))
        menu.addItem(.separator())
        item("Backend Keychain Setup…", #selector(openBackendKeychain))
        let auth = item("Authenticate Next Generated Launch", #selector(toggleNetworkBackendAuth),
                        enabled: launchEnvironment.env["LLAMA_SERVER_ALLOW_REMOTE"] == nil && networkRun == nil)
        auth.state = (try? guiLaunchEnvironment.backendMode()) == .authenticated ? .on : .off
        if networkBackend == nil { item("Requires a ready, authenticated generated server owned by this app") }
        menu.addItem(.separator())
        item("Enable Tailnet HTTPS…", #selector(enableNetwork),
             enabled: !changing && networkBackend != nil && networkRun == nil && !networkChecking && !networkCleanup)
        item("Disable Tailnet HTTPS", #selector(disableNetwork), enabled: networkRun?.lease.running == true)
        if let activeURL { item(activeURL) }
        let copy = item("Copy Tailnet API Endpoint (/v1)", #selector(copyNetworkEndpoint(_:)), enabled: activeURL != nil)
        copy.representedObject = networkRun?.id
        if activeURL != nil {
            item("Client authentication: HTTP Basic as llama")
            item("Chat: \(MenuGateway.chat)")
            item("Embeddings: \(MenuGateway.embeddings) (embedding model required)")
        }
        return menu
    }

    func inspectNetworkRecovery() {
        guard !networkChecking, networkRun == nil else { return }
        networkChecking = true
        Task { [home = networkHome] in
            let dirty = await Task.detached { MenuGateway.Recovery.inspect(home: home) }.value
            networkChecking = false
            networkCleanup = dirty
            networkNote = dirty ? MenuGateway.cleanup : nil
            updateMenu()
        }
    }

    @objc private func checkNetworkSetup() {
        guard !networkChecking, networkRun == nil else { return }
        networkChecking = true
        networkNote = "Checking Tailscale and Caddy…"
        updateMenu()
        Task { [home = networkHome, tools = networkTools] in
            let (note, dirty) = await Task.detached {
                if MenuGateway.Recovery.inspect(home: home) { return (MenuGateway.cleanup, true) }
                do {
                    _ = try tools().prerequisites()
                    return ("Tailscale, HTTPS and Caddy detected; Serve config empty", false)
                } catch { return (error.localizedDescription, false) }
            }.value
            networkChecking = false
            networkCleanup = dirty
            networkNote = note
            updateMenu()
        }
    }

    @objc private func toggleNetworkBackendAuth() {
        guard launchEnvironment.env["LLAMA_SERVER_ALLOW_REMOTE"] == nil, networkRun == nil else { return }
        useAuthenticatedLaunch.toggle()
        updateMenu()
    }

    func openNetworkURL(_ url: URL) { NSWorkspace.shared.open(url) }

    @objc private func openTailscaleApp() {
        let app = URL(fileURLWithPath: "/Applications/Tailscale.app")
        if FileManager.default.fileExists(atPath: app.path) { openNetworkURL(app) }
        else { sa("Tailscale app not found", "Use Tailscale Download, or open your existing Tailscale client to connect.") }
    }

    @objc private func openTailscaleDownload() {
        openNetworkURL(URL(string: "https://tailscale.com/download/macos")!)
    }

    @objc private func openHTTPSDocs() {
        openNetworkURL(URL(string: "https://tailscale.com/kb/1153/enabling-https")!)
    }

    @objc private func openServeDocs() {
        openNetworkURL(URL(string: "https://tailscale.com/kb/1242/tailscale-serve")!)
    }

    @objc private func openBackendKeychain() {
        let alert = NSAlert()
        alert.messageText = "Backend Keychain Setup"
        alert.informativeText = "In Keychain Access, add a generic password to the login keychain (File → New Password Item). Item: com.llama-menu.backend. Account: llama-server. Use a unique random key of 32–256 ASCII letters, digits, hyphens or underscores. Then select Authenticate Next Generated Launch and explicitly start or restart your generated server. This does not share it."
        alert.addButton(withTitle: "Open Keychain Access")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let paths = ["/System/Library/CoreServices/Applications/Keychain Access.app",
                     "/System/Applications/Utilities/Keychain Access.app", "/Applications/Utilities/Keychain Access.app"]
        if let path = paths.first(where: FileManager.default.fileExists(atPath:)) {
            openNetworkURL(URL(fileURLWithPath: path))
        } else {
            sa("Keychain Access not found", "Open Keychain Access yourself to create or update the backend item.")
        }
    }

    private func confirmNetworkPassword() -> String? {
        let alert = NSAlert()
        alert.messageText = "Enable Tailnet HTTPS?"
        alert.informativeText = "This app will own one foreground Tailscale Serve HTTPS route on port 443 and a private, authenticated loopback gateway to this model. Keep Serve administration exclusive while sharing. No Funnel, enrollment or existing rules are changed. Use a separate strong client password (24–72 printable ASCII characters, no spaces); clients use HTTP Basic as llama. Disable or quit to end this session."
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        alert.accessoryView = field
        alert.addButton(withTitle: "Enable Tailnet HTTPS")
        alert.addButton(withTitle: "Cancel")
        defer { field.stringValue = "" }
        return alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil
    }

    @objc private func enableNetwork() {
        guard !changing, networkRun == nil, !networkChecking, !networkCleanup, let initial = networkBackend,
              let password = confirmNetworkPassword(), let current = networkBackend,
              !changing, networkRun == nil, !networkChecking, !networkCleanup, current.listener == initial.listener,
              current.endpoint == initial.endpoint, current.key.value == initial.key.value, child?.running == true else { return }
        let lease = GatewayLease()
        let listener = current.listener, runtime = listener.runtime
        let seal = BackendSeal(runtime: runtime, endpoint: current.endpoint, listener: listener) {
            lease.running && RuntimeID.read(runtime.pid) == runtime
        }
        let run = MenuNetworkRun(listener: listener, lease: lease, ready: { [weak self] url in
            guard let self, lease.forwards, self.networkBackend?.listener == listener else {
                lease.stop()
                return
            }
            self.networkURL = url
            self.updateMenu()
        }, ended: { [weak self] reason, cleanup in
            self?.networkEnded(reason: reason, cleanup: cleanup)
        })
        networkRun = run
        networkNote = nil
        updateMenu()
        run.start(tools: networkTools, home: networkHome, seal: seal, key: current.key, password: password)
    }

    @objc private func disableNetwork() {
        guard let run = networkRun else { return }
        networkStopRequested = true
        networkURL = nil
        run.stop()
        updateMenu()
    }

    private func networkEnded(reason: String?, cleanup: Bool) {
        networkRun = nil
        networkURL = nil
        networkCopyPending = false
        networkCleanup = cleanup
        networkNote = cleanup ? MenuGateway.cleanup : (networkStopRequested ? nil : reason)
        networkStopRequested = false
        let quit = networkQuit
        networkQuit = nil
        updateMenu()
        if let reply = quit {
            if cleanup { reply(false) }
            else {
                switch quitBackend(reply: reply) {
                case .terminateNow: reply(true)
                case .terminateCancel: reply(false)
                default: break
                }
            }
        }
    }

    @objc private func copyNetworkEndpoint(_ item: NSMenuItem) {
        guard !networkCopyPending, item.isEnabled, let run = networkRun, let url = networkURL,
              item.representedObject as? UUID == run.id, run.lease.forwards,
              networkBackend?.listener == run.listener else { return }
        networkCopyPending = true
        run.verifyCopy { [weak self] valid in
            guard let self, self.networkRun === run else { return }
            self.networkCopyPending = false
            guard valid, self.networkURL == url, run.lease.forwards,
                  self.networkBackend?.listener == run.listener else { return }
            self.clipboard(url)
        }
    }

    func sa(_ t: String, _ m: String) { DispatchQueue.main.async { let a = NSAlert(); a.messageText = t; a.informativeText = m; a.runModal() } }
}

#if !MENU_TEST
@main
struct MenuBarApp {
    static func main() {
        MenuPortGuard.enterIfRequested()
        let app = NSApplication.shared
        let d = AppDelegate(); app.delegate = d; app.setActivationPolicy(.accessory); app.run()
    }
}
#endif
