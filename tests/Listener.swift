import Foundation

signal(SIGPIPE, SIG_IGN)
let env = ProcessInfo.processInfo.environment
var descriptors: [Int32] = []
let profile = env["PROFILE_FIXTURE"]
let args = Array(CommandLine.arguments.dropFirst())
let model = args.first == "-m" ? URL(fileURLWithPath: args[1]).lastPathComponent : ""
let embeddingModel = model.hasPrefix("nomic-embed-text-v1.5.")
let embedded = args.contains("--embeddings")
let advertised = embeddingModel ? "fixture/embeddings:v1.5" : "fixture/chat:current"
if URL(fileURLWithPath: CommandLine.arguments[0]).lastPathComponent == "controlled-llama-server" {
    let log = URL(fileURLWithPath: profile!).appending(path: "\(getpid()).argv")
    try JSONEncoder().encode(args).write(to: log, options: .atomic)
    dispatchMain() // Record real spawn arguments, without opening any socket.
}
if CommandLine.arguments.dropFirst().first == "-m" {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    if env["MENU_DIRECT_HOST"] != nil || profile != nil {
        // A replacement binds the same exact address after the old child exits,
        // even when its completed HTTP requests have left TIME_WAIT sockets.
        var reuse: Int32 = 1
        precondition(setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout.size(ofValue: reuse))) == 0)
    }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    if args.contains("--host"), args.contains("--port") {
        let arguments = CommandLine.arguments
        let host = arguments[arguments.firstIndex(of: "--host")! + 1]
        if let expected = env["LLAMA_SERVER_HOST"] { precondition(host == expected) }
        precondition(inet_pton(AF_INET, host, &address.sin_addr) == 1)
        address.sin_port = UInt16(arguments[arguments.firstIndex(of: "--port")! + 1])!.bigEndian
    }
    let size = socklen_t(address.sin_len)
    let result = withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) }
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
            if let marker = env["CLOSE_AFTER"], FileManager.default.fileExists(atPath: marker) {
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
            let violation = env["AUTH_VIOLATION"]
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
