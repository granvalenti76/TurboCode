import Foundation
import Testing
@testable import TurboCode

@Suite("Demo session player")
@MainActor
struct DemoSessionPlayerTests {
    @Test("every bundled script replays into user, widget, and assistant blocks")
    func bundledScriptsProduceTimelineWidgets() async {
        for script in DemoScriptLibrary.all {
            let timeline = ChatTimelineStore()
            let tools = ToolInteractionStore()
            let player = DemoSessionPlayer(timeline: timeline, tools: tools)

            await player.play(script, model: "Demo Model", pacing: .instant)

            let kinds = Set(timeline.blocks.map(\.kind))
            // Studio has no Git: its work ends in an artifact, not a commit.
            let expected: Set<ChatBlockKind> = script.domain == .cowork
                ? [.user, .assistant, .taskList, .diffPatch]
                : [.user, .assistant, .taskList, .diffPatch, .gitStatus, .gitCommit]
            #expect(kinds.isSuperset(of: expected), "\(script.id)")
            // A replay must end like a finished turn: no busy state, no live
            // text, no empty assistant bubble, no lingering tool indicator.
            #expect(!player.isPlaying)
            #expect(timeline.liveAssistant.isEmpty && timeline.liveReasoning.isEmpty)
            #expect(timeline.activeAssistantPlaceholderID == nil)
            #expect(!timeline.blocks.contains { $0.kind == .assistant && $0.text.isEmpty })
            #expect(tools.activeActivity == nil)
        }
    }

    @Test("the task list updates in place and ends fully done")
    func taskListUpdatesInPlace() async {
        let timeline = ChatTimelineStore()
        let player = DemoSessionPlayer(timeline: timeline, tools: ToolInteractionStore())

        await player.play(DemoScriptLibrary.offlineWeatherCache, model: "Demo Model", pacing: .instant)

        let lists = timeline.blocks.compactMap(\.taskList)
        #expect(lists.count == 1)
        #expect(lists.first?.completedCount == lists.first?.steps.count)
    }

    @Test("the first prompt precedes every receipt of its turn")
    func userPromptLeadsTheTimeline() async {
        let timeline = ChatTimelineStore()
        let player = DemoSessionPlayer(timeline: timeline, tools: ToolInteractionStore())

        await player.play(DemoScriptLibrary.flakyAsyncTest, model: "Demo Model", pacing: .instant)

        #expect(timeline.blocks.first?.kind == .user)
        #expect(timeline.blocks.filter { $0.kind == .user }.count == 2)
    }

    @Test("the Studio demo writes its artifact before showing it, with VM-only receipts")
    func studioDemoWritesThenShowsArtifact() async {
        let timeline = ChatTimelineStore()
        let player = DemoSessionPlayer(timeline: timeline, tools: ToolInteractionStore())
        var events: [String] = []
        let effects = DemoEffects(
            writeArtifact: { path, contents in
                events.append("write:\(path):\(contents.contains("<html"))")
            },
            showArtifact: { path in events.append("show:\(path)") }
        )

        await player.play(DemoScriptLibrary.studioLandingPage, model: "Demo Model", pacing: .instant, effects: effects)

        #expect(events == ["write:index.html:true", "show:index.html"])
        let receipts = timeline.blocks.compactMap(\.diffPatch)
        #expect(!receipts.isEmpty)
        // Display-only: a Studio receipt must never offer a Mac-side Undo.
        #expect(receipts.allSatisfy { $0.location == .coworkVM })
        #expect(receipts.first?.files.first?.path == "/out/index.html")
    }

    @Test("the research demo searches the web before writing its cited report")
    func researchDemoSearchesThenReports() async {
        let script = DemoScriptLibrary.studioResearchReport
        let toolNames = script.steps.compactMap { step -> String? in
            if case .tool(let name, _, _) = step { return name }
            return nil
        }
        let firstSearch = toolNames.firstIndex(of: "web_search")
        let write = toolNames.firstIndex(of: "vm_file")
        #expect(firstSearch != nil && write != nil && firstSearch! < write!)
        // Fictional sources only: a recording must not cite invented facts
        // to a real site.
        let links = DemoScriptLibrary.secondShopReport.components(separatedBy: "href=\"https://").dropFirst()
        #expect(!links.isEmpty)
        #expect(links.allSatisfy { $0.prefix { $0 != "/" && $0 != "\"" }.hasSuffix(".example") })

        var events: [String] = []
        let player = DemoSessionPlayer(timeline: ChatTimelineStore(), tools: ToolInteractionStore())
        await player.play(script, model: "Demo Model", pacing: .instant, effects: DemoEffects(
            writeArtifact: { path, _ in events.append("write:\(path)") },
            showArtifact: { path in events.append("show:\(path)") }
        ))
        #expect(events == ["write:report.html", "show:report.html"])
    }

    @Test("coding demos keep workspace receipts and ask for no side effects")
    func codingDemosHaveNoEffects() async {
        let timeline = ChatTimelineStore()
        let player = DemoSessionPlayer(timeline: timeline, tools: ToolInteractionStore())
        var calls = 0
        let effects = DemoEffects(
            writeArtifact: { _, _ in calls += 1 },
            showArtifact: { _ in calls += 1 }
        )

        await player.play(DemoScriptLibrary.offlineWeatherCache, model: "Demo Model", pacing: .instant, effects: effects)

        #expect(calls == 0)
        #expect(timeline.blocks.compactMap(\.diffPatch).allSatisfy { $0.location == nil })
    }

    @Test("demo receipts never point at a real workspace")
    func scriptsUseFictionalWorkspaceRoots() {
        for script in DemoScriptLibrary.all {
            #expect(!FileManager.default.fileExists(atPath: script.workspaceRoot), "\(script.id)")
        }
    }

    @Test("diff counts are derived from the before and after text")
    func diffReceiptCountsLines() {
        let receipt = DemoSessionPlayer.diffReceipt(for: [
            DemoFileEdit(path: "A.swift", original: "one\ntwo\nthree", modified: "one\n2\nthree\nfour"),
            DemoFileEdit(path: "B.swift", original: nil, modified: "x\ny")
        ])
        #expect(receipt.files.map(\.additions) == [2, 2])
        #expect(receipt.files.map(\.deletions) == [1, 0])
        #expect(receipt.reviewFiles.first?.modifiedText == "one\n2\nthree\nfour")
    }
}

@Suite("Demo session navigation")
@MainActor
struct DemoSessionNavigationTests {
    /// Regression: opening another chat mid-replay used to leave the player
    /// writing into the new timeline and then hit the persistence assertion
    /// ("Only the active conversation can use the visible timeline").
    @Test("opening another chat stops a running demo without saving into it")
    func openingAnotherChatStopsTheDemo() async throws {
        let directoryURL = FileManager.default.temporaryDirectory
            .appending(path: "demo-navigation-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directoryURL) }
        let store = ChatStore(conversationRepository: DiskConversationRepository(directoryURL: directoryURL))
        await store.createThread(title: "Other")
        let otherID = try #require(store.activeThreadId)

        let script = DemoScript(
            id: "navigation-test",
            title: "Navigation test",
            workspaceRoot: "/Users/demo/Developer/NavigationTest",
            steps: [.user("Hello"), .pause(30), .assistant("Never shown")]
        )
        let demo = Task { await store.playDemoSession(script) }
        while !store.demoSessionPlayer.isPlaying { await Task.yield() }
        let demoID = store.activeThreadId
        #expect(demoID != otherID)

        await store.openThread(otherID)
        await demo.value

        #expect(!store.demoSessionPlayer.isPlaying)
        #expect(store.activeThreadId == otherID)
        #expect(!store.blocks.contains { $0.text == "Hello" || $0.text == "Never shown" })
    }
}
