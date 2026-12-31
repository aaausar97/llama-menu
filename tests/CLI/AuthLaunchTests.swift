import Foundation

private let fixtureKey = "fixture_only_Llama_Backend_0123456789"

@main
struct AuthLaunchTests {
    static func main() async throws {
        let args = CommandLine.arguments
        if args[1] == "wire-test" {
            try await wire(url: URL(string: args[2])!, pid: pid_t(args[3])!)
            return
        }
        var environment = LaunchEnvironment()
        let isSupervisor = args[1] == "supervise"
        if isSupervisor {
            precondition(environment.env["LLAMA_API_KEY"] == nil, "key forwarded in supervisor environment")
            precondition(!args.contains(where: { $0.contains(fixtureKey) }), "key forwarded in supervisor argv")
        }
        let fixtureCredential = environment.env["FIXTURE_CREDENTIAL"]
        environment.readBackendKey = {
            switch fixtureCredential {
            case "missing": throw CocoaError(.fileNoSuchFile)
            case "empty": return Data()
            case "denied": throw LaunchFailure("private fixture diagnostic")
            case "supervisor-denied" where isSupervisor: throw LaunchFailure("private fixture diagnostic")
            case "short": return Data("too-short".utf8)
            case "space": return Data((fixtureKey + " ").utf8)
            case "comma": return Data((fixtureKey + ",another").utf8)
            case "control": return Data((fixtureKey + "\r\n\0").utf8)
            case "invalid-utf8": return Data(fixtureKey.utf8) + Data([0xff])
            default: return Data(fixtureKey.utf8)
            }
        }
        await LaunchHelper.run(environment: environment)
    }

    private static func wire(url: URL, pid: pid_t) async throws {
        for bearer in [nil, "incorrect-key"] as [String?] {
            let probe = ProbeClient(baseURL: url, bearer: bearer)
            do { _ = try await probe.props(); fatalError("unauthorized props request accepted") }
            catch ProbeError.authentication {}
            do { _ = try await probe.metrics(); fatalError("unauthorized metrics request accepted") }
            catch ProbeError.authentication {}
        }
        let owner = RuntimeID.read(pid)!
        let endpoint = Bind(host: "127.0.0.1", port: UInt16(url.port!))
        let inventory = await Inventory.poll(owner: owner, ownerOnly: true)
        guard let row = inventory.preferred(owner, at: endpoint), row.health == .ready else {
            fatalError("public health did not establish readiness at the exact owned listener")
        }
        let key = try BackendKey { Data(fixtureKey.utf8) }
        let observation = row.observation
        let matched = await ObservationSelection(observation: observation, ownedEndpoint: endpoint).details(key: key)
        guard case .success(let sample)? = matched?.metrics else { fatalError("owned metrics did not authenticate") }
        precondition(sample.generated == 42 && matched?.modelID == " fixture/advertised:model.gguf ",
                     "owned details did not authenticate with the exact advertised ID")
        let otherEndpoint = Bind(host: "127.0.0.2", port: endpoint.port)
        let wrongSocket = await ObservationSelection(observation: observation, ownedEndpoint: otherEndpoint).details(key: key)
        let wrongOwner = RuntimeID(pid: owner.pid, seconds: owner.seconds + 1, micros: owner.micros)
        let replaced = Observation(runtime: wrongOwner, destination: endpoint, sockets: observation.sockets)
        let wrongRuntime = await ObservationSelection(observation: replaced, ownedEndpoint: endpoint).details(key: key)
        let external = await ObservationSelection(observation: observation, ownedEndpoint: nil).details(key: key)
        precondition(wrongSocket == nil && wrongRuntime == nil && external == nil,
                     "credential used for a mismatched or unowned listener")
        print("PASS: missing/wrong key is rejected for props and metrics; correct Bearer authorizes owned metrics and model ID")
    }
}
