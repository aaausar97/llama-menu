import Foundation

enum Endpoint: Sendable { case occupied, unavailable, uncertain }

enum ProbeError: Error, Equatable, Sendable {
    case cancelled, timeout, refused, offline, authentication, unsupported, http(Int), invalidPayload

    var message: String {
        switch self {
        case .cancelled: return "cancelled"
        case .timeout: return "timed out"
        case .refused: return "connection refused"
        case .offline: return "offline"
        case .authentication: return "authentication required"
        case .unsupported: return "unsupported endpoint"
        case .http(let code): return "HTTP \(code)"
        case .invalidPayload: return "invalid response"
        }
    }
}

enum Health: Equatable, Sendable {
    case ready, loading, failed(ProbeError)

    // Only the fixed local listener is ever used for launch preflight.
    var endpoint: Endpoint {
        switch self {
        case .failed(.refused): return .unavailable
        case .failed(.offline), .failed(.timeout), .failed(.cancelled): return .uncertain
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

struct ServerProps: Decodable, Sendable {
    struct Settings: Decodable, Sendable { let nCtx: Int? }
    let defaultGenerationSettings: Settings?
    let totalSlots: Int?
    let modelPath: String?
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

    static func parse(_ data: Data) throws -> Metrics {
        guard let text = String(data: data, encoding: .utf8) else { throw ProbeError.invalidPayload }
        // One sample per llama.cpp series. Ignore comments, labels and optional timestamps.
        let sample = #/\h*([a-zA-Z_:][a-zA-Z0-9_:]*)(?:\h*\{(?:[^"}]|"(?:[^"\\]|\\.)*")*\})?\h+([^\s]+)(?:\h+-?\d+)?\h*/#
        var result = Metrics()
        var found = false
        for line in text.split(whereSeparator: \.isNewline) {
            guard let match = line.wholeMatch(of: sample), let value = Double(match.2) else { continue }
            found = true
            guard value.isFinite else { continue }
            func count() throws -> Int {
                guard let n = Int(match.2) ?? Int(exactly: value), n >= 0 else { throw ProbeError.invalidPayload }
                return n
            }
            switch match.1 {
            case "llamacpp:predicted_tokens_seconds": result.generationRate = value
            case "llamacpp:prompt_tokens_seconds": result.promptRate = value
            case "llamacpp:tokens_predicted_total": result.generated = try count()
            case "llamacpp:prompt_tokens_total": result.promptTokens = try count()
            case "llamacpp:n_decode_total": result.decodes = try count()
            default: continue
            }
        }
        guard found else { throw ProbeError.invalidPayload }
        return result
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
        configuration.connectionProxyDictionary = [:]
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
        var request = URLRequest(url: baseURL.appending(path: path))
        if let bearer { request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
            try Task.checkCancellation()
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw ProbeError.cancelled }
            switch (error as? URLError)?.code {
            case .timedOut: throw ProbeError.timeout
            case .cannotConnectToHost: throw ProbeError.refused
            default: throw ProbeError.offline
            }
        }
        guard let http = response as? HTTPURLResponse else { throw ProbeError.offline }
        switch http.statusCode {
        case 200: return data
        case 401, 403: throw ProbeError.authentication
        case 404, 405, 501: throw ProbeError.unsupported
        default:
            if (path == "slots" || path == "metrics"), (500...599).contains(http.statusCode) {
                struct Failure: Decodable {
                    struct Detail: Decodable {
                        let type: String?
                        let message: String?
                    }
                    let error: Detail
                }
                let detail = (try? decode(Failure.self, from: data))?.error
                if detail?.type == "not_supported_error" ||
                    detail?.message?.hasPrefix("This server does not support \(path) endpoint") == true {
                    throw ProbeError.unsupported
                }
            }
            throw ProbeError.http(http.statusCode)
        }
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

    func models() async throws -> [String] {
        struct List: Decodable {
            struct Model: Decodable { let id: String }
            let data: [Model]
        }
        return try decode(List.self, from: await get("v1/models")).data.map(\.id)
    }

    func props() async throws -> ServerProps { try decode(ServerProps.self, from: await get("props")) }
    func slots() async throws -> [Slot] { try decode([Slot].self, from: await get("slots")) }
    func metrics() async throws -> Metrics { try Metrics.parse(await get("metrics")) }
}
