import Foundation
import Testing
import FoundationModels
@testable import TurboCode

/// Returns a fixed verdict and records what it was asked.
@MainActor
private final class StubTaskListAdvisor: TaskListAdvising {
    let verdict: Bool?
    private(set) var messages: [String] = []

    init(_ verdict: Bool?) { self.verdict = verdict }

    func usesTaskList(for message: String) async -> Bool? {
        messages.append(message)
        return verdict
    }
}

@Suite("Task list advice")
@MainActor
struct TaskListAdvisorTests {
    private let dateNote = "\n\nToday is Sunday, 29 November 2026."

    @Test("A yes adds the reminder before the date note")
    func yesAddsReminderBeforeDate() async {
        let advisor = StubTaskListAdvisor(true)
        let result = await TaskListAdvicePrompts.advisedPrompt(
            stamped: "Fix the bug and run the tests" + dateNote,
            unstamped: "Fix the bug and run the tests",
            enabled: true,
            advisor: advisor
        )
        #expect(result == "Fix the bug and run the tests\n\n" + TaskListAdvicePrompts.note + dateNote)
        // The classifier reads the user's words, never the date note.
        #expect(advisor.messages == ["Fix the bug and run the tests"])
    }

    @Test("A no, a failure or a timeout leaves the prompt unchanged")
    func noOrNilLeavesPromptUnchanged() async {
        for verdict in [false, nil] as [Bool?] {
            let result = await TaskListAdvicePrompts.advisedPrompt(
                stamped: "Ciao" + dateNote,
                unstamped: "Ciao",
                enabled: true,
                advisor: StubTaskListAdvisor(verdict)
            )
            #expect(result == "Ciao" + dateNote)
        }
    }

    @Test("A message without a date note gets the reminder at the end")
    func reminderWithoutDateNote() async {
        let result = await TaskListAdvicePrompts.advisedPrompt(
            stamped: "Refactor the store",
            unstamped: "Refactor the store",
            enabled: true,
            advisor: StubTaskListAdvisor(true)
        )
        #expect(result == "Refactor the store\n\n" + TaskListAdvicePrompts.note)
    }

    @Test("When the option is off the on-device model is never asked")
    func disabledNeverCallsAdvisor() async {
        let advisor = StubTaskListAdvisor(true)
        let result = await TaskListAdvicePrompts.advisedPrompt(
            stamped: "Fix the bug and run the tests",
            unstamped: "Fix the bug and run the tests",
            enabled: false,
            advisor: advisor
        )
        #expect(result == "Fix the bug and run the tests")
        #expect(advisor.messages.isEmpty)
    }

    @Test("A long message is cut before it reaches the on-device model")
    func longMessageIsTruncated() {
        let long = String(repeating: "a", count: TaskListAdvicePrompts.messageCharacterLimit + 500)
        #expect(TaskListAdvicePrompts.classifierInput(for: long).count
            == TaskListAdvicePrompts.messageCharacterLimit)
        #expect(TaskListAdvicePrompts.classifierInput(for: "short") == "short")
    }

    @Test("Settings saved before the option existed keep it off")
    func legacySettingsDecodeWithOptionOff() throws {
        let legacy = #"{"responseStyle":"concise","verifiesChanges":true,"autoCompactThresholdPercent":80}"#
        let policy = try JSONDecoder().decode(AgentPolicy.self, from: Data(legacy.utf8))
        #expect(policy.suggestsTaskList == false)
        #expect(AgentPolicy().suggestsTaskList == false)

        var enabled = AgentPolicy()
        enabled.suggestsTaskList = true
        let roundTrip = try JSONDecoder().decode(
            AgentPolicy.self,
            from: JSONEncoder().encode(enabled)
        )
        #expect(roundTrip.suggestsTaskList)
    }
}

/// Real on-device verdicts on a labelled bilingual set. Opt in with
/// TURBOCODE_EVALUATE_TASKLIST_ADVICE=1 on a Mac with Apple Intelligence
/// (through xcodebuild: TEST_RUNNER_TURBOCODE_EVALUATE_TASKLIST_ADVICE=1).
/// The bar is generous on purpose: the reminder is governance, so an
/// occasional wrong verdict is harmless, but a model that cannot separate
/// chat from multi-step work should not ship behind this switch.
@Suite("Task list advice on the on-device model")
@MainActor
struct TaskListAdvisorLiveEvaluations {
    static let cases: [(Bool, String)] = [
        (true, "Correggi il bug nel parser, compila e lancia i test"),
        (true, "Fix the crash in SettingsStore, then build the project and run the focused tests"),
        (true, "Rinomina la classe ChatStore in AppChatStore in tutto il progetto e aggiorna i test"),
        (true, "Refactor the networking layer into a separate service, update every caller and add tests"),
        (true, "Aggiungi una sezione nelle impostazioni con un toggle, salvalo in SettingsStore e scrivi i test"),
        (true, "Implement dark mode support for the sidebar and the inspector panel"),
        (true, "Fammi una presentazione di 8 slide dai dati di vendita in sales.csv con grafici"),
        (true, "Analyze the three CSV files, merge them, compute monthly totals and export a PDF report"),
        (true, "Crea un sito web di una pagina per una pizzeria con menu, galleria e contatti"),
        (true, "Write a small HTML game with a score, levels and a restart button"),
        (true, "Trova perché l'app è lenta all'avvio, misura e proponi una correzione"),
        (true, "Migrate the persistence layer from JSON files to SwiftData and keep old sessions readable"),
        (true, "leggi tutti i file .md del progetto, riassumili e crea un indice in docs/INDEX.md"),
        (true, "Set up a GitHub Actions workflow that builds, tests and lints on every pull request"),
        (true, "Aggiorna la documentazione, il changelog e il numero di versione per la release 0.67"),
        (true, "ok ora fai tutto quello che abbiamo detto: modello, vista e test"),
        (false, "Ciao, come stai?"),
        (false, "Hello!"),
        (false, "Spiegami come funziona un actor in Swift"),
        (false, "What is the difference between a struct and a class?"),
        (false, "Leggi README.md e dimmi di cosa parla il progetto"),
        (false, "Show me the git status"),
        (false, "Traduci in inglese: il gatto dorme sul divano"),
        (false, "Che ore sono a Tokyo?"),
        (false, "Rename the variable foo to count in main.swift"),
        (false, "Grazie, perfetto"),
        (false, "Qual è il comando per lanciare i test?"),
        (false, "Fix the typo \"recieve\" in README.md"),
        (false, "cosa ne pensi di questa idea?"),
        (false, "Show me the contents of Package.swift"),
        (false, "sì"),
        (false, "Explain what this error means: Cannot find 'foo' in scope"),
    ]

    @Test("The on-device model separates multi-step work from chat",
          .enabled(if: ProcessInfo.processInfo.environment["TURBOCODE_EVALUATE_TASKLIST_ADVICE"] == "1"))
    func onDeviceVerdicts() async throws {
        guard case .available = SystemLanguageModel.default.availability else {
            Issue.record("On-device model unavailable")
            return
        }
        let advisor = FoundationModelsTaskListAdvisor()
        // Warm-up so the cold model load does not hit the deadline.
        _ = await advisor.usesTaskList(for: "hello")

        var wrong: [String] = []
        var undecided: [String] = []
        for (expected, prompt) in Self.cases {
            guard let verdict = await advisor.usesTaskList(for: prompt) else {
                undecided.append(prompt)
                continue
            }
            if verdict != expected { wrong.append("\(expected ? "missed" : "extra"): \(prompt)") }
        }
        let correct = Self.cases.count - wrong.count - undecided.count
        print("Task list advice: \(correct)/\(Self.cases.count) correct, undecided \(undecided.count)")
        wrong.forEach { print("  \($0)") }
        undecided.forEach { print("  undecided: \($0)") }
        #expect(Double(correct) / Double(Self.cases.count) >= 0.85)
    }
}
