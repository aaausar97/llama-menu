import Foundation

signal(SIGPIPE, SIG_IGN)
let env = ProcessInfo.processInfo.environment
var descriptors: [Int32] = []
if CommandLine.arguments.dropFirst().first == "-m" {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    if env["MENU_DIRECT_HOST"] != nil {
        // A replacement binds the same exact address after the old child exits,
        // even when its completed HTTP requests have left TIME_WAIT sockets.
        var reuse: Int32 = 1
        precondition(setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout.size(ofValue: reuse))) == 0)
    }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    if env["MENU_FIXTURE"] != nil {
        let arguments = CommandLine.arguments
        let host = arguments[arguments.firstIndex(of: "--host")! + 1]
        precondition(host == env["LLAMA_SERVER_HOST"])
        precondition(inet_pton(AF_INET, host, &address.sin_addr) == 1)
        address.sin_port = UInt16(arguments[arguments.firstIndex(of: "--port")! + 1])!.bigEndian
    }
    let size = socklen_t(address.sin_len)
    withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            precondition(bind(fd, $0, size) == 0)
        }
    }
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
            let request = String(decoding: buffer.prefix(n), as: UTF8.self)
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
            let ready = env["READY_GATE"].map { FileManager.default.fileExists(atPath: $0) } ?? true
            let badDetails = (route == "/metrics" || route == "/v1/models") && (!keyed || proofBlocked || !ready)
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
            case "/v1/models" where env["MENU_FIXTURE"] != nil:
                reply = fixtureReply("MODELS_FILE")
            default: reply = "404 Not Found\r\n\r\n"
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
