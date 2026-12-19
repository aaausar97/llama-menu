import Foundation

@main
struct LaunchHelper {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        let environment = LaunchEnvironment()
        do {
            switch args.first {
            case "model-dir" where args.count == 1:
                writeFields([environment.modelsDirectory])
            case "server-bin" where args.count == 1:
                writeFields([try environment.serverExecutable()])
            case "llama" where args.count == 1 || args == ["llama", "spec"]:
                try writePlan(LaunchCore.plan(.llama, model: LaunchCore.defaultModel,
                                              draft: args.count == 2 ? LaunchCore.defaultDraft : nil,
                                              environment: environment))
            case "models-serve" where args.count == 2:
                try writePlan(LaunchCore.plan(.modelsServe, model: args[1], environment: environment))
            default:
                throw LaunchFailure("Usage: llama-launch {model-dir|server-bin|llama [spec]|models-serve <filename>} (NUL-delimited output)")
            }
        } catch {
            FileHandle.standardError.write(Data("llama-launch: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    private static func writePlan(_ plan: LaunchPlan) { writeFields([plan.executable] + plan.arguments) }

    private static func writeFields(_ fields: [String]) {
        // The wrappers can read paths and argv verbatim, including newlines and shell metacharacters.
        FileHandle.standardOutput.write(Data((fields.joined(separator: "\0") + "\0").utf8))
    }
}
