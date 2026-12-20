import Foundation

func gatewayTests() throws {
    func refused(_ message: String, _ action: () throws -> Any) {
        expect((try? action()) == nil, message)
    }
    let status = TailnetStatus.read(Data(dualStack.utf8))
    let backend = Bind.standard
    func plan(_ args: [String], status: TailnetStatus = status, serve: TailnetCLI.Serve = .empty,
              interface: UInt32? = 9) throws -> GatewayPlan {
        try GatewayPlan(args, status: status, backend: backend, serve: { _, _, _ in serve }, interface: { _ in interface })
    }
    let local = try plan(["serve", "443", "19001"])
    expect(local.front == Bind(host: "127.0.0.1", port: 19001) && local.interface == nil, "Serve only uses a separate IPv4-loopback port")
    for args in [["serve", "0", "19001"], ["serve", "443", "11434"], ["serve", "443", "443"],
                 ["serve", "443", "19001", "--bg"], ["direct", "0.0.0.0", "8443", "/cert", "/key"],
                 ["direct", "192.168.1.2", "8443", "/cert", "/key"], ["direct", "100.101.102.107", "8443", "/cert", "/key"],
                 ["direct", "100.101.102.103", "8443"], ["direct", "100.101.102.103", "8443", "cert", "/key"],
                 ["direct", "fd7a:115c:a1e0::abcd%9", "8443", "/cert", "/key"]] {
        refused("unsafe plan must be refused: \(args)") { try plan(args) }
    }
    refused("existing exact Serve mapping is stale on startup") { try plan(["serve", "443", "19001"], serve: .exact("old")) }
    refused("ambiguous Serve does not fall back") { try plan(["serve", "443", "19001"], serve: .blocked) }
    refused("unadvertised HTTPS does not fall back") { try plan(["serve", "443", "19001"], status: TailnetStatus(state: .connected, addresses: status.addresses)) }
    refused("direct IP must also be assigned to a unique local utun interface") {
        try plan(["direct", "100.101.102.103", "8443", "/cert", "/key"], interface: nil)
    }
    let direct = try plan(["direct", "fd7a:115c:a1e0:0:0:0:0:abcd", "8443", "/cert file", "/key file"])
    expect(direct.front.description == "[fd7a:115c:a1e0::abcd]:8443" && direct.interface == 9, "direct IPv6 is one exact currently assigned address")
    var window = ServeWindow()
    expect(window.observe(.empty) == .waiting, "no Serve route means no forwarding")
    expect(window.observe(.exact("operator")) == .forward, "only exact foreground config opens forwarding")
    expect(window.observe(.exact("operator")) == .forward, "same foreground session stays eligible")
    expect(window.observe(.exact("replacement")) == .stop && window.observe(.exact("operator")) == .stop, "replaced session irrevocably closes gate")
    var removed = ServeWindow()
    _ = removed.observe(.exact("operator"))
    expect(removed.observe(.empty) == .stop, "removed Serve closes gate")
    var conflict = ServeWindow()
    expect(conflict.observe(.blocked) == .stop, "unknown/conflicting Serve never opens gate")

    let secret = "test-only_fake_backend_key_000000000000"
    let key = try BackendKey { Data(secret.utf8) }
    // Public fixture hash from Caddy v2.10.2 caddyauth.BcryptHash.FakeHash.
    let hash = "$2a$14$X3ulqf/iGxnf1k6oMZ.RZeJUoqI9PX2PM4rS5lkIKJXduLGXGPrt6"
    let directIPv4 = try plan(["direct", "100.101.102.103", "8443", "/cert", "/key"])
    for test in [local, direct, directIPv4] {
        let data = try test.proxyConfig(directory: "/private/tmp/fixture", backend: backend, key: key, hash: hash)
        let config = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        let admin = config["admin"] as! [String: Any]
        expect(admin["disabled"] as? Bool == true && (admin["config"] as? [String: Bool])?["persist"] == false,
               "proxy has no admin listener or config persistence")
        let apps = config["apps"] as! [String: Any]
        let http = apps["http"] as! [String: Any]
        let servers = http["servers"] as! [String: [String: Any]]
        let server = servers.values.first!
        expect(servers.count == 1 && server["listen"] as? [String] == ["unix//private/tmp/fixture/front"] &&
               (server["automatic_https"] as? [String: Bool])?["disable"] == true, "no TCP/UDP or automatic HTTPS listeners in Caddy")
        let policies = server["tls_connection_policies"] as? [[String: Any]]
        if case .direct = test.mode {
            expect(policies?.count == 1 && policies?.first?["default_sni"] as? String == test.front.host,
                   "direct TLS must use the selected numeric IP when the client sends no SNI")
        } else {
            expect(server["tls_connection_policies"] == nil, "Serve terminates TLS upstream; no default_sni on Caddy")
        }
        let routes = server["routes"] as! [[String: Any]]
        let handlers = routes.first!["handle"] as! [[String: Any]]
        expect(routes.count == 1 && routes.first!["match"] == nil &&
               handlers.map { $0["handler"] as? String } == ["authentication", "reverse_proxy"],
               "auth precedes proxy for every route/method, including health and OPTIONS")
        let providers = handlers[0]["providers"] as? [String: [String: [[String: String]]]]
        expect(providers?["http_basic"]?["accounts"] == [["username": "llama", "password": hash]],
               "Caddy v2.10.2's raw bcrypt hash works without re-encoding")
        expect((handlers[1]["upstreams"] as? [[String: String]]) == [["dial": "unix//private/tmp/fixture/back"]],
               "proxy can only dial the independently guarded private Unix relay")
        let headers = handlers[1]["headers"] as! [String: [String: Any]]
        expect((headers["request"]?["set"] as? [String: [String]])?["Authorization"] == ["Bearer \(secret)"],
               "replace client Basic auth with backend key only on the pinned relay")
    }
    refused("an invalid Caddy password hash must not configure a gateway") {
        try local.proxyConfig(directory: "/private/tmp/fixture", backend: backend, key: key, hash: "plaintext")
    }

    var attempts: [String?] = []
    let props = Data(#"{"total_slots":1}"#.utf8)
    expect(GatewayPlan.prove(key: key) { token in
        attempts.append(token)
        return (token == secret ? 200 : 401, props)
    } && attempts == [nil, "invalid", secret], "backend proof must run both negative controls before sending key")
    attempts.removeAll()
    expect(!GatewayPlan.prove(key: key) { token in attempts.append(token); return (200, props) } && attempts == [nil],
           "unauthenticated backend never sees key")
    expect(!GatewayPlan.prove(key: key) { token in (token == secret ? 200 : 403, Data("{}".utf8)) }, "HTTP 200 without properties is not proof")

    let owner = RuntimeID(pid: 12, seconds: 34, micros: 56)
    let dial = SocketTuple(local: Bind(host: "127.0.0.1", port: 23123), remote: backend)
    expect(dial.proves(peer: dial.reversed, launch: owner, current: owner, sameListener: true), "only exact reversed tuple in live owner permits bytes")
    expect(!dial.proves(peer: dial, launch: owner, current: owner, sameListener: true), "wrong connection cannot earn forwarding authority")
    expect(!dial.proves(peer: dial.reversed, launch: owner, current: RuntimeID(pid: 12, seconds: 35, micros: 0), sameListener: true), "reused PID cannot earn forwarding authority")
    expect(!dial.proves(peer: dial.reversed, launch: owner, current: owner, sameListener: false), "same child but replaced listener cannot earn forwarding authority")
    var supervisorAlive = true
    let observed = Observation(runtime: owner, destination: backend, sockets: [Listener(bind: backend, generation: 9)])
    let seal = BackendSeal(runtime: owner, endpoint: backend, listener: observed) { supervisorAlive }
    expect(seal.unchanged { _, _, _ in true }, "owned launch with the unchanged backend listener")
    supervisorAlive = false
    expect(!seal.unchanged { _, _, _ in true }, "an orphaned backend with the same TCP listener is no longer eligible")
    print("PASS: explicit gateway modes, no Serve fallback, independent gate, TLS/auth proxy policy, and backend/connection proof fixtures")
}
