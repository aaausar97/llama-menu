import Foundation

@main
struct LaunchCoreTests {
    static func equal<T: Equatable>(_ actual: T, _ expected: T, _ label: String) {
        guard actual == expected else { fail("\(label)\nexpected: \(expected)\nactual:   \(actual)") }
    }

    static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
        exit(1)
    }

    static func rejects(_ text: String, _ work: () throws -> Void) {
        do { try work() } catch {
            if error.localizedDescription.contains(text) { return }
            fail("expected error containing \(text), got \(error.localizedDescription)")
        }
        fail("expected error containing \(text)")
    }

    static func main() throws {
        try checkResolversAndPlans(in: CommandLine.arguments[1])
        try checkModelTuningProfiles(in: CommandLine.arguments[1])
        try checkGeneratedRoles(in: CommandLine.arguments[1])
        print("PASS: core profiles, GUI settings, draft and custom argv, quoting, resolver precedence and errors")
    }

    private static func ggufMetadata(_ entries: [(String, String)]) -> Data {
        var bytes = Data("GGUF".utf8)
        func number<T: FixedWidthInteger>(_ value: T) {
            var littleEndian = value.littleEndian
            withUnsafeBytes(of: &littleEndian) { bytes.append(contentsOf: $0) }
        }
        func string(_ text: String) {
            number(UInt64(text.utf8.count))
            bytes.append(contentsOf: text.utf8)
        }
        number(UInt32(3))
        number(UInt64(0))  // no tensors needed for launch planning
        number(UInt64(entries.count + 2))
        // Unrelated scalar and array metadata can precede the model identity.
        string("general.quantization_version")
        number(UInt32(4))
        number(UInt32(2))
        string("general.tags")
        number(UInt32(9))
        number(UInt32(8))
        number(UInt64(2))
        string("nomic-embed-text-v2-moe")
        string("code")
        for (key, value) in entries {
            string(key)
            number(UInt32(8))
            string(value)
        }
        return bytes
    }

    static func checkGeneratedRoles(in root: String) throws {
        let models = root + "/role-models"
        try FileManager.default.createDirectory(atPath: models, withIntermediateDirectories: true)
        func model(_ file: String, _ metadata: [(String, String)] = []) throws {
            try ggufMetadata(metadata).write(to: URL(fileURLWithPath: models + "/" + file))
        }
        let renamed = ["renamed-v1.gguf", "renamed-v15.gguf", "renamed-v2.gguf"]
        try model(renamed[0], [("general.name", "Nomic Embed Text V1"), ("general.architecture", "nomic-bert")])
        try model(renamed[1], [("general.architecture", "bert"), ("general.basename", "nomic-embed-text-v1.5")])
        try model(renamed[2], [("general.name", "Fine-tuned encoder"), ("general.architecture", "nomic-bert-moe"),
                               ("general.base_model.0.name", "nomic-ai/nomic-embed-text-v2-moe")])
        let canonical = ["nomic-embed-text-v1.Q4_K_M.gguf", "Nomic-ai_Nomic-Embed-Text-v1.5-Q8_0.gguf",
                         "nomic-embed-text-v2-moe.Q4_K_M.gguf"]
        let unrelated = ["Bert-Encoder.gguf", "My-nomic-embed-text-v1.gguf", "nomic-embed-text-v10.gguf",
                         "nomic-embed-text-v1.50.gguf", "nomic-embed-text-v2preview.gguf", "nomic-embed-chat-v1.gguf"]
        for file in canonical { try model(file) }
        for file in unrelated { try model(file, [("general.architecture", "bert"), ("general.name", "Unrelated encoder")]) }
        let mismatched = "metadata-wrong-architecture.gguf"
        try model(mismatched, [("general.name", "Nomic Embed Text V1.5"), ("general.architecture", "llama")])
        let truncated = "truncated.gguf"
        let incomplete = ggufMetadata([("general.name", "Nomic Embed Text V1")]).dropLast()
        try incomplete.write(to: URL(fileURLWithPath: models + "/" + truncated))
        let draft = "draft.gguf"
        try model(draft)
        var environment = LaunchEnvironment(env: ["LLAMA_MODELS_DIR": models, "LLAMA_SERVER_BIN": root + "/llama-server"],
                                            home: root, cwd: root)
        let settings = GUISettings(contextSize: 4096, kvCacheType: "f16", parallelSlots: 4, sampling: .creative)

        func base(_ file: String) -> [String] {
            ["-m", models + "/" + file, "--host", "127.0.0.1", "--port", "11434"]
        }
        let embeddingTail = ["-ngl", "99", "--threads", "8", "--metrics", "--sleep-idle-seconds", "180"]
        let llamaChatTail = ["-ngl", "99", "--ctx-size", "16384", "--batch-size", "512", "--threads", "8",
                             "--cache-type-k", "q8_0", "--cache-type-v", "q8_0", "-fa", "auto", "--jinja", "--metrics",
                             "--sleep-idle-seconds", "180"]
        var failures: [String] = []
        func check(_ label: String, _ expected: [String], _ actual: () throws -> [String]) {
            do {
                let result = try actual()
                if result != expected { failures.append("\(label)\n  expected: \(expected)\n  actual:   \(result)") }
            } catch { failures.append("\(label): \(error.localizedDescription)") }
        }
        for file in renamed + canonical {
            let expected = base(file) + ["--embeddings", "--pooling", "mean"] + embeddingTail
            for (label, profile) in [("llama", LaunchProfile.llama), ("models serve", .modelsServe), ("GUI", .gui(settings))] {
                check("\(label) embeds \(file) without chat tuning or draft", expected) {
                    try LaunchCore.plan(profile, model: file, draft: draft, environment: environment).arguments
                }
            }
        }
        for file in unrelated + [mismatched, truncated] {
            check("unknown model stays on the chat profile: \(file)", base(file) + llamaChatTail) {
                try LaunchCore.plan(.llama, model: file, environment: environment).arguments
            }
        }
        environment.env["LLAMA_SERVER_ROLE"] = "chat"
        check("CLI override can keep a Nomic model on chat", base(renamed[0]) + llamaChatTail) {
            try LaunchCore.plan(.llama, model: renamed[0], environment: environment).arguments
        }
        environment.env["LLAMA_SERVER_ROLE"] = "embeddings"
        check("CLI override enables embeddings with native pooling on unknown families",
              base(unrelated[0]) + ["--embeddings"] + embeddingTail) {
            try LaunchCore.plan(.llama, model: unrelated[0], draft: "missing.gguf", environment: environment).arguments
        }
        environment.env["LLAMA_SERVER_ROLE"] = "Embeddings"
        do {
            _ = try LaunchCore.plan(.llama, model: unrelated[0], environment: environment)
            failures.append("CLI rejects an invalid role before launching")
        } catch {
            if !error.localizedDescription.contains("LLAMA_SERVER_ROLE") { failures.append(error.localizedDescription) }
        }
        if !failures.isEmpty { fail(failures.joined(separator: "\n")) }

        environment.env.removeValue(forKey: "LLAMA_SERVER_ROLE")
        let nomic = renamed[0]
        let gui = LaunchProfile.gui(settings)
        let embeddings = try LaunchCore.plan(.llama, model: nomic, environment: environment)
        equal(embeddings.role, .embeddings, "metadata-driven plan carries the inference role")
        let chat = try LaunchCore.plan(.llama, model: nomic, role: .chat, environment: environment)
        equal(chat.role, .chat, "explicit chat takes precedence over model classification")
        equal(chat.arguments, base(nomic) + llamaChatTail, "explicit chat uses exact chat argv")
        let local = try LaunchCore.supervisedPlan(executable: chat.executable, arguments: chat.arguments, mode: .local,
                                                  role: .chat, environment: environment)
        equal(local.arguments, chat.arguments, "exact explicit chat profile passes supervision")
        let explicit = try LaunchCore.plan(.modelsServe, model: unrelated[0], role: .embeddings, environment: environment)
        equal(explicit.role, .embeddings, "explicit embeddings selects the role for an unknown model")
        equal(try LaunchCore.supervisedPlan(executable: explicit.executable, arguments: explicit.arguments,
                                           mode: .local, role: .embeddings, environment: environment).arguments,
              base(unrelated[0]) + ["--embeddings"] + embeddingTail, "explicit native-pooling profile passes supervision")
        let key = "fixture_key_with_32_or_more_characters"
        environment.readBackendKey = { Data(key.utf8) }
        let authenticated = try LaunchCore.supervisedPlan(executable: embeddings.executable, arguments: embeddings.arguments,
                                                           mode: .authenticated, role: .embeddings, environment: environment)
        equal(authenticated.credential?.value, key, "exact Nomic embedding profile supports authenticated supervision")
        environment.readBackendKey = { fail("invalid supervisor argv reached credential lookup") }
        for (role, args) in [(ServerRole.chat, embeddings.arguments),
                             (.embeddings, chat.arguments),
                             (.embeddings, embeddings.arguments + ["--api-key", "untrusted"]),
                             (.embeddings, embeddings.arguments.filter { $0 != "mean" }),
                             (.embeddings, explicit.arguments + ["--pooling", "mean"])] {
            rejects("Invalid supervisor launch arguments") {
                _ = try LaunchCore.supervisedPlan(executable: embeddings.executable, arguments: args, mode: .authenticated,
                                                  role: role, environment: environment)
            }
        }

        let customModel = ["-m", models + "/" + unrelated[0]]
        let custom = customModel + ["--embeddings", "--pooling", "cls"]
        let automatic = try LaunchCore.plan(gui, model: "", custom: custom, environment: environment)
        equal(automatic.role, .embeddings, "Custom Auto recognizes the native embeddings switch")
        let customChat = try LaunchCore.plan(gui, model: "", custom: custom, role: .chat, environment: environment)
        equal(customChat.role, .chat, "explicit Custom role selects only the probe route")
        equal(customChat.arguments, Bind.standard.arguments + custom, "explicit Custom role does not rewrite native argv")
        let customEmbedding = try LaunchCore.plan(gui, model: "", custom: customModel, role: .embeddings, environment: environment)
        equal(customEmbedding.arguments, Bind.standard.arguments + customModel, "explicit Custom embeddings adds no native flags")
        equal(try LaunchCore.plan(gui, model: "", custom: ["-m", "--embeddings"], environment: environment).role,
              .chat, "a flag-shaped model path is not a native embeddings switch")
        equal(try LaunchCore.plan(gui, model: "", custom: ["-m", "role-models/" + nomic], environment: environment).role,
              .embeddings, "Custom Auto can classify the actual relative model path")

        environment.env["LLAMA_SERVER_HOST"] = "::1"
        environment.env["LLAMA_SERVER_PORT"] = "18001"
        environment.bindAddressAvailability = { _ in .assigned }
        let second = try LaunchCore.plan(gui, model: nomic, portOverride: 18002, environment: environment)
        equal(second.endpoint, Bind(host: "::1", port: 18002), "generated second slot keeps the effective host")
        equal(second.arguments, ["-m", models + "/" + nomic] + second.endpoint.arguments + ["--embeddings", "--pooling", "mean"] + embeddingTail,
              "generated second slot changes only the port")
        equal(try LaunchCore.plan(gui, model: "", custom: custom, portOverride: 18002, environment: environment).endpoint,
              Bind(host: "::1", port: 18001), "generated port override does not change a custom plan")
        equal(try LaunchCore.guiArguments(settings, modelPath: models + "/" + nomic, environment: environment),
              ["-m", models + "/" + nomic, "--host", "::1", "--port", "18001", "--embeddings", "--pooling", "mean"] + embeddingTail,
              "role-aware editor seeds the exact generated argv")
        environment.env["LLAMA_SERVER_PORT"] = "not a port"
        rejects("LLAMA_SERVER_PORT") {
            _ = try LaunchCore.plan(gui, model: nomic, portOverride: 18002, environment: environment)
        }
        environment.env["LLAMA_SERVER_PORT"] = "18001"
        environment.env["LLAMA_SERVER_HOST"] = "not a host"
        rejects("LLAMA_SERVER_HOST") {
            _ = try LaunchCore.plan(gui, model: nomic, portOverride: 18002, environment: environment)
        }
        print("PASS: exact generated Nomic embedding argv, metadata and filename classification, role overrides, supervisor allowlist and GUI second port")
    }

    static func checkModelTuningProfiles(in root: String) throws {
        let fm = FileManager.default
        let suite = "LaunchCoreModelTuningTests.\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        defer { store.removePersistentDomain(forName: suite) }
        let modelsA = root + "/models-a", modelsB = root + "/models-b"
        try fm.createDirectory(atPath: modelsA, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: modelsB, withIntermediateDirectories: true)
        let name = "same.gguf"
        for path in [modelsA + "/" + name, modelsB + "/" + name] {
            try Data().write(to: URL(fileURLWithPath: path))
        }
        let environmentA = LaunchEnvironment(env: ["LLAMA_MODELS_DIR": modelsA, "LLAMA_SERVER_BIN": root + "/llama-server"],
                                             home: root, cwd: root)
        let environmentB = LaunchEnvironment(env: ["LLAMA_MODELS_DIR": modelsB, "LLAMA_SERVER_BIN": root + "/llama-server"],
                                             home: root, cwd: root)
        let tuningA = ModelTuning(contextSize: 4096, batchSize: 1024, kvCacheType: "f16", parallelSlots: 1)
        let tuningB = ModelTuning(contextSize: 32768, batchSize: 2048, kvCacheType: "q4_0", parallelSlots: 4)
        GUISettings.saveModelTuning(tuningA, for: environmentA.modelPath(name), defaults: store)
        GUISettings.saveModelTuning(tuningB, for: environmentB.modelPath(name), defaults: store)

        func argv(_ environment: LaunchEnvironment) throws -> [String] {
            let settings = GUISettings.load(for: environment.modelPath(name), defaults: store)
            return try LaunchCore.plan(.gui(settings), model: name, environment: environment).arguments
        }
        func values(_ args: [String]) -> [String] {
            ["--ctx-size", "--batch-size", "--cache-type-k", "--cache-type-v", "--parallel"].map { flag in
                guard let index = args.firstIndex(of: flag) else { return "automatic" }
                return args[index + 1]
            }
        }
        equal(values(try argv(environmentA)), ["4096", "1024", "f16", "f16", "1"], "model A generated tuning")
        equal(values(try argv(environmentB)), ["32768", "2048", "q4_0", "q4_0", "4"], "model B generated tuning")
        equal(values(try argv(environmentA)), ["4096", "1024", "f16", "f16", "1"], "model A restored after B")
        let recreated = GUISettings.load(for: environmentA.modelPath(name), defaults: store)
        equal(recreated.parallelSlots, 1, "recreated settings restore model A")
        let cli = try LaunchCore.plan(.llama, model: name, environment: environmentA).arguments
        equal(cli.contains("--parallel"), false, "CLI argv remains unchanged")
        store.set(1024, forKey: "batchSize")
        let unsaved = GUISettings.load(for: root + "/unprofiled.gguf", defaults: store)
        equal(unsaved.batchSize, 1024, "legacy global batch is the untuned model fallback")
        equal(unsaved.parallelSlots == nil, true, "untuned model keeps native automatic parallelism")
        let normalized = URL(fileURLWithPath: modelsA + "/sub/../" + name).path
        GUISettings.saveModelTuning(tuningA, for: normalized, defaults: store)
        equal(GUISettings.load(for: modelsA + "/" + name, defaults: store).contextSize, 4096,
              "profile keys use normalized absolute model paths")
        let profilesKey = "modelTuningProfiles"
        store.set([
            URL(fileURLWithPath: modelsA + "/" + name).standardized.path: [
                "contextSize": "bad", "batchSize": 1024, "kvCacheType": "f16", "parallelSlots": "1"
            ],
            URL(fileURLWithPath: modelsB + "/" + name).standardized.path: [
                "contextSize": tuningB.contextSize, "batchSize": tuningB.batchSize,
                "kvCacheType": tuningB.kvCacheType, "parallelSlots": "4"
            ]
        ], forKey: profilesKey)
        let malformed = GUISettings.load(for: modelsA + "/" + name, defaults: store)
        equal(malformed.modelTuning(), ModelTuning.fallback, "malformed tuning uses safe defaults")
        equal(GUISettings.load(for: modelsB + "/" + name, defaults: store).contextSize, 32768,
              "malformed profile does not discard unrelated valid profile")
        var reset = GUISettings.load(from: store)
        reset.reset(defaults: store)
        equal(store.object(forKey: profilesKey) == nil && store.object(forKey: "batchSize") == nil,
              true, "global reset clears profiles and legacy batch")
        print("PASS: per-model tuning profiles distinguish model roots and restore after reload")
    }

    static func checkGUIPort(store: UserDefaults, model: String, environment: LaunchEnvironment) throws {
        var env = environment
        func port(_ profile: LaunchProfile, custom: [String] = []) throws -> UInt16 {
            let plan = try LaunchCore.plan(profile, model: model, custom: custom, environment: env)
            equal(Array(plan.arguments[(plan.arguments.firstIndex(of: "--port")! + 1)...].prefix(1)),
                  [String(plan.endpoint.port)], "launch argv agrees with endpoint")
            return plan.endpoint.port
        }
        func gui() -> LaunchProfile { .gui(GUISettings.load(from: store)) }
        equal(try port(gui()), 11434, "old preferences default to port 11434")
        store.set("8001", forKey: "serverPort")
        equal(try port(gui()), 8001, "saved GUI port selected in generated launch")
        equal(GUISettings.load(from: store).batchSize, 1024, "old batch preference preserved")
        let custom = ["-m", env.modelPath(model)]
        equal(try port(gui(), custom: custom), 8001, "omitted custom port uses saved GUI port")
        for cli in [LaunchProfile.llama, .modelsServe] {
            equal(try port(cli), 11434, "CLI ignores the saved GUI port")
        }
        env.env["LLAMA_SERVER_PORT"] = "8002"
        for profile in [gui(), .llama, .modelsServe] {
            equal(try port(profile), 8002, "environment overrides the generated port")
        }
        equal(try port(gui(), custom: custom), 8002, "omitted custom port prefers environment")
        equal(try port(gui(), custom: custom + ["--port", "08003"]), 8003, "explicit custom port wins")
        env.env["LLAMA_SERVER_PORT"] = "+8002"
        rejects("LLAMA_SERVER_PORT") { _ = try port(gui(), custom: custom + ["--port", "8003"]) }
        env.env.removeValue(forKey: "LLAMA_SERVER_PORT")
        env.env["LLAMA_SERVER_HOST"] = "0.0.0.0"
        rejects("LLAMA_SERVER_HOST") { _ = try port(gui(), custom: custom + ["--host", "127.0.0.1"]) }
        env.env.removeValue(forKey: "LLAMA_SERVER_HOST")
        for corrupt in ["", "0", "65536", " 8001", "+8001", "８００１", "8001.0", 8001.5, true, ["8001"]] as [Any] {
            store.set(corrupt, forKey: "serverPort")
            equal(try port(gui()), 11434, "corrupt persisted GUI port: \(corrupt)")
        }
        store.set("8001", forKey: "serverPort")
        var settings = GUISettings.load(from: store)
        settings.reset(defaults: store)
        equal(store.object(forKey: "serverPort") == nil, true, "Reset All removes the persisted port")
        equal(try port(gui()), 11434, "Reset All survives reload")
        store.set(1024, forKey: "batchSize")
        print("PASS: saved GUI port, legacy and corrupt preferences, reset, custom/environment precedence and unchanged CLI")
        try checkGUIHost(store: store, model: model, environment: environment)
    }

    static func checkGUIHost(store: UserDefaults, model: String, environment: LaunchEnvironment) throws {
        var env = environment
        let fixture = "100.115.189.67", ipv6 = "fd12::beef"
        var assigned = Set([Bind.standard.host, "::1", fixture, ipv6])
        env.bindAddressAvailability = { address in
            switch address.text {
            case "192.0.2.255": return .broadcast
            case "192.0.2.1": return .ambiguous
            default: return assigned.contains(address.text) ? .assigned : .unassigned
            }
        }
        func plan(_ custom: [String] = []) throws -> LaunchPlan {
            try LaunchCore.plan(.gui(GUISettings.load(from: store)), model: model, custom: custom, environment: env)
        }
        func launch(_ host: String, _ port: UInt16, custom: [String] = [], _ label: String) throws {
            let actual = try plan(custom), expected = Bind(host: host, port: port)
            equal(actual.endpoint, expected, label)
            let argv = actual.arguments
            equal(Array(custom.isEmpty ? argv[2..<6] : argv[0..<4]), expected.arguments, "\(label) argv")
        }
        try launch("127.0.0.1", 11434, "default GUI host and port")
        var settings = GUISettings.load(from: store)
        try settings.selectServerHost(fixture, defaults: store, check: env.bindAddressAvailability)
        try settings.selectServerPort("8001", defaults: store)
        try launch(fixture, 8001, "persisted GUI host and port")
        let custom = ["-m", env.modelPath(model)]
        env.env["LLAMA_SERVER_HOST"] = "FD12:0:0:0::BEEF"
        try launch(ipv6, 8001, "environment host overrides only host")
        env.env["LLAMA_SERVER_PORT"] = "8002"
        try launch(fixture, 8002, custom: custom + ["--host", fixture], "custom host keeps environment port")
        try launch(ipv6, 8003, custom: custom + ["--port", "8003"], "custom port keeps environment host")
        env.env.removeValue(forKey: "LLAMA_SERVER_HOST")
        try launch(fixture, 8003, custom: custom + ["--port", "8003"], "custom port keeps saved host")
        env.env.removeValue(forKey: "LLAMA_SERVER_PORT")
        try launch(ipv6, 8001, custom: custom + ["--host", ipv6], "custom host keeps saved port")
        try launch("127.0.0.1", 8001, custom: custom + ["--host", "localhost"], "explicit localhost compatibility")
        env.env["LLAMA_SERVER_HOST"] = "127.4.3.2"
        rejects("not assigned") { _ = try plan() }
        let cli = try LaunchCore.plan(.llama, model: model, environment: env)
        equal(cli.endpoint, Bind(host: "127.4.3.2", port: 11434), "CLI loopback alias unchanged")
        env.env.removeValue(forKey: "LLAMA_SERVER_HOST")
        assigned.remove(fixture)
        rejects("not assigned") { _ = try plan() }
        try launch(ipv6, 8001, custom: custom + ["--host", ipv6], "valid override bypasses unavailable saved host")

        for (saved, diagnostic) in [
            ("localhost", "numeric unicast IP"), ("example.org", "numeric unicast IP"),
            ("0.0.0.0", "numeric unicast IP"), ("::", "numeric unicast IP"),
            ("224.0.0.1", "numeric unicast IP"), ("ff02::1", "numeric unicast IP"),
            ("255.255.255.255", "numeric unicast IP"), ("192.0.2.255", "broadcast address"),
            ("192.0.2.1", "multiple local interfaces"), ("127.1", "numeric unicast IP"),
            ("0177.0.0.1", "numeric unicast IP"), ("[::1]", "numeric unicast IP"),
            ("::ffff:127.0.0.1", "numeric unicast IP"), ("::FFFF:7f00:1", "numeric unicast IP"),
            ("::127.0.0.1", "numeric unicast IP"), ("fe80::1", "requires a scope"),
            ("fe80::1%en0", "scoped addresses"), ("127.0.0.1\0", "numeric unicast IP"),
            ("127.0.0.1,::1", "numeric unicast IP"), (" 127.0.0.1", "numeric unicast IP"),
        ] {
            store.set(saved, forKey: "serverHost")
            rejects(diagnostic) { _ = try plan() }
        }
        store.set(42, forKey: "serverHost")
        rejects("Server Host") { _ = try plan() }
        settings.resetServerHost(defaults: store)
        try launch("127.0.0.1", 8001, "host-only reset preserves port")
        settings.resetServerPort(defaults: store)
        print("PASS: GUI host validation, assigned fixture argv, independent overrides, and unchanged CLI alias")
    }

    static func checkResolversAndPlans(in root: String) throws {
        let fm = FileManager.default
        func directory(_ path: String) throws { try fm.createDirectory(atPath: path, withIntermediateDirectories: true) }
        func file(_ path: String, mode: Int = 0o644) throws {
            try Data().write(to: URL(fileURLWithPath: path))
            try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
        }
        let prefixA = root + "/brew a", prefixB = root + "/brew b", pathDir = root + "/PATH ; dir"
        let first = prefixA + "/bin/llama-server", second = prefixB + "/bin/llama-server"
        let pathBin = pathDir + "/llama-server", override = root + "/literal ; $server"
        for path in [prefixA + "/bin", prefixB + "/bin", pathDir] { try directory(path) }
        try file(first, mode: 0o755); try file(second, mode: 0o755); try file(pathBin)
        try fm.createSymbolicLink(atPath: override, withDestinationPath: first)
        var environment = LaunchEnvironment(env: ["PATH": "\(pathDir):\(prefixB)/bin", "HOME": root + "/env home"],
                                            home: root + "/account home", cwd: root,
                                            homebrewPrefixes: [prefixA, prefixB])
        equal(environment.modelsDirectory, root + "/env home/.models", "HOME default")
        environment.env.removeValue(forKey: "HOME")
        equal(environment.modelsDirectory, root + "/account home/.models", "account-home fallback")
        environment.env["LLAMA_MODELS_DIR"] = "models [x] ; space"
        let models = root + "/models [x] ; space"
        equal(environment.modelsDirectory, models, "relative directory override")
        try directory(models)
        equal(try environment.serverExecutable(), second, "skip nonexecutable PATH entry, then PATH before Homebrew")
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: pathBin)
        equal(try environment.serverExecutable(), pathBin, "PATH order")
        environment.env["LLAMA_SERVER_BIN"] = "literal ; $server"
        equal(try environment.serverExecutable(), override, "explicit relative symlink wins")
        for bad in [root + "/missing", pathDir] {
            environment.env["LLAMA_SERVER_BIN"] = bad
            rejects("LLAMA_SERVER_BIN is not an executable regular file: \(bad)") { _ = try environment.serverExecutable() }
        }
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: pathBin)
        environment.env["LLAMA_SERVER_BIN"] = pathBin
        rejects("LLAMA_SERVER_BIN") { _ = try environment.serverExecutable() }
        environment.env.removeValue(forKey: "LLAMA_SERVER_BIN")
        environment.env.removeValue(forKey: "PATH")
        equal(try environment.serverExecutable(), first, "first Homebrew prefix")
        try fm.removeItem(atPath: first)
        equal(try environment.serverExecutable(), second, "second Homebrew prefix")
        environment.homebrewPrefixes = []
        rejects("Install llama.cpp or set LLAMA_SERVER_BIN") { _ = try environment.serverExecutable() }
        let localBin = root + "/llama-server"
        try file(localBin, mode: 0o755)
        environment.env["PATH"] = ":\(prefixB)/bin"
        equal(try environment.serverExecutable(), localBin, "empty PATH entry refers to current directory")
        environment.env["LLAMA_SERVER_BIN"] = second

        let name = "model ; ' \" $|[x].gguf", draft = "draft space.gguf"
        let mainPath = models + "/" + name, draftPath = models + "/" + draft
        try file(mainPath)
        let gui = LaunchProfile.gui(GUISettings())
        let shared = ["-ngl", "99", "--ctx-size", "16384"]
        let cache = ["--threads", "8", "--cache-type-k", "q8_0", "--cache-type-v", "q8_0"]
        let templates = ["--jinja"]
        let idle = ["--sleep-idle-seconds", "180"]
        let base = ["-m", mainPath, "--host", "127.0.0.1", "--port", "11434"]
        let guiTail = cache + templates + ["--metrics"] + idle + ["-fa", "auto"]
        let guiArgs = base + shared + ["--batch-size", "2048"] + guiTail
        equal(try LaunchCore.plan(gui, model: name, environment: environment).arguments, guiArgs, "GUI default argv")
        equal(try LaunchCore.plan(gui, model: name, draft: draft, environment: environment).arguments, guiArgs, "GUI missing optional draft")
        let editorModelPath = models + "/not selected.gguf"
        let editorArgs = ["-m", editorModelPath] + guiArgs.dropFirst(2)
        equal(try LaunchCore.guiArguments(GUISettings(), modelPath: editorModelPath, draftPath: draftPath, environment: environment),
              editorArgs, "GUI editor seed omits missing draft without requiring a main model")
        rejects("Draft model not found: \(draftPath)") { _ = try LaunchCore.plan(.llama, model: name, draft: draft, environment: environment) }
        rejects("Model not found: \(models)/gone.gguf") { _ = try LaunchCore.plan(.modelsServe, model: "gone.gguf", environment: environment) }
        let suite = "LaunchCoreTests.\(UUID().uuidString)"
        func defaults() -> UserDefaults { UserDefaults(suiteName: suite)! }
        let store = defaults()
        defer { store.removePersistentDomain(forName: suite) }
        var fresh = GUISettings.load(from: store)
        equal(fresh.batchSize, 2048, "fresh GUI batch")
        fresh.selectBatchSize(1024, defaults: store)
        equal(fresh.batchSize, 1024, "current GUI batch")
        var reloaded = GUISettings.load(from: defaults())
        equal(reloaded.batchSize, 1024, "persisted GUI batch")
        try checkGUIPort(store: store, model: name, environment: environment)
        let selectedArgs = base + shared + ["--batch-size", "1024"] + guiTail
        equal(try LaunchCore.plan(.gui(reloaded), model: name, environment: environment).arguments,
              selectedArgs, "reloaded GUI launch")
        equal(try LaunchCore.guiArguments(reloaded, modelPath: editorModelPath, environment: environment),
              ["-m", editorModelPath] + selectedArgs.dropFirst(2), "reloaded GUI editor seed")
        reloaded.reset(defaults: defaults())
        equal(reloaded.batchSize, 2048, "reset current GUI batch")
        equal(store.object(forKey: "batchSize") == nil, true, "reset removes persisted batch")
        equal(GUISettings.load(from: defaults()).batchSize, 2048, "reset survives reload")
        for invalid in [777, "1024", 512.5] as [Any] {
            store.set(invalid, forKey: "batchSize")
            equal(GUISettings.load(from: defaults()).batchSize, 2048, "invalid GUI batch: \(invalid)")
        }

        try file(draftPath)
        let spec = ["--spec-draft-model", draftPath, "--spec-draft-type-k", "q8_0", "--spec-draft-type-v", "q8_0", "--spec-type", "draft-simple"]
        equal(try LaunchCore.guiArguments(GUISettings(), modelPath: editorModelPath, draftPath: draftPath, environment: environment),
              editorArgs + spec, "GUI editor seed includes existing draft without requiring a main model")
        equal(try LaunchCore.plan(gui, model: name, draft: draft, environment: environment).arguments,
              guiArgs + spec, "GUI launch includes existing draft")
        var cliTail: [String] = cache
        cliTail.append(contentsOf: ["-fa", "auto"])
        cliTail.append(contentsOf: templates)
        cliTail.append("--metrics")
        cliTail.append(contentsOf: idle)
        let llamaArgs = shared + ["--batch-size", "512"] + cliTail
        equal(try LaunchCore.plan(.llama, model: name, environment: environment).arguments, base + llamaArgs, "llama default argv")
        equal(try LaunchCore.plan(.llama, model: name, draft: draft, environment: environment).arguments, base + spec + llamaArgs, "llama spec argv")
        let serve = try LaunchCore.plan(.modelsServe, model: name, environment: environment)
        equal(serve.executable, second, "plan resolves the executable")
        equal(serve.arguments, base + shared + cliTail, "models serve argv")

        var settings = GUISettings(contextSize: 4096, kvCacheType: "f16", useMlock: true,
                                   useHighPrio: true, useFlashAttn: false, sampling: .creative)
        let tuned = base + ["-ngl", "99", "--ctx-size", "4096", "--batch-size", "2048", "--threads", "8", "--cache-type-k", "f16", "--cache-type-v", "f16"]
        let creative = ["--temp", "0.80", "--top-p", "0.95", "--top-k", "40", "--min-p", "0.02", "--repeat-penalty", "1.15",
                        "--dry-multiplier", "0.80", "--dry-base", "1.75", "--dry-allowed-length", "2", "--xtc-probability", "0.50", "--xtc-threshold", "0.10"]
        let tunedBase = tuned + templates + ["--metrics"] + idle + ["--mlock", "--prio", "2"]
        equal(try LaunchCore.plan(.gui(settings), model: name, draft: draft, environment: environment).arguments,
              tunedBase + spec + creative, "GUI toggles, draft and creative preset")
        settings.sampling = .reasoning
        equal(try LaunchCore.guiArguments(settings, modelPath: mainPath, environment: environment),
              tunedBase + ["--temp", "1.00", "--top-p", "1.00", "--top-k", "0", "--min-p", "0.00", "--repeat-penalty", "1.00"], "reasoning preset")
        settings.sampling = .structured
        equal(try LaunchCore.guiArguments(settings, modelPath: mainPath, environment: environment),
              tunedBase + ["--temp", "0.30", "--top-p", "0.70", "--top-k", "20", "--min-p", "0.10", "--repeat-penalty", "1.00"], "structured preset")

        let tokens = ["-m", mainPath, "--other", "$(not a command);*", "", "line\nbreak", "back\\slash", "a'b"]
        equal(try ArgumentText.parse(ArgumentText.render(tokens)), tokens, "argument editor round trip")
        equal(try ArgumentText.parse(#"--prompt "a b" literal\ space '$HOME' ; *"#),
              ["--prompt", "a b", "literal space", "$HOME", ";", "*"], "quotes without shell expansion")
        rejects("Unclosed quote or trailing backslash") { _ = try ArgumentText.parse("'unfinished") }
        rejects("Unclosed quote or trailing backslash") { _ = try ArgumentText.parse("trailing\\") }
        func endpointArgs(_ args: [String]) -> [String] {
            args.indices.filter { ["--host", "--port"].contains(args[$0]) }
                .flatMap { Array(args[$0...$0+1]) }
        }
        equal(try LaunchCore.plan(gui, model: name, custom: [], environment: environment).arguments,
              guiArgs, "empty custom uses generated argv")
        equal(endpointArgs(try LaunchCore.plan(gui, model: "", draft: draft, custom: tokens, environment: environment).arguments),
              ["--host", "127.0.0.1", "--port", "11434"], "custom argv without bind flags must explicitly stay on loopback")
        environment.env["LLAMA_SERVER_HOST"] = "::1"
        environment.env["LLAMA_SERVER_PORT"] = "065535"
        for profile in [gui, .llama, .modelsServe] {
            equal(endpointArgs(try LaunchCore.plan(profile, model: name, environment: environment).arguments),
                  ["--host", "::1", "--port", "65535"], "configured endpoint in all generated profiles")
        }
        let custom = ["-m", "--host.gguf", "--ctx-size", "4096"]
        let edited = try LaunchCore.plan(gui, model: "", custom: custom + ["--host", "::1"], environment: environment)
        equal(endpointArgs(edited.arguments), ["--host", "::1", "--port", "65535"], "custom host overrides only its own field")
        equal(edited.arguments.filter { !["--host", "::1", "--port", "65535"].contains($0) },
              custom, "custom keeps other tokens, including a flag-like model filename")
        let seeded = try LaunchCore.plan(gui, model: "", custom: guiArgs, environment: environment)
        equal(seeded.arguments, ["--host", "127.0.0.1", "--port", "11434"] + guiArgs.filter {
            !["--host", "127.0.0.1", "--port", "11434"].contains($0)
        }, "unchanged canonical editor argv is accepted with no duplicates")
        for host in ["", "0.0.0.0", "::", "192.0.2.1", "127.1", "127.0.0.256", "[::1]", "::ffff:127.0.0.1", "example.org", "/tmp/server.sock"] {
            environment.env["LLAMA_SERVER_HOST"] = host
            rejects("LLAMA_SERVER_HOST") { _ = try LaunchCore.plan(gui, model: name, environment: environment) }
            environment.env["LLAMA_SERVER_HOST"] = "localhost"
            rejects("--host") { _ = try LaunchCore.plan(gui, model: "", custom: tokens + ["--host", host], environment: environment) }
        }
        for port in ["", "0", "65536", " 123", "123 ", "+123", "1.0", "１２３", "99999999999999999999999999"] {
            environment.env["LLAMA_SERVER_PORT"] = port
            rejects("LLAMA_SERVER_PORT") { _ = try LaunchCore.plan(.llama, model: name, environment: environment) }
            environment.env["LLAMA_SERVER_PORT"] = "1"
            rejects("--port") { _ = try LaunchCore.plan(gui, model: "", custom: tokens + ["--port", port], environment: environment) }
        }
        equal(endpointArgs(try LaunchCore.plan(.modelsServe, model: name, environment: environment).arguments),
              ["--host", "127.0.0.1", "--port", "1"], "localhost is numeric and port 1 is valid")
        for flags in [["--host"], ["--port"], ["--host", "::1", "--host", "::1"], ["--port", "1", "--port", "1"],
                      ["--host=::1"], ["--port=123"], ["--unix-socket", "fixture.sock"], ["--unix_socket", "fixture.sock"],
                      ["--service-sock", "fixture.sock"], ["--service_sock", "fixture.sock"],
                      ["--service-sock=fixture.sock"], ["--service_sock=fixture.sock"], ["--host\0suffix", "0.0.0.0"]] {
            rejects("Custom Flags") { _ = try LaunchCore.plan(gui, model: "", custom: tokens + flags, environment: environment) }
        }

        environment.env["LLAMA_SERVER_PORT"] = "23456"
        let ordinary = try LaunchCore.plan(gui, model: "", custom: ["-m", "fixture.gguf"], environment: environment)
        equal(ordinary.endpoint, Bind(host: "127.0.0.1", port: 23456), "ordinary custom launch keeps the configured endpoint")
        equal(ordinary.arguments, ["--host", "127.0.0.1", "--port", "23456", "-m", "fixture.gguf"],
              "ordinary custom launch protects the endpoint prefix and preserves custom argv")

        // A built-in preset can overwrite the port even after the validated endpoint prefix.
        let acceptedPresets = ["--embd-gemma-default", "--embd_gemma_default"].filter { preset in
            (try? LaunchCore.plan(gui, model: "", custom: custom + [preset], environment: environment)) != nil
        }
        equal(acceptedPresets, [], "custom launch must reject port-changing presets")

        let sensitive = ["--api-key", "--api_key_file", "--tools", "--tools-runtime", "--server-tools",
                         "-ag", "--agent", "--ui-agent", "--webui-mcp-proxy", "--ui-mcp-proxy",
                         "--ui_mcp_proxy_allow_private_urls", "--mcp-servers-config", "--mcp-servers-json",
                         "--allow-unauthenticated-tools", "--webui-config-file", "--ui-config",
                         "--models-preset", "--models-dir", "--config", "--hf-repo", "--connect-code"]
        let privateValue = "do-not-echo-custom-value"
        for flag in sensitive {
            for spelling in [[flag, privateValue], ["\(flag)=\(privateValue)"]] {
                do {
                    _ = try LaunchCore.plan(gui, model: "", custom: custom + spelling, environment: environment)
                    fail("accepted restricted Custom Flags option \(flag)")
                } catch {
                    equal(error.localizedDescription.contains(privateValue), false, "Custom Flags diagnostic must not echo input")
                }
            }
        }
        equal(try LaunchCore.plan(gui, model: "", custom: custom + ["--temp", "0.8", "--jinja"], environment: environment).arguments,
              ordinary.endpoint.arguments + custom + ["--temp", "0.8", "--jinja"], "ordinary inference flags stay usable")

        for optIn in ["", "true", "01", " 1", "2"] {
            environment.env["LLAMA_SERVER_ALLOW_REMOTE"] = optIn
            rejects("LLAMA_SERVER_ALLOW_REMOTE") { _ = try LaunchCore.plan(.llama, model: name, environment: environment) }
        }
        environment.env["LLAMA_SERVER_ALLOW_REMOTE"] = "1"
        environment.env["LLAMA_SERVER_HOST"] = "192.0.2.1"
        for profile in [gui, .llama, .modelsServe] {
            rejects("LLAMA_SERVER_HOST") { _ = try LaunchCore.plan(profile, model: name, environment: environment) }
        }
        environment.env["LLAMA_SERVER_HOST"] = "::1"
        rejects("Custom Flags") { _ = try LaunchCore.plan(gui, model: name, custom: custom, environment: environment) }
        let fixtureKey = "fixture_key_with_32_or_more_characters"
        environment.readBackendKey = { Data(fixtureKey.utf8) }
        let secured = try LaunchCore.plan(gui, model: name, environment: environment)
        equal(secured.credential?.value == fixtureKey, true, "generated GUI auth uses the provisioned key")
        equal(secured.arguments.contains(where: { $0.contains(fixtureKey) }), false, "GUI argv never contains the key")
        equal(secured.endpoint, Bind(host: "::1", port: 23456), "GUI auth stays on IPv6 loopback")
        environment.readBackendKey = { fail("local mode tried to read Keychain") }
        environment.env["LLAMA_SERVER_ALLOW_REMOTE"] = "0"
        equal(try LaunchCore.plan(.llama, model: name, environment: environment).credential == nil, true, "explicit local mode")
    }
}
