import Foundation

enum TailnetValidation {
    static func fqdn(_ value: String) -> String? {
        guard value.utf8.count <= 254 else { return nil }
        let name = value.hasSuffix(".") ? String(value.dropLast()) : value
        let labels = name.utf8.split(separator: 46, omittingEmptySubsequences: false)
        guard name.utf8.count <= 253, labels.count >= 2, labels.allSatisfy({ label in
            (1...63).contains(label.count) && label.first != 45 && label.last != 45 && label.allSatisfy {
                (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45
            }
        }) else { return nil }
        return name.lowercased()
    }

    static func address(_ text: String) -> String? {
        guard text.utf8.allSatisfy({ (48...58).contains($0) || (65...70).contains($0) ||
            (97...102).contains($0) || $0 == 46 }) else { return nil }
        var v4 = in_addr()
        if inet_pton(AF_INET, text, &v4) == 1 {
            let n = UInt32(bigEndian: v4.s_addr)
            // Tailscale CGNAT, excluding its ChromeOS range and MagicDNS service address.
            guard n >> 22 == 0x6440_0000 >> 22, n >> 9 != 0x6473_5c00 >> 9, n != 0x6464_6464 else { return nil }
            return "\(n >> 24).\(n >> 16 & 255).\(n >> 8 & 255).\(n & 255)"
        }
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, text, &v6) == 1, withUnsafeBytes(of: v6, {
            $0.prefix(6).elementsEqual([0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0])
        }) else { return nil }
        var output = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &v6, &output, socklen_t(output.count)) != nil else { return nil }
        let ip = String(cString: output)
        return ip == "fd7a:115c:a1e0::53" ? nil : ip
    }
}
