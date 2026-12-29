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
        let method = ["v1/chat/completions", "v1/embeddings"].contains(path) ? "POST" : "GET"
        precondition(url == Self.baseURL.appending(path: path) && request.httpMethod == method)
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

    private static func checkRoles(_ probe: ProbeClient) async throws {
        let id = " a/B:C.gguf "
        let listed: Wire.Step = ("v1/models", "test-token", 200, #"{"data":[{"id":" a/B:C.gguf "}]}"#)
        let chat = #"{"object":"chat.completion","choices":[{"index":0,"message":{"role":"assistant","content":"z"}}]}"#
        let eos = #"{"object":"chat.completion","choices":[{"index":0,"message":{"role":"assistant","content":""},"finish_reason":"stop"}]}"#
        let reasoning = #"{"object":"chat.completion","choices":[{"index":0,"message":{"role":"assistant","reasoning_content":"z","content":null}}]}"#
        let embeddings = #"{"data":[{"index":0,"embedding":[1,0.2,-0.4]}]}"#
        func verify(_ role: ServerRole, _ steps: [Wire.Step], expected: ProbeError? = nil, allow: Int = 2) async throws {
            Wire.steps = steps
            var checks = 0
            do {
                let advertised = try await probe.verifyRole(role) {
                    checks += 1
                    return checks <= allow
                }
                precondition(expected == nil && advertised == id)
            } catch let error as ProbeError {
                precondition(error == expected, "unexpected role result: \(error)")
            }
            let expectedChecks = steps.count + (expected == .cancelled ? 1 : 0)
            precondition(checks == expectedChecks && Wire.steps!.isEmpty, "role requests escaped their ownership guards")
        }
        for reply in [chat, eos, reasoning] {
            try await verify(.chat, [listed, ("v1/chat/completions", "test-token", 200, reply)])
        }
        try await verify(.embeddings, [listed, ("v1/embeddings", "test-token", 200, embeddings)])
        for role in [ServerRole.chat, .embeddings] {
            for (body, error) in [(#"{"error":{"type":"out_of_memory","message":"SENTINEL"}}"#, ProbeError.allocation(500)),
                                  (#"{"error":{"message":"internal error"}}"#, .http(500)),
                                  (String(repeating: "x", count: 4097), .http(500))] {
                try await verify(role, [listed, (role.path, "test-token", 500, body)], expected: error)
            }
        }
        try await verify(.chat, [], expected: .cancelled, allow: 0)
        try await verify(.chat, [listed], expected: .cancelled, allow: 1)
        for listing in [#"{"data":[{"id":"a"},{"id":"b"}]}"#, #"{"data":[{"id":"  "}]}"#,
                        #"{"data":[{"id":"x"}],"error":{"message":"not a listing"}}"#] {
            try await verify(.chat, [("v1/models", "test-token", 200, listing)], expected: .invalidPayload)
        }
        for reply in [#"{"choices":[{"message":{"content":"looks plausible"}}]}"#,
                      #"{"object":"chat.completion","choices":[{"index":0,"message":{"role":"assistant","content":null}}]}"#,
                      #"{"object":"chat.completion","choices":[{"index":0,"message":{"role":"assistant","content":7}}]}"#,
                      #"{"object":"chat.completion","choices":[{"index":0,"message":{"role":"user","content":""}}]}"#,
                      embeddings,
                      #"{"object":"chat.completion","error":{"message":"hidden"},"choices":[{"index":0,"message":{"role":"assistant","content":"x"}}]}"#] {
            try await verify(.chat, [listed, ("v1/chat/completions", "test-token", 200, reply)], expected: .invalidPayload)
        }
        for vector in ["{}", #"{"data":[{"index":1,"embedding":[1]}]}"#,
                       #"{"data":[{"index":0,"embedding":[]}]}"#,
                       #"{"data":[{"index":0,"embedding":[1,true]}]}"#,
                       #"{"data":[{"index":0,"embedding":[1e309]}]}"#,
                       #"{"error":{"message":"hidden"},"data":[{"index":0,"embedding":[1]}]}"#] {
            try await verify(.embeddings, [listed, ("v1/embeddings", "test-token", 200, vector)], expected: .invalidPayload)
        }
        Wire.steps = nil
        print("PASS: exact model ID, role-specific bounded requests, ownership guards, genuine responses and error envelope rejection")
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
        let allocation = #"{"error":{"message":"failed to allocate buffer"},"prompt":"/private/SENTINEL"}"#
        for body in ["out of memory", #"{"prompt":"out of memory"}"#,
                     #"{"error":{"message":"prompt: out of memory"}}"#, allocation + String(repeating: " ", count: 4096)] {
            await health(500, body, .failed(.http(500)))
        }
        let boundary = allocation + String(repeating: " ", count: 4096 - allocation.utf8.count)
        await health(500, boundary, .failed(.allocation(500)))
        await health(500, boundary + " ", .failed(.http(500)))
        await health(500, allocation + "garbage", .failed(.http(500)))
        await health(500, #"{"error":{"message":"out of memory /private/SENTINEL"}}"#, .failed(.http(500)))
        await health(401, allocation, .failed(.authentication))
        await health(404, allocation, .failed(.unsupported))
        await health(503, allocation, .loading)
        print("PASS independent boundary, malformed, suffix, auth, unsupported, loading")
        Wire.reply = ("health", 500, allocation)
        let failure = await probe.health()
        precondition(failure.message == "HTTP 500 · allocation failed", "missed structured allocation evidence")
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
        try await checkRoles(probe)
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

        let failures: [(String, ProbeError)] = [
            ("role-limit-models", .invalidPayload), ("role-limit-reply", .invalidPayload),
            ("role-redirect", .http(307)), ("role-stall", .timeout)
        ]
        for (fixture, expected) in failures {
            let roleProbe = ProbeClient(baseURL: url.appending(path: fixture), bearer: "test-token", timeout: 0.5)
            do {
                _ = try await roleProbe.verifyRole(.chat) { true }
                fatalError("invalid role fixture accepted: \(fixture)")
            } catch let error as ProbeError {
                precondition(error == expected, "\(fixture): \(error)")
            }
        }
        precondition(!exists("role-followed"))
        try await waitFor("role-stall.closed")
        print("PASS: role verification caps both streamed bodies, blocks POST redirect and closes stalled inference")
    }
}
