import Foundation
import FoundationModels

/// The on-device model's verdict on one user message.
@Generable
nonisolated struct TaskListDecision: Sendable, Equatable {
    @Guide(description: "true when the request needs several distinct steps of work; false for conversation, questions, or a single quick action")
    var useTaskList: Bool
}

/// Pure prompt text and prompt shaping for the task list suggestion.
///
/// Governance, not enforcement: the working model always has task_list and
/// the mandate in its system prompt. The note only reminds it on messages
/// the on-device model reads as multi-step work, so a wrong verdict costs at
/// most one missing or superfluous reminder.
nonisolated enum TaskListAdvicePrompts {
    /// English, with no keywords to match: users write in many languages and
    /// the verdict must rest on the model's reading. Validated with greedy
    /// sampling on a bilingual set before shipping (see
    /// `TaskListAdvisorLiveEvaluations`); the schema plus these instructions
    /// scored far better than a free-text true/false answer.
    static let instructions = """
        You decide whether an AI coding agent should show the user a task list before working.
        The user message can be in any language.
        useTaskList is true when fulfilling the request needs several distinct steps of work, \
        such as reading, changing several things, creating files, building, testing, or producing a deliverable.
        useTaskList is false for greetings, thanks, short replies, opinions, questions that only need \
        an explanation, and a single quick action like showing one file or fixing one typo.
        """

    /// The on-device context is small; a pasted log or file must not push
    /// the instructions out. The head of a message carries the request.
    static let messageCharacterLimit = 2_000

    /// Placeholder wording: the user owns the final text.
    static let note = "Note: this request has several steps. Show them with task_list before you start."

    static func classifierInput(for message: String) -> String {
        String(message.prefix(messageCharacterLimit))
    }

    /// Appends the note only on a clear yes. Nil (unavailable, failed, too
    /// slow) and false leave the prompt byte-for-byte unchanged.
    static func apply(_ verdict: Bool?, to prompt: String) -> String {
        verdict == true ? prompt + "\n\n" + note : prompt
    }

    /// The whole send-time decision, kept here so it is testable without the
    /// send coordinator. `stamped` is `unstamped` plus the optional date
    /// note; the reminder is inserted between them so the date stays last.
    /// Disabled means the advisor is never called.
    @MainActor
    static func advisedPrompt(
        stamped: String,
        unstamped: String,
        enabled: Bool,
        advisor: any TaskListAdvising
    ) async -> String {
        guard enabled, stamped.hasPrefix(unstamped) else { return stamped }
        let verdict = await advisor.usesTaskList(for: unstamped)
        let dateSuffix = String(stamped.dropFirst(unstamped.count))
        return apply(verdict, to: unstamped) + dateSuffix
    }
}

/// Decides, before a message is sent, whether the working model should be
/// reminded to use task_list. Returns nil when no decision could be made.
@MainActor
protocol TaskListAdvising: AnyObject, Sendable {
    func usesTaskList(for message: String) async -> Bool?
}

/// On-device implementation. A fresh session per message, so one verdict
/// cannot sway the next, and a deadline so the send never waits long on an
/// optional hint.
@MainActor
final class FoundationModelsTaskListAdvisor: TaskListAdvising {
    /// Measured p95 is about 0.4 s; the margin covers a cold model load.
    static let deadline: Duration = .milliseconds(1_500)

    func usesTaskList(for message: String) async -> Bool? {
        guard case .available = SystemLanguageModel.default.availability else { return nil }
        let input = TaskListAdvicePrompts.classifierInput(for: message)
        return await withTaskGroup(of: Bool?.self) { group in
            group.addTask {
                do {
                    let session = LanguageModelSession(
                        model: .default,
                        instructions: TaskListAdvicePrompts.instructions
                    )
                    let response = try await session.respond(
                        to: input,
                        generating: TaskListDecision.self,
                        options: GenerationOptions(samplingMode: .greedy)
                    )
                    return response.content.useTaskList
                } catch {
                    return nil
                }
            }
            group.addTask {
                try? await Task.sleep(for: Self.deadline)
                return nil
            }
            // First finisher wins; a timeout yields nil and cancels the call.
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}
