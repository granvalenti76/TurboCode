import Foundation
import Testing
@testable import TurboCode

@Suite("Pinned request and commit offers")
struct PinnedRequestTests {
    // MARK: Pinned request

    @Test("The bar shows the first line of the turn's request and its progress")
    func showsTheTurnRequest() throws {
        var list = ChatBlock(kind: .taskList, text: "")
        list.taskList = TaskListBlock(title: "Plan", steps: [.init(title: "A", state: .done), .init(title: "B")])
        let blocks = [
            ChatBlock(id: "first", kind: .user, text: "\n  Create a guide \nwith examples"),
            list,
            ChatBlock(kind: .assistant, text: "Done"),
            ChatBlock(id: "second", kind: .user, text: "Thanks")
        ]
        let first = try #require(PinnedRequest(turnID: "first", blocks: blocks))
        #expect(first.title == "Create a guide")
        #expect(first.progress == "1 of 2")

        let live = try #require(PinnedRequest(turnID: nil, blocks: blocks))
        #expect(live.id == "second")
        #expect(live.progress == nil)
    }

    @Test("Turns without a request of the user pin nothing", arguments: [
        ChatBlock(id: "turn", kind: .assistant, text: "Hello"),
        ChatBlock(id: "turn", kind: .user, text: "  \n"),
        ChatBlock(id: "turn", kind: .user, text: "[User approved tool action]\nOperation: write")
    ])
    func pinsNothing(block: ChatBlock) {
        #expect(PinnedRequest(turnID: "turn", blocks: [block]) == nil)
        #expect(PinnedRequest(turnID: "missing", blocks: [block]) == nil)
    }

    @Test("The item that arrives at the top edge wins over the one that leaves", arguments: [false, true])
    @MainActor
    func trackerFollowsTheTopItem(leavesFirst: Bool) {
        let tracker = TopEdgeTracker()
        tracker.report("last", crosses: true)
        if leavesFirst { tracker.report("last", crosses: false) }
        tracker.report("previous", crosses: true)
        if !leavesFirst { tracker.report("last", crosses: false) }
        #expect(tracker.topItemID == "previous")
        tracker.report("previous", crosses: false)
        #expect(tracker.topItemID == nil)
    }

    @Test("Going to the request stops following the live reply")
    func showingTheRequestStopsFollowing() {
        var state = TimelineScrollFollowState()
        state.leaveLiveEdge()
        let follows = state.updateGeometry(
            from: TimelineScrollSnapshot(contentHeight: 1_000, visibleMaxY: 1_000),
            to: TimelineScrollSnapshot(contentHeight: 1_100, visibleMaxY: 1_000)
        )
        #expect(!follows)
    }

    // MARK: Commit offers

    @Test("Only files edited in the chat start an offer")
    func offersFollowTheChatFiles() {
        #expect(CommitRequest.offers(chatFiles: [], allFiles: ["a.rs"]).isEmpty)
        #expect(CommitRequest.offers(chatFiles: ["src/a.rs"], allFiles: ["src/a.rs"]).map(\.title)
            == ["Commit a.rs…"])
        let offers = CommitRequest.offers(chatFiles: ["src/a.rs", "b.rs"], allFiles: ["src/a.rs", "b.rs", "c"])
        #expect(offers.map(\.title) == ["Commit 2 files from this chat…", "Commit all 3 files…"])
        #expect(offers[0].prompt.contains("`src/a.rs`, `b.rs`"))
    }

    @Test("A commit request keeps the draft and replaces the other offer")
    func draftKeepsTheUserText() {
        let offers = CommitRequest.offers(chatFiles: ["a"], allFiles: ["a", "b"])
        let first = offers[0].draft(addingTo: "Use English.", replacing: offers)
        #expect(first == "Use English.\n\n" + offers[0].prompt)
        #expect(offers[0].draft(addingTo: first, replacing: offers) == first)
        #expect(offers[1].draft(addingTo: first, replacing: offers) == "Use English.\n\n" + offers[1].prompt)
    }
}
