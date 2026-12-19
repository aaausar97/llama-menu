import Cocoa

private final class Menu: AppDelegate {
    var rendered: NSMenu?
    override func updateMenu() { rendered = makeMenu() }
    override func sa(_ t: String, _ m: String) { print(t, m) }
    override func probe() -> Endpoint {
        Endpoint.probe(curl: modelsDir + "/curl")
    }
}

@main
struct MenuTests {
    static func main() throws {
        let root = CommandLine.arguments[1]
        let events = root + "/events"
        let menu = Menu()
        let fm = FileManager.default
        let curl = root + "/curl"
        let occupied = root + "/occupied"
        let script = """
            #!/bin/bash
            cd "${0%/*}"
            if [[ -e delay && -e events && ! -e waiting ]]; then
                touch waiting
                for ((i=0;i<200;i++)); do [[ -e delay ]] || exit 0; /bin/sleep .02; done
            fi
            [[ -e occupied ]] || exit 7
            """
        try script.write(toFile: curl, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: curl)
        func require(_ condition: @autoclosure () -> Bool, _ message: String) {
            let deadline = Date().addingTimeInterval(2)
            while !condition() {
                if Date() >= deadline { print("FAIL: \(message)"); exit(1) }
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            }
        }
        func history() -> String { (try? String(contentsOfFile: events, encoding: .utf8)) ?? "" }
        menu.customFlags = ["-c", """
            trap 'echo stop >> "$0"; exit' TERM
            echo start >> "$0"
            for ((i=0;i<150;i++)); do /bin/sleep .05; done
            """, events]
        try Data().write(to: URL(fileURLWithPath: occupied))
        menu.startServer()
        menu.checkHealth()
        menu.restartServer()
        menu.stopServer()
        menu.unload()
        require(!menu.isRunning && history().isEmpty, "external endpoint adopted")
        require(menu.rendered?.items.first?.title.contains("read-only") == true, "missing read-only status")
        for title in ["Start Server", "Stop Server", "Restart Server", "Unload Model"] {
            require(menu.rendered?.item(withTitle: title)?.isEnabled == false, "external control enabled: \(title)")
        }
        require(menu.prepareToQuit { _ in exit(1) } == .terminateNow, "external server blocked quit")
        try fm.removeItem(atPath: occupied)
        menu.checkHealth()
        print("PASS: GUI external endpoint remains read-only")

        let delay = root + "/delay"
        try Data().write(to: URL(fileURLWithPath: delay))
        menu.startServer()
        menu.startServer()
        require(history() == "start\n", "duplicate GUI launch while loading")
        require(fm.fileExists(atPath: root + "/waiting"), "startup poll not pending")
        menu.unload()
        menu.startServer()
        require(!menu.isRunning && history() == "start\nstop\n", "unload or duplicate launch during stop")
        menu.startServer()
        require(history() == "start\nstop\nstart\n", "second generation not started")
        try fm.removeItem(atPath: delay)
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        require(menu.isRunning && !menu.modelLoaded, "stale readiness marked a new child ready")
        print("PASS: GUI unload, duplicate exclusion and stale startup callback")

        try Data().write(to: URL(fileURLWithPath: occupied))
        menu.checkHealth()
        let missing = NSMenuItem()
        missing.representedObject = "missing.gguf"
        menu.switchModel(missing)
        require(menu.modelLoaded && !menu.customFlags.isEmpty && history() == "start\nstop\nstart\n", "invalid switch stopped server")
        try fm.removeItem(atPath: occupied)
        menu.restartServer()
        require(history() == "start\nstop\nstart\nstop\nstart\n", "restart did not replace owned child")
        var quit = false
        let reply = menu.prepareToQuit { quit = $0 }
        require(reply == .terminateLater, "quit did not wait for child")
        require(quit && !menu.isRunning && history().hasSuffix("start\nstop\n"), "GUI quit failed")
        print("PASS: GUI validation before switch, restart and quit")
    }
}
