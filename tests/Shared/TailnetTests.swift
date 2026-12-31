import Foundation

func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fputs("FAIL: \(message)\n", stderr); exit(1) }
}

let dualStack = """
{"BackendState":"Running","TailscaleIPs":["100.101.102.103","fd7a:115c:a1e0::abcd"],
 "Self":{"DNSName":"Box.sample.ts.net.","TailscaleIPs":["100.101.102.103","fd7a:115c:a1e0::abcd"],"CapMap":{"https":null}},
 "CurrentTailnet":{"MagicDNSSuffix":"sample.ts.net","MagicDNSEnabled":true},"CertDomains":["box.sample.ts.net"]}
"""

// v1.92.5: runServeStatus marshals ServeConfig; the foreground key is
// rands.HexString(16), and ExpandProxyTargetValue keeps this explicit target.
let exact = """
{
  "Foreground": {
    "0123456789abcdef": {
      "TCP": {
        "443": {
          "HTTPS": true
        }
      },
      "Web": {
        "box.sample.ts.net:443": {
          "Handlers": {
            "/": {
              "Proxy": "http://127.0.0.1:19001"
            }
          }
        }
      }
    }
  }
}
"""

@main struct TailnetTests {
    static func main() throws {
        let app = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
        expect(TailnetCLI.paths == [app, "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale"], "only standard absolute programs")
        let missing = TailnetCLI(executable: { _ in false }, run: { _, _ in fatalError("ran missing CLI") })
        expect(missing.detect().state == .missing, "missing CLI")
        var calls: [[String]] = []
        var reply = dualStack
        let cli = TailnetCLI(executable: { _ in true }, run: { path, args in
            expect(path == app, "never fall through from selected app")
            calls.append(args)
            return Data(reply.utf8)
        })
        let found = cli.detect()
        expect(found.state == .connected && found.addresses == ["100.101.102.103", "fd7a:115c:a1e0::abcd"], "self-only numerical addresses")
        expect(found.dnsName == "box.sample.ts.net" && found.httpsAdvertised, "normalize FQDN and require advertised HTTPS")
        expect(calls == [["status", "--json", "--peers=false"]], "status has no write or web flags")
        let homebrew = TailnetCLI(executable: { $0 == "/opt/homebrew/bin/tailscale" }, run: { path, _ in
            expect(path == "/opt/homebrew/bin/tailscale", "Homebrew detection")
            return nil
        })
        expect(homebrew.detect().state == .unavailable, "unreachable daemon is not a schema result")
        for state in ["NoState", "NeedsLogin", "NeedsMachineAuth", "Stopped", "Starting"] {
            reply = "{\"BackendState\":\"\(state)\",\"TailscaleIPs\":[\"100.101.102.103\"]}"
            let result = cli.detect()
            expect(result.state == .disconnected && result.addresses.isEmpty, "\(state) cannot authorize stale IPs")
        }
        for invalid in ["{}", "[]", "not JSON", dualStack.replacingOccurrences(of: "Running", with: "FutureState"),
                        dualStack.replacingOccurrences(of: "100.101.102.103", with: "192.168.1.2"),
                        dualStack.replacingOccurrences(of: "fd7a:115c:a1e0::abcd", with: "fd7a:115c:a1e0::abcd%utun0"),
                        dualStack.replacingOccurrences(of: "\"Self\":{", with: "\"SelfBroken\":{"),
                        dualStack.replacingOccurrences(of: "\"CurrentTailnet\"", with: "\"UnknownTailnet\""),
                        dualStack.replacingOccurrences(of: "\"100.101.102.103\",\"fd7a:115c:a1e0::abcd\"],\"CapMap", with: "\"100.101.102.107\"],\"CapMap")] {
            reply = invalid
            expect(cli.detect().state == .unsupported, "reject unexpected status or mismatched self addresses: \(invalid)")
        }
        for invalid in ["box.other.ts.net.", "x.y.sample.ts.net.", "-box.sample.ts.net.", "box.sample.ts.net..", "box/sample.ts.net."] {
            reply = dualStack.replacingOccurrences(of: "Box.sample.ts.net.", with: invalid)
            let result = cli.detect()
            expect(result.state == .connected && result.dnsName == nil && !result.httpsAdvertised, "invalid DNS disables Serve, not IP detection")
        }
        for unsupported in [dualStack.replacingOccurrences(of: "\"https\":null", with: "\"unrelated\":null"),
                            dualStack.replacingOccurrences(of: "true", with: "false"),
                            dualStack.replacingOccurrences(of: "[\"box.sample.ts.net\"]", with: "null")] {
            reply = unsupported
            expect(!cli.detect().httpsAdvertised, "all HTTPS prerequisites required")
        }
        reply = "null\n"
        expect(cli.serve(dns: "box.sample.ts.net", port: 443, gateway: 19001) == .empty, "upstream null means empty")
        expect(calls.last == ["serve", "status", "--json"], "Serve query is read-only")
        reply = "{ }"
        expect(cli.serve(dns: "box.sample.ts.net", port: 443, gateway: 19001) == .empty, "upstream empty config object")
        reply = exact
        expect(cli.serve(dns: "box.sample.ts.net", port: 443, gateway: 19001) == .exact("0123456789abcdef"), "v1.92.5 foreground HTTPS root mapping")
        for invalid in ["[]", "{\"Unknown\":{}}", "{\"AllowFunnel\":{\"box.sample.ts.net:443\":true}}",
                        "{\"TCP\":{\"443\":{\"HTTPS\":true}}}", "{\"Services\":{\"svc:other\":{\"Tun\":true}}}",
                        exact.replacingOccurrences(of: "HTTPS", with: "HTTP"),
                        exact.replacingOccurrences(of: "19001", with: "11434"),
                        exact.replacingOccurrences(of: "127.0.0.1", with: "localhost"),
                        exact.replacingOccurrences(of: "127.0.0.1:19001", with: "127.0.0.1:19001/"),
                        exact.replacingOccurrences(of: "\"/\"", with: "\"/foo\""),
                        exact.replacingOccurrences(of: "\"HTTPS\": true", with: "\"HTTPS\": false,\"HTTPS\": true"),
                        exact.replacingOccurrences(of: "\"Web\"", with: "\"AllowFunnel\":{\"box.sample.ts.net:443\":true},\"Web\"")] {
            reply = invalid
            expect(cli.serve(dns: "box.sample.ts.net", port: 443, gateway: 19001) == .blocked, "ambiguous or nonexact Serve must fail closed")
        }
        print("PASS: fixed CLI discovery, status schema, conservative HTTPS capability, and read-only exact Serve validation")
        let input = Data("injected stdin fixture".utf8)
        expect(FixedTool.capture("/bin/cat", [], input: input) == input, "fixed child securely receives piped input")
        expect(FixedTool.capture("/usr/bin/false", []) == nil, "nonzero child is not successful")
        expect(FixedTool.capture("/usr/bin/yes", []) == nil, "oversized child output is refused")
        print("PASS: fixed process stdin, exit status and bounded output")
        #if TAILNET_GATEWAY_TEST
        try gatewayTests()
        #endif
    }
}
