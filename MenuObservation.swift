import Foundation

struct MenuObservation: Equatable {
    enum Readout: Equatable {
        case checking, unavailable, ambiguous, unsupported, stale
        case live(Metrics, reset: Bool)

        var live: Metrics? { if case .live(let sample, _) = self { return sample }; return nil }
        var emptyLabel: String {
            switch self {
            case .checking: return "checking"
            case .ambiguous: return "ambiguous listener"
            case .unavailable: return "unavailable"
            case .unsupported: return "not supported"
            case .stale: return "stale"
            case .live: return "not reported"
            }
        }
    }

    private(set) var choice: ObservationChoice = .none
    private var readout: Readout = .checking
    private var lastDetails: ContinuousClock.Instant?
    private var hadMetrics = false
    private var counts = Metrics()
    private static let totals: [WritableKeyPath<Metrics, Int?>] = [\.generated, \.promptTokens, \.decodes]
    private var model: String?

    func metrics(at now: ContinuousClock.Instant = .now) -> Readout {
        if readout.live != nil && !fresh(at: now) { return .stale }
        return readout
    }

    func fresh(at now: ContinuousClock.Instant = .now) -> Bool {
        lastDetails.map { now < $0 + .seconds(12) } ?? false
    }

    var modelID: String? { fresh() ? model : nil }

    mutating func observe(_ choice: ObservationChoice, health: Health?, starting: Bool) {
        if choice != self.choice {
            self = MenuObservation()
            self.choice = choice
        }
        if choice == .ambiguous {
            readout = .ambiguous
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
        model = details.modelID
        switch details.metrics {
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
