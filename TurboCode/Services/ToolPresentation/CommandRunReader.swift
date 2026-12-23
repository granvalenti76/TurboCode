import Foundation

/// Reads what a finished command tool did, for the receipt under the answer.
///
/// Bash returns plain text on purpose: a structured output would reach the
/// model as escaped JSON. The host therefore reads the header its own tools
/// write before any program output, so what a program prints cannot change the
/// outcome. A call that ran nothing, such as one with invalid arguments, has no
/// such header and gives no command.
nonisolated enum CommandRunReader {
    static func read(
        id: String,
        toolName: String,
        argumentsJSON: String,
        output: String
    ) -> CommandRun? {
        switch toolName {
        case "bash":
            bash(id: id, command: argument("command", in: argumentsJSON), output: output)
        case "swift_package_manager":
            swiftPackageManager(id: id, output: output)
        case "xcode_project":
            xcode(id: id, scheme: argument("scheme", in: argumentsJSON), output: output)
        default:
            nil
        }
    }

    /// The command a call is about to run, for the row shown while it runs.
    /// Nil for calls that inspect or prepare files: they may run nothing, and
    /// the row would vanish without a result.
    static func startedCommand(toolName: String, argumentsJSON: String) -> String? {
        let action = argument("action", in: argumentsJSON)
        switch toolName {
        case "bash":
            return argument("command", in: argumentsJSON)
        case "swift_package_manager":
            return switch action {
            case "build": "swift build"
            case "test": joined("swift test", "--filter", argument("filter", in: argumentsJSON))
            case "run": joined("swift run", nil, argument("product", in: argumentsJSON))
            case "resolve", "update": "swift package \(action ?? "")"
            default: nil
            }
        case "xcode_project":
            guard let action, action == "build" || action == "test" else { return nil }
            return joined("xcodebuild \(action)", "-scheme", argument("scheme", in: argumentsJSON))
        default:
            return nil
        }
    }

    private static func joined(_ command: String, _ flag: String?, _ value: String?) -> String {
        guard let value else { return command }
        return [command, flag, value].compactMap { $0 }.joined(separator: " ")
    }

    // MARK: Bash

    private static func bash(id: String, command: String?, output: String) -> CommandRun? {
        guard let command, let outcome = BashOutcome.read(from: output) else { return nil }
        // After an approved rerun only the second attempt counts.
        let header: Substring = if let rerun = output.range(
            of: "\n\nApproved complete rerun:\n",
            options: .backwards
        ) {
            output[rerun.upperBound...]
        } else {
            output[...]
        }
        let exitCode = value("Exit code: ", in: header).flatMap { Int($0) }
        let status: CommandRun.Status = switch outcome {
        case .succeeded: .succeeded
        case .failed: .failed
        case .timedOut: .timedOut
        case .cancelled: .cancelled
        case .pathDenied: .blocked
        // Only the sandbox diagnostics are missing; the exit code still tells
        // how the command ended. Without one it never ran.
        case .diagnosticsIncomplete:
            exitCode.map { $0 == 0 ? .succeeded : .failed } ?? .blocked
        }
        return CommandRun(
            id: id,
            command: command,
            status: status,
            exitCode: exitCode,
            duration: value("Duration: ", in: header).flatMap(seconds)
        )
    }

    // MARK: Swift Package Manager

    private static func swiftPackageManager(id: String, output: String) -> CommandRun? {
        guard output.hasPrefix("Command: "),
              let command = value("Command: ", in: output[...]) else { return nil }
        let exitCode = value("Exit code: ", in: output[...]).flatMap { Int($0) }
        // The tool writes this right after the duration, before any output.
        let timedOut = output.components(separatedBy: "\n\n").dropFirst(3).first
            == "Command timed out or was cancelled."
        return CommandRun(
            id: id,
            command: withoutPackageFlags(command),
            status: timedOut ? .timedOut : (exitCode == 0 ? .succeeded : .failed),
            exitCode: exitCode,
            duration: value("Duration: ", in: output[...]).flatMap(seconds)
        )
    }

    /// The tool adds the same cache and sandbox flags to every command. They
    /// would push the part that differs out of the row.
    private static func withoutPackageFlags(_ command: String) -> String {
        [
            " --disable-sandbox",
            " --cache-path .swiftpm/cache",
            " --config-path .swiftpm/configuration",
            " --security-path .swiftpm/security"
        ].reduce(command) { $0.replacingOccurrences(of: $1, with: "") }
    }

    // MARK: Xcode

    private static func xcode(id: String, scheme: String?, output: String) -> CommandRun? {
        let lines = output.split(separator: "\n", maxSplits: 12, omittingEmptySubsequences: false)
        let title = lines.first?.split(separator: " ") ?? []
        guard title.count == 3, title[0] == "XCODE",
              title[2] == "SUCCEEDED" || title[2] == "FAILED" else { return nil }
        let status: CommandRun.Status = if title[2] == "SUCCEEDED" {
            .succeeded
        } else if lines.contains(where: { $0.hasPrefix("timeout: ") }) {
            .timedOut
        } else if lines.contains(where: { $0.hasPrefix("cancelled: ") }) {
            .cancelled
        } else {
            .failed
        }
        let name = scheme ?? lines.first { $0.hasPrefix("scheme: ") }.map {
            $0.dropFirst("scheme: ".count).components(separatedBy: " · ")[0]
        }
        return CommandRun(
            id: id,
            command: (["xcodebuild", title[1].lowercased()] + (name.map { ["-scheme", $0] } ?? []))
                .joined(separator: " "),
            status: status,
            exitCode: nil,
            duration: lines.first { $0.hasPrefix("duration: ") }
                .flatMap { seconds(String($0.dropFirst("duration: ".count))) }
        )
    }

    // MARK: Helpers

    /// First line that starts with `label`: the tools write their own lines
    /// before the output of the program.
    private static func value(_ label: String, in text: Substring) -> String? {
        text.split(separator: "\n").first { $0.hasPrefix(label) }
            .map { String($0.dropFirst(label.count)) }
    }

    /// Accepts `1.25 seconds`, `1.25s` and the exponent form of tiny durations.
    private static func seconds(_ text: String) -> Double? {
        Double(text.prefix { $0.isNumber || ".e-+".contains($0) })
    }

    private static func argument(_ name: String, in json: String) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)),
              let value = (object as? [String: Any])?[name] as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
