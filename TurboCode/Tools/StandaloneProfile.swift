import Foundation
import FoundationModels
import FoundationModelsUtilities

// MARK: - Standalone Profile

/// DynamicProfile for standalone mode with direct tools, disk-backed skills,
/// model selection, and reasoning level control.
nonisolated struct StandaloneProfile: LanguageModelSession.DynamicProfile {
    let instructions: String
    let diskSkills: [TurboCodeSkillDefinition]
    let workspaceRoot: String
    let model: any LanguageModel
    let temperature: Double?
    let samplingMode: GenerationOptions.SamplingMode?
    let reasoningLevel: ContextOptions.ReasoningLevel?
    let dropsCompletedToolCalls: Bool
    let executionPolicy: ExecutionPolicy
    let gitPolicy: GitPolicy
    let toolReceiptRegistry: ToolReceiptRegistry
    let toolPlan: ModelToolPlan
    let usesExclusiveToolSelection: Bool
    let supplementalTools: [any Tool]
    /// Created only when the experimental Safari gate is enabled. The
    /// prompt-based skill keeps activation content out of the cacheable prefix.
    let safariSkillActivations: SkillActivations?
    /// Created only when the user turned on the System Prompt Builder for
    /// this session. A separate `Skills` adapter from Safari's, so each keeps
    /// its own activation tool and neither depends on the other being on.
    var systemPromptBuilderActivations: SkillActivations? = nil
    let onToolStart: (@Sendable (Transcript.ToolCall) async -> Void)?
    let onToolEnd: (@Sendable (Transcript.ToolCall, Transcript.ToolOutput) async -> Void)?
    /// Supplies steering to inject between tool rounds. Nil for sessions
    /// that are not the user's conversation, such as benchmarks.
    var steeringAtToolBoundary: (@Sendable () async -> String?)? = nil

    var body: some LanguageModelSession.DynamicProfile {
        if dropsCompletedToolCalls {
            configuredProfile.droppingCompletedToolCalls()
        } else {
            configuredProfile
        }
    }

    /// Every tool registered here goes through `ArgumentGuardedTool`, so a
    /// call with a missing or mistyped field gets a corrective output instead
    /// of ending the turn. The framework's own `Skills` activation tools are
    /// not ours to wrap.
    private var configuredProfile: some LanguageModelSession.DynamicProfile {
        LanguageModelSession.Profile {
            Instructions(instructions)
            if let safariSkillActivations {
                // Foundation's dynamic `Skills` adapter is reserved here for
                // the on-demand Safari MCP catalog; disk-backed Markdown
                // skills are registered separately through `load_skill`.
                Skills(
                    activations: safariSkillActivations,
                    toolName: "activate_safari_skill",
                    instructions: Instructions(SafariMCPFeature.activationInstructions),
                    skills: [SafariMCPFeature.skill]
                )
            }
            if let systemPromptBuilderActivations {
                // The interview method and save_system_prompt enter the
                // instructions only once the model activates the skill.
                Skills(
                    activations: systemPromptBuilderActivations,
                    toolName: SystemPromptBuilderFeature.activationToolName,
                    instructions: Instructions(SystemPromptBuilderFeature.activationInstructions),
                    skills: [SystemPromptBuilderFeature.skill()]
                )
            }
            if usesExclusiveToolSelection {
                // Dynamic profiles are capability boundaries. Register the
                // resolved instances directly so no implicit capability can
                // appear outside the user's selection.
                ArgumentGuard.guarding(supplementalTools)
            } else {
                if !workspaceRoot.isEmpty {
                    // Tool policy lives in ModelSessionFactory's single
                    // instruction block. Keeping it out of this builder
                    // prevents Foundation Models from emitting a second
                    // system-prompt fragment for the same capability.
                    if toolPlan.contains(.readFile) {
                        ReadFileTool(
                            workspaceRoot: workspaceRoot,
                            executionPolicy: executionPolicy
                        ).guardingArguments()
                    }
                    if toolPlan.contains(.git) {
                        GitTool(
                            workspaceRoot: workspaceRoot,
                            policy: gitPolicy,
                            executionPolicy: executionPolicy,
                            receiptRegistry: toolReceiptRegistry
                        ).guardingArguments()
                    }
                    if toolPlan.contains(.bash) {
                        BashTool(workspaceRoot: workspaceRoot, executionPolicy: executionPolicy)
                            .guardingArguments()
                    }
                    if toolPlan.contains(.swiftPackageManager) {
                        SwiftPackageManagerTool(
                            workspaceRoot: workspaceRoot,
                            executionPolicy: executionPolicy,
                            receiptRegistry: toolReceiptRegistry
                        ).guardingArguments()
                    }
                    if toolPlan.contains(.searchWorkspace) {
                        // Ripgrep is a default exploration primitive and stays
                        // directly available whenever the plan authorizes it.
                        RipgrepTool(
                            workspaceRoot: workspaceRoot,
                            executionPolicy: executionPolicy
                        ).guardingArguments()
                    }
                    if toolPlan.contains(.fileSystem) {
                        // Profiles authorize tools directly. Skills remain
                        // instruction packs and never alter runtime capability.
                        FileSystemTool(
                            workspaceRoot: workspaceRoot,
                            receiptRegistry: toolReceiptRegistry
                        ).guardingArguments()
                    }
                    if toolPlan.contains(.editFile) {
                        EditFileTool(
                            workspaceRoot: workspaceRoot,
                            receiptRegistry: toolReceiptRegistry
                        ).guardingArguments()
                    }
                }
                if toolPlan.contains(.loadSkill) {
                    LoadSkillTool(skills: diskSkills).guardingArguments()
                }
                ArgumentGuard.guarding(supplementalTools)
            }
        }
        .model(model)
        .temperature(temperature)
        .samplingMode(samplingMode)
        .reasoningLevel(reasoningLevel)
        .onToolCall { call in
            if let action = onToolStart {
                await action(call)
            }
        }
        .onToolOutput { call, output in
            if let action = onToolEnd {
                await action(call, output)
            }
        }
        .modifier(SteeringBoundaryModifier(claim: steeringAtToolBoundary))
    }
}
