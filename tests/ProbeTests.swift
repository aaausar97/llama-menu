import Foundation

private final class Wire: URLProtocol {
    static var reply = ("", 200, "")
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let (path, code, body) = Self.reply
        let url = request.url!
        precondition(url.path == "/api/" + path && request.httpMethod == "GET")
        precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
        precondition(request.value(forHTTPHeaderField: "Cookie") == nil)
        if code == 0 {
            client!.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: nil,
                                       headerFields: ["Set-Cookie": "test=1", "Cache-Control": "max-age=600"])!
        client!.urlProtocol(self, didReceive: response, cacheStoragePolicy: .allowed)
        client!.urlProtocol(self, didLoad: Data(body.utf8))
        client!.urlProtocolDidFinishLoading(self)
    }
}

@main
struct ProbeTests {
    static func main() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Wire.self]
        let url = URL(string: ProcessInfo.processInfo.environment["PROBE_URL"]!)!
        let probe = ProbeClient(baseURL: url.appending(path: "api"), bearer: "test-token", configuration: config)
        func health(_ code: Int, _ body: String, _ expected: Health, _ presence: Endpoint = .occupied) async {
            Wire.reply = ("health", code, body)
            let actual = await probe.health()
            precondition(actual == expected && actual.endpoint == presence, "\(actual) for \(code)")
        }
        await health(200, #"{"status":"ok","extra":1}"#, .ready)
        await health(503, #"{"error":{"message":"Loading model"}}"#, .loading)
        for code in [401, 403] { await health(code, "", .failed(.authentication)) }
        for code in [404, 405, 501] { await health(code, "", .failed(.unsupported)) }
        await health(500, "", .failed(.http(500)))
        await health(200, "not json", .failed(.invalidPayload))
        await health(200, #"{"status":"error"}"#, .failed(.invalidPayload))
        await health(0, "", .failed(.offline), .uncertain)
        Wire.reply = ("v1/models", 200, #"{"data":[{"id":" a/B:C.gguf "},{"id":"alias"}],"models":[]}"#)
        let ids = try await probe.models()
        precondition(ids == [" a/B:C.gguf ", "alias"])
        Wire.reply = ("v1/models", 200, #"{"data":[{"id":false}]}"#)
        do { _ = try await probe.models(); fatalError() } catch ProbeError.invalidPayload {}
        Wire.reply = ("props", 200, #"{"total_slots":2,"default_generation_settings":{"n_ctx":8192},"junk":true}"#)
        let props = try await probe.props()
        precondition(props.totalSlots == 2 && props.defaultGenerationSettings?.nCtx == 8192 && props.modelPath == nil)
        Wire.reply = ("slots", 200, #"[{"id":0,"is_processing":false,"extra":1},{"id":1,"n_ctx":4096}]"#)
        let slots = try await probe.slots()
        precondition(slots[0].isProcessing == false && slots[1].id == 1 && slots[1].nCtx == 4096 && slots[1].isProcessing == nil)
        Wire.reply = ("slots", 500, #"{"error":{"type":"not_supported_error","message":"This server does not support slots endpoint"}}"#)
        do { _ = try await probe.slots(); fatalError() } catch ProbeError.unsupported {}
        Wire.reply = ("metrics", 500, #"{"error":{"type":"server_error","message":"This server does not support metrics endpoint. Start it with `--metrics`"}}"#)
        do { _ = try await probe.metrics(); fatalError() } catch ProbeError.unsupported {}
        Wire.reply = ("metrics", 500, #"{"error":{"type":"server_error","message":"internal error"}}"#)
        do { _ = try await probe.metrics(); fatalError() } catch ProbeError.http(500) {}
        Wire.reply = ("metrics", 200, """
            # TYPE llamacpp:tokens_predicted_total counter
            llamacpp:tokens_predicted_total{model="a } b"}   1.20e2
            llamacpp:n_decode_total\t0.000000
            llamacpp:prompt_tokens_total  47.0
            llamacpp:predicted_tokens_seconds 2.5
            llamacpp:predicted_tokens_seconds_extra 999
            llamacpp:prompt_tokens_seconds_total 999
            """)
        let m = try await probe.metrics()
        precondition(m.generated == 120 && m.decodes == 0 && m.promptTokens == 47 && m.generationRate == 2.5 && m.promptRate == nil)
        Wire.reply = ("metrics", 200, "llamacpp:prompt_tokens_seconds 4.5\nllamacpp:n_decode_total 9007199254740993")
        let partial = try await probe.metrics()
        precondition(partial == Metrics(promptRate: 4.5, decodes: 9007199254740993))
        for body in ["<html>bad</html>", "llamacpp:tokens_predicted_total 1.5"] {
            Wire.reply = ("metrics", 200, body)
            do { _ = try await probe.metrics(); fatalError() } catch ProbeError.invalidPayload {}
        }
        print("PASS: health vs occupancy, errors, request paths, bearer, models, props, slots and metrics")

        func exists(_ file: String) -> Bool { FileManager.default.fileExists(atPath: CommandLine.arguments[1] + "/" + file) }
        func waitFor(_ file: String) async throws {
            for _ in 0..<100 where !exists(file) { try await Task.sleep(for: .milliseconds(10)) }
            precondition(exists(file), "missing \(file)")
        }
        let refused = URL(string: ProcessInfo.processInfo.environment["REFUSED_URL"]!)!
        let absent = await ProbeClient(baseURL: refused).health()
        precondition(absent == .failed(.refused) && absent.endpoint == .unavailable)
        let redirect = await ProbeClient(baseURL: url.appending(path: "redirect"), bearer: "test-token").health()
        precondition(redirect == .failed(.http(302)) && redirect.endpoint == .occupied && !exists("followed"))
        let timeout = await ProbeClient(baseURL: url.appending(path: "stall"), timeout: 0.2).health()
        precondition(exists("stall") && timeout == .failed(.timeout) && timeout.endpoint == .uncertain)
        let task = Task { await ProbeClient(baseURL: url.appending(path: "cancel")).health() }
        try await waitFor("cancel")
        task.cancel()
        let cancelled = await task.value
        precondition(cancelled == .failed(.cancelled))
        try await waitFor("cancel.closed")
        print("PASS: blocked redirect, real timeout and in-flight cancellation closed socket")
    }
}
