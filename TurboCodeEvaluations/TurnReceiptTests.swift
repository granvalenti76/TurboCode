import Foundation
import Testing
@testable import TurboCode

@Suite("Turn receipt")
struct TurnReceiptTests {
    // MARK: Reading the tools' output

    @Test("A real bash run gives its command, exit code and duration", arguments: [
        ("true", CommandRun.Status.succeeded, 0),
        ("echo 'Exit code: 0'; exit 3", .failed, 3)
    ])
    func readsRealBashOutput(command: String, status: CommandRun.Status, exitCode: Int) async throws {
        let workspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("TurnReceiptTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let output = try await BashTool(
            workspaceRoot: workspace.path,
            sandboxViolationMonitor: TestBashSandboxMonitor(observations: [.complete])
        ).call(arguments: BashArguments(command: command))

        let run = try #require(read("bash", ["command": command], output))
        #expect(run.command == command)
        #expect(run.status == status)
        #expect(run.exitCode == exitCode)
        #expect(try #require(run.duration) >= 0)
    }

    @Test("After an approved rerun the second attempt counts")
    func rerunCounts() throws {
        let output = BashOutcome.succeeded.wrap("""
            First attempt:
            Exit code: 1

            Duration: 9.0 seconds

            Approved complete rerun:
            Exit code: 0

            Duration: 0.5 seconds
            """)
        let run = try #require(read("bash", ["command": "cat file"], output))
        #expect(run.exitCode == 0)
        #expect(run.duration == 0.5)
    }

    @Test("Swift Package Manager runs drop the flags the tool adds")
    func readsSwiftPackageManager() throws {
        let result = """
            Command: swift test --disable-sandbox --cache-path .swiftpm/cache --config-path \
            .swiftpm/configuration --security-path .swiftpm/security --filter A

            Exit code: 1

            Duration: 2.50s

            STDOUT:
            Command timed out or was cancelled.
            """
        let run = try #require(read("swift_package_manager", [:], result))
        #expect(run.command == "swift test --filter A")
        #expect(run.status == .failed)
        #expect(run.duration == 2.5)
    }

    @Test("Xcode builds and tests are commands, inspections are not")
    func readsXcode() throws {
        let output = "XCODE TEST FAILED\ncontainer: App.xcodeproj\nscheme: App · Debug\nduration: 12.0s\n"
        let run = try #require(read("xcode_project", [:], output))
        #expect(run.command == "xcodebuild test -scheme App")
        #expect(run.status == .failed)
        #expect(run.duration == 12)
        #expect(read("xcode_project", [:], "XCODE PROJECT\nschemes: App") == nil)
    }

    @Test("Calls that ran nothing and other tools give no command")
    func ignoresOtherOutput() {
        #expect(read("bash", ["command": " "], "Error: command cannot be empty.") == nil)
        #expect(read("swift_package_manager", [:], "Error: Package.swift was not found") == nil)
        #expect(read("read_file", ["path": "a"], "Bash outcome: succeeded") == nil)
    }

    // MARK: Timeline

    @Test("A turn keeps one block for its commands, a new turn starts another")
    @MainActor
    func timelineGroupsCommandsByTurn() {
        let store = ChatTimelineStore()
        store.blocks = [ChatBlock(kind: .user, text: "First")]
        store.presentCommandRun(run("1"))
        store.presentCommandRun(run("2"))
        store.presentCommandRun(run("2"))
        store.blocks.append(ChatBlock(kind: .user, text: "Second"))
        store.presentCommandRun(run("3"))

        #expect(store.blocks.compactMap(\.commandRuns).map { $0.map(\.id) } == [["1", "2"], ["3"]])
    }

    @Test("The receipt collects edits and commands, and is absent without them")
    func receiptCollectsTheTurn() throws {
        var commands = ChatBlock(kind: .commandRuns, text: "")
        commands.commandRuns = [run("1")]
        let answer = ChatBlock(kind: .assistant, text: "Done")
        let receipt = try #require(TurnReceipt(blocks: [commands, answer]))
        #expect(receipt.commands.map(\.id) == ["1"])
        #expect(receipt.edits.isEmpty)
        #expect(!TurnReceipt.contains(answer))
        #expect(TurnReceipt(blocks: [answer]) == nil)
    }

    // MARK: While the turn runs

    @Test("A starting call names its command only when it will run one", arguments: [
        ("bash", ["command": "ls -la"], "ls -la"),
        ("swift_package_manager", ["action": "test", "filter": "A"], "swift test --filter A"),
        ("swift_package_manager", ["action": "describe"], nil),
        ("xcode_project", ["action": "build", "scheme": "App"], "xcodebuild build -scheme App"),
        ("xcode_project", ["action": "inspect"], nil),
        ("read_file", ["path": "a"], nil)
    ] as [(String, [String: String], String?)])
    func namesTheStartedCommand(tool: String, arguments: [String: String], expected: String?) throws {
        let json = String(decoding: try JSONEncoder().encode(arguments), as: UTF8.self)
        #expect(CommandRunReader.startedCommand(toolName: tool, argumentsJSON: json) == expected)
    }

    @Test("A command is shown once, first running and then with its result")
    @MainActor
    func runningCommandGivesWayToItsResult() {
        let store = ToolInteractionStore()
        store.beginActivity(id: "read", toolName: "read_file", summary: "Reading a")
        store.beginActivity(id: "1", toolName: "bash", summary: "Running command", command: "true")
        func running(_ finished: [CommandRun]) -> [String] {
            CommandRunsPresentation.running(in: store.activities, finished: finished).map(\.id)
        }
        #expect(running([]) == ["1"])
        #expect(running([run("1")]).isEmpty)

        // Stop clears the activities, so no row keeps spinning.
        store.clearActivities()
        #expect(running([]).isEmpty)
    }

    @Test("The title counts finished, failed and running commands")
    func titles() {
        let failed = CommandRun(id: "2", command: "false", status: .failed, exitCode: 1, duration: 0)
        #expect(CommandRunsPresentation.title(finished: [], runningCount: 1) == "Running 1 command")
        #expect(CommandRunsPresentation.title(finished: [run("1")], runningCount: 0) == "Ran 1 command")
        #expect(CommandRunsPresentation.title(finished: [run("1"), failed], runningCount: 1)
            == "Ran 2 commands, 1 failed, 1 running")
    }

    // MARK: Persistence

    @Test("Commands survive saving and reloading the session")
    func commandsPersist() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TurnReceiptTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let repository = DiskConversationRepository(directoryURL: directory)
        var block = ChatBlock(kind: .commandRuns, text: "")
        block.commandRuns = [run("1")]
        try await repository.save(ConversationSnapshot(
            conversation: Conversation(id: "commands", title: "Commands"),
            modelBackend: ModelBackend.foundationApple.rawValue,
            blocks: [ChatBlock(kind: .user, text: "Do it"), block],
            transcript: nil
        ))
        let loaded = try #require(try await repository.load(id: "commands"))
        #expect(loaded.blocks.last?.kind == .commandRuns)
        #expect(loaded.blocks.last?.commandRuns == block.commandRuns)
    }

    @Test("Blocks saved before the receipt still decode")
    func legacyBlockDecodes() throws {
        let json = Data(#"{"id":"b","kind":"assistant","text":"Hi","createdAt":0}"#.utf8)
        #expect(try JSONDecoder().decode(StoredBlock.self, from: json).commandRuns == nil)
    }

    // MARK: Helpers

    private func run(_ id: String) -> CommandRun {
        CommandRun(id: id, command: "true", status: .succeeded, exitCode: 0, duration: 0.1)
    }

    private func read(_ tool: String, _ arguments: [String: String], _ output: String) -> CommandRun? {
        let json = (try? JSONEncoder().encode(arguments)).map { String(decoding: $0, as: UTF8.self) }
        return CommandRunReader.read(id: "call", toolName: tool, argumentsJSON: json ?? "{}", output: output)
    }
}
