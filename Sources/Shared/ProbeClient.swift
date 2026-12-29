import Foundation

enum Endpoint: Sendable { case occupied, unavailable, uncertain }

enum ProbeError: Error, Equatable, Sendable {
    case cancelled, timeout, refused, offline, occupied, bindFailed(Int32)
    case authentication, backendAuthenticationNotVerified, unsupported, http(Int), allocation(Int), invalidPayload

    var message: String {
        switch self {
        case .cancelled: return "cancelled"
        case .timeout: return "timed out"
        case .refused: return "connection refused"
        case .offline: return "offline"
        case .occupied: return "TCP address in use"
        case .bindFailed(let code): return String(cString: strerror(code))
        case .authentication: return "authentication required"
        case .backendAuthenticationNotVerified: return "backend authentication not verified"
        case .unsupported: return "unsupported endpoint"
        case .http(let code): return "HTTP \(code)"
        case .allocation(let code): return "HTTP \(code) · allocation failed"
        case .invalidPayload: return "invalid response"
        }
    }
}

enum Health: Equatable, Sendable {
    case ready, loading, failed(ProbeError)

    // Readiness is independent of occupancy.
    var endpoint: Endpoint {
        switch self {
        case .failed(.refused): return .unavailable
        case .failed(.offline), .failed(.timeout), .failed(.cancelled), .failed(.bindFailed): return .uncertain
        default: return .occupied
        }
    }

    var message: String {
        switch self {
        case .ready: return "ready"
        case .loading: return "loading"
        case .failed(let error): return error.message
        }
    }
}

extension Bind {
    // Check kernel bindability as well as HTTP: a raw TCP listener may never
    // answer /health, and a wildcard listener may cover this exact address.
    func launchAvailability(explicitGUIBind: Bool = false) async -> Health {
        let address: LocalBindAddress
        if explicitGUIBind {
            guard let checked = try? LocalBindAddress(host, setting: "Host") else { return .failed(.bindFailed(EINVAL)) }
            address = checked
        } else if host == "::1" {
            address = .ipv6(in6addr_loopback)
        } else {
            var ip = in_addr()
            guard host.hasPrefix("127."), inet_pton(AF_INET, host, &ip) == 1 else { return .failed(.bindFailed(EINVAL)) }
            address = .ipv4(ip)
        }
        guard let url = URL(string: "http://\(self)") else { return .failed(.bindFailed(EINVAL)) }
        return await Self.launchAvailability(explicitGUIBind: explicitGUIBind,
                                             bind: { bindFailure(at: address, reuseAddress: $0) },
                                             health: { await ProbeClient(baseURL: url).health() })
    }

    static func launchAvailability(explicitGUIBind: Bool, bind: (Bool) -> ProbeError?,
                                   health: () async -> Health) async -> Health {
        guard let failure = bind(!explicitGUIBind) else { return await health() }
        guard explicitGUIBind, failure == .occupied else { return .failed(failure) }

        // TIME_WAIT can block the exclusive bind after restart. Reuse alone
        // is not proof: BSD may allow it alongside a wildcard listener.
        // Both bind tests close their sockets before the exact-address probe.
        guard bind(true) == nil, await health() == .failed(.refused) else { return .failed(.occupied) }
        return .failed(.refused)
    }

    private func bindFailure(at address: LocalBindAddress, reuseAddress: Bool) -> ProbeError? {
        let family: Int32
        switch address {
        case .ipv4: family = AF_INET
        case .ipv6: family = AF_INET6
        }
        let fd = socket(family, SOCK_STREAM, 0)
        guard fd >= 0 else { return .bindFailed(errno) }
        defer { close(fd) }
        if reuseAddress {
            var reuse: Int32 = 1
            guard setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout.size(ofValue: reuse))) == 0 else {
                return .bindFailed(errno)
            }
        }
        func test<T>(_ address: inout T) -> ProbeError? {
            let length = socklen_t(MemoryLayout<T>.size)
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, length) }
            }
            guard result == 0, listen(fd, 1) == 0 else {
                let code = errno
                return code == EADDRINUSE ? .occupied : .bindFailed(code)
            }
            return nil
        }
        switch address {
        case .ipv6(let ip):
            var socket = sockaddr_in6()
            socket.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            socket.sin6_family = sa_family_t(AF_INET6)
            socket.sin6_port = port.bigEndian
            socket.sin6_addr = ip
            return test(&socket)
        case .ipv4(let ip):
            var socket = sockaddr_in()
            socket.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            socket.sin_family = sa_family_t(AF_INET)
            socket.sin_port = port.bigEndian
            socket.sin_addr = ip
            return test(&socket)
        }
    }
}

struct ServerProps: Decodable, Sendable {
    struct Settings: Decodable, Sendable { let nCtx: Int? }
    let defaultGenerationSettings: Settings?
    let totalSlots: Int?
    let modelPath: String?

    // Every field is optional on the wire; an empty/error object is not proof.
    var identifiesBackend: Bool {
        (totalSlots ?? 0) > 0 || (defaultGenerationSettings?.nCtx ?? 0) > 0 || modelPath?.isEmpty == false
    }
}

struct Slot: Decodable, Sendable {
    let id: Int
    let nCtx: Int?
    let isProcessing: Bool?
}

struct Metrics: Sendable, Equatable {
    var generationRate: Double?
    var promptRate: Double?
    var generated: Int?
    var promptTokens: Int?
    var decodes: Int?
    var processing: Int?
    var deferred: Int?

    static func parse(_ data: Data) throws -> Metrics {
        guard let text = String(data: data, encoding: .utf8) else { throw ProbeError.invalidPayload }
        // One sample per llama.cpp series. Ignore comments, labels and optional timestamps.
        let sample = #/\h*([a-zA-Z_:][a-zA-Z0-9_:]*)(?:\h*\{(?:[^"}]|"(?:[^"\\]|\\.)*")*\})?\h+([^\s]+)(?:\h+-?\d+)?\h*/#
        var result = Metrics()
        var found = false
        for line in text.split(whereSeparator: \.isNewline) {
            guard let match = line.wholeMatch(of: sample), let value = Double(match.2) else { continue }
            func rate() -> Double? { value.isFinite && value >= 0 ? value : nil }
            func count() -> Int? {
                guard let n = Int(match.2) ?? Int(exactly: value), n >= 0 else { return nil }
                return n
            }
            let valid: Bool
            switch match.1 {
            case "llamacpp:predicted_tokens_seconds": result.generationRate = rate(); valid = result.generationRate != nil
            case "llamacpp:prompt_tokens_seconds": result.promptRate = rate(); valid = result.promptRate != nil
            case "llamacpp:tokens_predicted_total": result.generated = count(); valid = result.generated != nil
            case "llamacpp:prompt_tokens_total": result.promptTokens = count(); valid = result.promptTokens != nil
            case "llamacpp:n_decode_total": result.decodes = count(); valid = result.decodes != nil
            case "llamacpp:requests_processing": result.processing = count(); valid = result.processing != nil
            case "llamacpp:requests_deferred": result.deferred = count(); valid = result.deferred != nil
            default: valid = true // Recognize Prometheus text even if it supplies none of our fields.
            }
            found = found || valid
        }
        guard found else { throw ProbeError.invalidPayload }
        return result
    }
}

extension ServerRole {
    var path: String {
        switch self {
        case .chat: "v1/chat/completions"
        case .embeddings: "v1/embeddings"
        }
    }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

final class ProbeClient: Sendable {
    private let baseURL: URL
    private let bearer: String?
    private let session: URLSession

    init(baseURL: URL, bearer: String? = nil, timeout: TimeInterval = 2,
         configuration: URLSessionConfiguration = .ephemeral) {
        self.baseURL = baseURL
        self.bearer = bearer
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.connectionProxyDictionary = [
            "HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
            "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0,
        ]
        session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let value = try? decoder.decode(type, from: data) else { throw ProbeError.invalidPayload }
        return value
    }

    private func get(_ path: String) async throws -> Data {
        try await get(path, bearer: bearer)
    }

    private func get(_ path: String, bearer: String?) async throws -> Data {
        try await exchange(path, bearer: bearer)
    }

    private func exchange(_ path: String, bearer: String?, body: Data? = nil,
                          responseLimit: Int? = nil, mayRequest: () -> Bool = { true }) async throws -> Data {
        var request = URLRequest(url: baseURL.appending(path: path))
        if let bearer { request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        do {
            if responseLimit != nil || path == "health" {
                let limit = responseLimit ?? Int.max
                guard !Task.isCancelled, mayRequest() else { throw ProbeError.cancelled }
                let (bytes, response) = try await session.bytes(for: request)
                var finished = false
                defer { if !finished { bytes.task.cancel() } }
                let expected = response.expectedContentLength
                do { try checkStatus(response, at: path) }
                catch ProbeError.http(let code) {
                    // Only inspect failures we actually observe. Never keep an
                    // incomplete envelope or change the public 503 loading gate.
                    guard (400...599).contains(code), !(path == "health" && code == 503),
                          (path == "health" || path.hasPrefix("v1/")), expected <= 4096 else {
                        throw ProbeError.http(code)
                    }
                    var envelope = Data()
                    do {
                        for try await byte in bytes {
                            guard envelope.count < 4096 else { throw ProbeError.http(code) }
                            envelope.append(byte)
                        }
                    } catch {
                        if Task.isCancelled { throw ProbeError.cancelled }
                        throw ProbeError.http(code)
                    }
                    try Task.checkCancellation()
                    if Self.allocationFailure(envelope) { throw ProbeError.allocation(code) }
                    throw ProbeError.http(code)
                }
                guard expected <= limit else { throw ProbeError.invalidPayload }
                var data = Data()
                if expected > 0, responseLimit != nil { data.reserveCapacity(Int(expected)) }
                for try await byte in bytes {
                    guard data.count < limit else { throw ProbeError.invalidPayload }
                    data.append(byte)
                }
                try Task.checkCancellation()
                finished = true
                return data
            }
            guard !Task.isCancelled, mayRequest() else { throw ProbeError.cancelled }
            let (data, response) = try await session.data(for: request)
            try Task.checkCancellation()
            try checkStatus(response, at: path, body: data)
            return data
        } catch let error as ProbeError { throw error }
        catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw ProbeError.cancelled }
            switch (error as? URLError)?.code {
            case .timedOut: throw ProbeError.timeout
            case .cannotConnectToHost: throw ProbeError.refused
            default: throw ProbeError.offline
            }
        }
    }

    private static func allocationFailure(_ data: Data) -> Bool {
        struct Envelope: Decodable {
            struct Detail: Decodable { let type: String?; let message: String? }
            let error: Detail
        }
        guard let detail = try? JSONDecoder().decode(Envelope.self, from: data).error else { return false }
        if ["out_of_memory", "allocation_failed"].contains(detail.type ?? "") { return true }
        switch detail.message?.lowercased() {
        case "out of memory", "failed to allocate memory", "failed to allocate buffer",
             "memory allocation failed", "std::bad_alloc": return true
        default: return false
        }
    }

    private func checkStatus(_ response: URLResponse, at path: String, body: Data? = nil) throws {
        guard let http = response as? HTTPURLResponse else { throw ProbeError.offline }
        switch http.statusCode {
        case 200: return
        case 401, 403: throw ProbeError.authentication
        case 404, 405, 501: throw ProbeError.unsupported
        default:
            if let body, (path == "slots" || path == "metrics"), (500...599).contains(http.statusCode) {
                struct Failure: Decodable {
                    struct Detail: Decodable {
                        let type: String?
                        let message: String?
                    }
                    let error: Detail
                }
                let detail = (try? decode(Failure.self, from: body))?.error
                if detail?.type == "not_supported_error" ||
                    detail?.message?.hasPrefix("This server does not support \(path) endpoint") == true {
                    throw ProbeError.unsupported
                }
            }
            throw ProbeError.http(http.statusCode)
        }
    }

    func startupMetrics() async throws -> Data {
        try await exchange("metrics", bearer: nil, responseLimit: 64 * 1024)
    }

    // A generic 503 (e.g. all slots busy) is not proof of model loading.
    // Return the bounded public health response without credentials or redirects.
    func startupResponse() async throws -> (Int, Data) {
        let (bytes, response) = try await session.bytes(from: baseURL.appending(path: "health"))
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse else { throw ProbeError.invalidPayload }
        var data = Data()
        if http.statusCode == 503 {
            for try await byte in bytes {
                guard data.count < 4096 else { throw ProbeError.invalidPayload }
                data.append(byte)
            }
        }
        return (http.statusCode, data)
    }

    func health() async -> Health {
        struct Reply: Decodable { let status: String }
        do {
            let reply = try decode(Reply.self, from: await get("health"))
            return reply.status == "ok" ? .ready : .failed(.invalidPayload)
        } catch ProbeError.http(503) { return .loading }
        catch let error as ProbeError { return .failed(error) }
        catch { return .failed(.offline) }
    }

    private struct Models: Decodable {
        struct Model: Decodable { let id: String }
        let data: [Model]
    }

    func models() async throws -> [String] {
        try decode(Models.self, from: await get("v1/models")).data.map(\.id)
    }

    private static func nonblankID(_ id: String) -> String? {
        id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : id
    }

    static func singleModelID(_ ids: [String]) -> String? {
        ids.count == 1 ? ids.first.flatMap(nonblankID) : nil
    }

    static func singleModelID(from data: Data) -> String? {
        guard let models = try? JSONDecoder().decode(Models.self, from: data), models.data.count == 1 else { return nil }
        return models.data.first.flatMap { nonblankID($0.id) }
    }

    private struct RoleReply<Payload: Decodable>: Decodable {
        enum Key: CodingKey { case error }
        let payload: Payload

        init(from decoder: Decoder) throws {
            guard try !decoder.container(keyedBy: Key.self).contains(.error) else {
                throw ProbeError.invalidPayload
            }
            payload = try Payload(from: decoder)
        }
    }

    func verifyRole(_ role: ServerRole, mayRequest: () -> Bool) async throws -> String {
        struct Chat: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable {
                    let role: String
                    let content: String?
                    let reasoningContent: String?
                }
                let index: Int
                let message: Message
            }
            let object: String
            let choices: [Choice]
        }
        struct Embeddings: Decodable {
            struct Entry: Decodable {
                let index: Int
                let embedding: [Double]
            }
            let data: [Entry]
        }
        let listing = try await exchange("v1/models", bearer: bearer, responseLimit: 64 * 1024, mayRequest: mayRequest)
        let advertised = try decode(RoleReply<Models>.self, from: listing).payload.data
        guard advertised.count == 1, let model = advertised.first.flatMap({ Self.nonblankID($0.id) }) else {
            throw ProbeError.invalidPayload
        }
        let parameters: [String: Any]
        switch role {
        case .chat:
            parameters = ["model": model, "max_tokens": 1, "stream": false,
                          "messages": [["role": "user", "content": "Hi"]]]
        case .embeddings:
            parameters = ["model": model, "input": "Hi"]
        }
        guard let body = try? JSONSerialization.data(withJSONObject: parameters) else { throw ProbeError.invalidPayload }
        let reply = try await exchange(role.path, bearer: bearer, body: body, responseLimit: 256 * 1024, mayRequest: mayRequest)
        switch role {
        case .chat:
            let chat = try decode(RoleReply<Chat>.self, from: reply).payload
            // The single generated token can be EOS or a filtered special token.
            guard chat.object == "chat.completion", chat.choices.count == 1, let choice = chat.choices.first,
                  choice.index == 0, choice.message.role == "assistant",
                  choice.message.content != nil || choice.message.reasoningContent != nil else {
                throw ProbeError.invalidPayload
            }
        case .embeddings:
            let vectors = try decode(RoleReply<Embeddings>.self, from: reply).payload.data
            guard vectors.count == 1, let vector = vectors.first, vector.index == 0,
                  !vector.embedding.isEmpty, vector.embedding.allSatisfy(\.isFinite) else {
                throw ProbeError.invalidPayload
            }
        }
        return model
    }

    // Health is public, and some builds exempt model listing too. Only send the
    // real key after /props denies both negative controls and ownership is fresh.
    func verifiesBackendKey(_ key: BackendKey, maySendKey: () -> Bool) async -> Bool {
        for token in [nil, "invalid"] as [String?] { // Shorter than any validated BackendKey.
            do {
                _ = try await get("props", bearer: token)
                return false
            } catch ProbeError.authentication { continue }
            catch { return false }
        }
        guard let props = try? decode(ServerProps.self, from: await exchange("props", bearer: key.value, mayRequest: maySendKey)) else {
            return false
        }
        return props.identifiesBackend
    }

    func props() async throws -> ServerProps { try decode(ServerProps.self, from: await get("props")) }
    func slots() async throws -> [Slot] { try decode([Slot].self, from: await get("slots")) }
    func metrics() async throws -> Metrics { try Metrics.parse(await get("metrics")) }
}
