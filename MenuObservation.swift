import Foundation

// The serializer has no fields that accept arbitrary strings from the app or backend.
final class RefreshTrace: @unchecked Sendable {
    enum Origin: String, Encodable, Sendable { case timer, check, manual, launch }
    enum Lane: String, Encodable, Sendable, CaseIterable { case primary, secondary, external }
    enum Role: String, Encodable, Sendable { case chat, embeddings, external, unknown }
    enum Tick: String, Encodable, Sendable { case scheduled, inFlight, stopping, changing, inactive }
    enum InventoryState: String, Encodable, Sendable { case owned, ownerMissing, unowned }
    enum Selection: String, Encodable, Sendable { case none, ambiguous, owned, external }
    enum Readiness: String, Encodable, Sendable { case unknown, loading, ready, failed }
    enum Auth: String, Encodable, Sendable { case notConfigured, publicOnly, notEligible, verified, unverified, changed }
    enum RoleProof: String, Encodable, Sendable { case verified, failed, cancelled }
    enum Outcome: String, Encodable, Sendable { case success, cancelled, timeout, authentication, unsupported, invalid, failed }
    enum Apply: String, Encodable, Sendable { case live, reset, stale, unsupported, unavailable, discarded, authentication, notReported, checking, ambiguous }
    enum Shown: String, Encodable, Sendable { case open, closed }
    enum Viewport: String, Encodable, Sendable { case visible, clipped, noLayout, hidden, absent }
    enum Observation: String, Encodable, Sendable { case publication, cooldown }

    struct Surface: Encodable, Hashable, Sendable {
        let popover: Int
        let view: Int
    }

    struct Sample: Encodable, Sendable {
        let n_decode_total: Int?
        let prompt_tokens_total: Int?
        let prompt_tokens_seconds: Double?

        init(_ metrics: Metrics) {
            n_decode_total = metrics.decodes
            prompt_tokens_total = metrics.promptTokens
            prompt_tokens_seconds = metrics.promptRate
        }
    }

    enum Event: Encodable, Sendable {
        case tick(poll: Int?, origin: Origin, lane: Lane, role: Role, state: Tick)
        case inventory(poll: Int, state: InventoryState, selection: Selection, readiness: Readiness)
        case auth(poll: Int, state: Auth)
        case roleProof(poll: Int, state: RoleProof)
        case scrapeStart(poll: Int)
        case scrapeComplete(poll: Int, outcome: Outcome, sample: Sample?)
        case apply(poll: Int, state: Apply)
        case shown(surface: Surface, state: Shown)
        case viewport(poll: Int?, surface: Surface, lane: Lane, role: Role, state: Viewport, decode: Int?, observation: Observation)
    }

    private struct Record: Encodable, Sendable {
        let elapsed_ms: UInt64
        let event: Event
    }

    private enum StateKey: Hashable {
        case skip(Lane, Origin), inventory(Int), auth(Int), roleProof(Int), viewport(Surface, Lane)
    }

    private enum State: Equatable {
        case skip(Role, Tick, Int?)
        case inventory(InventoryState, Selection, Readiness)
        case auth(Auth), roleProof(RoleProof), viewport(Role, Viewport, Int?)
    }

    static func enabled(_ value: String?) -> Bool { value == "1" }
    static let launch: RefreshTrace? = enabled(ProcessInfo.processInfo.environment["LLAMA_MENU_REFRESH_TRACE"])
        ? RefreshTrace() : nil

    private let clock: @Sendable () -> UInt64
    private let sink: @Sendable (Data) -> Void
    private let writer = DispatchQueue(label: "llama-menu.refresh-trace")
    private let lock = NSLock()
    private var start: UInt64?
    private var count = 0
    private var sequence = 0
    private var lastState: [StateKey: (value: State, elapsed: UInt64)] = [:]

    init(clock: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds / 1_000_000 },
         sink: @escaping @Sendable (Data) -> Void = { RefreshTrace.standardError($0) }) {
        self.clock = clock
        self.sink = sink
    }

    func nextID() -> Int {
        lock.withLock {
            sequence += 1
            return sequence
        }
    }

    var active: Bool {
        lock.withLock { elapsed(at: clock()) != nil }
    }

    var canCapturePresentation: Bool {
        lock.withLock { start == nil || elapsed(at: clock()) != nil }
    }

    private func elapsed(at now: UInt64) -> UInt64? {
        guard count < 256, let start, now >= start, now - start < 60_000 else { return nil }
        return now - start
    }

    func record(_ event: Event) {
        lock.withLock {
            let now = clock()
            if case .shown(_, .open) = event, start == nil { start = now }
            guard let elapsed = elapsed(at: now) else { return }
            let state: (StateKey, State)?
            switch event {
            case .tick(let poll, let origin, let lane, let role, let tick) where tick != .scheduled:
                state = (.skip(lane, origin), .skip(role, tick, poll))
            case .tick(_, let origin, let lane, _, .scheduled):
                lastState.removeValue(forKey: .skip(lane, origin))
                state = nil
            case .inventory(let poll, let inventory, let selection, let readiness):
                state = (.inventory(poll), .inventory(inventory, selection, readiness))
            case .auth(let poll, let auth): state = (.auth(poll), .auth(auth))
            case .roleProof(let poll, let proof): state = (.roleProof(poll), .roleProof(proof))
            case .viewport(_, let surface, let lane, let role, let viewport, let decode, _):
                state = (.viewport(surface, lane), .viewport(role, viewport, decode))
            case .shown(let surface, _):
                // A new presentation is evidence even if the same view was reused.
                for lane in Lane.allCases { lastState.removeValue(forKey: .viewport(surface, lane)) }
                state = nil
            default: state = nil
            }
            if let (key, value) = state {
                if let last = lastState[key], last.value == value, elapsed - last.elapsed < 5_000 { return }
                lastState[key] = (value, elapsed)
            }
            count += 1
            let record = Record(elapsed_ms: elapsed, event: event)
            // Enqueue under the lock for order. Neither serialization nor stderr I/O holds it.
            writer.async { [sink] in
                let encoder = JSONEncoder()
                encoder.outputFormatting = .sortedKeys
                guard var data = try? encoder.encode(record) else { return }
                data.append(0x0a)
                sink(data)
            }
        }
    }

    private static func standardError(_ data: Data) {
        // A closed trace pipe must not kill the app. Mask SIGPIPE only on this
        // writer thread and consume only a new pending signal before restoring.
        var signals = sigset_t(), previous = sigset_t(), pending = sigset_t()
        sigemptyset(&signals)
        sigaddset(&signals, SIGPIPE)
        guard pthread_sigmask(SIG_BLOCK, &signals, &previous) == 0 else { return }
        sigpending(&pending)
        let alreadyPending = sigismember(&pending, SIGPIPE) == 1
        data.withUnsafeBytes { bytes in
            guard var address = bytes.baseAddress else { return }
            var remaining = bytes.count
            while remaining > 0 {
                let written = write(STDERR_FILENO, address, remaining)
                if written < 0 && errno == EINTR { continue }
                guard written > 0 else { break }
                address += written
                remaining -= written
            }
        }
        if !alreadyPending {
            sigpending(&pending)
            if sigismember(&pending, SIGPIPE) == 1 {
                var signal: Int32 = 0
                sigwait(&signals, &signal)
            }
        }
        pthread_sigmask(SIG_SETMASK, &previous, nil)
    }

    #if MENU_TEST
    func drain() { writer.sync {} }
    #endif

    func scrape(_ poll: Int, _ result: Result<Metrics, ProbeError>?) {
        guard let result else { record(.scrapeStart(poll: poll)); return }
        switch result {
        case .success(let metrics):
            record(.scrapeComplete(poll: poll, outcome: .success, sample: Sample(metrics)))
        case .failure(let error):
            let outcome: Outcome
            switch error {
            case .cancelled: outcome = .cancelled
            case .timeout: outcome = .timeout
            case .authentication, .backendAuthenticationNotVerified: outcome = .authentication
            case .unsupported: outcome = .unsupported
            case .invalidPayload: outcome = .invalid
            default: outcome = .failed
            }
            record(.scrapeComplete(poll: poll, outcome: outcome, sample: nil))
        }
    }
}

struct MenuObservation: Equatable {
    enum Readout: Equatable {
        case checking, unavailable, ambiguous, unsupported, stale, authentication, notReported
        case live(Metrics, reset: Bool)

        var live: Metrics? { if case .live(let sample, _) = self { return sample }; return nil }

        var traceState: RefreshTrace.Apply {
            switch self {
            case .checking: return .checking
            case .unavailable: return .unavailable
            case .ambiguous: return .ambiguous
            case .unsupported: return .unsupported
            case .stale: return .stale
            case .authentication: return .authentication
            case .notReported: return .notReported
            case .live(_, let reset): return reset ? .reset : .live
            }
        }
        var emptyLabel: String {
            switch self {
            case .checking: return "checking"
            case .ambiguous: return "ambiguous listener"
            case .unavailable: return "unavailable"
            case .unsupported: return "not supported"
            case .stale: return "stale"
            case .authentication: return "authentication required"
            case .notReported, .live: return "not reported"
            }
        }
    }

    private(set) var choice: ObservationChoice = .none
    private(set) var health: Health?
    private var readout: Readout = .checking
    private var lastDetails: ContinuousClock.Instant?
    private var hadMetrics = false
    private var counts = Metrics()
    private static let totals: [WritableKeyPath<Metrics, Int?>] = [\.generated, \.promptTokens, \.decodes]
    private var model: String?
    private var protectedModel = false
    // Public details can arrive while a listener is loading. Only details accepted
    // in the current continuous ready phase may supply a local model copy value.
    private var readyDetails = false

    func metrics(at now: ContinuousClock.Instant = .now) -> Readout {
        if readout.live != nil && !fresh(at: now) { return .stale }
        return readout
    }

    func fresh(at now: ContinuousClock.Instant = .now) -> Bool {
        lastDetails.map { now < $0 + .seconds(12) } ?? false
    }

    var modelID: String? { fresh() ? model : nil }
    var modelRequiresAuthentication: Bool { fresh() && protectedModel }
    var canCopy: Bool { health == .ready && fresh() }
    var copyableModelID: String? { readyDetails ? modelID : nil }

    mutating func observe(_ choice: ObservationChoice, health: Health?, starting: Bool) {
        if choice != self.choice {
            self = MenuObservation()
            self.choice = choice
        }
        self.health = health
        if health != .ready { readyDetails = false }
        if choice == .ambiguous {
            readout = .ambiguous
        } else if let selection = choice.selection, selection.ownedEndpoint == nil {
            // A verified external socket can advertise public details without
            // being ready. Health still gates the existing copy actions.
            if lastDetails == nil { readout = .checking }
        } else if health == .ready && lastDetails == nil && !hadMetrics {
            readout = .checking
        } else if health != .ready {
            lastDetails = nil
            model = nil
            readout = hadMetrics ? .stale : (starting || health == .loading ? .checking : .unavailable)
        }
    }

    mutating func receive(_ details: ObservationSelection.Details, at now: ContinuousClock.Instant = .now) {
        lastDetails = now
        readyDetails = health == .ready
        model = details.modelID
        protectedModel = details.modelRequiresAuthentication
        let external = choice.selection.map { $0.ownedEndpoint == nil } ?? false
        switch details.metrics {
        case .success(let sample) where external && sample == Metrics(): readout = .notReported
        case .failure(.authentication) where external: readout = .authentication
        case .success(var sample):
            // llama.cpp's throughput gauges can still reflect the previous
            // counter epoch in the first sample after a reset.
            let reset = Self.totals.contains { key in
                guard let before = counts[keyPath: key], let after = sample[keyPath: key] else { return false }
                return after < before
            }
            if reset {
                counts = Metrics()
                sample.generationRate = nil
                sample.promptRate = nil
            }
            for key in Self.totals where sample[keyPath: key] != nil { counts[keyPath: key] = sample[keyPath: key] }
            hadMetrics = true
            readout = .live(sample, reset: reset)
        case .failure(.unsupported): readout = .unsupported
        case .failure: readout = hadMetrics ? .stale : .unavailable
        }
    }
}
