import SwiftUI

// MARK: - ChatContentView

struct ChatContentView: View {
    @Environment(ChatStore.self) private var chatStore
    @Environment(ChatPresentationViewModel.self) private var presentation
    @Environment(SettingsStore.self) private var settings
    @Environment(ApprovalStore.self) private var approvalStore
    @Environment(ComposerViewModel.self) private var composer
    @State private var isImageDropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            RuntimeBannerView()
            PromptTrialBanner()

            if let error = presentation.errorMessage {
                errorBanner(error)
            }

            if let previewID = chatStore.backgroundTurnStore.previewThreadID {
                // Another chat is running; this one is shown read-only so
                // the running turn is never interrupted.
                ConversationPreviewView(
                    title: chatStore.conversationStore.conversation(id: previewID)?.title ?? "Chat",
                    blocks: chatStore.backgroundTurnStore.previewBlocks,
                    runningTitle: chatStore.backgroundTurnStore.runningThreadID
                        .flatMap { chatStore.conversationStore.conversation(id: $0)?.title },
                    onOpen: { Task { await chatStore.openThread(previewID) } },
                    onReturn: { chatStore.returnToRunningThread() }
                )
                .transition(.opacity)
            } else if chatStore.isFirstMessage {
                firstMessageLayout
                    .transition(.opacity)
            } else {
                conversationLayout
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.4), value: chatStore.isFirstMessage)
        .contentShape(Rectangle())
        .dropDestination(for: URL.self) { urls, _ in
            // Dropped files belong to the running chat's composer, which a
            // preview does not show.
            guard !urls.isEmpty, chatStore.backgroundTurnStore.previewThreadID == nil else {
                return false
            }
            acceptDroppedFiles(urls)
            return true
        } isTargeted: { isImageDropTargeted = $0 }
        .overlay {
            if isImageDropTargeted {
                Rectangle()
                    .strokeBorder(Color.accentColor.opacity(0.5), lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
    }

    /// Decoding runs off the main actor so a large image never stalls the UI.
    /// The returned attachments join the draft that exists when decoding ends.
    private func acceptDroppedFiles(_ urls: [URL]) {
        let existingCount = composer.imageAttachments.count
        // Codex takes no images in any case, so it must not point to a setting
        // that would not help.
        let readerApplies = chatStore.canReadImages(enabled: true)
        let canRead = chatStore.canReadImages(enabled: settings.imageReaderEnabled)
        Task {
            let store = chatStore
            let outcome = await Task.detached {
                await ComposerImageIntake.process(
                    urls: urls,
                    existingCount: existingCount,
                    unsupportedNotice: readerApplies
                        ? ComposerImageNotice.readerOff
                        : ComposerImageNotice.visionUnsupported,
                    supportsVision: {
                        if canRead { return true }
                        return await store.activeModelSupportsImages()
                    }
                )
            }.value
            composer.addImages(outcome.attachments)
            if let notice = outcome.notice {
                composer.showImageNotice(notice)
            }
        }
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(.orange)
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            Spacer(minLength: 0)
            Button {
                presentation.errorMessage = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss error")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.orange.opacity(0.08))
    }

    // MARK: - First Message Layout (centered, narrow input)

    private var firstMessageLayout: some View {
        VStack(spacing: 24) {
            Spacer()

            // Studio (the Cowork domain) explains itself above the composer;
            // Coding keeps its plain prompt and only gains the connector
            // switches, so a connector is one click away in both.
            if chatStore.activeDomain == .cowork {
                StudioHomeView()
                    .frame(maxWidth: min(CGFloat(settings.maxChatWidth), 720))
            } else {
                VStack(spacing: 8) {
                    Text("What should we build in TurboCode?")
                        .font(AppTypography.emptyStateTitle)
                        .foregroundStyle(.primary)

                    Text("Ask anything or describe what you want to create")
                        .font(AppTypography.emptyStateSubtitle)
                        .foregroundStyle(.secondary)
                }

                // Codex sessions never receive connectors, so no switch.
                if chatStore.activeBackend != .codex {
                    HomeConnectorRow(domain: .coding)
                        .frame(maxWidth: min(CGFloat(settings.maxChatWidth), 720))
                }
            }

            InputFieldView(compact: true)
                .frame(maxWidth: min(CGFloat(settings.maxChatWidth), 720))

            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Conversation Layout (timeline + bottom input)

    private var conversationLayout: some View {
        VStack(spacing: 0) {
            MessageTimelineView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .topTrailing) {
                    if let notice = presentation.localCompactionNotice {
                        LocalCompactionNoticeView(notice: notice) {
                            presentation.clearCompactionNotice()
                        }
                        .padding(.top, 10)
                        .padding(.trailing, 14)
                    }
                }
                .overlay(alignment: .bottom) {
                    DynamicRoutingReceiptView()
                        .padding(.horizontal, 20)
                        .padding(.bottom, 12)
                }

            if let approval = approvalStore.pendingApproval {
                approvalBanner(
                    approval,
                    approve: approvalStore.approve,
                    reject: approvalStore.reject
                )
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if let approval = chatStore.pendingApproval {
                approvalBanner(
                    approval,
                    approve: chatStore.approveAction,
                    reject: chatStore.rejectAction
                )
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            InputFieldView()
                .frame(maxWidth: CGFloat(settings.maxChatWidth))
                .frame(maxWidth: .infinity)
        }
    }

    // MARK: - Approval Banner

    @ViewBuilder
    private func approvalBanner(
        _ approval: ApprovalRequest,
        approve: @escaping () -> Void,
        reject: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "hand.raised")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)

                Text(approval.displaySummary)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)

                Spacer(minLength: 12)
            }

            if let command = approval.command {
                VStack(alignment: .leading, spacing: 6) {
                    if approval.isCompleteCommandRerun {
                        Text("Outside the workspace: \(approval.path)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .lineLimit(3)
                    }

                    Text("Bash command")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)

                    Text(commandPreview(command))
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(.separator.opacity(0.55), lineWidth: 0.5)
                        }
                        .accessibilityLabel("Bash command")

                    if approval.isCompleteCommandRerun {
                        Text("Approval reruns the complete command. The first attempt may already have produced effects; approval does not roll them back.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else if let targets = approval.externalTargetDetails {
                VStack(alignment: .leading, spacing: 6) {
                    Text("External path")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)

                    Text(targets)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(.separator.opacity(0.55), lineWidth: 0.5)
                        }
                        .accessibilityLabel("External path")
                }
            }

            HStack(spacing: 8) {
                Spacer()

                Button(role: approval.operation == "removeFile" ? .destructive : nil) {
                    approve()
                } label: {
                    Text(approval.operation == "removeFile" ? "Delete" : "Allow")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button {
                    reject()
                } label: {
                    Text(approval.operation == "removeFile" ? "Cancel" : "Deny")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    private func commandPreview(_ command: String) -> String {
        command.count > 100 ? String(command.prefix(100)) + "…" : command
    }
}

private struct LocalCompactionNoticeView: View {
    let notice: LocalCompactionNotice
    let dismiss: () -> Void

    private var text: String {
        "Context compacted · ~\(shortCharacterCount(notice.sourceCharacters)) → ~\(shortCharacterCount(notice.retainedCharacters)) chars (estimate)"
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 10, weight: .semibold))
            Text(text)
                .font(AppTypography.metadata)
                .lineLimit(1)
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss context compaction status")
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay { Capsule().stroke(.separator.opacity(0.45), lineWidth: 0.5) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "Context compacted, approximately \(notice.sourceCharacters) to \(notice.retainedCharacters) characters"
        )
    }

    private func shortCharacterCount(_ count: Int) -> String {
        if count >= 1_000_000 { return "\(count / 1_000_000)M" }
        if count >= 1_000 { return "\(count / 1_000)K" }
        return "\(count)"
    }
}
