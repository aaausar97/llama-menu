import Foundation

// Presentation only: the effective URL is supplied for the selected listener.
// This normalizer neither chooses a destination nor configures probe transport.
struct APIEndpoint {
    let url: URL

    init?(_ effectiveURL: URL) {
        guard var parts = URLComponents(url: effectiveURL, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let encodedHost = parts.percentEncodedHost, let host = effectiveURL.host,
              Self.validHost(encodedHost.hasPrefix("[") ? encodedHost : host),
              parts.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        parts.user = nil
        parts.password = nil
        parts.query = nil
        parts.fragment = nil
        while parts.percentEncodedPath.hasSuffix("/") { parts.percentEncodedPath.removeLast() }
        let last = parts.percentEncodedPath.split(separator: "/").last
        if last?.removingPercentEncoding != "v1" { parts.percentEncodedPath += "/v1" }
        guard let url = parts.url else { return nil }
        self.url = url
    }

    private static func validHost(_ host: String) -> Bool {
        if host.hasPrefix("[") && host.hasSuffix("]") {
            let literal = host.dropFirst().dropLast()
            var address = in6_addr()
            return inet_pton(AF_INET6, String(literal), &address) == 1
        }
        let name = host.hasSuffix(".") ? host.dropLast() : host[...]
        return !name.isEmpty && name.utf8.count <= 253 && name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && $0.utf8.count <= 63 && $0.first != "-" && $0.last != "-" &&
                $0.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 }
        }
    }
}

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
