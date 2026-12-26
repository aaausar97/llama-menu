import Foundation
import Security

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

enum LocalBindAddress {
    case ipv4(in_addr), ipv6(in6_addr)

    init(_ value: String, setting: String, allowLocalhost: Bool = false) throws {
        let text = allowLocalhost && value == "localhost" ? Bind.standard.host : value
        if text.contains("%") {
            throw LaunchFailure("\(setting): scoped addresses are not supported. Use a non-link-local IP without a zone.")
        }
        let invalid = LaunchFailure("\(setting) must be a single numeric unicast IP, without brackets, a port, or a DNS name.")
        guard !text.utf8.contains(0) else { throw invalid }
        var v4 = in_addr()
        if inet_pton(AF_INET, text, &v4) == 1 {
            let first = UInt32(bigEndian: v4.s_addr) >> 24
            guard first > 0, first < 224 else { throw invalid }
            self = .ipv4(v4)
            // Darwin accepts leading-zero IPv4 components in inet_pton.
            guard self.text == text else { throw invalid }
            return
        }
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, text, &v6) == 1 else { throw invalid }
        try withUnsafeBytes(of: &v6) { bytes in
            if bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80 {
                throw LaunchFailure("\(setting): link-local IPv6 requires a scope, which is not supported. Use a non-link-local IP.")
            }
            let compatible = bytes.prefix(12).allSatisfy { $0 == 0 }
            let loopback = bytes.prefix(15).allSatisfy { $0 == 0 } && bytes[15] == 1
            let mapped = bytes.prefix(10).allSatisfy { $0 == 0 } && bytes[10] == 0xff && bytes[11] == 0xff
            guard bytes[0] != 0xff, !mapped, !compatible || loopback else { throw invalid }
        }
        self = .ipv6(v6)
    }

    var text: String {
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let size = socklen_t(buffer.count)
        switch self {
        case .ipv4(var address): _ = inet_ntop(AF_INET, &address, &buffer, size)
        case .ipv6(var address): _ = inet_ntop(AF_INET6, &address, &buffer, size)
        }
        return String(cString: buffer)
    }

    enum Availability { case assigned, unassigned, ambiguous, broadcast, unknown }

    static func availability(_ address: Self) -> Availability {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return .unknown }
        defer { freeifaddrs(first) }
        var matches = 0, usable = false
        for row in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let entry = row.pointee
            guard let local = entry.ifa_addr else { continue }
            let up = entry.ifa_flags & UInt32(IFF_UP) != 0
            switch address {
            case .ipv4(let wanted) where Int32(local.pointee.sa_family) == AF_INET:
                func ip(_ socket: UnsafePointer<sockaddr>) -> in_addr {
                    UnsafeRawPointer(socket).load(as: sockaddr_in.self).sin_addr
                }
                if entry.ifa_flags & UInt32(IFF_BROADCAST) != 0, let broadcast = entry.ifa_dstaddr,
                   Int32(broadcast.pointee.sa_family) == AF_INET, ip(broadcast).s_addr == wanted.s_addr {
                    return .broadcast
                }
                if ip(local).s_addr == wanted.s_addr { matches += 1; usable = up }
            case .ipv6(var wanted) where Int32(local.pointee.sa_family) == AF_INET6:
                var socket = UnsafeRawPointer(local).load(as: sockaddr_in6.self)
                if memcmp(&socket.sin6_addr, &wanted, MemoryLayout<in6_addr>.size) == 0 {
                    matches += 1
                    usable = up && socket.sin6_scope_id == 0
                }
            default: break
            }
        }
        if matches > 1 { return .ambiguous }
        return usable ? .assigned : .unassigned
    }

    func assignedText(setting: String, check: (Self) -> Availability) throws -> String {
        let ip = text
        switch check(self) {
        case .assigned: return ip
        case .unassigned: throw LaunchFailure("\(setting): \(ip) is not assigned to an active local interface.")
        case .ambiguous: throw LaunchFailure("\(setting): \(ip) is assigned to multiple local interfaces; choose an unambiguous address.")
        case .broadcast: throw LaunchFailure("\(setting): \(ip) is a broadcast address; choose a unicast IP.")
        case .unknown: throw LaunchFailure("\(setting): could not read local interface addresses.")
        }
    }
}

enum CLIStateDirectory {
    static func open(home: String, create: Bool) throws -> Int32 {
        let unavailable = LaunchFailure("No live CLI owner or unsafe control state")
        guard home.hasPrefix("/"), !home.utf8.contains(0) else { throw unavailable }
        let parent = Darwin.open(home, O_DIRECTORY | O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard parent >= 0 else { throw unavailable }
        defer { close(parent) }
        var info = stat()
        guard fstat(parent, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else { throw unavailable }
        if create {
            guard mkdirat(parent, ".llama-menu", 0o700) == 0 || errno == EEXIST else { throw unavailable }
        }
        let directory = openat(parent, ".llama-menu", O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw unavailable }
        guard fstat(directory, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700 else {
            close(directory)
            throw LaunchFailure("Unsafe or busy CLI directory")
        }
        return directory
    }
}

enum BackendMode: String {
    case local, authenticated
}

struct BackendKey: Sendable {
    private static let service = "com.llama-menu.backend"
    private static let account = "llama-server"
    private static let unreadable = LaunchFailure("Cannot read the llama-menu backend key from Keychain. Check that the item exists and access is allowed.")
    let value: String

    static func keychainData() throws -> Data {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else {
            throw unreadable
        }
        return data
    }

    init(read: () throws -> Data) throws {
        let bytes: Data
        do { bytes = try read() }
        catch { throw Self.unreadable }
        // One unambiguous Bearer token and one upstream key (not a CSV list).
        guard (32...256).contains(bytes.count), bytes.allSatisfy({
            switch $0 {
            case 45, 48...57, 65...90, 95, 97...122: return true
            default: return false
            }
        }) else {
            throw LaunchFailure("Invalid llama-menu backend key in Keychain. Use 32–256 ASCII letters, digits, hyphens or underscores.")
        }
        value = String(decoding: bytes, as: UTF8.self)
    }
}

enum NativeServerEnvironment {
    // Accept either an environ entry or a bare name from ProcessInfo.
    static func excludes(_ entry: UnsafePointer<CChar>) -> Bool {
        func starts(_ prefix: StaticString) -> Bool {
            strncmp(entry, UnsafeRawPointer(prefix.utf8Start).assumingMemoryBound(to: CChar.self), prefix.utf8CodeUnitCount) == 0
        }
        func named(_ name: StaticString) -> Bool {
            starts(name) && (entry[name.utf8CodeUnitCount] == 0 || entry[name.utf8CodeUnitCount] == 61)
        }
        // Native argument defaults, router child mode, and Vertex AI route/port overrides.
        return starts("LLAMA_ARG_") || starts("AIP_") || named("LLAMA_API_KEY") ||
            named("LLAMA_SERVER_ROUTER_PORT") || named("LLAMA_SERVER_CHILD_ROLE")
    }
}

struct LaunchEnvironment {
    var env: [String: String] = ProcessInfo.processInfo.environment
    var home: String = NSHomeDirectory()
    var cwd: String = FileManager.default.currentDirectoryPath
    var homebrewPrefixes = ["/opt/homebrew", "/usr/local"]
    var readBackendKey: () throws -> Data = BackendKey.keychainData
    var bindAddressAvailability: (LocalBindAddress) -> LocalBindAddress.Availability = LocalBindAddress.availability

    func backendMode() throws -> BackendMode {
        switch env["LLAMA_SERVER_ALLOW_REMOTE"] {
        case nil, "0": return .local
        case "1": return .authenticated
        default: throw LaunchFailure("LLAMA_SERVER_ALLOW_REMOTE must be unset, 0 or 1.")
        }
    }

    func credential(for mode: BackendMode) throws -> BackendKey? {
        guard mode == .authenticated else { return nil }
        return try BackendKey(read: readBackendKey)
    }

    var modelsDirectory: String {
        if let override = env["LLAMA_MODELS_DIR"], !override.isEmpty { return absolute(override) }
        let configuredHome = env["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? home
        return child(absolute(configuredHome), ".models")
    }

    func modelPath(_ filename: String) -> String { child(modelsDirectory, filename) }

    func endpoint(defaultPort: UInt16 = Bind.standard.port) throws -> Bind {
        let host = try env["LLAMA_SERVER_HOST"].map { try Bind.loopbackHost($0, setting: "LLAMA_SERVER_HOST") }
        let port = try env["LLAMA_SERVER_PORT"].map { try Bind.tcpPort($0, setting: "LLAMA_SERVER_PORT") }
        return Bind(host: host ?? Bind.standard.host, port: port ?? defaultPort)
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

struct ModelTuning: Equatable {
    static let contextSizes = [4096, 8192, 16384, 32768, 65536, 131072]
    static let kvCacheTypes = ["f16", "q8_0", "q4_0", "q4_1", "q5_0", "q5_1", "iq4_nl"]
    static let parallelChoices = [1, 2, 4]

    var contextSize: Int
    var batchSize: Int
    var kvCacheType: String
    var parallelSlots: Int?

    static let fallback = ModelTuning(contextSize: LaunchCore.contextSize, batchSize: 2048,
                                      kvCacheType: LaunchCore.kvCacheType, parallelSlots: nil)

    var validated: ModelTuning? {
        guard Self.contextSizes.contains(contextSize),
              GUISettings.batchSizes.contains(batchSize),
              Self.kvCacheTypes.contains(kvCacheType) else { return nil }
        if let parallelSlots, !Self.parallelChoices.contains(parallelSlots) { return nil }
        return self
    }

    var parallelLabel: String { parallelSlots.map(String.init) ?? "automatic" }
}

enum WorkloadPreset: String, CaseIterable {
    case singleRequest, concurrentRequests

    var tuning: ModelTuning {
        switch self {
        case .singleRequest:
            return ModelTuning(contextSize: 16384, batchSize: 2048, kvCacheType: "q8_0", parallelSlots: 1)
        case .concurrentRequests:
            return ModelTuning(contextSize: 32768, batchSize: 2048, kvCacheType: "q8_0", parallelSlots: 2)
        }
    }

    var title: String {
        switch self {
        case .singleRequest: return "Single Request (16K, 2048, Q8_0, 1 slot)"
        case .concurrentRequests: return "Concurrent Requests (32K, 2048, Q8_0, 2 slots)"
        }
    }
}

struct GUISettings {
    static let batchSizes = [512, 1024, 2048, 4096]
    private static let batchKey = "batchSize"
    private static let hostKey = "serverHost"
    private static let portKey = "serverPort"
    private static let tuningProfilesKey = "modelTuningProfiles"

    private(set) var batchSize = 2048
    private(set) var serverHost = Bind.standard.host
    private(set) var serverPort = Bind.standard.port
    var contextSize = LaunchCore.contextSize
    var kvCacheType = LaunchCore.kvCacheType
    var parallelSlots: Int?
    var useMlock = false
    var useHighPrio = false
    var useFlashAttn = true
    var sampling = SamplingPreset.standard

    static func load(from defaults: UserDefaults = .standard) -> GUISettings {
        var settings = GUISettings()
        if let size = defaults.object(forKey: batchKey) as? Int, batchSizes.contains(size) {
            settings.batchSize = size
        }
        if let stored = defaults.object(forKey: hostKey) {
            settings.serverHost = stored as? String ?? ""
        }
        if let text = defaults.object(forKey: portKey) as? String,
           let port = try? Bind.tcpPort(text, setting: "Server Port") {
            settings.serverPort = port
        }
        return settings
    }

    static func load(for modelPath: String, defaults: UserDefaults = .standard) -> GUISettings {
        var settings = load(from: defaults)
        let path = normalizedModelPath(modelPath)
        guard !path.isEmpty, let raw = profiles(from: defaults)[path] else { return settings }
        guard let tuning = decodeProfile(raw)?.validated else {
            settings.applyModelTuning(ModelTuning.fallback)
            return settings
        }
        settings.applyModelTuning(tuning)
        return settings
    }

    static func saveModelTuning(_ tuning: ModelTuning, for modelPath: String,
                                defaults: UserDefaults = .standard) {
        guard let tuning = tuning.validated else { return }
        let path = normalizedModelPath(modelPath)
        guard !path.isEmpty else { return }
        var profiles = profiles(from: defaults)
        profiles[path] = [
            "contextSize": tuning.contextSize,
            "batchSize": tuning.batchSize,
            "kvCacheType": tuning.kvCacheType,
            "parallelSlots": tuning.parallelSlots.map(String.init) ?? "automatic"
        ]
        defaults.set(profiles, forKey: tuningProfilesKey)
    }

    static func removeModelTuning(for modelPath: String, defaults: UserDefaults = .standard) {
        let path = normalizedModelPath(modelPath)
        guard !path.isEmpty else { return }
        var profiles = profiles(from: defaults)
        profiles.removeValue(forKey: path)
        if profiles.isEmpty { defaults.removeObject(forKey: tuningProfilesKey) }
        else { defaults.set(profiles, forKey: tuningProfilesKey) }
    }

    private static func normalizedModelPath(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        let expanded = (path as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded).standardizedFileURL.path
    }

    private static func profiles(from defaults: UserDefaults) -> [String: Any] {
        defaults.object(forKey: tuningProfilesKey) as? [String: Any] ?? [:]
    }

    private static func decodeProfile(_ raw: Any) -> ModelTuning? {
        guard let record = raw as? [String: Any],
              let context = record["contextSize"] as? Int,
              let batch = record["batchSize"] as? Int,
              let cache = record["kvCacheType"] as? String else { return nil }
        let parallel: Int?
        if let value = record["parallelSlots"] as? String {
            if value == "automatic" { parallel = nil }
            else if let parsed = Int(value) { parallel = parsed }
            else { return nil }
        } else if let value = record["parallelSlots"] as? Int {
            parallel = value
        } else {
            return nil
        }
        return ModelTuning(contextSize: context, batchSize: batch, kvCacheType: cache, parallelSlots: parallel)
    }

    mutating func applyModelTuning(_ tuning: ModelTuning) {
        contextSize = tuning.contextSize
        batchSize = tuning.batchSize
        kvCacheType = tuning.kvCacheType
        parallelSlots = tuning.parallelSlots
    }

    func modelTuning() -> ModelTuning {
        ModelTuning(contextSize: contextSize, batchSize: batchSize, kvCacheType: kvCacheType, parallelSlots: parallelSlots)
    }

    mutating func selectBatchSize(_ size: Int, defaults: UserDefaults = .standard) {
        guard Self.batchSizes.contains(size) else { return }
        batchSize = size
        defaults.set(size, forKey: Self.batchKey)
    }

    mutating func selectServerHost(_ text: String, defaults: UserDefaults = .standard,
                                   check: (LocalBindAddress) -> LocalBindAddress.Availability) throws {
        let setting = "Server Host"
        serverHost = try LocalBindAddress(text, setting: setting).assignedText(setting: setting, check: check)
        defaults.set(serverHost, forKey: Self.hostKey)
    }

    mutating func resetServerHost(defaults: UserDefaults = .standard) {
        serverHost = Bind.standard.host
        defaults.removeObject(forKey: Self.hostKey)
    }

    mutating func useEndpointPreferences(from applied: Self) {
        serverHost = applied.serverHost
        serverPort = applied.serverPort
    }

    mutating func selectServerPort(_ text: String, defaults: UserDefaults = .standard) throws {
        let port = try Bind.tcpPort(text, setting: "Server Port")
        serverPort = port
        defaults.set(String(port), forKey: Self.portKey)
    }

    mutating func resetServerPort(defaults: UserDefaults = .standard) {
        serverPort = Bind.standard.port
        defaults.removeObject(forKey: Self.portKey)
    }

    mutating func reset(defaults: UserDefaults = .standard) {
        resetServerHost(defaults: defaults)
        resetServerPort(defaults: defaults)
        defaults.removeObject(forKey: Self.batchKey)
        defaults.removeObject(forKey: Self.tuningProfilesKey)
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
    let credential: BackendKey?

    init(executable: String, arguments: [String], endpoint: Bind, credential: BackendKey? = nil) {
        self.executable = executable
        self.arguments = arguments
        self.endpoint = endpoint
        self.credential = credential
    }

    var mode: BackendMode { credential == nil ? .local : .authenticated }
}

enum LaunchCore {
    static let contextSize = 16384
    static let kvCacheType = "q8_0"
    static let defaultModel = "Qwen_Qwen3.5-9B-Q4_K_M.gguf"
    static let defaultDraft = "Qwen_Qwen3.5-0.8B-Q4_K_M.gguf"

    static func plan(_ profile: LaunchProfile, model: String, draft: String? = nil, custom: [String] = [],
                     environment: LaunchEnvironment = LaunchEnvironment()) throws -> LaunchPlan {
        let resolved = try resolveEndpoint(profile, custom: custom, environment: environment)
        let endpoint = resolved.endpoint
        if let (model, host, port) = resolved.custom {
            // Put validated pairs first so they cannot be consumed as values. The
            // explicit model also keeps llama-server out of implicit router mode.
            let arguments = endpoint.arguments + custom[model...model + 1] + custom.indices.compactMap { i in
                if i == model || i - 1 == model || i == host || i - 1 == host || i == port || i - 1 == port { return nil }
                return custom[i]
            }
            return LaunchPlan(executable: try environment.serverExecutable(), arguments: arguments, endpoint: endpoint)
        }
        let modelPath = environment.modelPath(model)
        guard isRegularFile(modelPath) else { throw LaunchFailure("Model not found: \(modelPath)") }
        var draftPath = draft.map(environment.modelPath)
        if let path = draftPath, !isRegularFile(path) {
            if case .llama = profile {
                throw LaunchFailure("Draft model not found: \(path). Download the draft GGUF into \(environment.modelsDirectory) first.")
            }
            draftPath = nil
        }
        return LaunchPlan(executable: try environment.serverExecutable(),
                          arguments: arguments(profile, modelPath: modelPath, draftPath: draftPath, endpoint: endpoint),
                          endpoint: endpoint, credential: try environment.credential(for: resolved.mode))
    }

    // The supervisor accepts only a generated CLI profile, including in auth mode.
    static func supervisedPlan(executable: String, arguments args: [String], mode: BackendMode,
                               environment: LaunchEnvironment) throws -> LaunchPlan {
        guard args.count >= 6, args[0] == "-m", !args[1].isEmpty, args[2] == "--host", args[4] == "--port" else {
            throw LaunchFailure("Invalid supervisor launch arguments")
        }
        let endpoint = try Bind(host: Bind.loopbackHost(args[3], setting: "Supervisor host"),
                                port: Bind.tcpPort(args[5], setting: "Supervisor port"))
        let draft = args.count > 7 && args[6] == "--spec-draft-model" ? args[7] : nil
        guard args == arguments(.llama, modelPath: args[1], draftPath: draft, endpoint: endpoint) ||
            args == arguments(.modelsServe, modelPath: args[1], draftPath: nil, endpoint: endpoint) else {
            throw LaunchFailure("Invalid supervisor launch arguments")
        }
        return LaunchPlan(executable: executable, arguments: args, endpoint: endpoint,
                          credential: try environment.credential(for: mode))
    }

    private typealias CustomIndices = (model: Int, host: Int?, port: Int?)

    private static func resolveEndpoint(_ profile: LaunchProfile, custom: [String], environment: LaunchEnvironment)
        throws -> (endpoint: Bind, hostSource: String, portSource: String, mode: BackendMode, custom: CustomIndices?) {
        guard case .gui(let settings) = profile else {
            return (try environment.endpoint(), "", "", try environment.backendMode(), nil)
        }
        // Validate explicit environment syntax even when Custom Flags override it.
        let envHost = "LLAMA_SERVER_HOST", envPort = "LLAMA_SERVER_PORT", flags = "Custom Flags"
        let address = try environment.env[envHost].map { try LocalBindAddress($0, setting: envHost, allowLocalhost: true) }
        let port = try environment.env[envPort].map { try Bind.tcpPort($0, setting: envPort) }
        let mode = try environment.backendMode()
        let indices = custom.isEmpty ? nil : try customOptions(custom, mode: mode)
        let hostSource = indices?.host != nil ? flags : address == nil ? "Server Host" : envHost
        let portSource = indices?.port != nil ? flags : port == nil ? "Server Port" : envPort
        let effectiveAddress: LocalBindAddress
        if let i = indices?.host {
            effectiveAddress = try LocalBindAddress(custom[i + 1], setting: "\(flags) --host", allowLocalhost: true)
        } else {
            effectiveAddress = try address ?? LocalBindAddress(settings.serverHost, setting: hostSource)
        }
        let effectivePort = try indices?.port.map { try Bind.tcpPort(custom[$0 + 1], setting: "\(flags) --port") }
            ?? port ?? settings.serverPort
        let ip = try effectiveAddress.assignedText(setting: indices?.host == nil ? hostSource : "\(flags) --host",
                                                    check: environment.bindAddressAvailability)
        return (Bind(host: ip, port: effectivePort), hostSource, portSource, mode, indices)
    }

    static func guiEndpoint(_ settings: GUISettings, custom: [String] = [], environment: LaunchEnvironment)
        throws -> (endpoint: Bind, hostSource: String, portSource: String) {
        let resolved = try resolveEndpoint(.gui(settings), custom: custom, environment: environment)
        return (resolved.endpoint, resolved.hostSource, resolved.portSource)
    }

    private static func customOptions(_ args: [String], mode: BackendMode) throws -> CustomIndices {
        guard mode == .local else {
            throw LaunchFailure("Custom Flags are unavailable with an authenticated backend. Use generated settings instead.")
        }
        guard !args.contains(where: { $0.utf8.contains(0) }) else {
            throw LaunchFailure("Custom Flags cannot contain NUL bytes.")
        }
        var model: Int?, host: Int?, port: Int?
        var i = 0
        while i < args.count {
            let token = args[i]
            if token == "-m" || token == "--model" {
                guard model == nil, i + 1 < args.count, !args[i + 1].isEmpty,
                      !["-m", "--model", "--host", "--port"].contains(args[i + 1]) else {
                    throw LaunchFailure("Custom Flags require exactly one -m or --model with a local model path.")
                }
                model = i
            }
            if token == "--host" || token == "--port" {
                let setting = "Custom Flags \(token)"
                guard !(token == "--host" ? host != nil : port != nil), i + 1 < args.count else {
                    throw LaunchFailure("\(setting) requires exactly one value and cannot be repeated.")
                }
                if token == "--host" {
                    host = i
                } else {
                    port = i
                }
                i += 2
                continue
            }
            if token.hasPrefix("-") {
                let name = token.prefix(while: { $0 != "=" }).replacingOccurrences(of: "_", with: "-")
                switch name {
                case "--host", "-host", "--port", "-port", "--unix-socket", "--socket", "--service-sock":
                    throw LaunchFailure("Custom Flags: use only --host ADDRESS and --port PORT for a TCP endpoint.")
                case "--api-key", "--api-key-file", "--api-keys", "--api-keys-file",
                     "--tools", "--server-tools", "--builtin-tools", "--enable-tools", "--tools-runtime",
                     "-ag", "--agent", "--ui-agent", "--allow-unauthenticated-tools",
                     "--mcp-proxy", "--ui-mcp-proxy", "--webui-mcp-proxy",
                     "--mcp-proxy-allow-private-urls", "--ui-mcp-proxy-allow-private-urls", "--webui-mcp-proxy-allow-private-urls",
                     "--mcp-servers-config", "--mcp-servers-json",
                     "--ui-config", "--webui-config", "--ui-config-file", "--webui-config-file",
                     "--config", "--config-file", "--preset", "--models-dir", "--models-preset", "--path",
                     "-hf", "-hfr", "--hf-repo", "-mu", "--model-url", "-dr", "--docker-repo",
                     "--connect", "--connect-code":
                    throw LaunchFailure("Custom Flags cannot set authentication, server tools, MCP, or unmanaged server configuration.")
                case "--embd-gemma-default",
                     "--fim-qwen-1.5b-default", "--fim-qwen-3b-default", "--fim-qwen-7b-default",
                     "--fim-qwen-7b-spec", "--fim-qwen-14b-spec", "--fim-qwen-30b-default",
                     "--gpt-oss-20b-default", "--gpt-oss-120b-default",
                     "--vision-gemma-4b-default", "--vision-gemma-12b-default":
                    throw LaunchFailure("Custom Flags cannot use port-changing presets. Specify the model with -m and set the port with --port PORT.")
                default: break
                }
            }
            i += 1
        }
        guard let model else { throw LaunchFailure("Custom Flags require a local model path (-m or --model).") }
        return (model, host, port)
    }

    // Also used to seed the editor, which need not have a main model or server yet.
    static func guiArguments(_ settings: GUISettings, modelPath: String, draftPath: String? = nil,
                             custom: [String] = [], environment: LaunchEnvironment) throws -> [String] {
        let resolved = try resolveEndpoint(.gui(settings), custom: custom, environment: environment)
        guard resolved.mode == .local else {
            throw LaunchFailure("Custom Flags are unavailable with an authenticated backend. Use generated settings instead.")
        }
        let existingDraft = draftPath.flatMap { isRegularFile($0) ? $0 : nil }
        return arguments(.gui(settings), modelPath: modelPath, draftPath: existingDraft, endpoint: resolved.endpoint)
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
        if let gui {
            args += ["--batch-size", String(gui.batchSize)]
            if let slots = gui.parallelSlots { args += ["--parallel", String(slots)] }
        } else if isLlama { args += ["--batch-size", "512"] }
        args += ["--threads", "8", "--cache-type-k", cache, "--cache-type-v", cache]
        if gui == nil { args += ["-fa", "auto"] }
        args += ["--jinja", "--metrics", "--sleep-idle-seconds", "180"]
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
