// llama-menu.swift — menu bar app (build with bash build.sh)

import Cocoa
import Foundation

class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem!
    private var child: OwnedChild?
    private var changing = false
    private var external = false
    var currentModel: String = ""
    var isRunning: Bool { child != nil }
    var modelLoaded: Bool = false
    var lastActivity: Date = Date()
    var customFlags: [String] = []

    var settings = GUISettings.load()
    var useSpeculative: Bool = false
    var draftModel: String = ""

    // Metrics
    var tokensPerSecond: Double = 0
    var promptTokensPerSecond: Double = 0
    var totalTokensGenerated: Int = 0
    var totalPromptTokens: Int = 0
    var nDecodeCalls: Int = 0
    var metricsGenItem: NSMenuItem?
    var metricsPromptItem: NSMenuItem?
    var metricsTotalItem: NSMenuItem?
    var metricsDecodeItem: NSMenuItem?

    let launchEnvironment = LaunchEnvironment()
    var modelsDir: String { launchEnvironment.modelsDirectory }
    let serverURL = "http://\(LaunchCore.host):\(LaunchCore.port)"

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

    // ─── METRICS ──────────────────────────────────────────────────────────────────

    func updateMetricsMenu() {
        // This will be called from updateMenu to refresh metrics display
        // The actual menu items are updated via tags
    }

    func fetchMetrics() {
        guard isRunning && modelLoaded else {
            if tokensPerSecond > 0 || promptTokensPerSecond > 0 {
                tokensPerSecond = 0; promptTokensPerSecond = 0
                DispatchQueue.main.async { [weak self] in self?.updateMenu() }
            }
            return
        }
        let generation = child
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        task.arguments = ["-s", "--max-time", "2", "\(serverURL)/metrics"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        do {
            try task.run()
            task.waitUntilExit()
            guard child === generation, modelLoaded, task.terminationStatus == 0,
                  let data = try? pipe.fileHandleForReading.readDataToEndOfFile(),
                  let output = String(data: data, encoding: .utf8) else { return }
            var newGenTps: Double = 0
            var newPromptTps: Double = 0
            for line in output.components(separatedBy: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.hasPrefix("llamacpp:predicted_tokens_seconds") {
                    let parts = trimmed.components(separatedBy: " ")
                    if parts.count >= 2, let val = Double(parts[1]) { newGenTps = val }
                } else if trimmed.hasPrefix("llamacpp:prompt_tokens_seconds") {
                    let parts = trimmed.components(separatedBy: " ")
                    if parts.count >= 2, let val = Double(parts[1]) { newPromptTps = val }
                } else if trimmed.hasPrefix("llamacpp:tokens_predicted_total") {
                    let parts = trimmed.components(separatedBy: " ")
                    if parts.count >= 2, let val = Int(parts[1]) { totalTokensGenerated = val }
                } else if trimmed.hasPrefix("llamacpp:prompt_tokens_total") {
                    let parts = trimmed.components(separatedBy: " ")
                    if parts.count >= 2, let val = Int(parts[1]) { totalPromptTokens = val }
                } else if trimmed.hasPrefix("llamacpp:n_decode_total") {
                    let parts = trimmed.components(separatedBy: " ")
                    if parts.count >= 2, let val = Int(parts[1]) { nDecodeCalls = val }
                }
            }
            let changed = abs(newGenTps - tokensPerSecond) > 0.5 || abs(newPromptTps - promptTokensPerSecond) > 0.5
            tokensPerSecond = newGenTps
            promptTokensPerSecond = newPromptTps
            if changed {
                DispatchQueue.main.async { [weak self] in self?.updateMenu() }
            }
        } catch { return }
    }

    // ─── LIFECYCLE ───────────────────────────────────────────────────────────────

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "🤖"
        statusItem.button?.font = NSFont.systemFont(ofSize: 14)
        updateMenu()
        Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            self?.checkHealth()
            self?.fetchMetrics()
        }
    }

    // ─── MENU ────────────────────────────────────────────────────────────────────

    @objc func updateMenu() { statusItem.menu = makeMenu() }

    private var canLaunch: Bool { !changing && !external && (!isRunning || (modelLoaded && child?.stopping == false)) }

    func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let models = scanModels()

        // Status — concise, fits in menu bar
        let statusTitle: String
        if child?.stopping == true {
            statusTitle = "Stopping..."
        } else if external {
            statusTitle = "External server (read-only)"
        } else if isRunning && modelLoaded {
            if tokensPerSecond > 0 {
                statusTitle = String(format: "● %@ ~%.0f tok/s", currentModel, tokensPerSecond)
            } else if promptTokensPerSecond > 0 {
                statusTitle = "● \(currentModel) reading..."
            } else {
                let idleMin = Int(Date().timeIntervalSince(lastActivity) / 60)
                let idleStr = idleMin > 0 ? " idle \(idleMin)m" : ""
                statusTitle = "● \(currentModel)\(idleStr)"
            }
        } else if isRunning {
            statusTitle = "● \(currentModel) loading..."
        } else {
            statusTitle = "○ Stopped"
        }
        menu.addItem(NSMenuItem(title: statusTitle, action: nil, keyEquivalent: ""))
        menu.items.first?.isEnabled = false
        menu.addItem(NSMenuItem.separator())

        // Model list with sizes
        for m in models {
            let check = (isRunning && modelLoaded && currentModel == m.file) ? " ✓" : ""
            let item = NSMenuItem(title: "\(m.file) (\(formatSize(m.size)))\(check)", action: #selector(switchModel(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = m.file; item.isEnabled = canLaunch; menu.addItem(item)
        }
        if models.isEmpty {
            let i = NSMenuItem(title: "No .gguf files in \(modelsDir)", action: nil, keyEquivalent: "")
            i.isEnabled = false; menu.addItem(i)
        }

        menu.addItem(NSMenuItem.separator())

        // Advanced submenu — all selectable, no modals
        let adv = NSMenu(title: "Advanced Settings")
        adv.addItem(toggleItem("Memory Lock", on: settings.useMlock, action: #selector(tMlock)))
        adv.addItem(toggleItem("High Priority", on: settings.useHighPrio, action: #selector(tPrio)))
        adv.addItem(toggleItem("Flash Attention", on: settings.useFlashAttn, action: #selector(tFA)))
        adv.addItem(NSMenuItem.separator())

        // Context Size submenu
        let ctxMenu = NSMenu(title: "Context Size")
        for (label,val) in [("4K",4096),("8K",8192),("16K",16384),("32K",32768),("64K",65536),("128K",131072)] {
            let item = NSMenuItem(title: label + (settings.contextSize == val ? " ✓" : ""), action: #selector(setCtx(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = val; ctxMenu.addItem(item)
        }
        let ctxItem = NSMenuItem(title: "Context: \(ctx(settings.contextSize))", action: nil, keyEquivalent: "")
        ctxItem.submenu = ctxMenu; adv.addItem(ctxItem)

        // KV Cache submenu
        let kvMenu = NSMenu(title: "KV Cache")
        for (label,val) in [("F16","f16"),("Q8_0","q8_0"),("Q4_0","q4_0"),("Q4_1","q4_1"),("Q5_0","q5_0"),("Q5_1","q5_1"),("IQ4_NL","iq4_nl")] {
            let item = NSMenuItem(title: label + (settings.kvCacheType == val ? " ✓" : ""), action: #selector(setKV(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = val; kvMenu.addItem(item)
        }
        let kvItem = NSMenuItem(title: "KV Cache: \(settings.kvCacheType)", action: nil, keyEquivalent: "")
        kvItem.submenu = kvMenu; adv.addItem(kvItem)

        // Batch Size submenu
        let batchMenu = NSMenu(title: "Batch Size")
        for val in GUISettings.batchSizes {
            let item = NSMenuItem(title: "\(val)" + (settings.batchSize == val ? " ✓" : ""), action: #selector(setBatch(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = val; batchMenu.addItem(item)
        }
        let batchItem = NSMenuItem(title: "Batch Size: \(settings.batchSize)", action: nil, keyEquivalent: "")
        batchItem.submenu = batchMenu; adv.addItem(batchItem)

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

        // Metrics submenu
        let metricsMenu = NSMenu(title: "Metrics")
        metricsGenItem = NSMenuItem(title: String(format: "Gen: %.0f tok/s", tokensPerSecond), action: nil, keyEquivalent: ""); metricsMenu.addItem(metricsGenItem!)
        metricsPromptItem = NSMenuItem(title: String(format: "Prompt: %.0f tok/s", promptTokensPerSecond), action: nil, keyEquivalent: ""); metricsMenu.addItem(metricsPromptItem!)
        metricsTotalItem = NSMenuItem(title: String(format: "Generated: %d tokens", totalTokensGenerated), action: nil, keyEquivalent: ""); metricsMenu.addItem(metricsTotalItem!)
        metricsDecodeItem = NSMenuItem(title: String(format: "Decodes: %d", nDecodeCalls), action: nil, keyEquivalent: ""); metricsMenu.addItem(metricsDecodeItem!)
        let metricsItem = NSMenuItem(title: "📊 Metrics", action: nil, keyEquivalent: "")
        metricsItem.submenu = metricsMenu; adv.addItem(metricsItem)

        adv.addItem(NSMenuItem.separator())
        let cf = NSMenuItem(title: "Custom Flags...", action: #selector(customCmd), keyEquivalent: "e"); cf.target = self; adv.addItem(cf)
        let rd = NSMenuItem(title: "Reset to Defaults", action: #selector(resetAll), keyEquivalent: ""); rd.target = self; adv.addItem(rd)

        let ai = NSMenuItem(title: "Advanced Settings", action: nil, keyEquivalent: "")
        ai.submenu = adv; menu.addItem(ai)

        // Server control
        menu.addItem(NSMenuItem.separator())
        let ul = NSMenuItem(title: "Unload Model", action: #selector(unload), keyEquivalent: "u"); ul.target = self; menu.addItem(ul)
        menu.addItem(NSMenuItem.separator())
        let s = NSMenuItem(title: "Start Server", action: #selector(startServer), keyEquivalent: "s"); s.target = self; menu.addItem(s)
        let x = NSMenuItem(title: "Stop Server", action: #selector(stopServer), keyEquivalent: "x"); x.target = self; menu.addItem(x)
        let r = NSMenuItem(title: "Restart Server", action: #selector(restartServer), keyEquivalent: "r"); r.target = self; menu.addItem(r)
        menu.addItem(NSMenuItem.separator())
        let wl = NSMenuItem(title: "Open Web Chat", action: #selector(openWeb), keyEquivalent: "w"); wl.target = self; menu.addItem(wl)
        let ref = NSMenuItem(title: "Refresh", action: #selector(updateMenu), keyEquivalent: ""); ref.target = self; menu.addItem(ref)
        let q = NSMenuItem(title: "Quit", action: #selector(quitApp), keyEquivalent: "q"); q.target = self; menu.addItem(q)

        s.isEnabled = canLaunch && !isRunning
        x.isEnabled = !changing && child?.stopping == false
        ul.isEnabled = x.isEnabled
        r.isEnabled = canLaunch && isRunning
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
    @objc func setCtx(_ s: NSMenuItem) { if let v = s.representedObject as? Int { settings.contextSize = v }; if isRunning { restartServer() } else { updateMenu() } }
    @objc func setKV(_ s: NSMenuItem) { if let v = s.representedObject as? String { settings.kvCacheType = v }; if isRunning { restartServer() } else { updateMenu() } }
    @objc func setBatch(_ s: NSMenuItem) {
        if let size = s.representedObject as? Int { settings.selectBatchSize(size) }
        if isRunning { restartServer() } else { updateMenu() }
    }
    @objc func setSamplingPreset(_ s: NSMenuItem) {
        if let p = s.representedObject as? String, let preset = SamplingPreset(rawValue: p) { settings.sampling = preset }
        if isRunning { restartServer() } else { updateMenu() }
    }

    @objc func resetAll() {
        settings.reset()
        useSpeculative = false; draftModel = ""; customFlags = []
        tokensPerSecond = 0; promptTokensPerSecond = 0; totalTokensGenerated = 0; totalPromptTokens = 0; nDecodeCalls = 0
        updateMenu()
    }

    @objc func customCmd() {
        let a = NSAlert(); a.messageText = "Custom Flags"; a.informativeText = "Enter replacement arguments, including -m path. Quote paths containing spaces."
        let i = NSTextField(frame: NSRect(x:0,y:0,width:500,height:60))
        let draftPath = selectedDraft.map(launchEnvironment.modelPath)
        i.stringValue = ArgumentText.render(LaunchCore.guiArguments(settings,
            modelPath: launchEnvironment.modelPath(currentModel), draftPath: draftPath))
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
        guard canLaunch else { return }
        do {
            let plan = try LaunchCore.plan(.gui(settings), model: model, draft: selectedDraft,
                                           custom: flags, environment: launchEnvironment)
            if child != nil {
                stop { [weak self] stopped in
                    if stopped { self?.start(plan, model: model, flags: flags) }
                }
            } else {
                start(plan, model: model, flags: flags)
            }
        } catch { sa("Failed", error.localizedDescription) }
    }

    private func start(_ plan: LaunchPlan, model: String, flags: [String]) {
        changing = true
        defer { changing = false; updateMenu() }
        let endpoint = probe()
        external = endpoint == .occupied
        guard endpoint == .unavailable else {
            sa("Not starting", "Endpoint occupied or unavailable for inspection.")
            return
        }
        do {
            let launched = try OwnedChild(plan)
            child = launched
            currentModel = model
            customFlags = flags
            lastActivity = Date()
            poll(launched, attempts: 60)
        } catch { sa("Failed", error.localizedDescription) }
    }

    private func poll(_ launched: OwnedChild, attempts: Int) {
        DispatchQueue.global().async { [weak self] in
            let ready = self?.probe() == .occupied
            DispatchQueue.main.async { [weak self] in
                guard let self, self.child === launched, !launched.stopping, !self.modelLoaded else { return }
                guard launched.running else { self.clearChild(); return }
                if ready {
                    self.modelLoaded = true
                    self.updateMenu()
                } else if attempts > 1 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                        guard self?.child === launched, !launched.stopping else { return }
                        self?.poll(launched, attempts: attempts - 1)
                    }
                } else {
                    self.sa("Timeout", "Server is not responding")
                }
            }
        }
    }

    private func clearChild() {
        child = nil; modelLoaded = false
        tokensPerSecond = 0; promptTokensPerSecond = 0; totalTokensGenerated = 0; totalPromptTokens = 0; nDecodeCalls = 0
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
        modelLoaded = false
        updateMenu()
        let deadline = DispatchTime.now() + 3
        func waitForExit() {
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
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: waitForExit)
            }
        }
        DispatchQueue.main.async(execute: waitForExit)
    }

    @objc func stopServer() { stop { _ in } }
    @objc func unload() { stopServer() }
    @objc func openWeb() { NSWorkspace.shared.open(URL(string: serverURL)!) }
    @objc func quitApp() { NSApp.terminate(nil) }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        prepareToQuit { sender.reply(toApplicationShouldTerminate: $0) }
    }

    func prepareToQuit(reply: @escaping (Bool) -> Void) -> NSApplication.TerminateReply {
        guard !changing, child?.stopping != true else { return .terminateCancel }
        guard isRunning else { return .terminateNow }
        stop { stopped in
            // A successful stop already completes asynchronously. Reply before
            // a new menu action can launch another child.
            if stopped { reply(true) }
            else { DispatchQueue.main.async { reply(false) } }
        }
        return .terminateLater
    }

    func probe() -> Endpoint { Endpoint.probe(curl: "/usr/bin/curl") }

    @objc func checkHealth() {
        guard !changing else { return }
        if let owned = child, !owned.running { clearChild() }
        if child?.stopping == true { return }
        let generation = child
        let result = probe()
        guard !changing, child === generation else { return }
        if let owned = generation {
            guard owned.running else { clearChild(); return }
            guard modelLoaded != (result == .occupied) else { return }
            modelLoaded = result == .occupied
        } else {
            guard result != .uncertain, external != (result == .occupied) else { return }
            external = result == .occupied
        }
        updateMenu()
    }

    func sa(_ t: String, _ m: String) { DispatchQueue.main.async { let a = NSAlert(); a.messageText = t; a.informativeText = m; a.runModal() } }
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
