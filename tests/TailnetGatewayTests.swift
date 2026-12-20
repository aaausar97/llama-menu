import Foundation

func gatewayTests() throws {
    func refused(_ message: String, _ action: () throws -> Any) {
        expect((try? action()) == nil, message)
    }
    func readStatus(tun: String? = nil, json fixture: String = dualStack) -> TailnetStatus {
        let json = tun.map { "{\"TUN\":\($0),\(fixture.dropFirst())" } ?? fixture
        return TailnetStatus.read(Data(json.utf8))
    }
    let status = readStatus(tun: "true")
    let backend = Bind.standard
    let ipv4 = "100.101.102.103", ipv6 = "fd7a:115c:a1e0::abcd"
    let active = UInt32(IFF_UP | IFF_RUNNING | IFF_POINTOPOINT)
    func row(_ ip: String, name: String = "utun8", index: UInt32 = 9, flags: UInt32 = active) -> LocalInterfaceAddress {
        LocalInterfaceAddress(ip: ip, name: name, index: index, flags: flags)
    }
    let supported = [row(ipv4), row(ipv6), row("fe80::1")]
    func plan(_ args: [String], status: TailnetStatus = status, serve: TailnetCLI.Serve = .empty,
              rows: [LocalInterfaceAddress]? = supported) throws -> GatewayPlan {
        try GatewayPlan(args, status: status, backend: backend, serve: { _, _, _ in serve }, localAddresses: { rows })
    }
    let local = try plan(["serve", "443", "19001"])
    expect(local.front == Bind(host: "127.0.0.1", port: 19001) && local.interface == nil, "Serve only uses a separate IPv4-loopback port")
    let singleStackJSON = """
    {"TUN":true,"BackendState":"Running","TailscaleIPs":["100.101.102.103"],
     "Self":{"DNSName":"Box.sample.ts.net.","TailscaleIPs":["100.101.102.103"],"CapMap":{"https":null}},
     "CurrentTailnet":{"MagicDNSSuffix":"sample.ts.net","MagicDNSEnabled":true},"CertDomains":["box.sample.ts.net"]}
    """
    let singleStack = TailnetStatus.read(Data(singleStackJSON.utf8))
    expect(singleStack.state == .connected && singleStack.tunEnabled && singleStack.addresses == ["100.101.102.103"],
           "IPv4-only status with TUN enabled must still be detected")
    let singleStackServe = try plan(["serve", "443", "19001"], status: singleStack)
    expect(singleStackServe.front == local.front && singleStackServe.interface == nil,
           "IPv4-only status must preserve Serve")
    let directV4Args = ["direct", ipv4, "8443", "/cert", "/key"]
    refused("IPv4-only status must refuse direct even on an otherwise eligible utun") {
        try plan(directV4Args, status: singleStack)
    }
    for tun in ["false", nil, "\"true\"", "1", "null"] {
        let label = tun.map { "TUN:\($0)" } ?? "missing TUN"
        let detected = readStatus(tun: tun)
        expect(detected.state == .connected && detected.addresses == ["100.101.102.103", "fd7a:115c:a1e0::abcd"],
               "\(label) must preserve connected dual-stack detection")
        let serve = try plan(["serve", "443", "19001"], status: detected)
        expect(serve.front == local.front && serve.interface == nil, "\(label) must preserve Serve")
        refused("\(label) must refuse direct even on an otherwise eligible utun") {
            try plan(directV4Args, status: detected)
        }
    }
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
    let direct = try plan(["direct", "fd7a:115c:a1e0:0:0:0:0:abcd", "8443", "/cert file", "/key file"])
    let directIPv4 = try plan(directV4Args)
    let binding = TailnetInterface(name: "utun8", index: 9)
    expect(direct.front.description == "[\(ipv6)]:8443" && direct.interface == binding, "direct listens on the selected IPv6 only")
    expect(directIPv4.front == Bind(host: ipv4, port: 8443) && directIPv4.interface == binding, "direct listens on the selected IPv4 only")
    let unsupported: [(String, [LocalInterfaceAddress]?)] = [
        ("snapshot unavailable", nil),
        ("only the selected IP", [row(ipv4)]),
        ("split interfaces", [row(ipv4), row(ipv6, name: "utun9", index: 10)]),
        ("same name but different indices", [row(ipv4), row(ipv6, index: 10)]),
        ("duplicate on the same interface", supported + [row(ipv6)]),
        ("duplicate on another utun", supported + [row(ipv4, name: "utun9", index: 10)]),
        ("duplicate on an inactive non-utun", [row(ipv6, name: "en0", index: 4, flags: 0)] + supported),
        ("not up", [row(ipv4), row(ipv6, flags: active & ~UInt32(IFF_UP))]),
        ("not running", [row(ipv4), row(ipv6, flags: active & ~UInt32(IFF_RUNNING))]),
        ("not point-to-point", [row(ipv4), row(ipv6, flags: active & ~UInt32(IFF_POINTOPOINT))]),
        ("loopback", [row(ipv4), row(ipv6, flags: active | UInt32(IFF_LOOPBACK))]),
        ("no index", [row(ipv4, index: 0), row(ipv6, index: 0)]),
        ("invalid utun name", [row(ipv4, name: "utun8x"), row(ipv6, name: "utun8x")]),
        ("extra node address", supported + [row("100.101.102.107")])
    ]
    for (label, rows) in unsupported {
        refused("direct must refuse \(label)") { try plan(directV4Args, rows: rows) }
        expect(!directIPv4.keepsDirectBinding(status: status, localAddresses: { rows }), "\(label) must prevent renewal")
    }
    expect(directIPv4.keepsDirectBinding(status: status, localAddresses: { supported }) &&
           direct.keepsDirectBinding(status: status, localAddresses: { supported }), "unchanged proof permits renewal for either selected IP")
    expect(!directIPv4.keepsDirectBinding(status: status, localAddresses: { [row(ipv4, index: 10), row(ipv6, index: 10)] }),
           "same utun name with changed index must not renew")
    expect(!directIPv4.keepsDirectBinding(status: status, localAddresses: { [row(ipv4, name: "utun9"), row(ipv6, name: "utun9")] }),
           "same index with changed utun name must not renew")
    for tun in ["false", nil] {
        expect(!directIPv4.keepsDirectBinding(status: readStatus(tun: tun), localAddresses: { supported }), "TUN loss must not renew")
    }
    expect(!directIPv4.keepsDirectBinding(status: singleStack, localAddresses: { supported }), "loss of the other reported IP must not renew")
    let replacement = "fd7a:115c:a1e0::ef01"
    let changed = readStatus(tun: "true", json: dualStack.replacingOccurrences(of: ipv6, with: replacement))
    let changedRows = [row(ipv4), row(replacement)]
    let changedPlan = try plan(directV4Args, status: changed, rows: changedRows)
    expect(changedPlan.interface == binding && !directIPv4.keepsDirectBinding(status: changed, localAddresses: { changedRows }),
           "a different eligible pair on the same utun must not renew")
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
