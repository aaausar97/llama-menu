import Foundation

signal(SIGPIPE, SIG_IGN)
let env = ProcessInfo.processInfo.environment
var descriptors: [Int32] = []
if CommandLine.arguments.dropFirst().first == "-m" {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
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
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            defer { close(client) }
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
            let response = env["RAW"] != nil ? "not HTTP" :
                request.hasPrefix("GET /health ") ? "200 OK\r\n\r\n{\"status\":\"ok\"}" : "404 Not Found\r\n\r\n"
            let data = Data("HTTP/1.0 \(response)".utf8)
            data.withUnsafeBytes { _ = write(client, $0.baseAddress, $0.count) }
        }
    }
}
dispatchMain()
