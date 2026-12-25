import Foundation

func gatewayTests() throws {
    let password = "Fixture-client-secret-0123456789"
    let header = "Basic " + Data("llama:\(password)".utf8).base64EncodedString()
    let boundaryProps = Data(#"{"total_slots":1}"#.utf8)
    let proof = MenuGateway.proveBasic(password: password) { authorization in
        authorization == header ? (200, boundaryProps) : (401, Data())
    }
    expect(proof == true, "Basic boundary refused the one valid credential")
    for bypass in [false, true] {
        expect(MenuGateway.proveBasic(password: password) { authorization in
            authorization == header || (bypass ? authorization == nil : authorization != nil)
                ? (200, boundaryProps) : (401, Data())
        } == false, "Basic boundary accepted missing or wrong credentials")
    }
    let recoveryHome = ProcessInfo.processInfo.environment["TMPDIR"]! + "/gui-recovery"
    try FileManager.default.createDirectory(atPath: recoveryHome, withIntermediateDirectories: false)
    do {
        let recovery = try MenuGateway.Recovery(home: recoveryHome)
        expect(!recovery.dirty, "fresh recovery state wasn't clean")
        try recovery.mark(port: 49123, nodeID: "nFixture", dnsName: "fixture.sample.ts.net")
        expect((try? MenuGateway.Recovery(home: recoveryHome)) == nil, "a peer acquired a live gateway's recovery lock")
    }
    let detached = try MenuGateway.Recovery(home: recoveryHome)
    expect(detached.dirty, "relaunch lost evidence of an unverified detach")
    print("PASS: Basic boundary rejects missing/wrong credentials; detached recovery is sticky and excludes a second owner")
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

    for (code, json) in [(403, #"{"data":[{"id":"denied"}]}"#), (200, #"{"data":[{"id":"a"},{"id":"b"}]}"#),
                         (200, #"{"data":[{"id":false}]}"#), (200, #"{"data":[{"id":" "}]}"#),
                         (200, #"{"data":[{"id":"/local/path.gguf"}]}"#), (200, "{\"data\":[{\"id\":\"\(secret)\"}]}"),
                         (200, "{\"data\":[{\"id\":\"\(hash)\"}]}"),
                         (200, "{\"data\":[{\"id\":\"\(String(repeating: "x", count: 513))\"}]}")] {
        expect(TailnetGateway.modelSnapshot(key: key, hash: hash) { _ in (code, Data(json.utf8)) } == nil,
               "unsafe, ambiguous or unavailable metadata must not be published")
    }
    guard let scratch = realpath(ProcessInfo.processInfo.environment["TMPDIR"]!, nil) else {
        fatalError("Could not canonicalize tailnet gateway fixture scratch parent: \(String(cString: strerror(errno)))")
    }
    let home = URL(fileURLWithPath: String(cString: scratch), isDirectory: true)
        .appendingPathComponent("direct-publication")
    free(scratch)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: home) }
    let parent = try CLIStateDirectory.open(home: home.path, create: true)
    defer { close(parent) }
    let producer4 = RuntimeID(pid: 41, seconds: 12, micros: 0)
    let producer6 = RuntimeID(pid: 61, seconds: 12, micros: 0)
    let writer4 = GatewayPublication.Writer(directory: parent, producer: producer4, producerGone: { _ in false })!
    let writer6 = GatewayPublication.Writer(directory: parent, producer: producer6, producerGone: { _ in false })!
    var live = [producer4.pid: producer4, producer6.pid: producer6]
    func readAssociation() -> GatewayAssociation? {
        GatewayPublication.association(for: observed, home: home.path, now: { 1 }, live: { live[$0] })
    }
    func duringFinalLookup(of producer: RuntimeID, _ change: () -> Void) -> GatewayAssociation? {
        var visits = 0
        let found = GatewayPublication.association(for: observed, home: home.path, now: { 1 }, live: { pid in
            if pid == producer.pid {
                visits += 1
                if visits == 2 { change() }
            }
            return live[pid]
        })
        expect(visits == 2, "fixture did not reach the final producer check")
        return found
    }
    supervisorAlive = true
    var v4 = GatewayForwarding(plan: directIPv4, initial: status, seal: seal, lease: GatewayLease(clock: { 1 }),
                               publisher: writer4, modelID: nil)
    var v6 = GatewayForwarding(plan: direct, initial: status, seal: seal, lease: GatewayLease(clock: { 1 }),
                               publisher: writer6, modelID: nil)
    func renew(_ gateway: inout GatewayForwarding, rows: [LocalInterfaceAddress]) throws {
        let step = try gateway.advance(status: status, serve: { _, _ in fatalError("direct mode queried Serve") },
                                       localAddresses: { rows }, proxyRunning: { true }, matches: { $0 == observed && $1 == owner && $2 == backend })
        expect(step == .forwarding && gateway.lease.forwards, "the full direct proof must enable forwarding")
    }
    expect(readAssociation() == nil, "startup proof alone must not publish")
    try renew(&v4, rows: supported)
    expect(readAssociation()?.url == "https://100.101.102.103:8443/v1" && readAssociation()?.modelID == nil,
           "direct IPv4 must publish its numeric HTTPS address even without optional metadata")
    try renew(&v6, rows: supported)
    expect(readAssociation() == nil && v4.lease.forwards && v6.lease.forwards, "two live associations cannot choose a URL or affect forwarding")
    live[producer4.pid] = RuntimeID(pid: producer4.pid, seconds: 13, micros: 0)
    expect(readAssociation()?.url == "https://[fd7a:115c:a1e0::abcd]:8443/v1", "reused producer PID must not mask canonical direct IPv6")
    let registry = home.appendingPathComponent(".llama-menu/gateways")
    let v6Record = registry.appendingPathComponent(String(producer6.pid))
    let replacementRecord = home.appendingPathComponent("replacement-record")
    try FileManager.default.copyItem(at: v6Record, to: replacementRecord)
    let replacedDuringRead = duringFinalLookup(of: producer6) {
        expect(rename(replacementRecord.path, v6Record.path) == 0, "could not replace the matched inode")
    }
    expect(replacedDuringRead == nil && readAssociation()?.producer == producer6,
           "reader must reject a replaced inode even if the new record has identical bytes")
    try renew(&v6, rows: supported)

    live[producer4.pid] = producer4
    live[producer6.pid] = nil
    // The reader still holds a shared registry flock when stop runs.
    let revokedDuringRead = duringFinalLookup(of: producer4) { v4.stop() }
    expect(revokedDuringRead == nil && !v4.lease.forwards && readAssociation() == nil,
           "stop must remove its record without waiting for the reader and the pending read must fail closed")
    live[producer6.pid] = producer6
    expect(readAssociation()?.producer == producer6, "revocation must leave the peer record intact")
    refused("loss of the unselected IPv4 must revoke published IPv6") { try renew(&v6, rows: [row(ipv6)]) }
    expect(readAssociation() == nil && !v6.lease.forwards, "direct proof loss must revoke forwarding and URL")
    print("PASS: direct publication uses dual-stack proof and fails closed on competing producers, proof loss, or a revoked/replaced record during lookup")
    try gatewayRegistryPruning(home: home, parent: parent, registry: registry, observed: observed)
}

private func gatewayRegistryPruning(home: URL, parent: Int32, registry: URL, observed: Observation) throws {
    let active = RuntimeID(pid: 71, seconds: 20, micros: 0)
    let joining = RuntimeID(pid: 72, seconds: 20, micros: 0)
    let writer = GatewayPublication.Writer(directory: parent, producer: active, producerGone: { _ in false })!
    let url = "https://node.example.ts.net:8443/v1"
    writer.publish(backend: observed, url: url, modelID: nil, expires: 2, now: 1, forwarding: { true })
    func recordPath(_ pid: pid_t) -> URL { registry.appendingPathComponent(String(pid)) }
    let activeBytes = try Data(contentsOf: recordPath(active.pid))
    var record = try JSONSerialization.jsonObject(with: activeBytes) as! [String: Any]
    var association = record["association"] as! [String: Any]
    func seed(_ bytes: Data, at path: URL) throws {
        try bytes.write(to: path)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
    }
    func crashRecord(_ pid: pid_t) throws -> Data {
        association["producer"] = ["pid": pid, "seconds": 10, "micros": 0]
        record["association"] = association
        return try JSONSerialization.data(withJSONObject: record)
    }
    func read(_ producer: RuntimeID, at now: UInt64) -> GatewayAssociation? {
        GatewayPublication.association(for: observed, home: home.path, now: { now },
                                       live: { $0 == producer.pid ? producer : nil })
    }
    let crashPIDs: ClosedRange<pid_t> = 1000...1063
    let misnamedPID: pid_t = 998
    var proofs = Set<pid_t>()
    func gone(_ id: RuntimeID) -> Bool {
        proofs.insert(id.pid)
        return (crashPIDs.contains(id.pid) || id.pid == misnamedPID) && id.seconds == 10
    }
    let unknown = registry.appendingPathComponent("unknown")
    let mismatched = recordPath(999)
    let misnamedBytes = try crashRecord(misnamedPID)
    try seed(misnamedBytes, at: unknown)
    try seed(misnamedBytes, at: mismatched)
    let smallRegistry = GatewayPublication.Writer(directory: parent, producer: joining, producerGone: gone)!
    smallRegistry.stop()
    expect(proofs == [active.pid], "pruning must only check the producer of a strictly recognized record")
    expect(read(active, at: 1)?.producer == active, "pruning removed a producer without proof it was gone")
    proofs.removeAll()
    for pid in crashPIDs { try seed(crashRecord(pid), at: recordPath(pid)) }
    expect(read(active, at: 1) == nil, "an oversized registry must fail closed even with a fresh match")

    let peer = openat(parent, "gateways", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    expect(peer >= 0 && flock(peer, LOCK_EX | LOCK_NB) == 0, "could not lock the fixture registry")
    defer { close(peer) }
    let busy = GatewayPublication.Writer(directory: parent, producer: joining, producerGone: gone)!
    busy.stop()
    expect(proofs.isEmpty, "writer init must skip pruning while a peer holds the registry lock")
    expect(flock(peer, LOCK_UN) == 0, "could not unlock the fixture registry")

    let recovered = GatewayPublication.Writer(directory: parent, producer: joining, producerGone: gone)!
    let remaining = crashPIDs.filter { FileManager.default.fileExists(atPath: recordPath($0).path) }
    expect(remaining.count == crashPIDs.count - 8, "startup must remove only a bounded batch of crash leftovers")
    expect(Set(crashPIDs).subtracting(remaining).isSubset(of: proofs),
           "pruning removed a record without checking its producer")
    let protectedBytes = try [recordPath(active.pid), unknown, mismatched].map { try Data(contentsOf: $0) }
    expect(protectedBytes == [activeBytes, misnamedBytes, misnamedBytes],
           "pruning must preserve the active producer and files with unknown or mismatched names")
    recovered.publish(backend: observed, url: url, modelID: nil, expires: 3, now: 2, forwarding: { true })
    expect(read(joining, at: 2)?.producer == joining, "bounded pruning must recover publication after 64 crash leftovers")
    print("PASS: startup skips a busy registry and clears a bounded batch of gone producer records without deleting active or unknown entries")
}
