import Foundation

// The main actor owns the generation and UI. Worker callbacks can complete
// after disable, but the revoked lease cannot be reopened.
final class MenuNetworkRun {
    let id = UUID()
    let lease: GatewayLease
    let listener: Observation
    private let queue = DispatchQueue(label: "llama-menu.network")
    private var gateway: MenuGateway?
    private var finished = false
    private let ready: (String) -> Void
    private let ended: (String?, Bool) -> Void

    init(listener: Observation, lease: GatewayLease, ready: @escaping (String) -> Void,
         ended: @escaping (String?, Bool) -> Void) {
        self.listener = listener
        self.lease = lease
        self.ready = ready
        self.ended = ended
    }

    func start(tools: @escaping () -> MenuGateway.IO, home: String, seal: BackendSeal, key: BackendKey, password: String) {
        queue.async { [self] in
            let gateway = MenuGateway(io: tools(), home: home, seal: seal, lease: lease)
            self.gateway = gateway
            do {
                let url = try gateway.start(key: key, password: password)
                DispatchQueue.main.async { self.ready(url) }
                scheduleCheck()
            } catch is MenuGateway.Recovery.Unverified {
                end(needsCleanup: true)
            } catch {
                end(reason: (error as? LaunchFailure)?.message ?? "Could not verify the private HTTPS gateway")
            }
        }
    }

    private func scheduleCheck() {
        queue.asyncAfter(deadline: .now() + 0.35) { [self] in
            guard !finished else { return }
            if !lease.running { end(); return }
            if gateway?.revalidate() == true { scheduleCheck() }
            else { end(reason: "Tailnet verification lost; forwarding stopped") }
        }
    }

    func verifyCopy(_ reply: @escaping (Bool) -> Void) {
        queue.async { [self] in
            let valid = !finished && gateway?.revalidate() == true
            if !valid && !finished { end(reason: "Tailnet verification lost; forwarding stopped") }
            DispatchQueue.main.async { reply(valid) }
        }
    }

    func stop() {
        lease.stop()
        queue.async { self.end() }
    }

    private func end(reason: String? = nil, needsCleanup: Bool = false) {
        guard !finished else { return }
        finished = true
        lease.stop()
        let clean = gateway?.stop() ?? true
        gateway = nil
        DispatchQueue.main.async { self.ended(reason, needsCleanup || !clean) }
    }
}
