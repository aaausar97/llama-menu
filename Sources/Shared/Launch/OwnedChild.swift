import Foundation

// Confined to one caller (the menu's main thread or the supervisor loop).
// Never hand this PID to Foundation.Process or a second waiter. With normal
// SIGCHLD semantics an exit between waitpid and kill leaves a zombie, not a
// reusable PID. Even an unexpected wait error permanently revokes authority.
final class OwnedChild {
    private(set) var pid: pid_t = 0
    private(set) var reaped = false
    private(set) var stopping = false
    private var capture: ChildLogCapture?

    init(_ plan: LaunchPlan, log: ServerLogHistory? = nil) throws {
        var action = sigaction()
        guard sigaction(SIGCHLD, nil, &action) == 0,
              action.__sigaction_u.__sa_handler == nil, action.sa_flags & SA_NOCLDWAIT == 0 else {
            throw LaunchFailure("Cannot exclusively wait for server")
        }
        var argv = ([plan.executable] + plan.arguments).map { strdup($0) }
        defer { argv.forEach { free($0) } }
        guard !argv.contains(nil) else { throw LaunchFailure("Cannot allocate server arguments") }
        argv.append(nil)
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw LaunchFailure("Cannot prepare server") }
        defer { posix_spawn_file_actions_destroy(&actions) }
        let pipes = try log.map { _ in
            [try ChildLogPipe(to: STDOUT_FILENO, actions: &actions),
             try ChildLogPipe(to: STDERR_FILENO, actions: &actions)]
        }
        var environment: [UnsafeMutablePointer<CChar>?] = []
        var entry = environ
        while let value = entry.pointee {
            if !NativeServerEnvironment.excludes(value) { environment.append(value) }
            entry += 1
        }
        var keyEntry: UnsafeMutablePointer<CChar>?
        defer {
            if let keyEntry {
                memset_s(keyEntry, strlen(keyEntry), 0, strlen(keyEntry))
                free(keyEntry)
            }
        }
        if let key = plan.credential {
            if pipes == nil {
                guard posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0) == 0,
                      posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0 else {
                    throw LaunchFailure("Cannot prepare authenticated server")
                }
            }
            guard let injected = strdup("LLAMA_API_KEY=" + key.value) else {
                throw LaunchFailure("Cannot prepare authenticated server")
            }
            keyEntry = injected
            environment.append(injected)
        }
        environment.append(nil)
        guard posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn(&pid, plan.executable, &actions, nil, &argv, &environment) == 0, pid > 0 else {
            throw LaunchFailure("Cannot spawn \(plan.executable)")
        }
        if let log, let pipes {
            log.append(.started)
            capture = ChildLogCapture(pipes, history: log)
        }
    }

    var running: Bool {
        guard pid > 0 else { return false }
        var status: Int32 = 0
        var result: pid_t
        repeat { result = waitpid(pid, &status, WNOHANG) } while result == -1 && errno == EINTR
        if result == 0 { return true }
        reaped = result == pid && (status & 0x7f) != 0x7f
        pid = 0
        capture?.finish(reaped ? (stopping ? .stopped : .exited) : .ownershipLost)
        capture = nil
        return false
    }

    func requestStop() throws {
        guard !stopping, running, kill(pid, SIGTERM) == 0 else { throw LaunchFailure("Cannot stop owned server") }
        stopping = true
        capture?.history.append(.stopping)
    }
}

// Only the GUI supplies a history. The ring holds categories, never child
// bytes. Copy the bounded ring under the lock; render text outside it.
final class ServerLogHistory: @unchecked Sendable {
    enum Event: String {
        case started = "Server process started."
        case stopping = "Stop requested."
        case stopped = "Server stopped."
        case exited = "Server process exited."
        case ownershipLost = "Server process ownership lost."
        case loading = "Model loading started."
        case loaded = "Model loaded."
        case loadFailed = "Model loading failed."
        case allocationFailed = "Memory allocation failed."
        case loop = "Server loop starting."
        case cleanup = "Server cleanup started."
    }

    let id = UUID()
    // requestStop logs synchronously; allow that one reentrant append.
    private let lock = NSRecursiveLock()
    private var startupEnded = false
    private var startupFailure: Event?
    private var exited = false
    private var onDrain: (@Sendable (Event) -> Void)?

    // The child may have exited before the first poll. Join its bounded
    // asynchronous tail without blocking waitpid or the main thread.
    func afterExit(_ callback: @escaping @Sendable (Event) -> Void) {
        lock.withLock {
            if exited {
                if let startupFailure { callback(startupFailure) }
            } else { onDrain = callback }
        }
    }

    func whileStarting(_ body: () throws -> Void) rethrows {
        try lock.withLock { if !startupEnded { try body() } }
    }
    private var ring = [Event](repeating: .started, count: 128)
    private var next = 0
    private var count = 0

    func append(_ event: Event) {
        lock.withLock {
            switch event {
            case .started, .loading, .allocationFailed: break
            default: startupEnded = true
            }
            if event == .allocationFailed || (event == .loadFailed && startupFailure == nil) {
                startupFailure = event
            }
            if event == .exited {
                exited = true
                if let startupFailure { onDrain?(startupFailure) }
                onDrain = nil
            }
            ring[next] = event
            next = (next + 1) % ring.count
            count = min(count + 1, ring.count)
        }
    }

    func snapshot() -> String {
        let events = lock.withLock {
            let start = (next + ring.count - count) % ring.count
            return (0..<count).map { ring[(start + $0) % ring.count] }
        }
        return events.map(\.rawValue).joined(separator: "\n")
    }
}

private final class ChildLogPipe {
    private var reader: Int32
    private var writer: Int32

    init(to destination: Int32, actions: inout posix_spawn_file_actions_t?) throws {
        let failure = LaunchFailure("Cannot prepare server log capture")
        var pair: [Int32] = [-1, -1]
        guard pipe(&pair) == 0 else { throw failure }
        // Own the pair locally until setup succeeds; throwing initializers
        // must also close descriptors. Never alias the child's stdio fds.
        var installed = false
        defer { if !installed { pair.forEach { if $0 >= 0 { close($0) } } } }
        for i in pair.indices {
            if pair[i] <= STDERR_FILENO {
                let moved = fcntl(pair[i], F_DUPFD_CLOEXEC, STDERR_FILENO + 1)
                guard moved >= 0 else { throw failure }
                close(pair[i])
                pair[i] = moved
            } else {
                guard fcntl(pair[i], F_SETFD, FD_CLOEXEC) == 0 else { throw failure }
            }
        }
        // The child gets ordinary blocking writes. Only our reader is nonblocking.
        guard fcntl(pair[0], F_SETFL, O_NONBLOCK) == 0,
              posix_spawn_file_actions_adddup2(&actions, pair[1], destination) == 0,
              posix_spawn_file_actions_addclose(&actions, pair[0]) == 0,
              posix_spawn_file_actions_addclose(&actions, pair[1]) == 0 else { throw failure }
        reader = pair[0]
        writer = pair[1]
        installed = true
    }

    func takeReader() -> Int32 {
        close(writer)
        writer = -1
        defer { reader = -1 }
        return reader
    }

    deinit {
        if reader >= 0 { close(reader) }
        if writer >= 0 { close(writer) }
    }
}

private final class ChildLogCapture: @unchecked Sendable {
    // One fixed read per source delivery. Dispatch coalesces readiness;
    // no read-until-empty loop or queued chunks on a continuously full pipe.
    private final class Stream {
        private static let signatures: [([UInt8], ServerLogHistory.Event)] = [
            (Array("libc++abi: terminating due to uncaught exception of type std::bad_alloc: std::bad_alloc".utf8), .allocationFailed),
            (Array("main: loading model".utf8), .loading),
            (Array("main: model loaded".utf8), .loaded),
            (Array("main: exiting due to model loading error".utf8), .loadFailed),
            (Array("main: starting the main loop...".utf8), .loop),
            (Array("main: cleaning up before exit...".utf8), .cleanup),
        ]
        private static let all = (1 << signatures.count) - 1
        private var possible = Stream.all
        private var offset = 0
        private let fd: Int32
        let source: DispatchSourceRead

        init(fd: Int32, queue: DispatchQueue) {
            self.fd = fd
            source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            // Only close after Dispatch relinquishes the fd. A pending event
            // won't read a recycled descriptor.
            source.setCancelHandler { close(fd) }
        }

        func readOnce(into history: ServerLogHistory) -> Bool {
            guard !source.isCancelled else { return false }
            return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 4096) { bytes in
                let n = read(fd, bytes.baseAddress!, bytes.count)
                if n <= 0 {
                    if n < 0 && errno == EINTR { return true }
                    if n == 0 || errno != EAGAIN { source.cancel() }
                    return false
                }
                defer { _ = memset_s(bytes.baseAddress!, n, 0, n) }
                for byte in bytes.prefix(n) {
                    if byte == 0x0a {
                        while possible != 0 {
                            let i = possible.trailingZeroBitCount
                            let (signature, event) = Self.signatures[i]
                            if offset == signature.count { history.append(event); break }
                            possible &= ~(1 << i)
                        }
                        possible = Self.all
                        offset = 0
                    } else if possible != 0 {
                        var candidates = possible
                        while candidates != 0 {
                            let i = candidates.trailingZeroBitCount
                            let bit = 1 << i
                            let signature = Self.signatures[i].0
                            if offset >= signature.count || byte != signature[offset] { possible &= ~bit }
                            candidates &= ~bit
                        }
                        // Once a record cannot match (including overlong ones),
                        // discard through LF. No raw line or unbounded counter.
                        offset += 1
                    }
                }
                return true
            }
        }
    }

    let history: ServerLogHistory
    private let queue: DispatchQueue
    private let streams: [Stream]

    init(_ pipes: [ChildLogPipe], history: ServerLogHistory) {
        let queue = DispatchQueue(label: "llama-menu.server-log", qos: .utility)
        self.queue = queue
        self.history = history
        streams = pipes.map { Stream(fd: $0.takeReader(), queue: queue) }
        for stream in streams {
            stream.source.setEventHandler { [weak stream] in _ = stream?.readOnce(into: history) }
            stream.source.activate()
        }
    }

    func finish(_ event: ServerLogHistory.Event) {
        // Reaping never waits on output. Preserve a bounded tail (even if a
        // descendant still holds a writer), then permanently seal this capture.
        queue.async { [self] in
            for stream in streams {
                for _ in 0..<16 { if !stream.readOnce(into: history) { break } }
                stream.source.cancel()
            }
            history.append(event)
        }
    }

    deinit { streams.forEach { $0.source.cancel() } }
}
