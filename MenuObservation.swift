import Foundation

struct MenuObservation: Equatable {
    enum Readout: Equatable {
        case checking, unavailable, ambiguous, unsupported, stale, authentication, notReported
        case live(Metrics, reset: Bool)

        var live: Metrics? { if case .live(let sample, _) = self { return sample }; return nil }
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
