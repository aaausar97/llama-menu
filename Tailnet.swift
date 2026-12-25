import Foundation

struct TailnetStatus: Equatable {
    enum State: String { case missing, unavailable, unsupported, disconnected, connected }
    let state: State
    var addresses: [String] = []
    var dnsName: String?
    var httpsAdvertised = false
    var tunEnabled = false
    var nodeID: String?

    private struct Wire: Decodable {
        struct Node: Decodable {
            let DNSName: String
            let TailscaleIPs: [String]
        }
        struct Network: Decodable {
            let MagicDNSSuffix: String
            let MagicDNSEnabled: Bool
        }
        let BackendState: String
        let TailscaleIPs: [String]?
        let `Self`: Node?
        let CurrentTailnet: Network?
        let CertDomains: [String]?
    }

    private struct WireStatus: Decodable {
        private enum CodingKeys: String, CodingKey { case TUN }
        let required: Wire
        let tunEnabled: Bool

        init(from decoder: Decoder) throws {
            required = try Wire(from: decoder)
            let features = try decoder.container(keyedBy: CodingKeys.self)
            tunEnabled = (try? features.decode(Bool.self, forKey: .TUN)) == true
        }
    }

    static func read(_ data: Data) -> Self {
        let unsupported = Self(state: .unsupported)
        guard let wire = try? JSONDecoder().decode(WireStatus.self, from: data) else { return unsupported }
        let status = wire.required
        switch status.BackendState {
        case "NoState", "NeedsLogin", "NeedsMachineAuth", "Stopped", "Starting": return Self(state: .disconnected)
        case "Running": break
        default: return unsupported
        }
        guard let node = status.Self, let tailnet = status.CurrentTailnet,
              let ips = status.TailscaleIPs, !ips.isEmpty else { return unsupported }
        let addresses = ips.compactMap(address)
        guard addresses.count == ips.count, Set(addresses).count == ips.count,
              node.TailscaleIPs.count == ips.count, Set(node.TailscaleIPs.compactMap(address)) == Set(addresses)
        else { return unsupported }
        var result = Self(state: .connected, addresses: addresses.sorted(), tunEnabled: wire.tunEnabled)
        if tailnet.MagicDNSEnabled,
           let suffix = fqdn(tailnet.MagicDNSSuffix), let name = fqdn(node.DNSName), name.hasSuffix("." + suffix),
           !name.dropLast(suffix.count + 1).contains(".") {
            result.dnsName = name
            // Prefer the modern map, including an empty map. Its values may be null.
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let selfNode = object?["Self"] as? [String: Any]
            if let id = selfNode?["ID"] as? String, (1...128).contains(id.utf8.count), id.utf8.allSatisfy({
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
            }) {
                result.nodeID = id
            }
            let advertised: Bool
            if let map = selfNode?["CapMap"] {
                advertised = (map as? [String: Any])?["https"] != nil
            } else {
                advertised = (selfNode?["Capabilities"] as? [String])?.contains("https") == true
            }
            result.httpsAdvertised = advertised && status.CertDomains?.contains(where: { fqdn($0) == name }) == true
        }
        return result
    }

    static func fqdn(_ value: String) -> String? {
        guard value.utf8.count <= 254 else { return nil }
        let name = value.hasSuffix(".") ? String(value.dropLast()) : value
        let labels = name.utf8.split(separator: 46, omittingEmptySubsequences: false)
        guard name.utf8.count <= 253, labels.count >= 2, labels.allSatisfy({ label in
            (1...63).contains(label.count) && label.first != 45 && label.last != 45 && label.allSatisfy {
                (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45
            }
        }) else { return nil }
        return name.lowercased()
    }

    static func address(_ text: String) -> String? {
        guard text.utf8.allSatisfy({ (48...58).contains($0) || (65...70).contains($0) ||
            (97...102).contains($0) || $0 == 46 }) else { return nil }
        var v4 = in_addr()
        if inet_pton(AF_INET, text, &v4) == 1 {
            let n = UInt32(bigEndian: v4.s_addr)
            // Tailscale CGNAT, excluding its ChromeOS range and MagicDNS service address.
            guard n >> 22 == 0x6440_0000 >> 22, n >> 9 != 0x6473_5c00 >> 9, n != 0x6464_6464 else { return nil }
            return "\(n >> 24).\(n >> 16 & 255).\(n >> 8 & 255).\(n & 255)"
        }
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, text, &v6) == 1, withUnsafeBytes(of: v6, {
            $0.prefix(6).elementsEqual([0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0])
        }) else { return nil }
        var output = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &v6, &output, socklen_t(output.count)) != nil else { return nil }
        let ip = String(cString: output)
        return ip == "fd7a:115c:a1e0::53" ? nil : ip
    }
}

struct TailnetCLI {
    enum Serve: Equatable { case empty, exact(String), blocked }
    static let paths = ["/Applications/Tailscale.app/Contents/MacOS/Tailscale",
                        "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale"]
    let path: String?
    private let run: (String, [String]) -> Data?

    static var environment: [String: String] {
        ["TAILSCALE_BE_CLI": "1", "TERM": "dumb", "SHLVL": "1", "HOME": NSHomeDirectory()]
    }

    init(executable: (String) -> Bool = FixedTool.executable,
         run: @escaping (String, [String]) -> Data? = { path, args in
            FixedTool.capture(path, args, environment: TailnetCLI.environment)
         }) {
        path = Self.paths.first(where: executable)
        self.run = run
    }

    func detect() -> TailnetStatus {
        guard let path else { return TailnetStatus(state: .missing) }
        guard let reply = run(path, ["status", "--json", "--peers=false"]) else { return TailnetStatus(state: .unavailable) }
        return TailnetStatus.read(reply)
    }

    func serve(dns: String? = nil, port: UInt16 = 0, gateway: UInt16 = 0) -> Serve {
        guard let path,
              let reply = run(path, ["serve", "status", "--json"]),
              let decoded = try? JSONSerialization.jsonObject(with: reply, options: .fragmentsAllowed),
              let compact = Self.compact(reply) else { return .blocked }
        if compact == "null" || compact == "{}" { return .empty }
        guard let dns, TailnetStatus.fqdn(dns) == dns, port != 0, gateway != 0 else { return .blocked }

        // Go's MarshalIndent emits the capitalized ServeConfig fields in this
        // order and omits empty maps. Match only that exact shape; a normal
        // dictionary comparison would silently accept duplicate JSON keys.
        let object = decoded as? [String: Any]
        guard let foreground = object?["Foreground"] as? [String: Any], foreground.count == 1,
              let session = foreground.keys.first, !session.isEmpty, session.utf8.count <= 128,
              session.utf8.allSatisfy({ (45...46).contains($0) || (48...57).contains($0) ||
                  (65...90).contains($0) || $0 == 95 || (97...122).contains($0) }) else { return .blocked }
        let expected = """
        {"Foreground":{"\(session)":{"TCP":{"\(port)":{"HTTPS":true}},"Web":{"\(dns):\(port)":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:\(gateway)"}}}}}}}
        """
        return compact == expected ? .exact(session) : .blocked
    }

    private static func compact(_ input: Data) -> String? {
        var output = Data(), quoted = false, escaped = false
        for byte in input {
            if quoted || ![9, 10, 13, 32].contains(byte) { output.append(byte) }
            if escaped { escaped = false }
            else if quoted && byte == 92 { escaped = true }
            else if byte == 34 { quoted.toggle() }
        }
        guard !quoted else { return nil }
        return String(data: output, encoding: .utf8)
    }
}

// Fixed tools only. Suppress diagnostic output (which may contain private data),
// cap output and elapsed time, and do not inherit socket or proxy overrides.
enum FixedTool {
    static func executable(_ path: String) -> Bool {
        var info = stat()
        return stat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_mode & 0o022 == 0 &&
            access(path, X_OK) == 0
    }

    // One waiter owns the PID until reaped, so a timeout cannot signal a
    // recycled PID. Explicit spawn actions keep relay sockets out of children.
    final class Child {
        private var pid: pid_t = 0
        private(set) var successful = false
        private var reaped = false

        init(_ path: String, _ args: [String], environment: [String: String], input: Data?, output: Pipe? = nil) throws {
            let failure = LaunchFailure("Cannot start required tool at \(path)")
            let stdin = input.map { _ in Pipe() }
            let writer = stdin?.fileHandleForWriting
            if let writer, fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == -1 { throw failure }
            var actions: posix_spawn_file_actions_t?, attrs: posix_spawnattr_t?
            guard posix_spawn_file_actions_init(&actions) == 0 else { throw failure }
            defer { posix_spawn_file_actions_destroy(&actions) }
            guard posix_spawnattr_init(&attrs) == 0 else { throw failure }
            defer { posix_spawnattr_destroy(&attrs) }
            var mask = sigset_t(), defaults = sigset_t()
            sigemptyset(&mask)
            sigemptyset(&defaults)
            for sig in [SIGINT, SIGTERM, SIGHUP, SIGPIPE] { sigaddset(&defaults, sig) }
            let flags = Int16(bitPattern: UInt16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF))
            func map(_ pipe: FileHandle?, to fd: Int32, mode: Int32) -> Int32 {
                if let pipe { return posix_spawn_file_actions_adddup2(&actions, pipe.fileDescriptor, fd) }
                return posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", mode, 0)
            }
            var argv = ([path] + args).map { strdup($0) }
            var env = environment.map { strdup("\($0.key)=\($0.value)") }
            defer { argv.forEach { free($0) }; env.forEach { free($0) } }
            guard !argv.contains(nil), !env.contains(nil) else { throw failure }
            argv.append(nil); env.append(nil)
            guard map(stdin?.fileHandleForReading, to: STDIN_FILENO, mode: O_RDONLY) == 0,
                  map(output?.fileHandleForWriting, to: STDOUT_FILENO, mode: O_WRONLY) == 0,
                  map(nil, to: STDERR_FILENO, mode: O_WRONLY) == 0,
                  posix_spawnattr_setflags(&attrs, flags) == 0,
                  posix_spawnattr_setsigmask(&attrs, &mask) == 0,
                  posix_spawnattr_setsigdefault(&attrs, &defaults) == 0,
                  posix_spawn(&pid, path, &actions, &attrs, &argv, &env) == 0 else { throw failure }
            try? output?.fileHandleForWriting.close()
            try? stdin?.fileHandleForReading.close()
            if let writer, let input {
                defer { try? writer.close() }
                // Input is bounded. Never block if the tool does not read stdin.
                let fd = writer.fileDescriptor
                guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0, (try? writer.write(contentsOf: input)) != nil else {
                    _ = stopAndVerify()
                    throw failure
                }
            }
        }

        var running: Bool {
            guard pid > 0 else { return false }
            var status: Int32 = 0
            var result: pid_t
            repeat { result = waitpid(pid, &status, WNOHANG) } while result < 0 && errno == EINTR
            if result == 0 { return true }
            reaped = result == pid && (status & 0x7f) != 0x7f
            successful = reaped && status == 0
            pid = 0
            return false
        }

        func stop(grace: Double = 1) {
            guard running else { return }
            if grace > 0 {
                kill(pid, SIGTERM)
                let end = DispatchTime.now() + grace
                while running && DispatchTime.now() < end { usleep(20_000) }
            }
            if running {
                kill(pid, SIGKILL)
                while waitpid(pid, nil, 0) < 0 && errno == EINTR {}
                pid = 0
            }
        }

        // The GUI has a bounded teardown budget and must distinguish reaping
        // its own process from losing the ability to wait for it.
        func stopAndVerify() -> Bool {
            if running {
                kill(pid, SIGTERM)
                let until = DispatchTime.now() + 0.5
                while running && DispatchTime.now() < until { usleep(20_000) }
                if running {
                    kill(pid, SIGKILL)
                    let until = DispatchTime.now() + 0.5
                    while running && DispatchTime.now() < until { usleep(20_000) }
                }
            }
            return reaped
        }

        deinit {
            // A child explicitly stopped by the GUI may be stuck in the
            // kernel; never turn its timeout into an unbounded deinit.
            if running { kill(pid, SIGKILL) }
        }
    }

    static func capture(_ path: String, _ args: [String], environment: [String: String] = [:], input: Data? = nil) -> Data? {
        let output = Pipe()
        guard let child = try? Child(path, args, environment: environment, input: input, output: output) else { return nil }
        defer { _ = child.stopAndVerify() }
        var result = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        let end = DispatchTime.now() + 3
        let fd = output.fileHandleForReading.fileDescriptor
        var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        while DispatchTime.now() < end {
            let ready = poll(&event, 1, 25)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0 else { return nil }
            let count = Darwin.read(fd, &buffer, buffer.count)
            guard count >= 0, result.count + count <= 256 * 1024 else { return nil }
            if count == 0 {
                while child.running && DispatchTime.now() < end { usleep(10_000) }
                return !child.running && child.successful ? result : nil
            }
            result.append(contentsOf: buffer.prefix(count))
        }
        return nil
    }
}
