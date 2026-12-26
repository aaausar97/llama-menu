import Foundation

private final class Wire: URLProtocol {
    static var reply = ("", 200, "")
    typealias Step = (path: String, bearer: String?, code: Int, body: String)
    static var steps: [Step]?
    static var baseURL: URL!
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let step: Step
        if Self.steps != nil {
            precondition(!Self.steps!.isEmpty, "unexpected request")
            step = Self.steps!.removeFirst()
        } else {
            let (path, code, body) = Self.reply
            step = (path, "test-token", code, body)
        }
        let (path, bearer, code, body) = step
        let url = request.url!
        precondition(url == Self.baseURL.appending(path: path) && request.httpMethod == "GET")
        precondition(request.value(forHTTPHeaderField: "Authorization") == bearer.map { "Bearer \($0)" })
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
    static func checkLaunchAvailability() async {
        func check(_ label: String, gui: Bool = true, exclusive: ProbeError? = nil, reuse: ProbeError? = nil,
                   http: Health = .failed(.refused), expected: Health, calls: [String]) async {
            var observed: [String] = []
            let actual = await Bind.launchAvailability(explicitGUIBind: gui, bind: { reuseAddress in
                observed.append(reuseAddress ? "reuse" : "exclusive")
                return reuseAddress ? reuse : exclusive
            }, health: {
                observed.append("health")
                return http
            })
            guard actual == expected, observed == calls else {
                print("FAIL: \(label): expected \(expected) via \(calls), got \(actual) via \(observed)")
                exit(1)
            }
        }

        let fallback = ["exclusive", "reuse", "health"]
        await check("TIME_WAIT permits restart only after exact HTTP refusal", exclusive: .occupied,
                    expected: .failed(.refused), calls: fallback)
        for health: Health in [.ready, .failed(.authentication), .failed(.timeout), .failed(.offline), .failed(.cancelled)] {
            await check("ambiguous or live listener must block after reuse: \(health)", exclusive: .occupied, http: health,
                        expected: .failed(.occupied), calls: fallback)
        }
        for failure: ProbeError in [.occupied, .bindFailed(EACCES)] {
            await check("failed reuse keeps the original conflict: \(failure)", exclusive: .occupied, reuse: failure,
                        expected: .failed(.occupied), calls: ["exclusive", "reuse"])
        }
        await check("exclusive success does not retry or mask a timeout", http: .failed(.timeout),
                    expected: .failed(.timeout), calls: ["exclusive", "health"])
        await check("no fallback on another bind error", exclusive: .bindFailed(EADDRNOTAVAIL),
                    expected: .failed(.bindFailed(EADDRNOTAVAIL)), calls: ["exclusive"])
        await check("CLI starts with reuse and keeps HTTP result", gui: false, http: .failed(.timeout),
                    expected: .failed(.timeout), calls: ["reuse", "health"])
        await check("CLI stops on a bind conflict", gui: false, reuse: .occupied,
                    expected: .failed(.occupied), calls: ["reuse"])
        print("PASS: GUI TIME_WAIT fallback requires exact HTTP refusal; conflicts, timeouts and CLI policy preserved")
    }

    static func main() async throws {
        await checkLaunchAvailability()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Wire.self]
        let offline = CommandLine.arguments.dropFirst().first == "--offline"
        let url = URL(string: offline ? "http://127.0.0.1:1" : ProcessInfo.processInfo.environment["PROBE_URL"]!)!
        Wire.baseURL = url.appending(path: "api")
        let probe = ProbeClient(baseURL: Wire.baseURL, bearer: "test-token", configuration: config)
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
        Wire.reply = ("metrics", 200, """
            llamacpp:requests_processing 0
            llamacpp:requests_deferred 2
            llamacpp:tokens_predicted_total 1.5
            llamacpp:prompt_tokens_total 17
            llamacpp:predicted_tokens_seconds -4
            llamacpp:prompt_tokens_seconds 3
            """)
        do {
            let partial = try await probe.metrics()
            guard partial.generated == nil, partial.promptTokens == 17,
                  partial.generationRate == nil, partial.promptRate == 3,
                  partial.processing == 0, partial.deferred == 2 else {
                print("FAIL: malformed fields hid or corrupted independent metrics")
                exit(1)
            }
        } catch {
            print("FAIL: partial metrics rejected: \(error)")
            exit(1)
        }
        print("PASS: health vs occupancy, errors, request paths, bearer, models, props, slots and metrics")

        let key = try BackendKey { Data("fixture_only_Llama_Backend_0123456789".utf8) }
        let proof = ProbeClient(baseURL: url.appending(path: "api"), configuration: config)
        let propsBody = #"{"total_slots":1,"model_path":"fixture.gguf"}"#
        let publicHealth: Wire.Step = ("health", nil, 200, #"{"status":"ok"}"#)
        let denied: [Wire.Step] = [("props", nil, 401, ""), ("props", "invalid", 403, "")]
        func verify(_ steps: [Wire.Step], expected: Bool = false, maySendKey: Bool = true) async {
            Wire.steps = [publicHealth] + steps
            let health = await proof.health()
            let verified = await proof.verifiesBackendKey(key) { maySendKey }
            precondition(health == .ready && verified == expected && Wire.steps!.isEmpty)
        }
        await verify(denied + [("props", key.value, 200, propsBody)], expected: true)
        await verify([("props", nil, 200, propsBody)]) // Missing key ignored; don't send any Bearer.
        await verify([denied[0], ("props", "invalid", 200, propsBody)]) // Wrong key ignored; don't send real key.
        await verify(denied + [("props", key.value, 403, "")])
        await verify([("props", nil, 404, "")])
        await verify([("props", nil, 302, "")])
        await verify([("props", nil, 0, "")])
        for body in ["{}", #"{"error":{"message":"not props"}}"#, #"{"total_slots":"invalid"}"#, "<html>no</html>"] {
            await verify(denied + [("props", key.value, 200, body)])
        }
        await verify(denied, maySendKey: false) // The association disappeared before the real key.
        Wire.steps = nil
        print("PASS: /props proof requires both denials and valid keyed success; no real key after failed controls or lost association")
        if offline { return }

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
