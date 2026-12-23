import SwiftUI

/// Which uncommitted files the inspector lists.
enum ChangesScope: Hashable {
    case thisChat
    case uncommitted
}

/// What the user is looking at in Changes. The panel owns it, because the file
/// views are rebuilt at every reload of the diffs and would forget it.
struct ChangesSelection: Equatable {
    /// Nil until the user picks one; the list then starts from this chat's
    /// files when there are any.
    var scope: ChangesScope?
    /// Git path of the open file, or nil for the list.
    var filePath: String?
}

/// Uncommitted files first, then the diff of the one the user opens.
struct ChangesInspectorView: View {
    let sections: [FileDiffSection]
    @Binding var selection: ChangesSelection

    @Environment(ChatStore.self) private var chatStore
    @State private var editedPaths: Set<String> = []
    @State private var showsDiscardConfirmation = false

    /// Studio edits stay in the VM, so its chats have no files of their own here.
    private var offersChatScope: Bool { chatStore.activeDomain != .cowork }

    private var chatSections: [FileDiffSection] {
        sections.filter {
            ChatEditedFiles.contains(
                $0.path,
                in: editedPaths,
                workspaceRoot: chatStore.workspaceRoot
            )
        }
    }

    private var openSection: FileDiffSection? {
        selection.filePath.flatMap { path in sections.first { $0.path == path } }
    }

    var body: some View {
        let chatSections = offersChatScope ? chatSections : []
        let scope = offersChatScope
            ? selection.scope ?? (chatSections.isEmpty ? .uncommitted : .thisChat)
            : .uncommitted
        let listed = scope == .thisChat ? chatSections : sections

        VStack(alignment: .leading, spacing: 0) {
            header(listed)
            if offersChatScope {
                scopePicker(scope, chatCount: chatSections.count)
            }
            Divider()

            if let openSection {
                FileDiffView(section: openSection) { selection.filePath = nil }
                    .id(openSection.path)
            } else if listed.isEmpty {
                emptyChatScope
            } else {
                fileList(listed)
            }

            if !chatStore.reviewComments.isEmpty {
                Divider()
                reviewBar
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { EditedPathsReader(paths: $editedPaths) }
        .onChange(of: sections.map(\.path), initial: true) { _, paths in
            // A committed or reverted file must not open by itself if it
            // changes again later.
            if let path = selection.filePath, !paths.contains(path) {
                selection.filePath = nil
            }
        }
        .confirmationDialog(
            "Discard all review comments?",
            isPresented: $showsDiscardConfirmation
        ) {
            Button("Discard Comments", role: .destructive) {
                chatStore.discardReviewComments()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("These comments have not been sent to the model.")
        }
    }

    // MARK: Header

    private func header(_ listed: [FileDiffSection]) -> some View {
        HStack(spacing: 10) {
            Text("Changes")
                .font(.system(size: 15, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            DiffCountsView(
                added: listed.reduce(0) { $0 + $1.added },
                removed: listed.reduce(0) { $0 + $1.removed }
            )

            Spacer(minLength: 8)

            Button {
                Task { await chatStore.reloadDiffs() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .help("Refresh changes")
            .accessibilityLabel("Refresh changes")

            Button {
                chatStore.closeRightPanel()
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .help("Close inspector")
            .accessibilityLabel("Close inspector")
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 42)
    }

    private func scopePicker(_ scope: ChangesScope, chatCount: Int) -> some View {
        Picker(
            "Which changes",
            selection: Binding(
                get: { scope },
                set: { selection = ChangesSelection(scope: $0, filePath: nil) }
            )
        ) {
            Text("This chat  \(chatCount)").tag(ChangesScope.thisChat)
            Text("Uncommitted  \(sections.count)").tag(ChangesScope.uncommitted)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.regular)
        .buttonSizing(.flexible)
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
    }

    // MARK: List

    private func fileList(_ listed: [FileDiffSection]) -> some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(listed) { section in
                    ChangedFileRow(
                        section: section,
                        commentCount: chatStore.reviewComments
                            .count { $0.anchor.filePath == section.path }
                    ) {
                        selection.filePath = section.path
                    }
                }
            }
            .padding(6)
        }
    }

    private var emptyChatScope: some View {
        VStack(spacing: 6) {
            Text("No uncommitted edits from this chat")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
            Text("Files changed by shell commands are listed under Uncommitted.")
                .font(AppTypography.metadata)
                .foregroundStyle(.tertiary)
                .frame(maxWidth: 240)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    // MARK: Review

    private var reviewBar: some View {
        HStack(spacing: 10) {
            Label(
                "\(chatStore.reviewComments.count) \(chatStore.reviewComments.count == 1 ? "comment" : "comments")",
                systemImage: "text.bubble"
            )
            .font(.system(size: 11.5, weight: .medium))

            if chatStore.outdatedReviewCommentCount > 0 {
                Menu {
                    ForEach(chatStore.reviewComments.filter(\.isOutdated)) { comment in
                        Button(role: .destructive) {
                            chatStore.removeReviewComment(comment.id)
                        } label: {
                            Label(
                                "Remove \(comment.anchor.filePath):\(comment.anchor.lineNumber)",
                                systemImage: "trash"
                            )
                        }
                    }
                } label: {
                    Label(
                        "\(chatStore.outdatedReviewCommentCount) outdated",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(AppTypography.metadata)
                    .foregroundStyle(.orange)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Refresh or remove outdated comments before sending")
            }

            Spacer(minLength: 8)

            Button("Discard") {
                showsDiscardConfirmation = true
            }
            .buttonStyle(.borderless)
            .disabled(chatStore.busy)

            Button("Send Review") {
                Task { await chatStore.sendReviewComments() }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(!chatStore.canSendReviewComments)
            .help(reviewSendHelp)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(.bar)
    }

    private var reviewSendHelp: String {
        if chatStore.outdatedReviewCommentCount > 0 {
            return "Refresh or remove outdated comments before sending"
        }
        if chatStore.busy { return "Wait for the current response to finish" }
        return "Send all review comments as one request"
    }
}

/// Follows the timeline on behalf of the list. The timeline changes with every
/// streamed token; reading it here keeps those updates from rebuilding the
/// open diff and its syntax highlighting.
private struct EditedPathsReader: View {
    @Binding var paths: Set<String>
    @Environment(ChatStore.self) private var chatStore

    var body: some View {
        Color.clear
            .onChange(of: ChatEditedFiles.paths(in: chatStore.blocks), initial: true) { _, new in
                paths = new
            }
    }
}

// MARK: - File Row

private struct ChangedFileRow: View {
    let section: FileDiffSection
    let commentCount: Int
    let open: () -> Void

    @State private var isHovering = false

    private var folder: String {
        let folder = (section.path as NSString).deletingLastPathComponent
        return folder.isEmpty ? "" : folder + "/"
    }

    var body: some View {
        Button(action: open) {
            HStack(spacing: 8) {
                Image(systemName: InspectorFilePresentation.symbolName(for: section.path))
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
                    .accessibilityHidden(true)

                // The folder gives way first: the name is what identifies the file.
                HStack(spacing: 0) {
                    if !folder.isEmpty {
                        Text(folder)
                            .foregroundStyle(.secondary)
                            .truncationMode(.middle)
                    }
                    Text(section.fileName)
                        .truncationMode(.middle)
                        .layoutPriority(1)
                }
                .lineLimit(1)

                Spacer(minLength: 8)

                if commentCount > 0 {
                    Label("\(commentCount)", systemImage: "text.bubble.fill")
                        .font(AppTypography.metadata)
                        .foregroundStyle(Color.accentColor)
                        .accessibilityLabel("\(commentCount) comments")
                }
                if section.diffLines.isEmpty {
                    // Binary, empty or unreadable: Git gives no lines to count.
                    Text("No text")
                        .font(AppTypography.metadata)
                        .foregroundStyle(.tertiary)
                } else {
                    DiffCountsView(added: section.added, removed: section.removed)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .font(.system(size: 12.5))
            .padding(.horizontal, 8)
            .frame(minHeight: 32)
            .background(
                Color.primary.opacity(isHovering ? 0.05 : 0),
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(section.path)
    }
}

/// Added and removed lines; a side without lines is left out.
private struct DiffCountsView: View {
    let added: Int
    let removed: Int

    var body: some View {
        HStack(spacing: 6) {
            if added > 0 {
                Text("+\(added)").foregroundStyle(.green)
            }
            if removed > 0 {
                Text("-\(removed)").foregroundStyle(.red)
            }
        }
        .font(.system(size: 11, weight: .medium, design: .monospaced))
        .lineLimit(1)
        .fixedSize()
    }
}

// MARK: - File Diff

private enum DiffContextMode: String, CaseIterable, Identifiable {
    case focused = "Focused"
    case full = "Full"

    var id: Self { self }
}

/// The diff of one file, with line comments.
private struct FileDiffView: View {
    let section: FileDiffSection
    let onBack: () -> Void
    private let gutterWidth: CGFloat
    private let unwrappedWidth: CGFloat
    private let syntaxTokensByLineID: [UUID: [InspectorSyntaxToken]]

    @Environment(ChatStore.self) private var chatStore
    @AppStorage("inspector.diffWrapsLines") private var wrapsLines = true
    @AppStorage("inspector.diffContext") private var contextMode: DiffContextMode = .focused
    @State private var editingLineID: UUID?
    @State private var revealedContextIndices: Set<Int> = []

    init(section: FileDiffSection, onBack: @escaping () -> Void) {
        self.section = section
        self.onBack = onBack
        // Measure the immutable Git snapshot once, not while the user reveals
        // context or writes a comment.
        let gutterWidth = InspectorDiffLayout.gutterWidth(for: section.diffLines)
        self.gutterWidth = gutterWidth
        unwrappedWidth = InspectorDiffLayout.minimumContentWidth(
            for: section.diffLines,
            gutterWidth: gutterWidth
        )
        syntaxTokensByLineID = InspectorSyntaxHighlighter.tokens(
            for: section.diffLines,
            filePath: section.path
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if section.diffLines.isEmpty {
                Text("No text to compare")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                diff
            }
        }
        .onChange(of: section.diffLines.map(\.id)) { _, visibleIDs in
            guard let editingLineID, !visibleIDs.contains(editingLineID) else { return }
            self.editingLineID = nil
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Button(action: onBack) {
                Label("Files", systemImage: "chevron.left")
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help("Back to the list of files")

            Text(section.fileName)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity)
                .help(section.path)

            DiffCountsView(added: section.added, removed: section.removed)

            Menu {
                Picker("Context", selection: $contextMode) {
                    ForEach(DiffContextMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                Toggle("Wrap Lines", isOn: $wrapsLines)
            } label: {
                Image(systemName: "line.3.horizontal.decrease")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Diff options")
            .accessibilityLabel("Diff options")
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 36)
    }

    private var diff: some View {
        GeometryReader { geometry in
            let viewportWidth = geometry.size.width
            let contentWidth = wrapsLines ? viewportWidth : max(viewportWidth, unwrappedWidth)

            ScrollView(wrapsLines ? .vertical : [.horizontal, .vertical]) {
                DiffLinesView(
                    rows: displayRows,
                    allLines: section.diffLines,
                    filePath: section.path,
                    viewportWidth: viewportWidth,
                    contentWidth: contentWidth,
                    gutterWidth: gutterWidth,
                    wrapsLines: wrapsLines,
                    syntaxTokensByLineID: syntaxTokensByLineID,
                    comments: chatStore.reviewComments,
                    editingLineID: $editingLineID,
                    onRevealOmitted: reveal,
                    onSaveComment: { id, anchor, body in
                        _ = chatStore.upsertReviewComment(id: id, anchor: anchor, body: body)
                        editingLineID = nil
                    },
                    onRemoveComment: { id in
                        chatStore.removeReviewComment(id)
                        editingLineID = nil
                    }
                )
            }
            .scrollIndicators(.visible)
        }
    }

    private var displayRows: [InspectorDiffRow] {
        switch contextMode {
        case .full:
            section.diffLines.enumerated().map { index, line in
                InspectorDiffRow(
                    id: "line-\(index)-\(line.id)",
                    content: .line(index: index, line: line)
                )
            }
        case .focused:
            InspectorDiffRowBuilder.focusedRows(
                section.diffLines,
                contextRadius: 3,
                revealedIndices: revealedContextIndices
            )
        }
    }

    private func reveal(_ range: ClosedRange<Int>) {
        withAnimation(.easeInOut(duration: 0.16)) {
            revealedContextIndices.formUnion(range)
        }
    }
}
