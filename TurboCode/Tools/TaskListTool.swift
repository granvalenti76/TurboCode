import Foundation
import FoundationModels

/// Arguments of `task_list`. Only `@Guide` text reaches the model.
@Generable
struct TaskListArguments {
    @Guide(description: "set: show a new list of steps. update: change the state of one step.")
    var action: String
    @Guide(description: "For set: the goal in a few words, shown as the list title.")
    var title: String?
    @Guide(description: "For set: 1 to 8 short steps in order, each a few words starting with a verb.")
    var steps: [String]?
    @Guide(description: "For update: the step number, starting at 1.")
    var step: Int?
    @Guide(description: "For update: active when you start the step, done when it is finished.")
    var state: String?
}

/// Shows the user the steps of a multi-step request and marks them as they
/// finish. The host draws the list as `TaskListWidget` above the reply and
/// updates it in place; the model receives only a one-line confirmation.
///
/// It changes nothing on the Mac or in the Studio VM: it only produces a
/// receipt. That is why it may join Studio sessions next to the VM tools.
/// The method (when to plan, how to split work) lives in the bundled `plan`
/// and `tasks` skills, so this description stays short for small models.
struct TaskListTool: Tool {
    typealias Arguments = TaskListArguments
    typealias Output = ToolCommandOutput

    static let maximumSteps = 8
    static let maximumTitleLength = 80

    private let state: TaskListState
    private let receiptRegistry: ToolReceiptRegistry?

    init(state: TaskListState = TaskListState(), receiptRegistry: ToolReceiptRegistry? = nil) {
        self.state = state
        self.receiptRegistry = receiptRegistry
    }

    var name: String { ToolCapabilityID.taskList.rawValue }

    var description: String {
        """
        Show the user the steps of a multi-step task; they watch it live. Call \
        set before the work starts, then update a step when it starts \
        (active) and when it ends (done), as it happens.
        """
    }

    var includesSchemaInInstructions: Bool { true }

    func call(arguments: TaskListArguments) async throws -> ToolCommandOutput {
        switch await state.apply(arguments) {
        case .failure(let failure):
            return .plain(failure.message)
        case .success(let list):
            return await .recording(.taskList(list), text: Self.reply(for: list), in: receiptRegistry)
        }
    }

    static func summary(of list: TaskListBlock) -> String { list.summary }

    /// The list plus a pointer to where the work stands. A reminder, never a
    /// rule: the tool accepts any update, so a model that honestly closes two
    /// steps at once is not blocked (see the governance line in the prompt).
    static func reply(for list: TaskListBlock) -> String {
        let next: String
        if let index = list.steps.firstIndex(where: { $0.state == .active }) {
            next = "Now: \(index + 1). \(list.steps[index].title). Mark it done when it ends."
        } else if let index = list.steps.firstIndex(where: { $0.state == .pending }) {
            next = "Next: \(index + 1). \(list.steps[index].title). Mark it active when you start."
        } else {
            next = "All steps are done."
        }
        return list.summary + "\n" + next
    }
}

/// The list a session is working on. One instance per tool registration, so
/// `update` always refers to the latest `set` of the same session.
actor TaskListState {
    private(set) var current: TaskListBlock?

    init(current: TaskListBlock? = nil) {
        self.current = current
    }

    /// Validation failures come back as text the model can act on rather than
    /// thrown errors, which small models tend to retry blindly.
    func apply(_ arguments: TaskListArguments) -> Result<TaskListBlock, TaskListFailure> {
        switch arguments.action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "set":
            let steps = (arguments.steps ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard !steps.isEmpty else {
                return .failure("task_list set needs at least one step.")
            }
            guard steps.count <= TaskListTool.maximumSteps else {
                return .failure("task_list set accepts at most \(TaskListTool.maximumSteps) steps; merge related ones.")
            }
            let title = (arguments.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            // A second set in the same job usually adds newly found work to the
            // list (the prompt asks for it). Steps whose title is unchanged keep
            // their state and the list keeps its id, so the widget updates in
            // place instead of emptying dots the user already saw fill.
            let previous = current
            let titles = steps.map { String($0.prefix(TaskListTool.maximumTitleLength)) }
            let kept = previous.map { list in
                Dictionary(list.steps.map { ($0.title, $0.state) }, uniquingKeysWith: { first, _ in first })
            } ?? [:]
            // A list sharing no step with the previous one is a new job.
            let continues = titles.contains { kept[$0] != nil }
            let list = TaskListBlock(
                id: continues ? previous?.id ?? UUID().uuidString : UUID().uuidString,
                title: String((title.isEmpty ? "Steps" : title).prefix(TaskListTool.maximumTitleLength)),
                steps: titles.map { TaskListBlock.Step(title: $0, state: kept[$0] ?? .pending) }
            )
            current = list
            return .success(list)
        case "update":
            guard var list = current else {
                return .failure("No task list yet. Call task_list with action set first.")
            }
            guard let number = arguments.step, list.steps.indices.contains(number - 1) else {
                return .failure("task_list update needs a step number from 1 to \(list.steps.count).")
            }
            guard let raw = arguments.state?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  let newState = TaskListBlock.StepState(rawValue: raw), newState != .pending else {
                return .failure("task_list update needs state active or done.")
            }
            // One step is active at a time. A step left active and never
            // marked done goes back to pending: the list must not claim it.
            if newState == .active {
                for index in list.steps.indices where list.steps[index].state == .active {
                    list.steps[index].state = .pending
                }
            }
            list.steps[number - 1].state = newState
            current = list
            return .success(list)
        default:
            return .failure("task_list action must be set or update.")
        }
    }
}

struct TaskListFailure: Error, ExpressibleByStringLiteral, ExpressibleByStringInterpolation {
    let message: String
    init(_ message: String) { self.message = message }
    init(stringLiteral value: String) { self.message = value }
    init(stringInterpolation: DefaultStringInterpolation) {
        self.message = String(stringInterpolation: stringInterpolation)
    }
}
