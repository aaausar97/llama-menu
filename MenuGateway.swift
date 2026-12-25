import Foundation

// GUI-only orchestration, confined to one worker queue. The lease is also
// revoked by the main thread before changing or stopping the model.
final class MenuGateway {
    typealias Reply = (Int, Data)?
    typealias Request = (String?) -> Reply
    static let httpsPort: UInt16 = 443
    static let cleanup = "Cleanup Required — see Tailscale Serve help before sharing again"
    static let chat = "/v1/chat/completions"
    static let embeddings = "/v1/embeddings"
    private static let invalidBasic = basic("invalid")

    struct Child {
        let running: () -> Bool
        let stop: () -> Bool

        init(_ tool: FixedTool.Child) {
            running = { tool.running }
            stop = tool.stopAndVerify
        }

        init(running: @escaping () -> Bool, stop: @escaping () -> Bool) {
            self.running = running
            self.stop = stop
        }
    }

    struct Front {
        let endpoint: Bind
        let attach: (GatewayLease, @escaping () -> Int32?) -> Void
        let stop: (_ releaseReservation: Bool) -> Bool
    }

    struct Proxy {
        let running: () -> Bool
        let stop: () -> Bool
        let connect: () -> Int32?
        let backend: Request
        let basic: Request
    }

    struct IO {
        let cli: TailnetCLI
        let caddyInstalled: Bool
        let reserve: () throws -> Front
        let proxy: (GatewayPlan, BackendSeal, BackendKey, String, GatewayLease) throws -> Proxy
        let foreground: ([String]) throws -> Child
        let https: (String, TailnetStatus, String?) -> Reply
        var matches: (Observation, RuntimeID, Bind) -> Bool = Inventory.matchesOwnedSocket

        func prerequisites() throws -> TailnetStatus {
            let node = cli.detect()
            switch node.state {
            case .missing: throw LaunchFailure("Tailscale CLI not found — open Tailscale or its download page")
            case .disconnected: throw LaunchFailure("Tailscale is disconnected — connect in the Tailscale app")
            case .unsupported, .unavailable: throw LaunchFailure("Tailscale status unavailable or unsupported — check the native app and Serve docs")
            case .connected: break
            }
            guard node.httpsAdvertised, node.dnsName != nil else {
                throw LaunchFailure("MagicDNS and HTTPS are not advertised — see HTTPS admin docs")
            }
            guard node.nodeID != nil else {
                throw LaunchFailure("Tailscale did not report a stable node ID — check the native app and Serve docs")
            }
            guard cli.serve() == .empty else {
                throw LaunchFailure("Serve config is occupied, ambiguous or unavailable — no rules changed")
            }
            guard caddyInstalled else { throw LaunchFailure("Caddy not found — this needs an existing Homebrew Caddy") }
            return node
        }

        static func live() -> Self {
            let cli = TailnetCLI()
            let caddy = ["/opt/homebrew/bin/caddy", "/usr/local/bin/caddy"].first(where: FixedTool.executable)
            return Self(cli: cli, caddyInstalled: caddy != nil, reserve: {
                let (fd, endpoint, reservation) = try MenuPortGuard.reserve()
                var relay: ByteRelay?
                return Front(endpoint: endpoint, attach: { lease, connect in
                    relay = ByteRelay(listener: fd, allowed: { lease.forwards }, peer: connect)
                }, stop: { release in
                    let stopped = relay?.stop() ?? (close(fd) == 0)
                    let settled = reservation.finish(release: release)
                    return stopped && settled
                })
            }, proxy: { plan, seal, key, password, lease in
                guard let caddy else { throw LaunchFailure("Caddy not found") }
                return try privateProxy(caddy: caddy, plan: plan, seal: seal, key: key, password: password, lease: lease)
            }, foreground: { args in
                guard let path = cli.path else { throw LaunchFailure("Tailscale CLI not found") }
                return Child(try FixedTool.Child(path, args, environment: TailnetCLI.environment, input: nil))
            }, https: { url, node, authorization in
                guard let host = node.dnsName, let address = node.addresses.first(where: { !$0.contains(":") }) ?? node.addresses.first else { return nil }
                let ip = address.contains(":") ? "[\(address)]" : address
                return TailnetGateway.request(url: url, options: ["--proto", "=https", "--resolve", "\(host):443:\(ip)"],
                                             authorization: authorization, timeout: "1")
            })
        }
    }

    // No PIDs or credentials. Hold the same inode locked from the clean
    // check through teardown. A new app never signals a recovered process or
    // clears ambiguous state, even if Serve later reports empty.
    final class Recovery {
        static let name = "gui-serve-recovery"
        struct Unverified: Error {}
        private let directory: Int32
        private let fd: Int32
        var dirty: Bool {
            var info = stat()
            return fstat(fd, &info) != 0 || info.st_size != 0
        }

        static func inspect(home: String) -> Bool {
            var info = stat()
            let path = home + "/.llama-menu/" + name
            if lstat(path, &info) != 0, errno == ENOENT { return false }
            return (try? Recovery(home: home, create: false).dirty) != false
        }

        init(home: String, create: Bool = true) throws {
            guard let directory = try? CLIStateDirectory.open(home: home, create: create) else { throw Unverified() }
            let fd = openat(directory, Self.name, (create ? O_CREAT | O_RDWR : O_RDONLY) | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
            var info = stat()
            guard fd >= 0, fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode == S_IFREG | 0o600,
                  info.st_nlink == 1, flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                if fd >= 0 { close(fd) }
                close(directory)
                throw Unverified()
            }
            self.directory = directory
            self.fd = fd
        }

        func mark(port: UInt16, nodeID: String, dnsName: String) throws {
            let bytes = "\(port)\n\(nodeID)\n\(dnsName)\n"
            guard bytes.withCString({ pwrite(fd, $0, bytes.utf8.count, 0) }) == bytes.utf8.count,
                  fsync(fd) == 0, fsync(directory) == 0 else { throw Unverified() }
        }

        func clear() -> Bool { ftruncate(fd, 0) == 0 && fsync(fd) == 0 }
        deinit { close(fd); close(directory) }
    }

    static func validPassword(_ value: String) -> Bool {
        (24...72).contains(value.utf8.count) && value.utf8.allSatisfy { (33...126).contains($0) }
    }

    private static func basic(_ secret: String) -> String { "Basic " + Data("llama:\(secret)".utf8).base64EncodedString() }

    // No reply can be transient during startup. A concrete mismatch is not
    // retryable: do not send the client password after a failed control.
    private static func basicDenials(_ request: Request) -> Bool? {
        for authorization in [nil, invalidBasic] {
            guard let reply = request(authorization) else { return nil }
            guard reply.0 == 401 else { return false }
        }
        return true
    }

    static func proveBasic(password: String, request: Request) -> Bool? {
        let denied = basicDenials(request)
        guard denied == true else { return denied }
        return request(basic(password)).map { GatewayPlan.provesProps($0) }
    }

    let lease: GatewayLease
    private let io: IO
    private let home: String
    private let seal: BackendSeal
    private var recovery: Recovery?
    private var marked = false
    private var front: Front?
    private var proxy: Proxy?
    private var serve: Child?
    private var serveNode: TailnetStatus?
    private var forwarding: GatewayForwarding?
    private var stopped = false

    init(io: IO, home: String, seal: BackendSeal, lease: GatewayLease) {
        self.io = io
        self.home = home
        self.seal = seal
        self.lease = lease
    }

    func start(key: BackendKey, password: String) throws -> String {
        guard lease.running, Self.validPassword(password), password != key.value else {
            throw LaunchFailure("Use a separate client password of 24–72 printable ASCII characters, with no spaces")
        }
        let node = try io.prerequisites()
        guard let dns = node.dnsName, let nodeID = node.nodeID, seal.unchanged(matches: io.matches) else {
            throw LaunchFailure("Owned backend listener changed")
        }
        let state = try Recovery(home: home)
        guard !state.dirty else { throw Recovery.Unverified() }
        recovery = state
        guard let reserved = try? io.reserve() else { throw LaunchFailure("Could not reserve a private loopback port") }
        front = reserved
        let plan = try GatewayPlan(["serve", String(Self.httpsPort), String(reserved.endpoint.port)], status: node,
                                   backend: seal.endpoint, serve: io.cli.serve, localAddresses: { nil })
        guard plan.front == reserved.endpoint, lease.running else { throw LaunchFailure("Loopback reservation unavailable") }
        marked = true
        try state.mark(port: plan.front.port, nodeID: nodeID, dnsName: dns)
        guard let privateProxy = try? io.proxy(plan, seal, key, password, lease) else {
            throw LaunchFailure("Could not start the private Caddy gateway — check Caddy and retry")
        }
        proxy = privateProxy
        guard GatewayPlan.prove(key: key, request: privateProxy.backend) else {
            throw LaunchFailure("Owned backend authentication not verified")
        }
        let caddyDeadline = DispatchTime.now() + 3
        var caddyProof: Bool?
        while lease.running && privateProxy.running() {
            caddyProof = Self.proveBasic(password: password) { authorization in
                lease.running ? privateProxy.basic(authorization) : nil
            }
            if caddyProof != nil || DispatchTime.now() >= caddyDeadline { break }
            usleep(50_000)
        }
        guard caddyProof == true, lease.running else {
            throw LaunchFailure("Caddy Basic authentication not verified — no Serve started")
        }
        reserved.attach(lease, privateProxy.connect)
        // Check the status and the entire Serve config again at the mutation
        // boundary. The CLI itself does not provide a compare-and-set API to us.
        guard io.cli.detect() == node, io.cli.serve() == .empty, seal.unchanged(matches: io.matches), lease.running else {
            throw LaunchFailure("Serve prerequisites or backend changed during startup — no Serve started")
        }
        guard let child = try? io.foreground(["serve", "--https=\(Self.httpsPort)", "http://\(plan.front)"]) else {
            throw LaunchFailure("Could not start foreground Tailscale Serve — check Serve help")
        }
        serve = child
        serveNode = node
        forwarding = GatewayForwarding(plan: plan, initial: node, seal: seal, lease: lease, publisher: nil, modelID: nil)
        let base = "https://\(dns)"
        let deadline = DispatchTime.now() + 12
        repeat {
            let step = try advance()
            if step == .forwarding, try proveHTTPS(base: base, node: node, password: password), try advance() == .forwarding {
                return base + "/v1"
            }
            usleep(100_000)
        } while lease.running && DispatchTime.now() < deadline
        throw LaunchFailure("Exact foreground Serve HTTPS and Basic authentication could not be verified — check Serve docs")
    }

    private func proveHTTPS(base: String, node: TailnetStatus, password: String) throws -> Bool {
        func request(_ path: String, _ authorization: String?) -> Reply {
            guard (try? advance()) == .forwarding else { return nil }
            return io.https(base + path, node, authorization)
        }
        let failed = LaunchFailure("HTTPS client authentication failed — forwarding stopped")
        // GET denials exercise the real API paths without running inference.
        for path in [Self.chat, Self.embeddings] {
            guard let denied = Self.basicDenials({ request(path, $0) }) else { return false }
            guard denied else { throw failed }
        }
        guard let proved = Self.proveBasic(password: password, request: { request("/props", $0) }) else { return false }
        guard proved else { throw failed }
        return true
    }

    private func advance() throws -> GatewayForwarding.Step {
        guard lease.running, let front, let serve, let serveNode, serve.running(), let proxy, proxy.running() else {
            lease.stop()
            throw LaunchFailure("Foreground Serve or Caddy exited; forwarding stopped")
        }
        let port = front.endpoint.port
        let node = io.cli.detect()
        guard node.nodeID == serveNode.nodeID else {
            lease.stop()
            throw LaunchFailure("Tailscale node changed; forwarding stopped")
        }
        let read = io.cli.serve
        return try forwarding!.advance(status: node, serve: { read($0, $1, port) }, localAddresses: { nil },
                                        proxyRunning: { serve.running() && proxy.running() }, matches: io.matches)
    }

    func revalidate() -> Bool {
        let valid = lease.forwards && (try? advance()) == .forwarding
        if !valid { lease.stop() }
        return valid
    }

    func stop() -> Bool {
        precondition(!stopped)
        stopped = true
        lease.stop()
        let serveReaped = serve?.stop() ?? true
        var routeGone = serve == nil
        if let node = serveNode {
            // Keep the port reserved (but gated closed) during the daemon's
            // foreground-session removal. Never ask it to remove a mapping.
            let deadline = DispatchTime.now() + 1.5
            repeat {
                // The current node's empty config means nothing about the
                // node on which this foreground session was created.
                routeGone = io.cli.detect() == node && io.cli.serve() == .empty && io.cli.detect() == node
                if !routeGone && DispatchTime.now() < deadline { usleep(50_000) }
            } while !routeGone && DispatchTime.now() < deadline
        }
        let releaseReservation = serveReaped && routeGone
        let frontStopped = front?.stop(releaseReservation) ?? true
        let proxyStopped = proxy?.stop() ?? true
        return releaseReservation && frontStopped && proxyStopped && (!marked || recovery?.clear() == true)
    }

    private static func privateProxy(caddy: String, plan: GatewayPlan, seal: BackendSeal, key: BackendKey,
                                     password: String, lease: GatewayLease) throws -> Proxy {
        var template = Array("/private/tmp/llama-gui.XXXXXXXX".utf8CString)
        guard let path = mkdtemp(&template) else { throw LaunchFailure("Cannot create private gateway directory") }
        let directory = String(cString: path)
        let environment = ["HOME": directory, "XDG_DATA_HOME": directory, "XDG_CONFIG_HOME": directory]
        let backPath = directory + "/back", frontPath = directory + "/front"
        var upstream: ByteRelay?
        var ready = false
        defer {
            if !ready {
                _ = upstream?.stop()
                try? FileManager.default.removeItem(atPath: directory)
            }
        }
        guard let back = SocketAddress.socketPath(backPath), let front = SocketAddress.socketPath(frontPath),
              let output = FixedTool.capture(caddy, ["hash-password", "--algorithm", "bcrypt", "--bcrypt-cost", "12"],
                                             environment: environment, input: Data((password + "\n").utf8)),
              let hash = String(data: output, encoding: .utf8)?.trimmingCharacters(in: .newlines), lease.running else {
            throw LaunchFailure("Caddy could not prepare client authentication")
        }
        let config = try plan.proxyConfig(directory: directory, backend: seal.endpoint, key: key, hash: hash)
        let relay = ByteRelay(listener: try back.listen(on: nil), allowed: { lease.running }, peer: seal.connect)
        upstream = relay
        let running = try FixedTool.Child(caddy, ["run", "--config", "-"], environment: environment, input: config)
        ready = true
        return Proxy(running: { running.running }, stop: {
            let reaped = running.stopAndVerify()
            let closed = relay.stop()
            return reaped && closed && (try? FileManager.default.removeItem(atPath: directory)) != nil
        }, connect: front.dial, backend: { token in
            TailnetGateway.request(socket: backPath, url: "http://127.0.0.1/props", bearer: token, timeout: "0.8")
        }, basic: { authorization in
            TailnetGateway.request(url: "http://127.0.0.1/props", options: ["--unix-socket", frontPath],
                                  authorization: authorization, timeout: "0.8")
        })
    }
}
