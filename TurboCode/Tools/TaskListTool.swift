import Foundation
import FoundationModels

/// Arguments of `task_list`. Only `@Guide` text reaches the model.
@Generable
struct TaskListArguments {
    @Guide(description: "set: show a new list of steps. update: change the state of one step.")
    var action: String
    @Guide(description: "For set: the goal in a few words, shown as the list title.")
    var title: String?
    @Guide(description: "For set: 2 to 8 short steps in order, each a few words starting with a verb.")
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
        Show the user the steps of a multi-step task and mark progress. Call \
        set once with the steps, then update each step to active when you \
        start it and done right after it is finished. Never mark a step done \
        before it is.
        """
    }

    var includesSchemaInInstructions: Bool { true }

    func call(arguments: TaskListArguments) async throws -> ToolCommandOutput {
        switch await state.apply(arguments) {
        case .failure(let failure):
            return .plain(failure.message)
        case .success(let list):
            return await .recording(.taskList(list), text: Self.summary(of: list), in: receiptRegistry)
        }
    }
    static func summary(of list: TaskListBlock) -> String { list.summary }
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
            let list = TaskListBlock(
                title: String((title.isEmpty ? "Steps" : title).prefix(TaskListTool.maximumTitleLength)),
                steps: steps.map { TaskListBlock.Step(title: String($0.prefix(TaskListTool.maximumTitleLength))) }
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
