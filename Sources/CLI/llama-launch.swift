import Foundation

// One private mailbox per CLI child. Clients serialize the entire
// replacement with a directory lock. The supervisor inherits the mailbox's
// exclusive lock on stdin; the server gets /dev/null instead.
private enum State: UInt8 {
    case booting = 1, running, stop, lost = 5, check, prepared, launch, cancel

    static func valid(_ fd: Int32) -> Bool {
        var info = stat()
        return fstat(fd, &info) == 0 && info.st_uid == geteuid() && info.st_nlink == 1 &&
            info.st_mode == S_IFREG | 0o600
    }

    static func read(_ fd: Int32) throws -> State {
        var bytes: (UInt8, UInt8) = (0, 0)
        guard valid(fd), pread(fd, &bytes, 2, 0) == 1, let state = State(rawValue: bytes.0) else {
            throw LaunchFailure("Invalid server state")
        }
        return state
    }

    func write(_ fd: Int32) throws {
        var value = rawValue
        guard pwrite(fd, &value, 1, 0) == 1 else { throw LaunchFailure("Cannot update server state") }
    }
}

// Only a positive waitpid result earns a terminal record. Never interpret
// an unlocked live opcode, an old PID, or a partial write as a clean exit.
private enum Reap: String {
    case spontaneous = "reaped:exit"
    case requested = "reaped:stop"

    func record() throws {
        let count = rawValue.utf8.count
        // Keep byte zero for in-flight client requests. A late check or stop
        // cannot clobber the supervisor's terminal record.
        _ = try State.read(0)
        guard rawValue.withCString({ pwrite(0, $0, count, 1) }) == count else { throw unavailable }
    }

    static func read(_ fd: Int32) throws -> Reap {
        let length = 1 + Reap.spontaneous.rawValue.utf8.count
        var bytes = [UInt8](repeating: 0, count: length + 1)
        guard State.valid(fd), pread(fd, &bytes, length + 1, 0) == length,
              let state = State(rawValue: bytes[0]), [.running, .stop, .check].contains(state),
              let result = Reap(rawValue: String(decoding: bytes[1..<length], as: UTF8.self)),
              result != .requested || state == .stop else {
            throw unavailable
        }
        return result
    }
}

// The launch client seals successful role verification separately from the
// supervisor's RSS snapshot. The inode, runtime and endpoint bind it to this
// launch; the kernel socket generation distinguishes close/rebind by that PID.
private struct RoleSocket: Codable {
    private static let key = "com.llama-menu.role"
    let generation: UInt64
    let vflag: UInt8

    init(_ socket: Listener) {
        generation = socket.generation
        vflag = socket.vflag
    }

    func matches(_ observation: Observation) -> Bool {
        guard !observation.contested, observation.sockets.count == 1, let socket = observation.sockets.first else { return false }
        return generation == socket.generation && vflag == socket.vflag
    }

    func write(_ fd: Int32) throws {
        let data = try JSONEncoder().encode(self)
        guard data.withUnsafeBytes({ fsetxattr(fd, Self.key, $0.baseAddress, $0.count, 0, XATTR_CREATE) }) == 0 else {
            throw LaunchFailure("Cannot save verified server role")
        }
    }

    static func read(_ fd: Int32) -> Self? {
        var data = Data(count: 128)
        let count = data.withUnsafeMutableBytes { fgetxattr(fd, key, $0.baseAddress, $0.count, 0, 0) }
        guard count > 0 else { return nil }
        data.count = count
        return try? JSONDecoder().decode(Self.self, from: data)
    }
}

// A display-only snapshot on the locked inode. The control protocol never
// reads this attribute, and only the supervisor queries its own child's RSS.
private struct Snapshot: Codable {
    static let key = "com.llama-menu.status"
    let pid: pid_t
    let runtime: RuntimeID?
    let path: String
    let speculative: Bool
    // Older supervisors always planned the default bind.
    let endpoint: Bind?
    let authenticated: Bool?
    let role: ServerRole?
    var megabytes: UInt64?
    var roleSocket: RoleSocket? = nil

    private enum CodingKeys: String, CodingKey {
        case pid, runtime, path, speculative, endpoint, authenticated, role, megabytes
    }

    func sameLaunch(as other: Snapshot?) -> Bool {
        guard let other else { return false }
        return pid == other.pid && runtime == other.runtime && endpoint == other.endpoint &&
            authenticated == other.authenticated && path == other.path && speculative == other.speculative &&
            role == other.role
    }

    mutating func publish(initial: Bool) {
        var task = proc_taskinfo()
        let size = Int32(MemoryLayout.size(ofValue: task))
        let bytes = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &task, size)
        let memory = bytes == size ? task.pti_resident_size / 1_048_576 : nil
        guard initial || memory != megabytes else { return }
        megabytes = memory
        guard let data = try? JSONEncoder().encode(self) else { return }
        _ = data.withUnsafeBytes { fsetxattr(0, Self.key, $0.baseAddress, $0.count, 0, 0) }
    }

    static func read(includeProof: Bool = false) throws -> Snapshot {
        let directory = try openDirectory(create: false, exclusive: false)
        defer { close(directory) }
        let fd = openat(directory, "owner", O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw unavailable }
        defer { close(fd) }
        var snapshot = try read(fd)
        if includeProof { snapshot.roleSocket = RoleSocket.read(fd) }
        return snapshot
    }

    static func read(_ fd: Int32) throws -> Snapshot {
        var data = Data(count: 8192)
        let count = data.withUnsafeMutableBytes { fgetxattr(fd, key, $0.baseAddress, $0.count, 0, 0) }
        guard count > 0, try live(fd) == .running else { throw unavailable }
        data.count = count
        return try JSONDecoder().decode(Self.self, from: data)
    }
}

private struct SnapshotBusy: Error {}

#if PROBE_TEST
private let fixtureProbe = ProbeClient(baseURL: URL(string: ProcessInfo.processInfo.environment["PROBE_URL"]!)!)
#endif

private func requireAvailable(_ endpoint: Bind) async throws {
    let initial: Health
    #if PROBE_TEST
    if endpoint == .standard, let url = ProcessInfo.processInfo.environment["PREFLIGHT_URL"].flatMap(URL.init(string:)) {
        initial = await ProbeClient(baseURL: url).health()
    } else {
        initial = await endpoint.launchAvailability()
    }
    #else
    initial = await endpoint.launchAvailability()
    #endif
    guard initial.endpoint == .unavailable else {
        throw LaunchFailure("Endpoint \(endpoint) occupied or unavailable for inspection (\(initial.message)); not starting")
    }
}

private func report(_ command: String, environment: LaunchEnvironment) async {
    let initial = try? Snapshot.read()
    if command == "current", let initial {
        print((initial.path as NSString).lastPathComponent)
        return
    }
    let configured = Result { try environment.endpoint() }
    let target = try? configured.get()
    #if PROBE_TEST
    let inventory = await Inventory.poll(owner: initial?.runtime, target: target,
                                         transport: target == .standard ? fixtureProbe : nil)
    #else
    let inventory = await Inventory.poll(owner: initial?.runtime, target: target)
    #endif
    var path = ""
    var lines: [String] = []
    do {
        let snapshot = try Snapshot.read(includeProof: command != "current")
        path = snapshot.path
        let model = (snapshot.path as NSString).lastPathComponent
        let ram = snapshot.megabytes.map { "\($0) MB" } ?? "unavailable"
        let mode = snapshot.speculative ? "speculative decoding" : "standard"
        let owner = snapshot.runtime
        let authenticated = snapshot.authenticated == true
        let ownedRow = inventory.preferred(owner, at: snapshot.endpoint ?? .standard)
        var roleVerified = false
        if let ownedRow, ownedRow.health == .ready, snapshot.sameLaunch(as: initial) {
            if let seal = snapshot.roleSocket {
                roleVerified = snapshot.role != nil && seal.matches(ownedRow.observation)
            } else if command == "status", snapshot.authenticated == false {
                roleVerified = (try? await verifyDeferredRole(snapshot, observation: ownedRow.observation)) == true
            }
        }
        var verified = false
        if command != "current", authenticated, roleVerified,
           let owner, let endpoint = snapshot.endpoint, let ownedRow, ownedRow.health == .ready,
           let key = try? BackendKey(read: environment.readBackendKey) {
            verified = await Inventory.proveAuthentication(for: ownedRow.observation, owner: owner,
                                                           endpoint: endpoint, key: key) {
                snapshot.sameLaunch(as: try? Snapshot.read())
            } == .verified
            guard snapshot.sameLaunch(as: try? Snapshot.read()) else {
                path = ""
                throw SnapshotBusy()
            }
        }
        func status(_ row: Inventory.Row?) -> String {
            if row?.health == .ready, row != ownedRow || !roleVerified { return "role not verified" }
            if authenticated, row == ownedRow, !verified { return ProbeError.backendAuthenticationNotVerified.message }
            return authenticated && row != ownedRow ? "unknown" : row?.health?.message ?? "unknown"
        }
        if command == "current" {
            lines.append(model)
        } else {
            lines.append("CLI server (\(status(ownedRow)))\nPID: \(snapshot.pid)  RAM: \(ram)\nMode: \(mode)\nModel: \(model)")
            if let role = snapshot.role { lines.append("Role: \(role.title) (/\(role.path))") }
            if verified { lines.append("Auth: authenticated loopback backend") }
            for row in inventory.rows where row.observation.runtime == owner {
                lines.append("\(row.observation.address) — \(status(row))")
            }
            lines += inventory.externalTitles(excluding: owner)
            if let target, let fallback = inventory.fallbackTitle(at: target) { lines.append(fallback) }
        }
    } catch is SnapshotBusy {
        lines.append("CLI ownership busy (status unknown)")
    } catch {
        lines = inventory.externalTitles(excluding: nil)
        if let target, let fallback = inventory.fallbackTitle(at: target) { lines.append(fallback) }
    }
    if command != "current" || path.isEmpty, case .failure(let error) = configured {
        lines.append("Launch endpoint: \(error.localizedDescription)")
    }
    let message = lines.isEmpty ? (inventory.fallback?.endpoint == .unavailable ? "Not running" : "Endpoint status unknown") : lines.joined(separator: "\n")
    if command == "list-status" {
        FileHandle.standardOutput.write(Data((path + "\0" + message + "\0").utf8))
    } else { print(message) }
}

private func supervise(executable: String, arguments: [String], mode: BackendMode, role: ServerRole,
                       environment: LaunchEnvironment) throws {
    signal(SIGHUP, SIG_IGN)
    guard try State.read(0) == .booting else { throw LaunchFailure("Invalid launch request") }
    let plan = try LaunchCore.supervisedPlan(executable: executable, arguments: arguments, mode: mode, role: role,
                                            environment: environment)
    if mode == .authenticated {
        // A prepared supervisor holds a validated key, but cannot spawn until
        // the client has reaped the old child and published this mailbox.
        try State.prepared.write(0)
        let deadline = DispatchTime.now() + 15
        while (try? State.read(0)) == .prepared && DispatchTime.now() < deadline { usleep(25_000) }
        guard (try? State.read(0)) == .launch else { return }
    }
    let child = try OwnedChild(plan)
    var snapshot = Snapshot(pid: child.pid, runtime: RuntimeID.read(child.pid), path: plan.arguments[1],
                            speculative: plan.arguments.contains("--spec-draft-model"), endpoint: plan.endpoint,
                            authenticated: mode == .authenticated, role: plan.role)
    snapshot.publish(initial: true)
    try State.running.write(0)
    var nextSample = DispatchTime.now() + 1
    while child.running {
        if DispatchTime.now() >= nextSample {
            snapshot.publish(initial: false)
            nextSample = DispatchTime.now() + 1
        }
        if !child.stopping {
            switch try State.read(0) {
            case .stop:
                do { try child.requestStop() }
                catch where child.reaped { break }
            case .check: if child.running { try State.running.write(0) }
            default: break
            }
        }
        usleep(100_000)
    }
    guard child.reaped else { try State.lost.write(0); return }
    try (child.stopping ? Reap.requested : .spontaneous).record()
}

private let unavailable = LaunchFailure("No live CLI owner or unsafe control state")

private func live(_ fd: Int32) throws -> State {
    guard flock(fd, LOCK_EX | LOCK_NB) == -1, errno == EWOULDBLOCK else { throw unavailable }
    return try State.read(fd)
}

private func openDirectory(create: Bool, exclusive: Bool) throws -> Int32 {
    let home = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
    let directory = try CLIStateDirectory.open(home: home, create: create)
    guard flock(directory, (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB) == 0 else {
        let contended = errno == EWOULDBLOCK
        close(directory)
        if !exclusive && contended { throw SnapshotBusy() }
        throw LaunchFailure("Unsafe or busy CLI directory")
    }
    return directory
}

private func startSupervisor(_ plan: LaunchPlan, directory: Int32, name: String, quiet: Bool) throws -> FileHandle {
    let flags = O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
    let fd = openat(directory, name, flags | O_CREAT | O_EXCL | O_EXLOCK, 0o600)
    guard fd >= 0 else { throw unavailable }
    let mailbox = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var started = false
    defer { if !started { _ = unlinkat(directory, name, 0) } }
    try State.booting.write(fd)

    let owner = Process()
    owner.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    owner.arguments = ["supervise", plan.mode.rawValue, plan.role.rawValue, plan.executable] + plan.arguments
    owner.environment = ProcessInfo.processInfo.environment.filter { name, _ in
        !name.withCString(NativeServerEnvironment.excludes)
    }
    owner.standardInput = mailbox
    if quiet { owner.standardOutput = FileHandle.nullDevice; owner.standardError = FileHandle.nullDevice }
    try owner.run()
    try mailbox.close()
    let current = openat(directory, name, flags)
    guard current >= 0 else { throw unavailable }
    started = true
    return FileHandle(fileDescriptor: current, closeOnDealloc: true)
}

private func stopAndReap(_ fd: Int32) throws {
    try State.stop.write(fd)
    let deadline = DispatchTime.now() + 3
    while flock(fd, LOCK_EX | LOCK_NB) != 0 {
        guard errno == EWOULDBLOCK, DispatchTime.now() < deadline else {
            throw LaunchFailure("Stop timed out; not replacing server")
        }
        usleep(25_000)
    }
    guard try Reap.read(fd) == .requested else { throw unavailable }
}

private func confirmChildRunning(_ fd: Int32) throws {
    // Require a fresh waitpid after the probe, not a cached live byte.
    try State.check.write(fd)
    let deadline = DispatchTime.now() + 2
    while try live(fd) == .check && DispatchTime.now() < deadline { usleep(25_000) }
    guard try live(fd) == .running else { throw unavailable }
}

private func verifyDeferredRole(_ snapshot: Snapshot, observation: Observation) async throws -> Bool {
    guard let role = snapshot.role, let owner = snapshot.runtime, let endpoint = snapshot.endpoint,
          let socket = observation.sockets.first, let url = endpoint.url else { return false }
    // Serialize with replacement and other explicit status probes. Never mint
    // a new seal for a launch that already proved a different socket.
    let directory = try openDirectory(create: false, exclusive: true)
    defer { close(directory) }
    let fd = openat(directory, "owner", O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { throw unavailable }
    defer { close(fd) }
    func mayRequest() -> Bool {
        snapshot.sameLaunch(as: try? Snapshot.read(fd)) &&
            Inventory.matchesOwnedSocket(observation, owner: owner, endpoint: endpoint)
    }
    if let existing = RoleSocket.read(fd) {
        return mayRequest() && existing.matches(observation)
    }
    _ = try await ProbeClient(baseURL: url).verifyRole(role, mayRequest: mayRequest)
    try confirmChildRunning(fd)
    guard mayRequest() else { return false }
    try RoleSocket(socket).write(fd)
    return true
}

private func control(_ plan: LaunchPlan?, quiet: Bool = false, restart: Bool = false) async throws {
    let directory = try openDirectory(create: plan != nil && !restart, exclusive: true)
    defer { close(directory) }

    var prepared: FileHandle?
    defer {
        if let prepared {
            try? State.cancel.write(prepared.fileDescriptor)
            _ = unlinkat(directory, "pending", 0)
        }
    }
    func prepare(_ plan: LaunchPlan) throws {
        guard plan.mode == .authenticated, prepared == nil else { return }
        // A client interrupted before publishing could only have left an
        // unauthorized, expiring supervisor at this name.
        guard unlinkat(directory, "pending", 0) == 0 || errno == ENOENT else { throw unavailable }
        let handle = try startSupervisor(plan, directory: directory, name: "pending", quiet: quiet)
        prepared = handle
        let fd = handle.fileDescriptor
        let deadline = DispatchTime.now() + 30
        while (try? live(fd)) == .booting && DispatchTime.now() < deadline { usleep(25_000) }
        guard (try? live(fd)) == .prepared else {
            throw LaunchFailure("Cannot prepare authenticated CLI supervisor. Check access to the llama-menu backend key in Keychain.")
        }
    }

    let flags = O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
    let previous = openat(directory, "owner", flags)
    if previous >= 0 {
        defer { close(previous) }
        if flock(previous, LOCK_EX | LOCK_NB) == 0 {
            guard plan != nil, !restart else { throw unavailable }
            _ = try Reap.read(previous)
        } else {
            guard errno == EWOULDBLOCK, try State.read(previous) == .running else { throw unavailable }
            if let plan, plan.endpoint != (try Snapshot.read(previous).endpoint ?? .standard) {
                try await requireAvailable(plan.endpoint)
                guard try live(previous) == .running else { throw unavailable }
            }
            if let plan {
                try prepare(plan)
                guard try live(previous) == .running else { throw unavailable }
            }
            try stopAndReap(previous)
            print("Stopped")
        }
        guard unlinkat(directory, "owner", 0) == 0 else { throw unavailable }
    } else if errno != ENOENT || restart || plan == nil { throw unavailable }
    guard let plan else { return }
    try await requireAvailable(plan.endpoint)

    try prepare(plan)
    let handle: FileHandle
    if let staged = prepared {
        guard try live(staged.fileDescriptor) == .prepared,
              renameat(directory, "pending", directory, "owner") == 0 else { throw unavailable }
        try State.launch.write(staged.fileDescriptor)
        handle = staged
        prepared = nil
    } else {
        handle = try startSupervisor(plan, directory: directory, name: "owner", quiet: quiet)
    }
    defer { try? handle.close() }
    let current = handle.fileDescriptor
    let failure = "\(plan.role.title) verification (/\(plan.role.path)) at \(plan.endpoint)"
    func reject(_ reason: String) throws -> Never {
        // The directory lock still grants exclusive control of this mailbox,
        // even when the child has stopped listening or switched its socket.
        if let state = try? live(current), state == .running || state == .check {
            do {
                try stopAndReap(current)
                guard unlinkat(directory, "owner", 0) == 0 else { throw unavailable }
            } catch { throw LaunchFailure("\(failure): \(reason); \(error.localizedDescription)") }
        }
        throw LaunchFailure("\(failure): \(reason)")
    }
    let deadline = DispatchTime.now() + 3
    while let state = try? live(current), state == .booting || state == .launch {
        guard DispatchTime.now() < deadline else { try reject("supervisor did not start") }
        usleep(25_000)
    }
    guard (try? live(current)) == .running else { try reject(unavailable.message) }
    #if !SHELL_TEST
    let launched = try? Snapshot.read(current)
    let ownerID = launched?.runtime
    func stillOwned() -> Bool { launched?.sameLaunch(as: try? Snapshot.read(current)) == true }
    #endif
    func verify(_ probe: ProbeClient, mayRequest: () -> Bool) async throws {
        do { _ = try await probe.verifyRole(plan.role, mayRequest: mayRequest) }
        catch let error as ProbeError { try reject(error.message) }
        catch { try reject(ProbeError.invalidPayload.message) }
        do { try confirmChildRunning(current) }
        catch { try reject(unavailable.message) }
        guard mayRequest() else { try reject("owned listener changed") }
    }

    let attempts = quiet ? 20 : 15
    var health: Health?
    for attempt in 1...attempts {
        guard (try? live(current)) == .running else { try reject(unavailable.message) }
        #if SHELL_TEST
        // Script children have no sockets; the shell harness supplies their HTTP transport.
        health = await fixtureProbe.health()
        if health == .ready, plan.mode == .local {
            try await verify(fixtureProbe) { (try? live(current)) == .running }
            print("Server ready on http://\(plan.endpoint)")
            return
        }
        #else
        let inventory = await Inventory.poll(owner: ownerID, ownerOnly: true)
        let row = inventory.preferred(ownerID, at: plan.endpoint)
        health = row?.health
        if health == .ready, let ownerID, let observation = row?.observation,
           let socket = observation.sockets.first, let url = plan.endpoint.url {
            func mayRequest() -> Bool {
                stillOwned() && Inventory.matchesOwnedSocket(observation, owner: ownerID, endpoint: plan.endpoint)
            }
            if mayRequest() {
                let proof: Inventory.AuthenticationProof
                if let key = plan.credential {
                    proof = await Inventory.proveAuthentication(for: observation, owner: ownerID, endpoint: plan.endpoint,
                                                               key: key, stillOwned: stillOwned)
                } else { proof = .verified }
                switch proof {
                case .unverified: try reject(ProbeError.backendAuthenticationNotVerified.message)
                case .changed: break
                case .verified:
                    try await verify(ProbeClient(baseURL: url, bearer: plan.credential?.value), mayRequest: mayRequest)
                    do { try RoleSocket(socket).write(current) }
                    catch { try reject("cannot save verified server role") }
                    print("Server ready on http://\(plan.endpoint)")
                    return
                }
            }
        }
        #endif
        if attempt < attempts { try await Task.sleep(for: .seconds(1)) }
    }
    if plan.mode == .authenticated { try reject(ProbeError.backendAuthenticationNotVerified.message) }
    if health == nil || health == .loading {
        do { try confirmChildRunning(current) }
        catch { try reject(unavailable.message) }
        print("Server still loading (\(health?.message ?? "no listener yet"))")
        return
    }
    let detail = health == .ready ? "ownership not verified" : health?.message ?? "unknown"
    try reject("no exact owned listener became ready (\(detail))")
}

private func tailnet(_ args: [String], environment: LaunchEnvironment) throws {
    switch args.first {
    case "status" where args.count == 1, "serve-check" where args.count == 3:
        try TailnetGateway.report(args)
    case "gateway-serve", "gateway-direct":
        guard args.count == (args.first == "gateway-serve" ? 4 : 6) else { throw LaunchFailure(TailnetGateway.usage) }
        // Keep the CLI owner directory shared-locked for the entire gateway
        // lifetime. Stop/replacement cannot start until forwarding has ended.
        let directory = try openDirectory(create: false, exclusive: false)
        defer { close(directory) }
        let fd = openat(directory, "owner", O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw unavailable }
        let mailbox = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let snapshot = try Snapshot.read(fd)
        guard snapshot.authenticated == true, let runtime = snapshot.runtime, runtime.pid == snapshot.pid,
              let endpoint = snapshot.endpoint, endpoint.port != 0,
              (try? Bind.loopbackHost(endpoint.host, setting: "Backend host")) == endpoint.host,
              let listener = Inventory.unique(Inventory.Snapshot.capture(owner: runtime).observations).first(where: {
                  $0.runtime == runtime && $0.isBound(to: endpoint) && $0.sockets.count == 1
              }) else { throw LaunchFailure("An authenticated CLI-owned loopback backend with a unique listener is required") }
        let seal = BackendSeal(runtime: runtime, endpoint: endpoint, listener: listener) {
            snapshot.sameLaunch(as: try? Snapshot.read(mailbox.fileDescriptor))
        }
        try TailnetGateway.run(args, seal: seal, stateDirectory: directory, readKey: environment.readBackendKey)
    default:
        throw LaunchFailure(TailnetGateway.usage)
    }
}

#if !AUTH_TEST
@main
#endif
struct LaunchHelper {
    static func main() async { await run(environment: LaunchEnvironment()) }

    // Keep the synchronous supervisor entry on the main thread. A cooperative
    // executor thread can block SIGTERM, a mask the spawned server inherits.
    @MainActor static func run(environment: LaunchEnvironment) async {
        let args = Array(CommandLine.arguments.dropFirst())
        do {
            switch args.first {
            case "model-dir" where args.count == 1:
                FileHandle.standardOutput.write(Data((environment.modelsDirectory + "\0").utf8))
            case "server-bin" where args.count == 1:
                FileHandle.standardOutput.write(Data((try environment.serverExecutable() + "\0").utf8))
            case "supervise" where args.count >= 4:
                guard let mode = BackendMode(rawValue: args[1]), let role = ServerRole(rawValue: args[2]) else {
                    throw LaunchFailure("Invalid supervisor mode or role")
                }
                try supervise(executable: args[3], arguments: Array(args.dropFirst(4)), mode: mode, role: role,
                              environment: environment)
            case "status", "current", "list-status": await report(args[0], environment: environment)
            case "tailnet": try tailnet(Array(args.dropFirst()), environment: environment)
            case "stop": try await control(nil)
            case "start", "restart":
                let draft = args.dropFirst().first == "spec" ? LaunchCore.defaultDraft : nil
                let plan = try LaunchCore.plan(.llama, model: LaunchCore.defaultModel, draft: draft, environment: environment)
                if plan.role == .embeddings {
                    print("Starting embeddings...")
                } else if let draft {
                    print("Starting WITH speculative decoding...\n  Main:  \(LaunchCore.defaultModel)\n  Draft: \(draft)")
                } else {
                    print("Starting (no speculative decoding)...")
                }
                try await control(plan, restart: args.first == "restart")
            case "models-serve" where args.count == 2:
                let plan = try LaunchCore.plan(.modelsServe, model: args[1], environment: environment)
                print("Serving: \(args[1])")
                try await control(plan, quiet: true)
            default: throw LaunchFailure("Invalid launch command")
            }
        } catch {
            FileHandle.standardError.write(Data("llama-launch: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}
