import Foundation
import Testing
@testable import TurboCode

/// Returns scripted outputs and records what it was asked.
@MainActor
private final class StubReasoningCaptioner: ReasoningCaptioning {
    let isAvailable: Bool
    private var outputs: [String?]
    private let onCall: (Int) -> Void
    private(set) var inputs: [String] = []

    init(
        _ outputs: [String?],
        isAvailable: Bool = true,
        onCall: @escaping (Int) -> Void = { _ in }
    ) {
        self.outputs = outputs
        self.isAvailable = isAvailable
        self.onCall = onCall
    }

    func caption(for input: String) async -> String? {
        inputs.append(input)
        onCall(inputs.count)
        return outputs.isEmpty ? nil : outputs.removeFirst()
    }
}

@Suite("Reasoning narrator")
@MainActor
struct ReasoningNarratorTests {
    private func context(_ reasoning: String) -> TurnStatusContext {
        TurnStatusContext(
            lastUserMessage: "Correggi il bug",
            reasoning: reasoning,
            assistantText: "",
            toolCalls: []
        )
    }

    /// Runs the narrator for a fixed number of polls on a simulated clock
    /// that advances one second per poll, growing the reasoning each time.
    private func captions(
        from captioner: StubReasoningCaptioner,
        polls: Int,
        context makeContext: @escaping (Int) -> TurnStatusContext?
    ) async -> [String?] {
        let narrator = ReasoningNarrator(captioner: captioner, pollInterval: .zero)
        var poll = 0
        var seen: [String?] = []
        let task = Task { @MainActor in
            await narrator.run(now: { Double(poll) }) {
                seen.append(narrator.caption)
                poll += 1
                if poll >= polls { withUnsafeCurrentTask { $0?.cancel() } }
                return makeContext(poll)
            }
        }
        await task.value
        return seen
    }

    @Test("Refreshes wait for the first delay, the interval and new text")
    func pacingLimitsRefreshes() {
        var pacing = ReasoningCaptionPacing(now: 0)
        #expect(pacing.step(length: 500, now: 1) == .wait)
        #expect(pacing.step(length: 600, now: 2) == .refresh)
        #expect(pacing.step(length: 2_000, now: 5) == .wait)
        #expect(pacing.step(length: 2_000, now: 6) == .refresh)
        #expect(pacing.step(length: 2_100, now: 10) == .wait)
    }

    @Test("Quiet reasoning clears the caption and a new segment starts over")
    func pacingHandlesQuietAndReset() {
        var pacing = ReasoningCaptionPacing(now: 0)
        #expect(pacing.step(length: 900, now: 2) == .refresh)
        #expect(pacing.step(length: 900, now: 7) == .wait)
        #expect(pacing.step(length: 900, now: 8) == .clear)
        #expect(pacing.step(length: 300, now: 9) == .refresh)
    }

    @Test("Input keeps the start of the request and the end of the reasoning")
    func inputIsBounded() {
        let input = ReasoningCaptionPrompts.input(for: TurnStatusContext(
            lastUserMessage: "START" + String(repeating: "u", count: 5_000),
            reasoning: String(repeating: "r", count: 50_000) + "END",
            assistantText: "",
            toolCalls: []
        ))
        #expect(input.contains("START"))
        #expect(input.hasSuffix("END"))
        #expect(input.count < 2_000)
    }

    @Test("Output is reduced to one short line")
    func outputIsCleaned() {
        #expect(ReasoningCaptionPrompts.cleaned("\n “Confronta due strade.”\nAltro") == "Confronta due strade")
        #expect(ReasoningCaptionPrompts.cleaned(" \n\"\"") == nil)
        let long = ReasoningCaptionPrompts.cleaned(String(repeating: "parola ", count: 40))
        #expect(long?.hasSuffix("parola…") == true)
        #expect((long?.count ?? .max) <= ReasoningCaptionPrompts.captionLimit + 1)
    }

    @Test("Elapsed time reads as seconds, then minutes and padded seconds")
    func elapsedTimeFormat() {
        #expect(TurnElapsedFormat.string(seconds: -1) == "0s")
        #expect(TurnElapsedFormat.string(seconds: 8.9) == "8s")
        #expect(TurnElapsedFormat.string(seconds: 65) == "1m 05s")
        #expect(TurnElapsedFormat.string(seconds: 754) == "12m 34s")
    }

    @Test("A failed refresh keeps the previous caption")
    func failureKeepsPreviousCaption() async {
        let captioner = StubReasoningCaptioner(["Legge il codice", nil])
        let seen = await captions(from: captioner, polls: 9) { poll in
            context(String(repeating: "x", count: poll * 300))
        }
        #expect(captioner.inputs.count == 2)
        #expect(seen.first == .some(nil))
        #expect(seen.last == "Legge il codice")
    }

    @Test("No caption without an on-device model or a narratable turn")
    func unavailableMeansPlainLabel() async {
        let unavailable = StubReasoningCaptioner(["No"], isAvailable: false)
        let narrator = ReasoningNarrator(captioner: unavailable, pollInterval: .zero)
        await narrator.run(now: { 0 }) { context("text") }
        #expect(narrator.caption == nil)
        #expect(unavailable.inputs.isEmpty)

        let unused = StubReasoningCaptioner(["No"])
        _ = await captions(from: unused, polls: 8) { _ in nil }
        #expect(unused.inputs.isEmpty)
    }

    @Test("A caption that arrives after cancellation is dropped")
    func lateCaptionIsDropped() async {
        let captioner = StubReasoningCaptioner(["Tardi"]) { _ in
            withUnsafeCurrentTask { $0?.cancel() }
        }
        let narrator = ReasoningNarrator(captioner: captioner, pollInterval: .zero)
        var time = 0.0
        let task = Task { @MainActor in
            await narrator.run(now: { time += 1; return time }) {
                context(String(repeating: "x", count: 500))
            }
        }
        await task.value
        #expect(captioner.inputs.count == 1)
        #expect(narrator.caption == nil)
    }
}

/// Opt-in look at real on-device captions: prints them for a human to judge,
/// and checks only that they arrive within the deadline.
/// Run with TEST_RUNNER_TURBOCODE_EVALUATE_REASONING_CAPTIONS=1.
@Suite("Reasoning caption live evaluation")
@MainActor
struct ReasoningCaptionLiveEvaluations {
    @Test(
        "On-device captions arrive in time",
        .enabled(if: ProcessInfo.processInfo.environment["TURBOCODE_EVALUATE_REASONING_CAPTIONS"] == "1")
    )
    func liveCaptions() async {
        let samples: [(String, String)] = [
            ("Correggi il test che fallisce ogni tanto", "The test sometimes fails because the courier delivers the message before the observer is registered. One option is to add a sleep, but that only hides the race. A better option is to await the registration before sending. Let me check how the observer is created and whether it exposes an async hook."),
            ("Add dark mode to the settings page", "The settings page hardcodes white backgrounds in three places. I could replace each with a semantic color, or introduce a token. There is already an AppSurface type with canvas and card tokens, so reusing it is cleaner. I need to see which views do not use it yet."),
            ("Perché la build è lenta?", "Looking at the build log, most of the time goes to type checking one SwiftUI body. The expression in the toolbar has many nested ternaries. Splitting it into smaller views should help. But first I should confirm with the timing flag that this is really the slowest function."),
            ("Scrivi un gioco di carte in HTML", "Okay, I need a deck, a shuffle and a turn loop. Fisher-Yates is the right shuffle. For the state, a single object with hands and table is enough. Now, should the computer player be random or follow a simple rule? A simple rule is more fun: play the lowest winning card.")
        ]
        let captioner = FoundationModelsReasoningCaptioner()
        for (request, reasoning) in samples {
            let start = ContinuousClock.now
            let output = await captioner.caption(for: ReasoningCaptionPrompts.input(
                for: TurnStatusContext(
                    lastUserMessage: request,
                    reasoning: reasoning,
                    assistantText: "",
                    toolCalls: []
                )
            ))
            let caption = output.flatMap(ReasoningCaptionPrompts.cleaned)
            print("CAPTION [\(ContinuousClock.now - start)] \(request) -> \(caption ?? "nil")")
            #expect(caption != nil)
        }
    }
}
