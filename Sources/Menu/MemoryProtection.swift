import Foundation

// Main-thread state. Times are monotonic seconds, never wall-clock dates.
struct MemoryProtection {
    var enabled = false {
        didSet { if !enabled { self = Self() } }
    }
    private(set) var recovering = false
    struct Load: Equatable {
        let generation: UInt64
        let role: ServerRole
        let runtime: RuntimeID

        func verified(latest: UInt64, live: RuntimeID?, owned: Bool, uniqueSocket: Bool,
                      health: Health?, pastStartup: Bool) -> Self? {
            guard generation == latest, live == runtime, runtime.seconds > 0, owned,
                  uniqueSocket, health == .loading, !pastStartup else { return nil }
            return self
        }
    }
    struct Ticket: Equatable {
        let load: Load
        let start: Double
        let issued: Double
    }
    private var critical: (load: Load, since: Double)?
    private var attempted: UInt64?
    private var last: Double?
    private var normalSince: Double?

    // Display samples may break either window, never start or extend one.
    mutating func invalidateInterruptedWindows(_ level: Int32?, at now: Double) {
        guard enabled else { return }
        let contiguous = last.map { now >= $0 && now - $0 <= 1.5 } ?? false
        if !contiguous || level != 4 { critical = nil }
        if !contiguous || level != 1 { normalSince = nil }
    }

    private mutating func observe(_ level: Int32?, at now: Double) {
        invalidateInterruptedWindows(level, at: now)
        last = now
        if recovering && level == 1 {
            let start = normalSince ?? now
            normalSince = start
            if now - start >= 5 { recovering = false }
        }
    }

    mutating func tick(_ level: Int32?, at now: Double, loading load: Load?) -> Ticket? {
        guard enabled else { return nil }
        observe(level, at: now)
        guard level == 4, let load, attempted != load.generation else { critical = nil; return nil }
        if critical?.load != load { critical = (load, now) }
        guard let critical, now - critical.since >= 3 else { return nil }
        return Ticket(load: load, start: critical.since, issued: now)
    }

    mutating func authorize(_ ticket: Ticket, level: Int32?, at now: Double, loading: Load?) -> Bool {
        guard let current = tick(level, at: now, loading: loading), current.load == ticket.load,
              current.start == ticket.start, now - ticket.issued <= 1.5 else { return false }
        attempted = ticket.load.generation
        recovering = true
        return true
    }

    // Display metrics tolerate partial/duplicate samples. Stop authorization
    // requires exactly one unlabelled zero per gauge and no evidence of work.
    static func confirmsIdle(_ data: Data) -> Bool {
        guard let text = String(data: data, encoding: .utf8) else { return false }
        var required: Set<String> = ["llamacpp:requests_processing", "llamacpp:requests_deferred"]
        let work = ["llamacpp:prompt_tokens_total", "llamacpp:tokens_predicted_total", "llamacpp:n_decode_total",
                    "llamacpp:prompt_tokens_seconds", "llamacpp:predicted_tokens_seconds"]
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard let name = fields.first, !name.hasPrefix("#") else { continue }
            let gauge = name.hasPrefix("llamacpp:requests_")
            guard gauge || work.contains(where: { name.hasPrefix($0) }) else { continue }
            guard fields.count == 2, fields[1].wholeMatch(of: #/0(?:\.0+)?/#) != nil else { return false }
            if gauge && required.remove(String(name)) == nil { return false }
        }
        return required.isEmpty
    }

    static func isLoading(_ status: Int, _ body: Data) -> Bool {
        struct Response: Decodable {
            struct Detail: Decodable { let type, message: String; let code: Int }
            let error: Detail
        }
        guard status == 503, body.count <= 4096,
              let error = try? JSONDecoder().decode(Response.self, from: body).error else { return false }
        return error.code == 503 && error.type == "unavailable_error" && error.message == "Loading model"
    }

    mutating func refusal(_ level: Int32?, at now: Double) -> String? {
        guard enabled else { return nil }
        observe(level, at: now)
        switch level {
        case 4:
            recovering = true
            return "Critical memory pressure"
        case 1, 2: return recovering ? "Wait for 5 seconds of Normal pressure" : nil
        default: return "Cannot verify memory pressure"
        }
    }
}
