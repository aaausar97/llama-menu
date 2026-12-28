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

    private mutating func observe(_ level: Int32?, at now: Double) {
        let contiguous = last.map { now >= $0 && now - $0 <= 1.5 } ?? false
        if !contiguous || level != 4 { critical = nil }
        last = now
        if !contiguous || level != 1 { normalSince = nil }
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
