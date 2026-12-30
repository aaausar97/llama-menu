import Foundation

@main
struct InventoryTests {
    static func main() async {
        let a = RuntimeID(pid: 1, seconds: 9, micros: 1)
        let b = RuntimeID(pid: 2, seconds: 9, micros: 1)
        let recycled = RuntimeID(pid: 1, seconds: 9, micros: 2)
        let wildcard = Listener(bind: Bind(host: "0.0.0.0", port: Bind.standard.port), generation: 1)
        let local = Listener(bind: .standard, generation: 2)
        let remote = Listener(bind: Bind(host: "192.0.2.1", port: 8000), generation: 3)
        precondition(remote.bind.url == nil && wildcard.bind.url == Bind.standard.url)
        precondition(Bind(host: "::", port: 8000).url?.absoluteString == "http://[::1]:8000")
        var snapshot = Inventory.Snapshot()
        snapshot.add(a, [local, wildcard, local])
        snapshot.add(a, [remote, wildcard])
        let before = snapshot.observations
        precondition(before.count == 2 && Inventory.unique(before).count == 1)
        let key = Inventory.unique(before).first!
        let samples = [key: Health.ready]
        precondition(Inventory.reconcile(samples, current: before).preferred(a)?.health == .ready)
        snapshot.add(b, [local])
        let shared = snapshot.observations
        precondition(shared.count == 3 && Inventory.unique(shared).isEmpty)
        let ambiguous = Inventory.reconcile(samples, current: shared, fallback: .ready)
        precondition(ambiguous.rows.allSatisfy { $0.health == nil } && ambiguous.fallbackTitle(at: .standard) == nil)
        let unverified = Inventory.reconcile([:], current: [], fallback: .ready)
        precondition(unverified.fallbackTitle(at: .standard)?.contains("external/unverified") == true && unverified.preferred(a) == nil)
        for (id, sockets) in [(recycled, [local, wildcard]), (a, [Listener(bind: .standard, generation: 4)]), (a, [])] {
            var changed = Inventory.Snapshot()
            changed.add(id, sockets)
            precondition(Inventory.reconcile(samples, current: changed.observations).rows.allSatisfy { $0.health == nil })
            precondition(!Inventory.unique(changed.observations).contains(key))
        }
        var overlap = Inventory.Snapshot()
        let loopback = Listener(bind: Bind(host: "127.0.0.2", port: local.bind.port), generation: 5)
        overlap.add(a, [loopback])
        overlap.add(b, [local, Listener(bind: Bind(host: "::", port: local.bind.port), generation: 6)])
        precondition(Inventory.unique(overlap.observations).count == 3)
        overlap.add(b, [wildcard])
        let eligible = Inventory.unique(overlap.observations)
        precondition(eligible.count == 1 && eligible.first?.destination?.host == "::1")
        print("PASS: duplicate/wildcard aliases, ambiguity, PID reuse, socket replacement and disappearance")
        let any6 = Bind(host: "::", port: local.bind.port)
        for dual in [true, false] {
            var families = Inventory.Snapshot()
            let flags = UInt8(dual ? INI_IPV4 | INI_IPV6 : INI_IPV6)
            families.add(a, [Listener(bind: any6, generation: 7, vflag: flags)])
            let single = Inventory.reconcile([:], current: families.observations, fallback: .ready)
            precondition(single.rows.count == 1 && single.rows[0].observation.destination?.host == "::1")
            precondition((single.fallbackTitle(at: .standard) == nil) == dual, "incorrect IPv4 fallback for IPv6 wildcard")
            let v6 = Bind(host: "::1", port: local.bind.port)
            let configured = Inventory.reconcile([:], current: families.observations, fallback: .ready, target: v6)
            precondition(configured.fallbackTitle(at: v6) == nil, "IPv6 wildcard did not claim the configured address")
            families.add(b, [local])
            precondition(families.observations.count == 2)
            precondition(Inventory.unique(families.observations).count == (dual ? 0 : 2), "incorrect IPv4 overlap")
        }
        // Model the canonical libproc result without opening the default port.
        var canonical = Inventory.Snapshot()
        canonical.add(a, [Listener(bind: .standard, generation: 8, vflag: UInt8(INI_IPV4))])
        let occupied = Inventory.reconcile([:], current: canonical.observations, fallback: .ready)
        precondition(occupied.rows.first?.observation.destination == .standard && occupied.fallbackTitle(at: .standard) == nil,
                     "canonical IPv4 listener should claim the default endpoint")
        var mapped = Inventory.Snapshot()
        mapped.add(a, [Listener(bind: Bind(host: "::ffff:127.0.0.1", port: local.bind.port), generation: 8)])
        mapped.add(b, [Listener(bind: any6, generation: 9, vflag: UInt8(INI_IPV6))])
        precondition(Inventory.unique(mapped.observations).count == 1)
        mapped.add(b, [local])
        precondition(Inventory.unique(mapped.observations).map(\.destination?.host) == ["::1"],
                     "mapped address should contest only IPv4")
        print("PASS: dual-stack fallback suppression, IPv4 overlap, IPv6-only separation and mapped collision")
        let owner = RuntimeID.read(pid_t(CommandLine.arguments[1])!)!
        if CommandLine.arguments.dropFirst(2).first == "shared" {
            // Simulate a formerly unique sample just before a second process
            // inherited the same listener. It must not trigger a metrics GET.
            var prior = Inventory.Snapshot()
            prior.add(owner, Listener.all(owner.pid))
            let observation = Inventory.unique(prior.observations).first!
            let selection = ObservationSelection(observation: observation, ownedEndpoint: observation.destination)
            let result = await selection.details(key: nil)
            precondition(result == nil)
            print("PASS: hidden co-owner invalidates previously unique metrics target")
            return
        }
        let inventory = await Inventory.poll(owner: owner, ownerOnly: true)
        guard let row = inventory.preferred(owner), row.health == .ready else { fatalError("missing live listener") }
        let result = await ObservationSelection(observation: row.observation,
                                                ownedEndpoint: row.observation.destination).details(key: nil)
        precondition(result?.metrics == .failure(.unsupported) && result?.modelID == nil)
        print("PASS: real nonstandard owned listener ready with unavailable metrics")
    }
}
