import Foundation

struct LaunchFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct Bind: Hashable, Codable, Sendable, CustomStringConvertible {
    let host: String
    let port: UInt16

    static let standard = Bind(host: "127.0.0.1", port: 11434)
    var description: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }
    var arguments: [String] { ["--host", host, "--port", String(port)] }

    static func loopbackHost(_ value: String, setting: String) throws -> String {
        if value == "localhost" { return standard.host }
        if value == "::1" { return value }
        var ipv4 = in_addr()
        if !value.utf8.contains(0), value.hasPrefix("127."), inet_pton(AF_INET, value, &ipv4) == 1 { return value }
        throw LaunchFailure("\(setting) must be a loopback address (127.x.x.x, ::1, or localhost). Remote binds are not supported.")
    }

    static func tcpPort(_ value: String, setting: String) throws -> UInt16 {
        guard value.utf8.allSatisfy({ (48...57).contains($0) }), let port = UInt16(value), port != 0 else {
            throw LaunchFailure("\(setting) must be an ASCII decimal port from 1 to 65535.")
        }
        return port
    }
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

    func endpoint() throws -> Bind {
        let host = try env["LLAMA_SERVER_HOST"].map { try Bind.loopbackHost($0, setting: "LLAMA_SERVER_HOST") }
        let port = try env["LLAMA_SERVER_PORT"].map { try Bind.tcpPort($0, setting: "LLAMA_SERVER_PORT") }
        return Bind(host: host ?? Bind.standard.host, port: port ?? Bind.standard.port)
    }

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
    let endpoint: Bind
}

enum LaunchCore {
    static let contextSize = 16384
    static let kvCacheType = "q8_0"
    static let defaultModel = "Qwen_Qwen3.5-9B-Q4_K_M.gguf"
    static let defaultDraft = "Qwen_Qwen3.5-0.8B-Q4_K_M.gguf"

    static func plan(_ profile: LaunchProfile, model: String, draft: String? = nil, custom: [String] = [],
                     environment: LaunchEnvironment = LaunchEnvironment()) throws -> LaunchPlan {
        let configured = try environment.endpoint()
        if case .gui = profile, !custom.isEmpty {
            // The override supplies its own -m and does not depend on the selected model.
            let (endpoint, host, port) = try endpointOptions(custom, defaultingTo: configured)
            // Put the validated pairs first so a preceding custom option cannot consume them as values.
            let arguments = endpoint.arguments + custom.indices.compactMap { i in
                if i == host || i - 1 == host || i == port || i - 1 == port { return nil }
                return custom[i]
            }
            return LaunchPlan(executable: try environment.serverExecutable(), arguments: arguments, endpoint: endpoint)
        }
        let modelPath = environment.modelPath(model)
        guard isRegularFile(modelPath) else { throw LaunchFailure("Model not found: \(modelPath)") }
        let draftPath = draft.map(environment.modelPath)
        if case .gui(let settings) = profile {
            return LaunchPlan(executable: try environment.serverExecutable(),
                              arguments: guiArguments(settings, modelPath: modelPath, draftPath: draftPath, endpoint: configured),
                              endpoint: configured)
        }
        if case .llama = profile, let draftPath, !isRegularFile(draftPath) {
            throw LaunchFailure("Draft model not found: \(draftPath). Download the draft GGUF into \(environment.modelsDirectory) first.")
        }
        return LaunchPlan(executable: try environment.serverExecutable(),
                          arguments: arguments(profile, modelPath: modelPath, draftPath: draftPath, endpoint: configured),
                          endpoint: configured)
    }

    // The supervisor recovers the exact effective endpoint from the forwarded argv.
    static func supervisedPlan(executable: String, arguments: [String]) throws -> LaunchPlan {
        let (endpoint, host, port) = try endpointOptions(arguments, defaultingTo: .standard)
        guard arguments.first == "-m", host == 2, port == 4,
              arguments[3] == endpoint.host, arguments[5] == String(endpoint.port) else {
            throw LaunchFailure("Invalid supervisor endpoint")
        }
        return LaunchPlan(executable: executable, arguments: arguments, endpoint: endpoint)
    }

    static func customEndpoint(_ arguments: [String], environment: LaunchEnvironment) throws -> Bind {
        try endpointOptions(arguments, defaultingTo: environment.endpoint()).0
    }

    private static func endpointOptions(_ args: [String], defaultingTo fallback: Bind) throws -> (Bind, Int?, Int?) {
        guard !args.contains(where: { $0.utf8.contains(0) }) else {
            throw LaunchFailure("Custom Flags cannot contain NUL bytes.")
        }
        var host: Int?, port: Int?
        var address = fallback.host, number = fallback.port
        var i = 0
        while i < args.count {
            let token = args[i]
            if token == "--host" || token == "--port" {
                let setting = "Custom Flags \(token)"
                guard !(token == "--host" ? host != nil : port != nil), i + 1 < args.count else {
                    throw LaunchFailure("\(setting) requires exactly one value and cannot be repeated.")
                }
                if token == "--host" {
                    address = try Bind.loopbackHost(args[i + 1], setting: setting)
                    host = i
                } else {
                    number = try Bind.tcpPort(args[i + 1], setting: setting)
                    port = i
                }
                i += 2
                continue
            }
            if token.hasPrefix("-") {
                let name = token.prefix(while: { $0 != "=" }).replacingOccurrences(of: "_", with: "-")
                switch name {
                case "--host", "-host", "--port", "-port", "--unix-socket", "--socket", "--service-sock":
                    throw LaunchFailure("Custom Flags: use only --host ADDRESS and --port PORT for a loopback TCP endpoint (not \(name)).")
                case "--embd-gemma-default",
                     "--fim-qwen-1.5b-default", "--fim-qwen-3b-default", "--fim-qwen-7b-default",
                     "--fim-qwen-7b-spec", "--fim-qwen-14b-spec", "--fim-qwen-30b-default",
                     "--gpt-oss-20b-default", "--gpt-oss-120b-default",
                     "--vision-gemma-4b-default", "--vision-gemma-12b-default":
                    throw LaunchFailure("Custom Flags: \(token) overrides the port. Remove the preset, specify the model with -m and set the port with --port PORT.")
                default: break
                }
            }
            i += 1
        }
        return (Bind(host: address, port: number), host, port)
    }

    // Also used to seed the editor, which need not have a main model or server yet.
    static func guiArguments(_ settings: GUISettings, modelPath: String, draftPath: String? = nil,
                             endpoint: Bind = .standard) -> [String] {
        let existingDraft = draftPath.flatMap { isRegularFile($0) ? $0 : nil }
        return arguments(.gui(settings), modelPath: modelPath, draftPath: existingDraft, endpoint: endpoint)
    }

    private static func arguments(_ profile: LaunchProfile, modelPath: String, draftPath: String?, endpoint: Bind) -> [String] {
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
        var args = ["-m", modelPath] + endpoint.arguments
        if isLlama, let draftPath { args += draftArguments(draftPath) }
        let cache = gui?.kvCacheType ?? kvCacheType
        args += ["-ngl", "99", "--ctx-size", String(gui?.contextSize ?? contextSize)]
        if let gui { args += ["--batch-size", String(gui.batchSize)] }
        else if isLlama { args += ["--batch-size", "512"] }
        args += ["--threads", "8", "--cache-type-k", cache, "--cache-type-v", cache]
        if gui == nil { args += ["-fa", "auto"] }
        args += ["--tools", "all", "--jinja"]
        if !isLlama { args += ["--ui-mcp-proxy"] }
        args += ["--metrics", "--sleep-idle-seconds", "180"]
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
