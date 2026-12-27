import Foundation

/// MainActor projection boundary for one response.
///
/// Provider and runtime ownership stay outside this type. It only translates
/// already-admitted response state into timeline and review presentation.
@MainActor
final class ChatResponsePresenter {
    /// How a provider reports assistant text while one turn is running. A
    /// steering segment must hide what earlier segments already show, and
    /// what that means depends on this shape.
    enum AssistantTextScope {
        /// Every update repeats the whole turn (Codex).
        case turn
        /// Every update holds only the current model request, so the text
        /// restarts after each tool round (Foundation Models snapshots).
        case modelRequest
    }

    private let timeline: ChatTimelineStore
    private let reviewCoordinator: ReviewCoordinator?
    private var segmentPlaceholders: [TurnID: String] = [:]
    private var assistantPrefixes: [TurnID: String] = [:]
    private var reasoningPrefixes: [TurnID: String] = [:]
    /// Latest text exactly as the provider reported it. Prefixes are taken
    /// from here, not from the timeline: after a first steering the timeline
    /// holds only the current segment, which is no prefix of the whole turn.
    private var reportedAssistant: [TurnID: String] = [:]
    private var reportedReasoning: [TurnID: String] = [:]
    private var assistantTextScopes: [TurnID: AssistantTextScope] = [:]

    init(
        timeline: ChatTimelineStore,
        reviewCoordinator: ReviewCoordinator?
    ) {
        self.timeline = timeline
        self.reviewCoordinator = reviewCoordinator
    }

    var workspaceListings: [WorkspaceListingBlock] {
        timeline.workspaceListingPresentations
    }

    func beginResponse(
        displayText: String?,
        imageThumbnails: [ChatImageThumbnail] = [],
        imageReadings: [ChatImageReading] = [],
        placeholderID: String,
        model: String,
        turnID: TurnID,
        assistantTextScope: AssistantTextScope
    ) {
        timeline.beginResponse(
            displayText: displayText,
            imageThumbnails: imageThumbnails,
            imageReadings: imageReadings,
            placeholderID: placeholderID,
            model: model
        )
        segmentPlaceholders[turnID] = placeholderID
        assistantTextScopes[turnID] = assistantTextScope
    }

    @discardableResult
    func beginSteeringSegment(
        turnID: TurnID,
        displayText: String,
        metadata: SteeringDeliveryMetadata,
        model: String
    ) -> Bool {
        guard let placeholderID = timeline.beginSteeringSegment(
            displayText: displayText,
            metadata: metadata,
            model: model
        ) else { return false }
        segmentPlaceholders[turnID] = placeholderID
        assistantPrefixes[turnID] = reportedAssistant[turnID]
        reasoningPrefixes[turnID] = reportedReasoning[turnID]
        return true
    }

    func presentSteeringDelivery(
        displayText: String,
        metadata: SteeringDeliveryMetadata
    ) {
        timeline.presentSteeringDelivery(
            displayText: displayText,
            metadata: metadata
        )
    }

    func placeholderID(for turnID: TurnID, fallback: String) -> String {
        segmentPlaceholders[turnID] ?? fallback
    }

    func publishAssistant(_ text: String, turnID: TurnID) {
        reportedAssistant[turnID] = text
        timeline.liveAssistant = segmentedAssistantText(text, turnID: turnID)
    }

    func publishReasoning(_ text: String, turnID: TurnID) {
        reportedReasoning[turnID] = text
        timeline.liveReasoning = segmentedReasoningText(text, turnID: turnID)
    }

    func segmentedAssistantText(_ text: String, turnID: TurnID) -> String {
        let prefix = assistantPrefixes[turnID]
        if assistantTextScopes[turnID] == .modelRequest {
            // Until the next request starts, updates repeat the text already
            // shown above the steering message. Any other text belongs to a
            // new request and is kept whole, even if it opens the same way.
            return text == prefix ? "" : text
        }
        return segmented(text, prefix: prefix)
    }

    func segmentedReasoningText(_ text: String, turnID: TurnID) -> String {
        segmented(text, prefix: reasoningPrefixes[turnID])
    }

    func finalizeResponse(
        placeholderID: String,
        assistantBlock: ChatBlock?,
        reasoningBlock: ChatBlock?
    ) {
        timeline.finalizeResponse(
            placeholderID: placeholderID,
            assistantBlock: assistantBlock,
            reasoningBlock: reasoningBlock
        )
    }

    func replaceResponse(placeholderID: String, block: ChatBlock) {
        timeline.replaceBlock(id: placeholderID, with: block)
    }

    func finishResponse(placeholderID: String) {
        let turnID = segmentPlaceholders.first { $0.value == placeholderID }?.key
        timeline.finishResponse(placeholderID: placeholderID)
        segmentPlaceholders = segmentPlaceholders.filter { $0.value != placeholderID }
        if let turnID {
            assistantPrefixes.removeValue(forKey: turnID)
            reasoningPrefixes.removeValue(forKey: turnID)
            reportedAssistant.removeValue(forKey: turnID)
            reportedReasoning.removeValue(forKey: turnID)
            assistantTextScopes.removeValue(forKey: turnID)
        }
    }

    func resetLiveResponse() {
        timeline.liveReasoning = ""
        timeline.liveAssistant = ""
    }

    func clearEditGroup(_ editGroupID: String) {
        timeline.clearEditGroup(editGroupID)
    }

    func present(
        _ receipt: ToolReceipt,
        toolCallID: String,
        editGroupID: String?
    ) {
        switch receipt {
        case .workspaceListing(let listing):
            timeline.presentWorkspaceListing(listing)
        case .pluginWidget(let widget):
            timeline.presentPluginWidget(widget, toolCallID: toolCallID)
        case .diffPatch(let artifact):
            reviewCoordinator?.presentDiffPatch(
                artifact,
                editGroupID: editGroupID
            )
        case .gitStatus(let status):
            reviewCoordinator?.presentGitStatus(status)
        case .gitCommit(let commit):
            reviewCoordinator?.presentGitCommit(commit)
            reviewCoordinator?.repositoryChanged()
        case .repositoryChanged:
            reviewCoordinator?.repositoryChanged()
        case .taskList(let list):
            timeline.presentTaskList(list)
        case .commandRun(let run):
            timeline.presentCommandRun(run)
        }
    }

    private func segmented(_ text: String, prefix: String?) -> String {
        guard let prefix, !prefix.isEmpty, text.hasPrefix(prefix) else {
            return text
        }
        return String(text.dropFirst(prefix.count))
    }
}
