import Foundation

// The menu reads only this display protocol, never the CLI ownership mailbox.
struct GatewayAssociation: Equatable, Codable {
    let producer: RuntimeID
    let epoch: UUID
    let url: String
    let modelID: String?
}

enum GatewayPublication {
    static let leaseNanoseconds: UInt64 = 2_000_000_000
    private static let directoryName = "gateways"
    private static let maxEntries = 64
    private static let maxPruned = 8
    private static let maxBytes = 4096

    static func uptime() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    static func apiURL(host: String, port: UInt16) -> String {
        let authority = host.contains(":") ? "[\(host)]" : host
        return "https://\(authority)\(port == 443 ? "" : ":\(port)")/v1"
    }

    private static func validURL(_ text: String) -> Bool {
        guard let parts = URLComponents(string: text), let encoded = parts.percentEncodedHost,
              let port = UInt16(exactly: parts.port ?? 443), port != 0 else { return false }
        let host = encoded.hasPrefix("[") && encoded.hasSuffix("]") ? String(encoded.dropFirst().dropLast()) : encoded
        let dns = TailnetValidation.fqdn(host) == host && host.split(separator: ".").last?.utf8.contains(where: {
            (97...122).contains($0)
        }) == true
        guard dns || TailnetValidation.address(host) == host else { return false }
        let canonical = apiURL(host: host, port: port)
        // A byte-for-byte comparison also rejects escaped hosts, userinfo, query,
        // fragment, alternative port syntax, and every path other than /v1.
        return text == canonical || text == String(canonical.dropLast(3))
    }

    static func modelID(_ value: String?) -> String? {
        guard let value, value.utf8.count <= 512,
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        // A local filesystem model path is not a portable advertised ID.
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/"), !trimmed.hasPrefix("~/"),
              !trimmed.hasPrefix("./"), !trimmed.hasPrefix("../"), !trimmed.contains("://") else { return nil }
        return value
    }

    private struct Record: Codable {
        let backend: RuntimeID
        let bind: Bind
        let generation: UInt64
        let expires: UInt64
        let association: GatewayAssociation

        func fresh(at now: UInt64) -> Bool {
            expires > now && expires - now <= GatewayPublication.leaseNanoseconds
        }
    }

    private static func openRegistry(_ parent: Int32, create: Bool) -> Int32? {
        if create && mkdirat(parent, directoryName, 0o700) != 0 && errno != EEXIST { return nil }
        let fd = openat(parent, directoryName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode == S_IFDIR | 0o700 else {
            close(fd)
            return nil
        }
        return fd
    }

    private static func entryName(_ entry: UnsafeMutablePointer<dirent>) -> String {
        withUnsafeBytes(of: &entry.pointee.d_name) {
            String(cString: $0.baseAddress!.assumingMemoryBound(to: CChar.self))
        }
    }

    private static func namedPID(_ name: String) -> pid_t? {
        guard let pid = pid_t(name), pid > 0, String(pid) == name else { return nil }
        return pid
    }

    private static func openRecord(_ directory: Int32, _ name: String) -> Int32 {
        openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    }

    private static func validFile(_ info: stat) -> Bool {
        info.st_mode == S_IFREG | 0o600 && info.st_nlink == 1 &&
            info.st_uid == geteuid() && (1...Int64(maxBytes)).contains(info.st_size)
    }

    private static func validIdentity(_ id: RuntimeID) -> Bool {
        id.pid > 0 && id.seconds > 0 && id.micros < 1_000_000
    }

    private static func readRecord(_ fd: Int32, pid: pid_t) -> Record? {
        var info = stat()
        guard fstat(fd, &info) == 0, validFile(info) else { return nil }
        var bytes = Data(count: Int(info.st_size) + 1)
        let count = bytes.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, 0) }
        guard count == Int(info.st_size) else { return nil }
        bytes.count = count
        guard let record = try? JSONDecoder().decode(Record.self, from: bytes),
              record.association.producer.pid == pid, validIdentity(record.association.producer),
              validIdentity(record.backend), record.expires > 0, record.bind.port != 0,
              (try? Bind.loopbackHost(record.bind.host, setting: "Backend host")) == record.bind.host,
              validURL(record.association.url), modelID(record.association.modelID) == record.association.modelID else { return nil }
        return record
    }

    private static func stillNamed(_ directory: Int32, _ name: String, fd: Int32) -> Bool {
        // Keep the original inode open so replacing it cannot recycle its number.
        var original = stat(), current = stat()
        return fstat(fd, &original) == 0 &&
            fstatat(directory, name, &current, AT_SYMLINK_NOFOLLOW) == 0 && validFile(current) &&
            original.st_dev == current.st_dev && original.st_ino == current.st_ino
    }

    private static func producerGone(_ producer: RuntimeID) -> Bool {
        if let current = RuntimeID.read(producer.pid) { return current != producer }
        // An unreadable identity (including a permission failure) is not proof.
        return kill(producer.pid, 0) == -1 && errno == ESRCH
    }

    private static func prune(_ directory: Int32, producerGone: (RuntimeID) -> Bool) {
        // The caller holds the nonblocking writer lock. Use a separate directory
        // stream so closing it cannot drop that lock or consume the writer fd.
        let scan = openat(directory, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard scan >= 0 else { return }
        guard let stream = fdopendir(scan) else { close(scan); return }
        defer { closedir(stream) }
        var pruned = 0
        for _ in 0..<maxEntries {
            guard let entry = readdir(stream) else { return }
            let name = entryName(entry)
            guard let pid = namedPID(name) else { continue }
            let fd = openRecord(directory, name)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            guard let record = readRecord(fd, pid: pid), producerGone(record.association.producer),
                  stillNamed(directory, name, fd: fd), unlinkat(directory, name, 0) == 0 else { continue }
            pruned += 1
            if pruned == maxPruned { return }
        }
    }

    static func association(for source: Observation, home: String, now: () -> UInt64 = uptime,
                            live: (pid_t) -> RuntimeID? = RuntimeID.readLive) -> GatewayAssociation? {
        guard !source.contested, let bind = source.destination, bind.port != 0,
              (try? Bind.loopbackHost(bind.host, setting: "Backend host")) == bind.host,
              source.sockets.count == 1, let listener = source.sockets.first, listener.bind == bind,
              let parent = try? CLIStateDirectory.open(home: home, create: false) else { return nil }
        defer { close(parent) }
        guard let directory = openRegistry(parent, create: false) else { return nil }
        // Serialize the bounded view with publications and pruning. Revocation
        // does not take this lock, so recheck the matched inode before returning.
        guard flock(directory, LOCK_SH | LOCK_NB) == 0, let stream = fdopendir(directory) else {
            close(directory)
            return nil
        }
        defer { closedir(stream) }
        let start = now()
        var match: (record: Record, name: String, fd: Int32)?
        defer { if let match { close(match.fd) } }
        for index in 0...maxEntries {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0, let match,
                      live(match.record.association.producer.pid) == match.record.association.producer,
                      match.record.fresh(at: now()), stillNamed(directory, match.name, fd: match.fd) else { return nil }
                return match.record.association
            }
            guard index < maxEntries else { return nil }
            let name = entryName(entry)
            guard let pid = namedPID(name) else { continue }
            var fd = openRecord(directory, name)
            guard fd >= 0 else { continue }
            defer { if fd >= 0 { close(fd) } }
            guard let record = readRecord(fd, pid: pid), record.backend == source.runtime,
                  record.bind == bind, record.generation == listener.generation, record.fresh(at: start),
                  live(pid) == record.association.producer else { continue }
            guard match == nil else { return nil }
            match = (record, name, fd)
            fd = -1
        }
        return nil
    }

    final class Writer {
        private let directory: Int32
        private let producer: RuntimeID
        private let name: String
        private let temporary: String
        private let lock = NSLock()
        private var previous: (record: Record, fd: Int32)?
        private var stopped = false

        init?(directory parent: Int32, producer: RuntimeID? = RuntimeID.readLive(getpid()),
              producerGone: (RuntimeID) -> Bool = GatewayPublication.producerGone) {
            guard let producer, GatewayPublication.validIdentity(producer),
                  let directory = GatewayPublication.openRegistry(parent, create: true) else { return nil }
            self.directory = directory
            self.producer = producer
            name = String(producer.pid)
            temporary = ".\(producer.pid).tmp"
            if flock(directory, LOCK_EX | LOCK_NB) == 0 {
                GatewayPublication.prune(directory, producerGone: producerGone)
                _ = flock(directory, LOCK_UN)
            }
        }

        func publish(backend: Observation, url: String, modelID: String?, expires: UInt64, now: UInt64,
                     forwarding: () -> Bool) {
            lock.withLock {
                guard !stopped, backend.sockets.count == 1, let socket = backend.sockets.first,
                      backend.isBound(to: socket.bind), GatewayPublication.validURL(url),
                      GatewayPublication.modelID(modelID) == modelID,
                      flock(directory, LOCK_EX | LOCK_NB) == 0 else { return }
                defer { _ = flock(directory, LOCK_UN) }
                let epoch = previous.flatMap { $0.record.fresh(at: now) ? $0.record.association.epoch : nil } ?? UUID()
                let record = Record(backend: backend.runtime, bind: socket.bind, generation: socket.generation,
                                    expires: expires, association: .init(producer: producer, epoch: epoch, url: url, modelID: modelID))
                guard record.fresh(at: now), let data = try? JSONEncoder().encode(record),
                      data.count <= GatewayPublication.maxBytes else { return }
                _ = unlinkat(directory, temporary, 0)
                let fd = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard fd >= 0 else { return }
                var published = false
                defer {
                    if !published { close(fd); _ = unlinkat(directory, temporary, 0) }
                }
                guard fchmod(fd, 0o600) == 0,
                      data.withUnsafeBytes({ Darwin.write(fd, $0.baseAddress, $0.count) }) == data.count,
                      forwarding(), renameat(directory, temporary, directory, name) == 0 else { return }
                if let previous { close(previous.fd) }
                previous = (record, fd)
                published = true
            }
        }

        func stop() {
            lock.withLock {
                guard !stopped else { return }
                stopped = true
                guard let previous else { return }
                self.previous = nil
                defer { close(previous.fd) }
                // One foreground writer owns this live PID's slot. Peers can
                // neither publish to it nor prune it while this producer lives.
                // Unlink atomically without waiting for any peer registry lock.
                if GatewayPublication.stillNamed(directory, name, fd: previous.fd) {
                    _ = unlinkat(directory, name, 0)
                }
            }
        }

        deinit { stop(); close(directory) }
    }
}
