import Foundation

signal(SIGPIPE, SIG_IGN)
let env = ProcessInfo.processInfo.environment
var descriptors: [Int32] = []
let profile = env["PROFILE_FIXTURE"]
let args = Array(CommandLine.arguments.dropFirst())
let model = args.first == "-m" ? URL(fileURLWithPath: args[1]).lastPathComponent : ""
let embeddingModel = model.hasPrefix("nomic-embed-text-v1.5.")
let embedded = args.contains("--embeddings")
if let profile, profile.hasSuffix("/wrong-role"), !model.isEmpty {
    try Data().write(to: URL(fileURLWithPath: profile).appending(path: "spawn-\(getpid())"))
}
if embedded, let profile, FileManager.default.fileExists(atPath: profile + "/delay-stop") {
    signal(SIGTERM, SIG_IGN)
    DispatchQueue.global().async {
        for _ in 0..<1000 {
            if !FileManager.default.fileExists(atPath: profile + "/delay-stop") { break }
            usleep(10_000)
        }
        exit(0)
    }
}
let advertised = embeddingModel ? "fixture/embeddings:v1.5" : "fixture/chat:current"
if let directory = env["SERVER_LOG_FIXTURE"] {
    func marker(_ name: String) -> Bool { FileManager.default.fileExists(atPath: directory + "/" + name) }
    func mark(_ name: String) { precondition(FileManager.default.createFile(atPath: directory + "/" + name, contents: nil)) }
    @discardableResult
    func emit(_ text: String, to fd: Int32) -> Bool {
        text.utf8CString.withUnsafeBufferPointer { bytes in
            var offset = 0
            while offset < bytes.count - 1 {
                let n = write(fd, bytes.baseAddress! + offset, bytes.count - 1 - offset)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                offset += n
            }
            return true
        }
    }
    if args == ["--late-log-writer"] {
        for _ in 0..<800 {
            if marker("late") { break }
            usleep(10_000)
        }
        if !emit("main: exiting due to model loading error\n", to: STDERR_FILENO) && errno == EPIPE {
            mark("late-closed")
        }
        mark("late-attempted")
        exit(0)
    }
    if !model.isEmpty {
        DispatchQueue.global().async {
            if embeddingModel {
                emit("main: starting the main loop...\n", to: STDERR_FILENO)
                emit("Authorization: Bearer \(env["LLAMA_API_KEY"] ?? "raw-log-canary")\n", to: STDOUT_FILENO)
                while !marker("exit-embed") { usleep(10_000) }
                emit("main: cleaning up before exit...\nmain: exiting due to model loading error", to: STDERR_FILENO)
                exit(7)
            } else if marker("restart") {
                emit("main: exiting due to model loading error\n", to: STDERR_FILENO)
            } else if marker("replacement") {
                emit("main: model loaded\n", to: STDOUT_FILENO)
            } else {
                emit("main: load", to: STDOUT_FILENO)
                emit("main: starting the main loop...\n", to: STDERR_FILENO)
                usleep(50_000)
                emit("ing model\n", to: STDOUT_FILENO)
                emit("POST /v1/chat/completions HTTP/1.1\nAuthorization: Bearer raw-log-", to: STDOUT_FILENO)
                usleep(50_000)
                emit("canary\nX-Request-ID: raw-log-canary\n{\"prompt\":\"raw-log-canary\",\n \"completion\":\"raw-log-canary\", \"embedding\":[987654]}\n", to: STDOUT_FILENO)
                emit("main: exiting due to model loading error raw-log-canary\n", to: STDERR_FILENO)
                emit("raw-log-canary https://fixture.invalid/private /private/fixture-model LLAMA_ARG_SECRET\n", to: STDERR_FILENO)
                emit(String(repeating: "x", count: 131_072) + "main: exiting due to model loading error\n", to: STDOUT_FILENO)
                emit("main: model loaded\n", to: STDOUT_FILENO)
                let writer = Process()
                writer.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
                writer.arguments = ["--late-log-writer"]
                try! writer.run()
                mark("initial-written")
                while !marker("flood") { usleep(10_000) }
                emit(String(repeating: "main: starting the main loop...\n", count: 512), to: STDERR_FILENO)
                mark("flood-active")
                let batch = String(repeating: "raw-log-canary\nmain: starting the main loop...\n", count: 512)
                while true { emit(batch, to: STDERR_FILENO) }
            }
        }
    }
}
if URL(fileURLWithPath: CommandLine.arguments[0]).lastPathComponent == "controlled-llama-server" {
    let log = URL(fileURLWithPath: profile!).appending(path: "\(getpid()).argv")
    try JSONEncoder().encode(args).write(to: log, options: .atomic)
    dispatchMain() // Record real spawn arguments, without opening any socket.
}
if let directory = env["SERVER_MEMORY_FIXTURE"], embeddingModel {
    DispatchQueue.global().async {
        while !FileManager.default.fileExists(atPath: directory + "/exit-embed") { usleep(10_000) }
        exit(0)
    }
}
if args.first == "-m" {
    let host = args.firstIndex(of: "--host").map { args[$0 + 1] } ?? "127.0.0.1"
    let port = args.firstIndex(of: "--port").map { UInt16(args[$0 + 1])! } ?? 0
    if let expected = env["LLAMA_SERVER_HOST"] { precondition(host == expected) }
    let hostPort = env["HOST_PORT_FIXTURE"]
    if let hostPort {
        // Record attempted spawns even if they lose the bind.
        let log = URL(fileURLWithPath: hostPort).appending(path: "\(getpid()).argv")
        try JSONEncoder().encode(args).write(to: log, options: .atomic)
    }
    let v6 = host.contains(":")
    let fd = socket(v6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0)
    precondition(fd >= 0)
    var enabled: Int32 = 1
    if env["MENU_DIRECT_HOST"] != nil || profile != nil || hostPort != nil {
        // A replacement can bind despite its predecessor's TIME_WAIT sockets.
        precondition(setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0)
    }
    func bindAddress<T>(_ address: inout T) -> Int32 {
        withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<T>.size)) }
        }
    }
    let result: Int32
    if v6 {
        precondition(setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0)
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = port.bigEndian
        precondition(inet_pton(AF_INET6, host, &address.sin6_addr) == 1)
        result = bindAddress(&address)
    } else {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        precondition(inet_pton(AF_INET, host, &address.sin_addr) == 1)
        result = bindAddress(&address)
    }
    guard result == 0 else { exit(1) }
    precondition(listen(fd, 10) == 0)
    descriptors = [fd]
} else {
    descriptors = CommandLine.arguments.dropFirst().map { Int32($0)! }
}
for fd in descriptors {
    let duplicate = dup(fd) // A duplicate descriptor is not another endpoint.
    DispatchQueue.global().async {
        while true {
            var peer = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let client = withUnsafeMutablePointer(to: &peer) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(fd, $0, &length) }
            }
            guard client >= 0 else { return }
            defer { close(client) }
            if let host = env["MENU_DIRECT_HOST"], peer.sin_addr.s_addr != inet_addr(host) { continue }
            var buffer = [UInt8](repeating: 0, count: 4096)
            let n = read(client, &buffer, buffer.count)
            guard n > 0 else { continue }
            var request = String(decoding: buffer.prefix(n), as: UTF8.self)
            if request.hasPrefix("POST ") {
                let parts = request.components(separatedBy: "\r\n\r\n")
                let length = parts[0].lowercased().components(separatedBy: "\r\n")
                    .first { $0.hasPrefix("content-length:") }?.split(separator: ":").last
                let wanted = length.flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } ?? 0
                var remaining = wanted - (parts.dropFirst().joined(separator: "\r\n\r\n").utf8.count)
                while remaining > 0 && remaining <= 4096 {
                    let count = read(client, &buffer, min(remaining, buffer.count))
                    if count <= 0 { break }
                    request += String(decoding: buffer.prefix(count), as: UTF8.self)
                    remaining -= count
                }
            }
            let marker = env["CLOSE_AFTER"] ?? profile.map { $0 + (embeddingModel ? "/close-embed" : "/close-chat") }
            if let marker, FileManager.default.fileExists(atPath: marker) {
                close(duplicate)
                close(fd)
                return
            }
            if let marker = env["REQUEST_LOG"] {
                let log = open(marker, O_CREAT | O_WRONLY, 0o600)
                precondition(log >= 0)
                close(log)
            }
            func fixtureReply(_ key: String) -> String {
                let body = try! String(contentsOfFile: env[key]!, encoding: .utf8)
                if body == "@404" { return "404 Not Found\r\n\r\n" }
                if body == "@503" { return "503 Service Unavailable\r\n\r\n" }
                return "200 OK\r\n\r\n" + body
            }
            let route = request.split(separator: " ").dropFirst().first
            let violation = env["SERVER_LOG_FIXTURE"] != nil && env["LLAMA_API_KEY"] == nil ? nil : env["AUTH_VIOLATION"]
            let authorization = request.components(separatedBy: "\r\n").first {
                $0.lowercased().hasPrefix("authorization:")
            }?.dropFirst("authorization:".count).trimmingCharacters(in: .whitespaces)
            let keyed = env["LLAMA_API_KEY"].map { authorization == "Bearer \($0)" } ?? false
            let proofBlocked = env["BLOCK_PROOF"].map { FileManager.default.fileExists(atPath: $0) } ?? false
            let gate = profile != nil && embeddingModel ? profile! + "/embed-ready" : env["READY_GATE"]
            let chatBlocked = profile.map { !embeddingModel && FileManager.default.fileExists(atPath: $0 + "/hold-chat") } ?? false
            let ready = !chatBlocked && (gate.map { FileManager.default.fileExists(atPath: $0) } ?? true)
            let badDetails = ["/metrics", "/v1/models", "/v1/chat/completions", "/v1/embeddings"]
                .contains(route.map(String.init) ?? "") && (!keyed || proofBlocked || !ready)
            let reply: String
            switch route {
            case _ where violation != nil && (badDetails || (route == "/health" && authorization != nil)):
                precondition(FileManager.default.createFile(atPath: violation!, contents: nil))
                reply = "403 Forbidden\r\n\r\n"
            case "/props" where violation != nil:
                reply = keyed && !proofBlocked && ready
                    ? "200 OK\r\n\r\n{\"total_slots\":1,\"model_path\":\"fixture.gguf\"}"
                    : "401 Unauthorized\r\n\r\n"
            case "/health" where !ready && profile?.hasSuffix("/wrong-role") == true:
                reply = "503 Service Unavailable\r\n\r\n" + #"{"error":{"code":503,"message":"Loading model","type":"unavailable_error"}}"#
            case "/health":
                reply = ready ? "200 OK\r\n\r\n{\"status\":\"ok\"}" : "503 Service Unavailable\r\n\r\n"
            case "/metrics" where env["MENU_FIXTURE"] != nil:
                if let override = env["MENU_METRICS_STATUS"],
                   let status = try? String(contentsOfFile: override, encoding: .utf8) {
                    reply = status == "503" ? "503 Service Unavailable\r\n\r\n" : "404 Not Found\r\n\r\n"
                } else {
                    reply = fixtureReply("METRICS_FILE")
                }
            case "/metrics" where profile != nil:
                let key = embeddingModel ? "embed" : "chat"
                let value = try? String(contentsOfFile: profile! + "/\(key)-metrics", encoding: .utf8)
                if value == "disabled" { reply = "404 Not Found\r\n\r\n" }
                else if value == "stale" { reply = "503 Service Unavailable\r\n\r\n" }
                else if let value,
                        value.hasPrefix("llamacpp:") || value.hasPrefix("# HELP llamacpp:") || value.hasPrefix("# TYPE llamacpp:") {
                    reply = "200 OK\r\n\r\n" + value
                }
                else {
                    let total = Int(value ?? "") ?? (embeddingModel ? 81 : 23)
                    reply = "200 OK\r\n\r\nllamacpp:prompt_tokens_total \(total)\nllamacpp:tokens_predicted_total \(embeddingModel ? 0 : 9)\n"
                }
            case "/v1/models" where env["MENU_FIXTURE"] != nil:
                reply = fixtureReply("MODELS_FILE")
            case "/v1/models" where !model.isEmpty:
                reply = "200 OK\r\n\r\n{\"data\":[{\"id\":\"\(advertised)\"}]}"
            case "/v1/chat/completions", "/v1/embeddings":
                let ids = env["MODELS_FILE"]
                    .flatMap { try? Data(contentsOf: URL(fileURLWithPath: $0)) }
                    .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                let id = (ids?["data"] as? [[String: Any]])?.first?["id"] as? String ?? advertised
                let payload = request.range(of: "\r\n\r\n").flatMap {
                    try? JSONSerialization.jsonObject(with: Data(request[$0.upperBound...].utf8)) as? [String: Any]
                }
                let roleUnavailable = profile.map {
                    FileManager.default.fileExists(atPath: $0 + (embedded ? "/hold-embed-route" : "/hold-chat-route"))
                } ?? false
                if !ready || roleUnavailable { reply = "503 Service Unavailable\r\n\r\n" }
                else if (route == "/v1/embeddings") != embedded || model == "reject.gguf" ||
                            model.hasPrefix("trace-filename-canary-") || (embeddingModel && !embedded) {
                    reply = "501 Not Implemented\r\n\r\n{\"error\":{\"message\":\"unsupported route\"}}"
                } else if payload?["model"] as? String != id || !request.hasPrefix("POST ") {
                    reply = "400 Bad Request\r\n\r\n"
                } else if embedded && payload?["input"] is String {
                    reply = "200 OK\r\n\r\n{\"object\":\"list\",\"data\":[{\"object\":\"embedding\",\"index\":0,\"embedding\":[0.25,-0.5]}],\"model\":\"fixture\"}"
                } else if !embedded && payload?["messages"] is [[String: String]] {
                    reply = "200 OK\r\n\r\n{\"object\":\"chat.completion\",\"choices\":[{\"index\":0,\"message\":{\"role\":\"assistant\",\"content\":\"ok\"},\"finish_reason\":\"length\"}],\"model\":\"fixture\"}"
                } else { reply = "400 Bad Request\r\n\r\n" }
            default: reply = "404 Not Found\r\n\r\n"
            }
            if let profile, let route, !model.isEmpty {
                let port = args[args.firstIndex(of: "--port")! + 1]
                let fd = open(profile + "/requests", O_CREAT | O_APPEND | O_WRONLY, 0o600)
                precondition(fd >= 0)
                // Keep a multiline model filename in one record. The route
                // and response status remain the last two fields.
                let name = model.replacingOccurrences(of: "\r", with: "\\r").replacingOccurrences(of: "\n", with: "\\n")
                let record = "\(getpid()) \(port) \(name) \(route) \(reply.prefix(3))\n"
                record.utf8CString.withUnsafeBufferPointer {
                    precondition(write(fd, $0.baseAddress, $0.count - 1) == $0.count - 1)
                }
                close(fd)
            }
            if let log = env["MENU_DIRECT_LOG"], let route {
                let fd = open(log, O_CREAT | O_APPEND | O_WRONLY, 0o600)
                precondition(fd >= 0)
                let record = "\(route) \(reply.prefix(3))\n"
                record.utf8CString.withUnsafeBufferPointer { _ = write(fd, $0.baseAddress, $0.count - 1) }
                close(fd)
            }
            let response = env["RAW"] != nil ? "not HTTP" : reply
            let data = Data("HTTP/1.0 \(response)".utf8)
            data.withUnsafeBytes { _ = write(client, $0.baseAddress, $0.count) }
        }
    }
}
dispatchMain()
