import Foundation

// Display identity only. Neither a PID nor a successful probe confers control.
struct RuntimeID: Hashable, Codable, Sendable {
    let pid: pid_t
    let seconds: UInt64
    let micros: UInt64

    static func read(_ pid: pid_t) -> Self? { read(pid, requireLive: false) }
    static func readLive(_ pid: pid_t) -> Self? { read(pid, requireLive: true) }

    private static func read(_ pid: pid_t, requireLive: Bool) -> Self? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        // Darwin's SZOMB is a PID awaiting collection, not a live producer.
        guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_uid == geteuid(), !requireLive || info.pbi_status != 5 else { return nil }
        return Self(pid: pid, seconds: info.pbi_start_tvsec, micros: info.pbi_start_tvusec)
    }
}

extension Bind {
    var destination: Bind {
        switch host {
        case "0.0.0.0": return Bind(host: "127.0.0.1", port: port)
        case "::": return Bind(host: "::1", port: port)
        default: return self
        }
    }
    func overlaps(_ other: Bind) -> Bool {
        guard port == other.port else { return false }
        if host == other.host { return true }
        guard host.contains(":") == other.host.contains(":") else { return false }
        return host == "0.0.0.0" || host == "::" || other.host == "0.0.0.0" || other.host == "::"
    }

    // Explicit GUI binds do not use the loopback projection for wildcards.
    var directURL: URL? {
        guard port != 0, (try? LocalBindAddress(host, setting: "Host")) != nil else { return nil }
        return URL(string: "http://\(self)")
    }

    var url: URL? {
        let target = destination
        if target.host != "::1" {
            var address = in_addr()
            guard target.host.hasPrefix("127."), inet_pton(AF_INET, target.host, &address) == 1 else { return nil }
        }
        guard target.port != 0 else { return nil }
        return URL(string: "http://\(target)")
    }
}

struct Listener: Hashable, Sendable {
    let bind: Bind
    let generation: UInt64
    var vflag: UInt8 = 0

    // Coverage is collision evidence, not another probe destination.
    private var ipv4: Bind? {
        if !bind.host.contains(":") { return bind }
        let both = UInt8(INI_IPV4 | INI_IPV6)
        if bind.host == "::", vflag & both == both {
            return Bind(host: "0.0.0.0", port: bind.port)
        }
        // inet_ntop renders mapped addresses with a dotted IPv4 suffix.
        if bind.host.hasPrefix("::ffff:"), bind.host.contains(".") {
            return Bind(host: String(bind.host.dropFirst("::ffff:".count)), port: bind.port)
        }
        return nil
    }

    func overlaps(_ other: Listener) -> Bool {
        guard bind.port == other.bind.port else { return false }
        let lhs = ipv4, rhs = other.ipv4
        if let lhs, let rhs { return lhs.overlaps(rhs) }
        // Mapped addresses cover IPv4 only, unlike a dual-stack wildcard.
        guard lhs == nil || bind.host == "::", rhs == nil || other.bind.host == "::" else { return false }
        return bind.overlaps(other.bind)
    }

    func claims(_ target: Bind) -> Bool {
        overlaps(Listener(bind: target, generation: 0))
    }

    static func read(_ pid: pid_t, _ fd: Int32) -> Self? {
        var socket = socket_fdinfo()
        let size = Int32(MemoryLayout.size(ofValue: socket))
        guard proc_pidfdinfo(pid, fd, PROC_PIDFDSOCKETINFO, &socket, size) == size else { return nil }
        let info = socket.psi
        guard info.soi_kind == SOCKINFO_TCP, info.soi_protocol == IPPROTO_TCP,
              info.soi_proto.pri_tcp.tcpsi_state == TSI_S_LISTEN else { return nil }
        var ip = info.soi_proto.pri_tcp.tcpsi_ini
        var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let length = socklen_t(text.count)
        // Darwin exports mapped IPv4 listeners as AF_INET6 but strips the ::ffff: prefix.
        let families = UInt8(INI_IPV4 | INI_IPV6)
        let family = info.soi_family == AF_INET6 && ip.insi_vflag & families == UInt8(INI_IPV4)
            ? AF_INET : info.soi_family
        switch family {
        case AF_INET:
            guard inet_ntop(AF_INET, &ip.insi_laddr.ina_46.i46a_addr4, &text, length) != nil else { return nil }
        case AF_INET6:
            guard inet_ntop(AF_INET6, &ip.insi_laddr.ina_6, &text, length) != nil else { return nil }
        default: return nil
        }
        let port = UInt16(bigEndian: UInt16(truncatingIfNeeded: ip.insi_lport))
        return Self(bind: Bind(host: String(cString: text), port: port), generation: ip.insi_gencnt, vflag: ip.insi_vflag)
    }

    static func all(_ pid: pid_t) -> [Self] {
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else { return [] }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / stride + 16)
        let used = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        return fds.prefix(max(0, Int(used) / stride)).compactMap {
            $0.proc_fdtype == PROX_FDTYPE_SOCKET ? read(pid, $0.proc_fd) : nil
        }
    }
}

struct Observation: Hashable, Sendable {
    let runtime: RuntimeID
    let destination: Bind?
    let sockets: Set<Listener>
    var contested = false
    func claims(_ target: Bind) -> Bool { sockets.contains { $0.claims(target) } }
    func isBound(to target: Bind?) -> Bool {
        guard let target, destination == target, !sockets.isEmpty else { return false }
        return sockets.allSatisfy { $0.bind == target }
    }
    func probeURL(owner: RuntimeID?, ownedEndpoint: Bind?) -> URL? {
        if runtime == owner, let ownedEndpoint {
            return isBound(to: ownedEndpoint) ? ownedEndpoint.directURL : nil
        }
        return destination?.url
    }

    var address: String {
        guard let destination else { return "no observed listener" }
        return sockets.first(where: { $0.bind != destination })?.bind.description ?? destination.description
    }
}

struct Inventory: Sendable {
    struct Row: Equatable, Sendable {
        let observation: Observation
        let health: Health?
        var title: String {
            "PID: \(observation.runtime.pid)  \(observation.address) — \(health?.message ?? "unknown")"
        }
        var externalTitle: String { "External (read-only)  \(title)" }
    }
    var rows: [Row] = []
    var fallback: Health?

    func preferred(_ owner: RuntimeID?, at endpoint: Bind? = nil) -> Row? {
        let owned = rows.lazy.filter { $0.observation.runtime == owner && (endpoint == nil || $0.observation.isBound(to: endpoint)) }
        return owned.first { $0.health == .ready } ?? owned.first { $0.health != nil } ?? owned.first
    }

    func externalTitles(excluding owner: RuntimeID?) -> [String] {
        rows.compactMap { $0.observation.runtime == owner ? nil : $0.externalTitle }
    }

    func fallbackTitle(at target: Bind) -> String? {
        guard let fallback, fallback.endpoint != .unavailable else { return nil }
        let status = fallback.endpoint == .uncertain ? "status unknown" : "occupied"
        let detail = fallback == .ready ? "" : ": \(fallback.message)"
        return "Endpoint \(target) \(status) (external/unverified, read-only)\(detail)"
    }

    struct Snapshot {
        private(set) var processes: [RuntimeID: Set<Listener>] = [:]
        private var collisions: Set<Bind> = []
        mutating func add(_ runtime: RuntimeID, _ listeners: [Listener]) {
            processes[runtime, default: []].formUnion(listeners)
        }
        var observations: [Observation] {
            processes.flatMap { runtime, listeners -> [Observation] in
                if listeners.isEmpty { return [Observation(runtime: runtime, destination: nil, sockets: [])] }
                return Dictionary(grouping: listeners, by: { $0.bind.destination }).map {
                    Observation(runtime: runtime, destination: $0.key, sockets: Set($0.value),
                                contested: collisions.contains($0.key))
                }
            }.sorted {
                if $0.runtime.pid != $1.runtime.pid { return $0.runtime.pid < $1.runtime.pid }
                return $0.address < $1.address
            }
        }

        static func capture(owner: RuntimeID?) -> Self {
            var result = Self()
            let bytes = proc_listpids(UInt32(PROC_UID_ONLY), geteuid(), nil, 0)
            let stride = MemoryLayout<pid_t>.stride
            var pids = [pid_t](repeating: 0, count: max(0, Int(bytes) / stride) + 64)
            let used = pids.withUnsafeMutableBytes {
                proc_listpids(UInt32(PROC_UID_ONLY), geteuid(), $0.baseAddress, Int32($0.count))
            }
            // PROC_PIDPATHINFO_MAXSIZE is a compound macro unavailable to Swift.
            var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
            #if PROBE_TEST
            let allowed = ProcessInfo.processInfo.environment["FIXTURE_PIDS"]?.split(separator: ",").compactMap { pid_t($0) }
            #endif
            var others: [RuntimeID] = []
            for pid in pids.prefix(max(0, Int(used) / stride)) where pid > 0 {
                #if PROBE_TEST
                guard allowed?.contains(pid) == true || pid == owner?.pid else { continue }
                #endif
                guard let id = RuntimeID.read(pid) else { continue }
                guard id == owner || (proc_pidpath(pid, &path, UInt32(path.count)) > 0 &&
                                      String(cString: path).hasSuffix("/llama-server")) else {
                    others.append(id)
                    continue
                }
                let listeners = Listener.all(pid)
                if RuntimeID.read(pid) == id { result.add(id, listeners) }
            }

            // Other executables can answer a shared socket, but never become rows.
            let candidates = result.processes.flatMap { id, listeners in
                listeners.filter { $0.bind.url != nil || (id == owner && $0.bind.directURL != nil) }
            }
            guard !candidates.isEmpty else { return result }
            for id in others {
                let listeners = Listener.all(id.pid)
                guard !listeners.isEmpty, RuntimeID.read(id.pid) == id else { continue }
                for candidate in candidates where listeners.contains(where: candidate.overlaps) {
                    result.collisions.insert(candidate.bind.destination)
                }
            }
            return result
        }
    }

    // Only a unique, unchanged socket set may carry a sample across an await.
    static func unique(_ rows: [Observation], owner: RuntimeID? = nil, ownedEndpoint: Bind? = nil) -> Set<Observation> {
        let groups = Dictionary(grouping: rows, by: { $0.destination?.port })
        return Set(rows.filter { row in
            guard !row.contested, let target = row.destination,
                  row.probeURL(owner: owner, ownedEndpoint: ownedEndpoint) != nil else { return false }
            let explicitOwner = row.runtime == owner && ownedEndpoint != nil
            return !groups[target.port, default: []].contains { other in
                (other.runtime != row.runtime || (explicitOwner && other != row)) && other.sockets.contains { socket in
                    row.sockets.contains(where: socket.overlaps)
                }
            }
        })
    }

    static func reconcile(_ samples: [Observation: Health], current: [Observation],
                          fallback: Health? = nil, target: Bind? = .standard,
                          owner: RuntimeID? = nil, ownedEndpoint: Bind? = nil) -> Inventory {
        let eligible = unique(current, owner: owner, ownedEndpoint: ownedEndpoint)
        let rows = current.map { Row(observation: $0, health: eligible.contains($0) ? samples[$0] : nil) }
        let claimed = target.map { endpoint in current.contains { $0.claims(endpoint) } } ?? false
        return Inventory(rows: rows, fallback: claimed ? nil : fallback)
    }

    // The GUI retains exclusive waitpid authority throughout the poll. Resolve
    // its child on the cooperative executor, not during AppKit event handling.
    static func poll(childPID: pid_t?, target: Bind?) async -> (RuntimeID?, Inventory) {
        let owner = childPID.flatMap(RuntimeID.read)
        return (owner, await poll(owner: owner, target: target, explicitGUIBind: true))
    }

    static func poll(owner: RuntimeID?, target: Bind? = nil, transport: ProbeClient? = nil,
                     ownerOnly: Bool = false, explicitGUIBind: Bool = false) async -> Inventory {
        let ownedEndpoint = explicitGUIBind ? target : nil
        let before = Snapshot.capture(owner: owner).observations
        let fallbackURL = target.flatMap { endpoint in
            before.contains { $0.claims(endpoint) } ? nil : (explicitGUIBind ? endpoint.directURL : endpoint.url)
        }
        async let fallback = fallbackURL.map { transport ?? ProbeClient(baseURL: $0) }?.health()
        let samples = await withTaskGroup(of: (Observation, Health).self) { group in
            for observation in unique(before, owner: owner, ownedEndpoint: ownedEndpoint) {
                // Startup needs the other owners for ambiguity checks only.
                guard !ownerOnly || observation.runtime == owner,
                      let url = observation.probeURL(owner: owner, ownedEndpoint: ownedEndpoint) else { continue }
                group.addTask { (observation, await ProbeClient(baseURL: url).health()) }
            }
            var results: [Observation: Health] = [:]
            for await (key, value) in group { results[key] = value }
            return results
        }
        let occupancy = await fallback
        guard !Task.isCancelled else { return Inventory() }
        let after = Snapshot.capture(owner: owner).observations
        return reconcile(samples, current: after, fallback: occupancy, target: target,
                         owner: owner, ownedEndpoint: ownedEndpoint)
    }

    static func ownsBind(_ endpoint: Bind, owner: RuntimeID, in rows: [Observation]) -> Bool {
        var found = false
        for row in rows where row.claims(endpoint) {
            guard row.runtime == owner, row.isBound(to: endpoint), !row.contested else { return false }
            found = true
        }
        return found
    }

    enum AuthenticationProof { case verified, unverified, changed }

    static func matchesOwnedSocket(_ observation: Observation, owner: RuntimeID, endpoint: Bind) -> Bool {
        guard !Task.isCancelled, observation.runtime == owner, observation.isBound(to: endpoint),
              observation.sockets.count == 1 else { return false }
        return unique(Snapshot.capture(owner: owner).observations).contains(observation)
    }

    static func proveAuthentication(for observation: Observation, owner: RuntimeID, endpoint: Bind,
                                    key: BackendKey, explicitGUIBind: Bool = false,
                                    stillOwned: () -> Bool = { true }) async -> AuthenticationProof {
        func matches() -> Bool {
            if explicitGUIBind {
                guard !Task.isCancelled, stillOwned() else { return false }
                let rows = Snapshot.capture(owner: owner).observations
                return ObservationChoice(rows, owner: owner, ownedEndpoint: endpoint).selection?.observation == observation
            }
            return matchesOwnedSocket(observation, owner: owner, endpoint: endpoint) && stillOwned()
        }
        guard let url = explicitGUIBind ? endpoint.directURL : endpoint.url, matches() else { return .changed }
        var allowed = true
        let verified = await ProbeClient(baseURL: url).verifiesBackendKey(key) {
            allowed = matches()
            return allowed
        }
        guard allowed, matches() else { return .changed }
        return verified ? .verified : .unverified
    }

    var observations: [Observation] { rows.map(\.observation) }
}

// The menu observes one explicitly launched address, or one unambiguous
// external listener. Display order and health never choose between listeners.
enum ObservationChoice: Equatable, Sendable {
    case none, ambiguous, selected(ObservationSelection)

    init(_ rows: [Observation], owner: RuntimeID?, ownedEndpoint: Bind?) {
        let candidates = rows.filter {
            if let ownedEndpoint { return $0.runtime == owner && $0.isBound(to: ownedEndpoint) }
            return $0.destination?.url != nil
        }
        guard let row = candidates.first else { self = .none; return }
        guard candidates.count == 1, row.sockets.count == 1, !row.contested,
              !rows.contains(where: { other in
                  other != row && other.sockets.contains { socket in row.sockets.contains(where: socket.overlaps) }
              }) else { self = .ambiguous; return }
        guard row.probeURL(owner: owner, ownedEndpoint: ownedEndpoint) != nil else { self = .none; return }
        self = .selected(ObservationSelection(observation: row, ownedEndpoint: ownedEndpoint))
    }

    var selection: ObservationSelection? {
        if case .selected(let selection) = self { return selection }
        return nil
    }
}

struct ObservationSelection: Equatable, Sendable {
    let observation: Observation
    let ownedEndpoint: Bind?
    var url: URL? { observation.probeURL(owner: observation.runtime, ownedEndpoint: ownedEndpoint) }

    struct Details: Sendable {
        let metrics: Result<Metrics, ProbeError>
        let modelID: String?
        var modelRequiresAuthentication = false
    }

    private func matchesInventory(_ observations: ((RuntimeID?) -> [Observation])? = nil) -> Bool {
        guard !Task.isCancelled else { return false }
        let owner = ownedEndpoint.map { _ in observation.runtime }
        let rows = observations?(owner) ?? Inventory.Snapshot.capture(owner: owner).observations
        return ObservationChoice(rows, owner: owner, ownedEndpoint: ownedEndpoint) == .selected(self)
    }

    // Reuse exactly the same selection check for probe batches and copy
    // actions; a menu item can outlive the socket it was rendered for.
    func isCurrent() async -> Bool { matchesInventory() }

    func proveRole(_ role: ServerRole, key: BackendKey?) async throws -> String {
        guard ownedEndpoint != nil, let url, matchesInventory() else { throw ProbeError.cancelled }
        let client = ProbeClient(baseURL: url, bearer: key?.value, timeout: 8)
        do {
            let model = try await client.verifyRole(role) { matchesInventory() }
            guard matchesInventory() else { throw ProbeError.cancelled }
            return model
        } catch {
            guard matchesInventory() else { throw ProbeError.cancelled }
            throw error
        }
    }

    // Scoped by the GUI poll, when tracing. The CLI and ordinary polls leave it unset.
    @TaskLocal static var metricsTrace: (@Sendable (Result<Metrics, ProbeError>?) -> Void)?

    // The caller supplies the key only after proof for this exact launch socket.
    func details(key: BackendKey?, configuration: URLSessionConfiguration? = nil,
                 observations: ((RuntimeID?) -> [Observation])? = nil) async -> Details? {
        guard key == nil || observation.isBound(to: ownedEndpoint),
              let url, matchesInventory(observations) else { return nil }
        let probe = ProbeClient(baseURL: url, bearer: key?.value, configuration: configuration ?? .ephemeral)
        async let metrics: Result<Metrics, ProbeError> = {
            let trace = Self.metricsTrace
            trace?(nil)
            let result = await Self.read { try await probe.metrics() }
            trace?(result)
            return result
        }()
        async let models = Self.read { ProbeClient.singleModelID(try await probe.models()) }
        let (sample, model) = await (metrics, models)
        guard matchesInventory(observations) else { return nil }
        return Details(metrics: sample, modelID: try? model.get(),
                       modelRequiresAuthentication: model == .failure(.authentication))
    }

    private static func read<Value: Sendable>(_ get: () async throws -> Value) async -> Result<Value, ProbeError> {
        do { return .success(try await get()) }
        catch let error as ProbeError { return .failure(error) }
        catch { return .failure(.offline) }
    }
}
