import Foundation

// The relay owns the public TCP socket. Caddy listens on a private Unix socket
// and handles all HTTP/TLS. A second relay is Caddy's only upstream, checking
// who accepted each new backend TCP connection before relaying any bytes.
struct SocketTuple: Equatable {
    let local: Bind
    let remote: Bind
    var reversed: Self { Self(local: remote, remote: local) }

    func proves(peer: Self, launch: RuntimeID, current: @autoclosure () -> RuntimeID?,
                sameListener: @autoclosure () -> Bool) -> Bool {
        reversed == peer && launch == current() && sameListener()
    }

    static func read(_ fd: Int32) -> Self? {
        guard let local = SocketAddress.endpoint(fd, peer: false), let remote = SocketAddress.endpoint(fd, peer: true) else { return nil }
        return Self(local: local, remote: remote)
    }
}

struct BackendSeal {
    let runtime: RuntimeID
    let endpoint: Bind
    let listener: Observation
    let stillOwned: () -> Bool

    func unchanged(matches: (Observation, RuntimeID, Bind) -> Bool = Inventory.matchesOwnedSocket) -> Bool {
        matches(listener, runtime, endpoint) && stillOwned()
    }

    func connect() -> Int32? {
        guard unchanged(), let address = SocketAddress.tcp(endpoint), let fd = address.dial() else { return nil }
        var keep = false
        defer { if !keep { close(fd) } }
        guard let tuple = SocketTuple.read(fd), tuple.remote == endpoint else { return nil }
        // TCP connect can complete before the server has accepted the socket.
        // Require the exact reverse tuple in the original process's FD table.
        let end = DispatchTime.now() + 0.4
        repeat {
            if acceptedByOwner(tuple) {
                keep = true
                return fd
            }
            usleep(10_000)
        } while DispatchTime.now() < end && RuntimeID.read(runtime.pid) == runtime
        return nil
    }

    private func acceptedByOwner(_ client: SocketTuple) -> Bool {
        let pid = runtime.pid, wanted = client.reversed
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return false }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 16)
        let used = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        for fd in fds.prefix(max(0, Int(used) / stride)) where fd.proc_fdtype == PROX_FDTYPE_SOCKET {
            var socket = socket_fdinfo()
            let size = Int32(MemoryLayout.size(ofValue: socket))
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &socket, size) == size,
                  socket.psi.soi_kind == SOCKINFO_TCP, socket.psi.soi_protocol == IPPROTO_TCP,
                  socket.psi.soi_proto.pri_tcp.tcpsi_state == TSI_S_ESTABLISHED else { continue }
            var info = socket.psi.soi_proto.pri_tcp.tcpsi_ini
            guard UInt16(truncatingIfNeeded: info.insi_lport).bigEndian == wanted.local.port,
                  UInt16(truncatingIfNeeded: info.insi_fport).bigEndian == wanted.remote.port else { continue }
            let ipv6 = wanted.local.host.contains(":")
            guard ipv6 ? info.insi_vflag & UInt8(INI_IPV6) != 0 : info.insi_vflag & UInt8(INI_IPV4) != 0 else { continue }
            let family = ipv6 ? AF_INET6 : AF_INET
            let local = ipv6 ? SocketAddress.text(family, &info.insi_laddr.ina_6) :
                SocketAddress.text(family, &info.insi_laddr.ina_46.i46a_addr4)
            let remote = ipv6 ? SocketAddress.text(family, &info.insi_faddr.ina_6) :
                SocketAddress.text(family, &info.insi_faddr.ina_46.i46a_addr4)
            guard let local, let remote else { continue }
            let observed = SocketTuple(local: Bind(host: local, port: wanted.local.port),
                                       remote: Bind(host: remote, port: wanted.remote.port))
            if client.proves(peer: observed, launch: runtime, current: RuntimeID.read(pid), sameListener: unchanged()) {
                return true
            }
        }
        return false
    }
}

struct LocalInterfaceAddress {
    let ip: String
    let name: String
    let index: UInt32
    let flags: UInt32

    static func snapshot() -> [Self]? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(first) }

        let entries = sequence(first: first, next: { $0.pointee.ifa_next })
        // Take interface indices from the AF_LINK rows of the same snapshot.
        var indices: [String: UInt32] = [:]
        for row in entries {
            let entry = row.pointee
            guard let address = entry.ifa_addr, Int32(address.pointee.sa_family) == AF_LINK else { continue }
            let link = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_dl.self)
            indices[String(cString: entry.ifa_name)] = UInt32(link.pointee.sdl_index)
        }
        return entries.compactMap { row in
            let entry = row.pointee
            guard let address = entry.ifa_addr, let ip = SocketAddress.numeric(address)?.host else { return nil }
            let name = String(cString: entry.ifa_name)
            return Self(ip: ip, name: name, index: indices[name] ?? 0, flags: entry.ifa_flags)
        }
    }
}

struct TailnetInterface: Equatable {
    let name: String
    let index: UInt32

    static func select(ipv4: String, ipv6: String, rows: [LocalInterfaceAddress]) -> Self? {
        let required = UInt32(IFF_UP | IFF_RUNNING | IFF_POINTOPOINT)
        var binding: Self?
        var foundV4 = false, foundV6 = false
        for row in rows where row.ip == ipv4 || row.ip == ipv6 {
            // Count matches before excluding any device or checking its flags.
            if row.ip == ipv4 {
                guard !foundV4 else { return nil }
                foundV4 = true
            } else {
                guard !foundV6 else { return nil }
                foundV6 = true
            }
            let suffix = row.name.utf8.dropFirst(4)
            guard row.name.hasPrefix("utun"), !suffix.isEmpty, suffix.allSatisfy({ (48...57).contains($0) }),
                  row.index != 0, row.flags & required == required, row.flags & UInt32(IFF_LOOPBACK) == 0 else { return nil }
            let current = Self(name: row.name, index: row.index)
            guard binding == nil || binding == current else { return nil }
            binding = current
        }
        guard foundV4, foundV6, let binding else { return nil }
        guard !rows.contains(where: { $0.name == binding.name && $0.ip != ipv4 && $0.ip != ipv6 &&
            TailnetValidation.address($0.ip) != nil }) else { return nil }
        return binding
    }
}

// Listener and dial addresses are constructed from numeric bytes, never DNS.
enum SocketAddress {
    case v4(sockaddr_in), v6(sockaddr_in6), unix(sockaddr_un)

    static func tcp(_ bind: Bind) -> Self? {
        guard !bind.host.utf8.contains(0), bind.port != 0 else { return nil }
        if bind.host.contains(":") {
            var address = sockaddr_in6()
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_port = bind.port.bigEndian
            guard inet_pton(AF_INET6, bind.host, &address.sin6_addr) == 1 else { return nil }
            return .v6(address)
        }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = bind.port.bigEndian
        guard inet_pton(AF_INET, bind.host, &address.sin_addr) == 1 else { return nil }
        return .v4(address)
    }

    static func reserveLoopback() throws -> (Int32, Bind) {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        let fd = try Self.v4(address).listen(on: nil)
        guard let endpoint = endpoint(fd, peer: false), endpoint.host == "127.0.0.1", endpoint.port != 0 else {
            close(fd)
            throw LaunchFailure("Cannot identify the reserved loopback port")
        }
        return (fd, endpoint)
    }

    static func socketPath(_ path: String) -> Self? {
        var address = sockaddr_un()
        guard path.hasPrefix("/"), !path.utf8.contains(0), path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        return .unix(address)
    }

    private var family: Int32 {
        switch self { case .v4: return AF_INET; case .v6: return AF_INET6; case .unix: return AF_UNIX }
    }

    private func withAddress(_ operation: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        func call<T>(_ value: T) -> Int32 {
            withUnsafePointer(to: value) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { operation($0, socklen_t(MemoryLayout<T>.size)) }
            }
        }
        switch self { case .v4(let a): return call(a); case .v6(let a): return call(a); case .unix(let a): return call(a) }
    }

    static func prepare(_ fd: Int32) -> Bool {
        fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 && fcntl(fd, F_SETFL, O_NONBLOCK) == 0 && fcntl(fd, F_SETNOSIGPIPE, 1) == 0
    }

    func listen(on interface: TailnetInterface?) throws -> Int32 {
        let fd = socket(family, SOCK_STREAM, 0)
        guard fd >= 0 else { throw LaunchFailure("Cannot create gateway socket") }
        var keep = false
        defer { if !keep { close(fd) } }
        guard Self.prepare(fd) else { throw LaunchFailure("Cannot prepare gateway socket") }
        if family == AF_INET6 {
            var one: Int32 = 1
            guard setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &one, 4) == 0 else { throw LaunchFailure("Cannot enforce IPv6-only listener") }
        }
        if let interface {
            var index = interface.index
            let (level, name) = family == AF_INET6 ? (IPPROTO_IPV6, IPV6_BOUND_IF) : (IPPROTO_IP, IP_BOUND_IF)
            guard setsockopt(fd, level, name, &index, 4) == 0 else { throw LaunchFailure("Cannot restrict listener to the tailnet interface") }
        }
        // No reuse options: refuse an occupied gateway port rather than share.
        guard withAddress({ Darwin.bind(fd, $0, $1) }) == 0, Darwin.listen(fd, 16) == 0 else {
            throw LaunchFailure("Cannot bind gateway listener (port may be in use)")
        }
        keep = true
        return fd
    }

    func dial() -> Int32? {
        let fd = socket(family, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var keep = false
        defer { if !keep { close(fd) } }
        guard Self.prepare(fd) else { return nil }
        if withAddress({ Darwin.connect(fd, $0, $1) }) != 0 {
            guard errno == EINPROGRESS else { return nil }
            var event = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            var error: Int32 = 0, length: socklen_t = 4
            guard poll(&event, 1, 400) == 1, getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0, error == 0 else { return nil }
        }
        keep = true
        return fd
    }

    static func text<T>(_ family: Int32, _ address: inout T) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        return withUnsafePointer(to: &address) {
            inet_ntop(family, $0, &buffer, socklen_t(buffer.count)) != nil ? String(cString: buffer) : nil
        }
    }

    static func endpoint(_ fd: Int32, peer: Bool) -> Bind? {
        var buffer = sockaddr_storage()
        var size = socklen_t(MemoryLayout.size(ofValue: buffer))
        return withUnsafeMutablePointer(to: &buffer) { ptr in
            let result = ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                peer ? getpeername(fd, $0, &size) : getsockname(fd, $0, &size)
            }
            return result == 0 ? numeric(ptr) : nil
        }
    }

    fileprivate static func numeric(_ address: UnsafeRawPointer) -> Bind? {
        switch Int32(address.assumingMemoryBound(to: sockaddr.self).pointee.sa_family) {
        case AF_INET:
            var value = address.load(as: sockaddr_in.self)
            return text(AF_INET, &value.sin_addr).map { Bind(host: $0, port: value.sin_port.bigEndian) }
        case AF_INET6:
            var value = address.load(as: sockaddr_in6.self)
            return text(AF_INET6, &value.sin6_addr).map { Bind(host: $0, port: value.sin6_port.bigEndian) }
        default: return nil
        }
    }
}

final class ByteRelay {
    private let source: DispatchSourceRead
    private let group = DispatchGroup()

    init(listener: Int32, allowed: @escaping () -> Bool, peer: @escaping () -> Int32?) {
        let queue = DispatchQueue(label: "llama-menu.relay.accept")
        let source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: queue)
        let capacity = DispatchSemaphore(value: 24)
        let group = self.group
        source.setEventHandler {
            // Bound accepts per event; avoid starving cancellation on a busy socket.
            for _ in 0..<24 {
                let client = accept(listener, nil, nil)
                if client < 0 { return }
                guard allowed(), SocketAddress.prepare(client), capacity.wait(timeout: .now()) == .success else {
                    close(client)
                    continue
                }
                DispatchQueue.global().async(group: group) {
                    defer { close(client); capacity.signal() }
                    guard allowed(), let upstream = peer() else { return }
                    defer { close(upstream) }
                    Self.copy(client, upstream, allowed: allowed)
                }
            }
        }
        group.enter()
        source.setCancelHandler { close(listener); group.leave() }
        self.source = source
        source.resume()
    }

    @discardableResult func stop() -> Bool {
        source.cancel()
        return group.wait(timeout: .now() + 2) == .success
    }

    // Raw duplex copy: one bounded buffer per direction with backpressure.
    // Neither request data nor a backend response is parsed here.
    private static func copy(_ lhs: Int32, _ rhs: Int32, allowed: () -> Bool) {
        struct Channel {
            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            var start = 0, end = 0
            var eof = false
        }
        var channels = [Channel(), Channel()]
        let sockets = [lhs, rhs]
        var events = sockets.map { pollfd(fd: $0, events: 0, revents: 0) }
        while allowed() {
            if channels.allSatisfy(\.eof) { return }
            for i in 0..<2 {
                let other = 1 - i
                events[i].events = 0
                if !channels[i].eof && channels[i].end == 0 { events[i].events |= Int16(POLLIN) }
                if channels[other].end != 0 { events[i].events |= Int16(POLLOUT) }
                // poll reports HUP even for events == 0. Disable inactive
                // entries so a half-closed stream cannot cause a busy loop.
                events[i].fd = events[i].events == 0 ? -1 : sockets[i]
            }
            let n = poll(&events, 2, 200)
            if n == 0 || (n < 0 && errno == EINTR) { continue }
            guard n > 0, allowed() else { return }
            for i in 0..<2 {
                let other = 1 - i
                let flags = Int32(events[i].revents), fd = events[i].fd
                if flags & (POLLERR | POLLNVAL) != 0 ||
                    (flags & POLLHUP != 0 && Int32(events[i].events) & POLLOUT != 0 && flags & POLLOUT == 0) { return }
                if flags & (POLLIN | POLLHUP) != 0, !channels[i].eof, channels[i].end == 0 {
                    let count = channels[i].buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
                    if count > 0 { channels[i].end = count }
                    else if count == 0 {
                        channels[i].eof = true
                        shutdown(sockets[other], SHUT_WR)
                    } else if errno != EAGAIN && errno != EINTR { return }
                }
                if flags & POLLOUT != 0, channels[other].end != 0 {
                    let start = channels[other].start, count = channels[other].end - start
                    let sent = channels[other].buffer.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!.advanced(by: start), count) }
                    if sent > 0 {
                        channels[other].start += sent
                        if channels[other].start == channels[other].end {
                            channels[other].start = 0; channels[other].end = 0
                        }
                    } else if sent == 0 || (errno != EAGAIN && errno != EINTR) { return }
                }
            }
        }
    }
}
