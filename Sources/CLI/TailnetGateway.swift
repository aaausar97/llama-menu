import Foundation

struct ServeWindow {
    enum Action { case waiting, forward, stop }
    private var session: String?
    private var stopped = false

    mutating func observe(_ config: TailnetCLI.Serve) -> Action {
        guard !stopped else { return .stop }
        switch config {
        case .empty where session == nil: return .waiting
        case .exact(let id) where session == nil || session == id:
            session = id
            return .forward
        default:
            stopped = true
            return .stop
        }
    }
}

private struct DirectProof: Equatable {
    let interface: TailnetInterface
    private let ipv4: String
    private let ipv6: String

    init?(ip: String, status: TailnetStatus, localAddresses: () -> [LocalInterfaceAddress]?) {
        guard status.state == .connected, status.tunEnabled, status.addresses.count == 2 else { return nil }
        // TailnetStatus normalizes and validates the reported node IPs.
        let first = status.addresses[0], second = status.addresses[1]
        let firstIsV6 = first.contains(":")
        guard firstIsV6 != second.contains(":"), ip == first || ip == second else { return nil }
        let ipv4 = firstIsV6 ? second : first, ipv6 = firstIsV6 ? first : second
        guard let rows = localAddresses(), let interface = TailnetInterface.select(ipv4: ipv4, ipv6: ipv6, rows: rows) else { return nil }
        self.interface = interface
        self.ipv4 = ipv4
        self.ipv6 = ipv6
    }
}

struct GatewayPlan {
    enum Mode { case serve(String, UInt16), direct(String, String) }
    let mode: Mode
    let front: Bind
    private let directProof: DirectProof?
    var interface: TailnetInterface? { directProof?.interface }

    init(_ args: [String], status: TailnetStatus, backend: Bind,
         serve: (String, UInt16, UInt16) -> TailnetCLI.Serve, localAddresses: () -> [LocalInterfaceAddress]?) throws {
        guard status.state == .connected else { throw LaunchFailure("Tailscale is \(status.state.rawValue); no gateway started") }
        switch args.first {
        case "serve" where args.count == 3:
            let port = try Bind.tcpPort(args[1], setting: "Serve HTTPS port")
            let local = try Bind.tcpPort(args[2], setting: "Gateway loopback port")
            guard local != backend.port, local != port, port != backend.port else {
                throw LaunchFailure("Serve, gateway and backend must use different ports")
            }
            guard status.httpsAdvertised, let dns = status.dnsName else { throw LaunchFailure("MagicDNS and HTTPS are not both advertised; no gateway started") }
            guard serve(dns, port, local) == .empty else { throw LaunchFailure("Serve config is not known empty; refusing to start") }
            mode = .serve(dns, port)
            front = Bind(host: "127.0.0.1", port: local)
            directProof = nil
        case "direct" where args.count == 5:
            guard let ip = TailnetValidation.address(args[1]),
                  let proof = DirectProof(ip: ip, status: status, localAddresses: localAddresses) else {
                throw LaunchFailure("Direct mode requires TUN enabled and one reported IPv4 and IPv6, both assigned uniquely to the same active utun. Select one of those IPs, or use Serve if available.")
            }
            let port = try Bind.tcpPort(args[2], setting: "Direct HTTPS port")
            guard port != backend.port else { throw LaunchFailure("Choose a gateway port different from the backend port") }
            guard args[3...4].allSatisfy({ $0.hasPrefix("/") && $0.utf8.count <= 512 && !$0.contains("{") && !$0.contains("}") }) else {
                throw LaunchFailure("Direct mode needs absolute PEM certificate and key paths (no placeholders)")
            }
            mode = .direct(args[3], args[4])
            front = Bind(host: ip, port: port)
            directProof = proof
        default:
            throw LaunchFailure("Use gateway-serve HTTPS_PORT LOOPBACK_PORT HASH_FILE or gateway-direct IP PORT CERT_PEM KEY_PEM HASH_FILE")
        }
    }

    func keepsDirectBinding(status: TailnetStatus, localAddresses: () -> [LocalInterfaceAddress]?) -> Bool {
        guard let directProof else { return false }
        return DirectProof(ip: front.host, status: status, localAddresses: localAddresses) == directProof
    }

    func proxyConfig(directory: String, backend: Bind, key: BackendKey, hash: String) throws -> Data {
        guard hash.wholeMatch(of: #/\$2[aby]\$(?:1[0-6])\$[A-Za-z0-9./]{53}/#) != nil else {
            throw LaunchFailure("Use a Caddy bcrypt password hash (cost 10–16), not a plaintext password")
        }
        let authentication: [String: Any] = ["handler": "authentication", "providers": ["http_basic": [
            "accounts": [["username": "llama", "password": hash]]
        ]]]
        let proxy: [String: Any] = [
            "handler": "reverse_proxy", "upstreams": [["dial": "unix/\(directory)/back"]],
            "transport": ["protocol": "http", "versions": ["1.1"], "keep_alive": ["enabled": false]],
            "headers": ["request": ["set": ["Authorization": ["Bearer \(key.value)"], "Host": [backend.description]],
                                    "delete": ["Proxy-Authorization", "Upgrade"]]]
        ]
        var server: [String: Any] = [
            "listen": ["unix/\(directory)/front"], "protocols": ["h1"], "automatic_https": ["disable": true],
            "read_header_timeout": 5_000_000_000, "idle_timeout": 15_000_000_000,
            "routes": [["handle": [authentication, proxy], "terminal": true]]
        ]
        var apps: [String: Any] = [:]
        if case .direct(let cert, let keyFile) = mode {
            apps["tls"] = ["certificates": ["load_files": [["certificate": cert, "key": keyFile]]]]
            // IP clients omit SNI, and Caddy sees a Unix socket, not the TCP listener.
            server["tls_connection_policies"] = [["alpn": ["http/1.1"], "default_sni": front.host]]
        }
        apps["http"] = ["servers": ["gateway": server]]
        return try JSONSerialization.data(withJSONObject: [
            "admin": ["disabled": true, "config": ["persist": false]], "apps": apps
        ])
    }

    static func prove(key: BackendKey, request: (String?) -> (Int, Data)?) -> Bool {
        for token in [nil, "invalid"] as [String?] {
            guard let (status, _) = request(token), status == 401 || status == 403 else { return false }
        }
        return provesProps(request(key.value))
    }

    static func provesProps(_ response: (Int, Data)?) -> Bool {
        guard let (status, body) = response, status == 200 else { return false }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let props = try? decoder.decode(ServerProps.self, from: body) else { return false }
        return props.identifiesBackend
    }
}

// A short lease is separate from the proxy's all-route auth configuration.
// A stuck status query or signal cannot keep the forwarding gate open.
final class GatewayLease {
    private let lock = NSLock()
    private let clock: () -> UInt64
    private var until: UInt64 = 0
    private var stopped = false

    init(clock: @escaping () -> UInt64 = GatewayPublication.uptime) { self.clock = clock }

    var running: Bool { lock.withLock { !stopped } }
    var forwards: Bool { lock.withLock { !stopped && clock() < until } }
    func renew() -> (now: UInt64, until: UInt64)? {
        lock.withLock {
            guard !stopped else { return nil }
            let now = clock()
            until = now + GatewayPublication.leaseNanoseconds
            return (now, until)
        }
    }
    func stop() { lock.withLock { stopped = true } }
}

// Entered only after backend authentication, Caddy readiness and bind checks.
// The sole lease-renewal transition also supplies the optional display record.
struct GatewayForwarding {
    enum Step: Equatable { case waiting, forwarding, ended }
    let plan: GatewayPlan
    let initial: TailnetStatus
    let seal: BackendSeal
    let lease: GatewayLease
    let publisher: GatewayPublication.Writer?
    let modelID: String?
    private var window = ServeWindow()
    private var forwarded = false

    init(plan: GatewayPlan, initial: TailnetStatus, seal: BackendSeal, lease: GatewayLease,
         publisher: GatewayPublication.Writer?, modelID: String?) {
        self.plan = plan
        self.initial = initial
        self.seal = seal
        self.lease = lease
        self.publisher = publisher
        self.modelID = modelID
    }

    func stop() {
        lease.stop()
        publisher?.stop()
    }

    mutating func advance(status: TailnetStatus, serve: (String, UInt16) -> TailnetCLI.Serve,
                          localAddresses: () -> [LocalInterfaceAddress]?, proxyRunning: () -> Bool,
                          matches: (Observation, RuntimeID, Bind) -> Bool = Inventory.matchesOwnedSocket) throws -> Step {
        do {
            return try renew(status: status, serve: serve, localAddresses: localAddresses,
                             proxyRunning: proxyRunning, matches: matches)
        } catch {
            stop()
            throw error
        }
    }

    private mutating func renew(status: TailnetStatus, serve: (String, UInt16) -> TailnetCLI.Serve,
                                localAddresses: () -> [LocalInterfaceAddress]?, proxyRunning: () -> Bool,
                                matches: (Observation, RuntimeID, Bind) -> Bool) throws -> Step {
        let host: String, port: UInt16
        switch plan.mode {
        case .serve(let dns, let httpsPort):
            guard status.state == .connected, status.addresses == initial.addresses, seal.unchanged(matches: matches) else {
                throw LaunchFailure("Tailscale node or owned backend listener changed; gateway closed")
            }
            guard status.dnsName == dns, status.httpsAdvertised else {
                throw LaunchFailure("Serve HTTPS prerequisites changed; gateway closed")
            }
            let config = serve(dns, httpsPort)
            switch window.observe(config) {
            case .waiting: return .waiting
            case .forward: break
            case .stop:
                if forwarded && config == .empty { stop(); return .ended }
                throw LaunchFailure("Unexpected or replaced Serve config; gateway closed")
            }
            host = dns
            port = httpsPort
        case .direct:
            guard plan.keepsDirectBinding(status: status, localAddresses: localAddresses) else {
                throw LaunchFailure("Tailscale node or direct interface changed; gateway closed")
            }
            host = plan.front.host
            port = plan.front.port
        }
        guard seal.unchanged(matches: matches) else { throw LaunchFailure("Owned backend listener changed; gateway closed") }
        guard proxyRunning() else { throw LaunchFailure("Caddy exited; gateway closed") }
        guard let renewed = lease.renew() else { stop(); return .ended }
        publisher?.publish(backend: seal.listener, url: GatewayPublication.apiURL(host: host, port: port),
                           modelID: modelID, expires: renewed.until, now: renewed.now, forwarding: { lease.forwards })
        forwarded = true
        return .forwarding
    }
}

enum TailnetGateway {
    static let usage = "Use llama tailnet status | serve-check HTTPS_PORT LOOPBACK_PORT | gateway-serve HTTPS_PORT LOOPBACK_PORT HASH_FILE | gateway-direct IP PORT CERT_PEM KEY_PEM HASH_FILE"

    static func report(_ args: [String]) throws {
        let cli = TailnetCLI()
        let status = cli.detect()
        print("Tailscale: \(status.state.rawValue)\(cli.path.map { " (\($0))" } ?? "")")
        if !status.addresses.isEmpty { print("Node IPs: \(status.addresses.joined(separator: ", "))") }
        if let dns = status.dnsName { print("MagicDNS: \(dns)") }
        if args == ["status"] {
            let readable = status.httpsAdvertised && cli.serve() == .empty
            print("Serve: \(readable ? "HTTPS prerequisites advertised; config JSON is empty" : "not confirmed (HTTPS or empty config not verified)")")
            print("Detection only; does not test or start exposure.")
            return
        }
        guard args.count == 3, args.first == "serve-check", status.httpsAdvertised, let dns = status.dnsName else {
            throw LaunchFailure("Cannot validate Serve: HTTPS and MagicDNS must already be advertised. \(usage)")
        }
        let port = try Bind.tcpPort(args[1], setting: "Serve HTTPS port"), local = try Bind.tcpPort(args[2], setting: "Gateway loopback port")
        switch cli.serve(dns: dns, port: port, gateway: local) {
        case .empty: print("Serve: empty config; no matching mapping detected.")
        case .exact: print("Serve: exact foreground mapping recorded; gateway state and reachability not checked.")
        case .blocked: throw LaunchFailure("Serve config is occupied, ambiguous or unavailable; no change made")
        }
    }

    static func run(_ args: [String], seal: BackendSeal, stateDirectory: Int32, readKey: () throws -> Data) throws {
        guard let action = args.first, (action == "gateway-serve" && args.count == 4) ||
            (action == "gateway-direct" && args.count == 6) else { throw LaunchFailure(usage) }
        let cli = TailnetCLI(), initial = cli.detect()
        let plan = try GatewayPlan([action == "gateway-serve" ? "serve" : "direct"] + args.dropFirst().dropLast(),
                                   status: initial, backend: seal.endpoint, serve: cli.serve, localAddresses: LocalInterfaceAddress.snapshot)
        let caddyPaths = ["/opt/homebrew/bin/caddy", "/usr/local/bin/caddy"]
        guard let caddy = caddyPaths.first(where: FixedTool.executable) else { throw LaunchFailure("Gateway needs an existing Homebrew Caddy executable") }
        let hash = try passwordHash(args.last!)
        let lease = GatewayLease()
        let publisher = GatewayPublication.Writer(directory: stateDirectory)
        let signals = [SIGINT, SIGTERM, SIGHUP].map { sig in
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            source.setEventHandler { lease.stop(); publisher?.stop() }
            source.resume()
            return source
        }
        defer { lease.stop(); publisher?.stop(); signals.forEach { $0.cancel() } }
        var template = Array("/private/tmp/llama-gateway.XXXXXXXX".utf8CString)
        guard let made = mkdtemp(&template) else { throw LaunchFailure("Cannot create private gateway directory") }
        let directory = String(cString: made)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        guard let back = SocketAddress.socketPath(directory + "/back"), let front = SocketAddress.socketPath(directory + "/front"),
              let incoming = SocketAddress.tcp(plan.front) else { throw LaunchFailure("Cannot prepare gateway addresses") }
        let key = try BackendKey(read: readKey)
        let config = try plan.proxyConfig(directory: directory, backend: seal.endpoint, key: key, hash: hash)
        let upstream = ByteRelay(listener: try back.listen(on: nil), allowed: { lease.running }, peer: seal.connect)
        defer { lease.stop(); upstream.stop() }
        guard GatewayPlan.prove(key: key, request: { token in
            request(socket: directory + "/back", url: "http://127.0.0.1/props", bearer: token)
        }), seal.unchanged(), lease.running else { throw LaunchFailure("Backend authentication or listener ownership not verified; no gateway started") }

        let proxy = try FixedTool.Child(caddy, ["run", "--config", "-"], environment: ["HOME": directory, "XDG_DATA_HOME": directory,
                                                                                      "XDG_CONFIG_HOME": directory], input: config)
        defer { proxy.stop() }
        let tls = plan.interface != nil
        let url = (tls ? "https" : "http") + "://127.0.0.1/health"
        let deadline = DispatchTime.now() + 3
        var ready = false
        while !ready && lease.running && proxy.running && DispatchTime.now() < deadline {
            // Probe the private socket without credentials. In direct mode a
            // successful TLS handshake is required even on this local check.
            ready = request(socket: directory + "/front", url: url, localTLS: tls)?.0 == 401
            if !ready { usleep(50_000) }
        }
        guard ready, proxy.running, lease.running, seal.unchanged() else {
            throw LaunchFailure("Caddy did not start an authenticated private listener; no gateway started")
        }

        // One bounded, optional snapshot before any lease exists. The key
        // crosses only the already-proved Unix upstream and its socket guard.
        let modelID = publisher.flatMap { _ in
            modelSnapshot(key: key, hash: hash) {
                request(socket: directory + "/back", url: "http://127.0.0.1/v1/models", bearer: $0, timeout: "0.35")
            }
        }
        func checkServe(_ dns: String, _ port: UInt16) -> TailnetCLI.Serve { cli.serve(dns: dns, port: port, gateway: plan.front.port) }
        switch plan.mode {
        case .serve(let dns, let port):
            guard checkServe(dns, port) == .empty else { throw LaunchFailure("Serve config changed during startup; no gateway started") }
        case .direct:
            guard plan.keepsDirectBinding(status: cli.detect(), localAddresses: LocalInterfaceAddress.snapshot) else {
                throw LaunchFailure("Tailscale node or direct interface changed during startup; no gateway started")
            }
        }
        let clients = ByteRelay(listener: try incoming.listen(on: plan.interface), allowed: { lease.forwards }, peer: front.dial)
        defer {
            lease.stop()
            publisher?.stop()
            // Keep the closed gate's port reserved briefly on normal exit.
            // Only the foreground Serve operator can remove the mapping.
            if case .serve(let dns, let port) = plan.mode, checkServe(dns, port) != .empty {
                notice("Forwarding stopped. Stop the foreground Serve command now; do not reuse loopback port \(plan.front.port) until Serve is confirmed empty.")
                let until = DispatchTime.now() + 5
                repeat { usleep(250_000) } while DispatchTime.now() < until && checkServe(dns, port) != .empty
            }
            clients.stop()
        }
        var forwarding = GatewayForwarding(plan: plan, initial: initial, seal: seal, lease: lease,
                                            publisher: publisher, modelID: modelID)
        if case .serve(_, let port) = plan.mode, let path = cli.path {
            notice("Private gateway bound at \(plan.front). Not forwarding. In a second terminal on this node, with exclusive Serve administration, run:")
            notice("TAILSCALE_BE_CLI=1 '\(path)' serve --https=\(port) http://\(plan.front)")
        }
        var announced = false
        while lease.running && proxy.running {
            switch try forwarding.advance(status: cli.detect(), serve: checkServe,
                                           localAddresses: LocalInterfaceAddress.snapshot, proxyRunning: { proxy.running }) {
            case .waiting: break
            case .ended:
                if announced, case .serve = plan.mode { notice("Foreground Serve ended; gateway closed.") }
                return
            case .forwarding:
                if !announced {
                    switch plan.mode {
                    case .serve: notice("Exact foreground Serve config detected; gateway forwarding enabled. Remote reachability not verified.")
                    case .direct: notice("Direct HTTPS gateway at https://\(plan.front); remote reachability not verified.")
                    }
                }
                announced = true
            }
            usleep(400_000)
        }
        if lease.running { throw LaunchFailure("Caddy exited; gateway closed") }
    }

    private static func notice(_ text: String) {
        FileHandle.standardOutput.write(Data((text + "\n").utf8))
    }

    private static func passwordHash(_ path: String) throws -> String {
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw LaunchFailure("Cannot open gateway password hash file") }
        defer { close(fd) }
        var info = stat(), buffer = [UInt8](repeating: 0, count: 65)
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_mode & 0o077 == 0, (60...62).contains(info.st_size) else {
            throw LaunchFailure("Password hash file must be private, owned by you, and contain one bcrypt hash")
        }
        let size = read(fd, &buffer, buffer.count)
        guard size == Int(info.st_size) else { throw LaunchFailure("Cannot read gateway password hash file") }
        return String(decoding: buffer.prefix(size), as: UTF8.self).trimmingCharacters(in: .newlines)
    }

    static func modelSnapshot(key: BackendKey, hash: String, request: (String) -> (Int, Data)?) -> String? {
        guard let (status, body) = request(key.value), status == 200, body.count <= 131_072,
              let id = GatewayPublication.modelID(ProbeClient.singleModelID(from: body)),
              !id.contains(key.value), !id.contains(hash) else { return nil }
        return id
    }

    static func request(socket: String, url: String, bearer: String? = nil, localTLS: Bool = false,
                        timeout: String = "2") -> (Int, Data)? {
        request(url: url, options: ["--unix-socket", socket] + (localTLS ? ["--insecure"] : []),
                authorization: bearer.map { "Bearer " + $0 }, timeout: timeout)
    }

    static func request(url: String, options: [String], authorization: String?, timeout: String) -> (Int, Data)? {
        var args = ["--disable", "--silent", "--max-time", timeout, "--max-filesize", "131072", "--noproxy", "*",
                    "--write-out", "%{http_code}"] + options
        if authorization != nil { args += ["--header", "@-"] }
        guard var body = FixedTool.capture("/usr/bin/curl", args + [url], input: authorization.map { Data("Authorization: \($0)\n".utf8) }),
              body.count >= 3, let status = Int(String(decoding: body.suffix(3), as: UTF8.self)) else { return nil }
        body.removeLast(3)
        return (status, body)
    }
}
