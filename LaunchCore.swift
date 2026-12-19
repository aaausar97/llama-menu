import Foundation

struct LaunchFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct LaunchEnvironment {
    var env: [String: String] = ProcessInfo.processInfo.environment
    var home: String = NSHomeDirectory()
    var cwd: String = FileManager.default.currentDirectoryPath
    var homebrewPrefixes = ["/opt/homebrew", "/usr/local"]

    var modelsDirectory: String {
        if let override = env["LLAMA_MODELS_DIR"], !override.isEmpty { return absolute(override) }
        let configuredHome = env["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? home
        return child(absolute(configuredHome), ".models")
    }

    func modelPath(_ filename: String) -> String { child(modelsDirectory, filename) }

    func serverExecutable() throws -> String {
        if let override = env["LLAMA_SERVER_BIN"], !override.isEmpty {
            let path = absolute(override)
            guard isRegularFile(path), FileManager.default.isExecutableFile(atPath: path) else {
                throw LaunchFailure("LLAMA_SERVER_BIN is not an executable regular file: \(path). Set it to the llama-server executable or unset it.")
            }
            return path
        }
        if let path = env["PATH"] {
            for directory in path.components(separatedBy: ":") {
                if let found = server(in: directory.isEmpty ? cwd : absolute(directory)) { return found }
            }
        }
        for prefix in homebrewPrefixes {
            if let found = server(in: child(prefix, "bin")) { return found }
        }
        throw LaunchFailure("llama-server not found in PATH or Homebrew prefixes. Install llama.cpp or set LLAMA_SERVER_BIN.")
    }

    private func server(in directory: String) -> String? {
        let path = child(directory, "llama-server")
        return isRegularFile(path) && FileManager.default.isExecutableFile(atPath: path) ? path : nil
    }

    private func absolute(_ path: String) -> String { path.hasPrefix("/") ? path : child(cwd, path) }

    private func child(_ directory: String, _ name: String) -> String {
        directory.hasSuffix("/") ? directory + name : directory + "/" + name
    }
}

private func isRegularFile(_ path: String) -> Bool {
    var info = stat()
    // Follow symlinks, as executables in Homebrew's bin directory are usually links.
    return stat(path, &info) == 0 && (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG)
}

enum SamplingPreset: String, CaseIterable {
    case standard, reasoning, creative, structured

    var values: (temperature: Double, topP: Double, topK: Int, minP: Double, repeatPenalty: Double) {
        switch self {
        case .standard:   return (0.7, 0.9, 40, 0.05, 1.1)
        case .reasoning:  return (1.0, 1.0, 0, 0.0, 1.0)
        case .creative:   return (0.8, 0.95, 40, 0.02, 1.15)
        case .structured: return (0.3, 0.7, 20, 0.1, 1.0)
        }
    }

    var arguments: [String] {
        guard self != .standard else { return [] }
        let v = values
        var args = ["--temp", decimal(v.temperature), "--top-p", decimal(v.topP), "--top-k", String(v.topK),
                    "--min-p", decimal(v.minP), "--repeat-penalty", decimal(v.repeatPenalty)]
        if self == .creative {
            args += ["--dry-multiplier", "0.80", "--dry-base", "1.75", "--dry-allowed-length", "2",
                     "--xtc-probability", "0.50", "--xtc-threshold", "0.10"]
        }
        return args
    }

    private func decimal(_ value: Double) -> String { String(format: "%.2f", value) }
}

struct GUISettings {
    static let batchSizes = [512, 1024, 2048, 4096]
    private static let batchKey = "batchSize"

    private(set) var batchSize = 2048
    var contextSize = LaunchCore.contextSize
    var kvCacheType = LaunchCore.kvCacheType
    var useMlock = false
    var useHighPrio = false
    var useFlashAttn = true
    var sampling = SamplingPreset.standard

    static func load(from defaults: UserDefaults = .standard) -> GUISettings {
        var settings = GUISettings()
        if let size = defaults.object(forKey: batchKey) as? Int, batchSizes.contains(size) {
            settings.batchSize = size
        }
        return settings
    }

    mutating func selectBatchSize(_ size: Int, defaults: UserDefaults = .standard) {
        guard Self.batchSizes.contains(size) else { return }
        batchSize = size
        defaults.set(size, forKey: Self.batchKey)
    }

    mutating func reset(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: Self.batchKey)
        self = GUISettings()
    }
}

enum LaunchProfile {
    case gui(GUISettings), llama, modelsServe
}

struct LaunchPlan {
    let executable: String
    let arguments: [String]
}

enum LaunchCore {
    static let host = "127.0.0.1"
    static let port = "11434"
    static let contextSize = 16384
    static let kvCacheType = "q8_0"
    static let defaultModel = "Qwen_Qwen3.5-9B-Q4_K_M.gguf"
    static let defaultDraft = "Qwen_Qwen3.5-0.8B-Q4_K_M.gguf"

    static func plan(_ profile: LaunchProfile, model: String, draft: String? = nil, custom: [String] = [],
                     environment: LaunchEnvironment = LaunchEnvironment()) throws -> LaunchPlan {
        if case .gui = profile, !custom.isEmpty {
            // The override supplies its own -m and does not depend on the selected model.
            return LaunchPlan(executable: try environment.serverExecutable(), arguments: custom)
        }
        let modelPath = environment.modelPath(model)
        guard isRegularFile(modelPath) else { throw LaunchFailure("Model not found: \(modelPath)") }
        let draftPath = draft.map(environment.modelPath)
        if case .gui(let settings) = profile {
            return LaunchPlan(executable: try environment.serverExecutable(),
                              arguments: guiArguments(settings, modelPath: modelPath, draftPath: draftPath))
        }
        if case .llama = profile, let draftPath, !isRegularFile(draftPath) {
            throw LaunchFailure("Draft model not found: \(draftPath). Download the draft GGUF into \(environment.modelsDirectory) first.")
        }
        return LaunchPlan(executable: try environment.serverExecutable(),
                          arguments: arguments(profile, modelPath: modelPath, draftPath: draftPath))
    }

    // Also used to seed the editor, which need not have a main model or server yet.
    static func guiArguments(_ settings: GUISettings, modelPath: String, draftPath: String? = nil) -> [String] {
        let existingDraft = draftPath.flatMap { isRegularFile($0) ? $0 : nil }
        return arguments(.gui(settings), modelPath: modelPath, draftPath: existingDraft)
    }

    private static func arguments(_ profile: LaunchProfile, modelPath: String, draftPath: String?) -> [String] {
        let gui: GUISettings?
        let isLlama: Bool
        switch profile {
        case .gui(let settings):
            gui = settings; isLlama = false
        case .llama:
            gui = nil; isLlama = true
        case .modelsServe:
            gui = nil; isLlama = false
        }
        var args = ["-m", modelPath]
        if isLlama, let draftPath { args += draftArguments(draftPath) }
        let cache = gui?.kvCacheType ?? kvCacheType
        args += ["-ngl", "99", "--ctx-size", String(gui?.contextSize ?? contextSize)]
        if let gui { args += ["--batch-size", String(gui.batchSize)] }
        else if isLlama { args += ["--batch-size", "512"] }
        args += ["--threads", "8", "--cache-type-k", cache, "--cache-type-v", cache]
        if gui == nil { args += ["-fa", "auto"] }
        args += ["--tools", "all", "--jinja"]
        if !isLlama { args += ["--ui-mcp-proxy"] }
        args += ["--metrics", "--host", host, "--port", port, "--sleep-idle-seconds", "180"]
        if let gui {
            if gui.useFlashAttn { args += ["-fa", "auto"] }
            if gui.useMlock { args += ["--mlock"] }
            if gui.useHighPrio { args += ["--prio", "2"] }
            if let draftPath { args += draftArguments(draftPath) }
            args += gui.sampling.arguments
        }
        return args
    }

    private static func draftArguments(_ path: String) -> [String] {
        ["--spec-draft-model", path, "--spec-draft-type-k", kvCacheType,
         "--spec-draft-type-v", kvCacheType, "--spec-type", "draft-simple"]
    }
}

// An editor for argv, not a shell: quotes and backslashes group text; nothing expands.
enum ArgumentText {
    static func render(_ args: [String]) -> String {
        args.map { token in
            if !token.isEmpty && token.allSatisfy({ !$0.isWhitespace && $0 != "'" && $0 != "\"" && $0 != "\\" }) {
                return token
            }
            return "'" + token.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }.joined(separator: " ")
    }

    static func parse(_ text: String) throws -> [String] {
        var args: [String] = [], token = ""
        var quote: Character?, escaped = false, started = false
        for c in text {
            if escaped { token.append(c); escaped = false }
            else if c == "\\" && quote != "'" { started = true; escaped = true }
            else if let end = quote {
                if c == end { quote = nil } else { token.append(c) }
            } else if c == "'" || c == "\"" { started = true; quote = c }
            else if c.isWhitespace {
                if started { args.append(token); token = ""; started = false }
            } else { started = true; token.append(c) }
        }
        guard quote == nil, !escaped else { throw LaunchFailure("Unclosed quote or trailing backslash in custom flags.") }
        if started { args.append(token) }
        return args
    }
}
