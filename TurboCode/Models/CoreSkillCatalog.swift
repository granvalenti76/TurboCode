import Foundation

/// Skills TurboCode ships for every session, Coding and Studio alike.
///
/// `plan` and `tasks` work together with the `task_list` tool: `plan` thinks
/// a request through when the approach is not obvious, `tasks` splits the
/// work and keeps the widget up to date. Both are written for code and for
/// personal planning, so they make sense in either domain. They are locked
/// on: a profile cannot remove them, and a user skill with the same name
/// replaces the bundled one (same rule as the Studio skills).
///
/// Files are named `core-*.md` so their bundle resource names cannot clash
/// with another `plan.md`; the skill name comes from the front matter.
nonisolated enum CoreSkillCatalog {
    static let planSkillName = "plan"
    static let tasksSkillName = "tasks"

    static let resourceNames = ["core-plan", "core-tasks"]

    /// The bundled core skills. A missing or malformed resource only removes
    /// that skill; the session itself is unaffected.
    @MainActor
    static func skills(bundle: Bundle = .main) -> [TurboCodeSkillDefinition] {
        resourceNames.compactMap { name in
            if bundle == .main, let cached = cache[name] { return cached }
            guard let url = bundle.url(forResource: name, withExtension: "md")
                    ?? bundle.url(forResource: name, withExtension: "md", subdirectory: "CoreSkills"),
                  let skill = try? TurboCodeSkillDefinition(contentsOf: url) else {
                return nil
            }
            if bundle == .main { cache[name] = skill }
            return skill
        }
    }

    /// Adds the core skills a user skill of the same name does not replace.
    @MainActor
    static func adding(to skills: [TurboCodeSkillDefinition], bundle: Bundle = .main) -> [TurboCodeSkillDefinition] {
        skills + Self.skills(bundle: bundle).filter { core in !skills.contains { $0.name == core.name } }
    }

    @MainActor private static var cache: [String: TurboCodeSkillDefinition] = [:]
}
