import AppKit
import SwiftUI

/// Summary of where a Coding session works, shown above the changes whether or
/// not the workspace is a Git repository.
struct EnvironmentSectionView: View {
    @Environment(ChatStore.self) private var chatStore
    @State private var instructionsStatus = WorkspaceInstructionsStatus.missing
    @State private var presentedInstructions: WorkspaceInstructions?

    private var workspaceRoot: String { chatStore.workspaceRoot }

    /// What this session can reach, as listed on the Connectors page. Web
    /// Search is not an MCP connector, but it is switched on there too.
    private var connectorNames: [String] {
        let enabled = chatStore.activeConversation?.connectors ?? []
        var names = MCPConnectorCatalog.all
            .filter { enabled.contains($0.id) && $0.domains.contains(chatStore.activeDomain) }
            .map(\.name)
        // Without a provider the tool is not offered, whatever was stored.
        if enabled.contains(WebSearchFeature.id), WebSearchFeature.isAvailable {
            names.append(WebSearchFeature.displayName)
        }
        return names
    }

    /// A turn can create or edit `AGENTS.md`, so read it again when one ends.
    private struct RefreshKey: Equatable {
        let workspaceRoot: String
        let busy: Bool
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
            if workspaceRoot.isEmpty {
                row("folder", "No workspace")
            } else {
                workspaceRow
                if chatStore.isGitRepository {
                    branchRow
                }
                instructionsRow
            }
            connectorsRow
        }
        .font(.system(size: 12))
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .padding(.bottom, 16)
        .task(id: RefreshKey(workspaceRoot: workspaceRoot, busy: chatStore.busy)) {
            instructionsStatus = .read(workspaceRoot: workspaceRoot)
        }
        .sheet(item: $presentedInstructions) { instructions in
            WorkspaceInstructionsSheet(
                instructions: instructions,
                workspaceRoot: workspaceRoot
            )
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("Environment")
                .font(.system(size: 13, weight: .semibold))
                .accessibilityAddTraits(.isHeader)

            Spacer(minLength: 8)

            // Remote workspaces do not exist yet, so the location is fixed.
            Label("Local", systemImage: "laptopcomputer")
                .font(AppTypography.metadata)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color.primary.opacity(0.05), in: Capsule())
        }
        .padding(.bottom, 8)
    }

    private var workspaceRow: some View {
        row("folder", URL(fileURLWithPath: workspaceRoot).lastPathComponent) {
            Text((workspaceRoot as NSString).abbreviatingWithTildeInPath)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .help(workspaceRoot)
        .contextMenu {
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(workspaceRoot, forType: .string)
            }
            Button("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting(
                    [URL(fileURLWithPath: workspaceRoot)]
                )
            }
        }
    }

    /// SF Symbols has no Git logo; the branch symbol stands for it.
    private var branchRow: some View {
        row("arrow.triangle.branch", "Branch") {
            value(chatStore.currentBranch.isEmpty ? "—" : chatStore.currentBranch)
                .truncationMode(.middle)
        }
        .help(chatStore.currentBranch)
    }

    @ViewBuilder
    private var instructionsRow: some View {
        switch instructionsStatus {
        case .missing:
            button(help: "Prepare a request to create AGENTS.md") {
                chatStore.composerViewModel.messageText = WorkspaceEnvironment.draft(
                    addingCreateRequestTo: chatStore.composerViewModel.messageText
                )
                chatStore.setRoute(.chat)
            } label: {
                row("doc.badge.plus", "Instructions") {
                    Text("Create").foregroundStyle(Color.accentColor)
                }
            }
        case .loaded(let instructions):
            button(help: "Show the instructions sent to the model") {
                presentedInstructions = instructions
            } label: {
                row("doc.text", "Instructions") {
                    value(instructions.relativePath)
                    chevron
                }
            }
        case .unusable:
            row("doc.text", "Instructions") {
                Text("AGENTS.md not loaded").foregroundStyle(.orange)
            }
            .help("It is empty, over 32 KB, not UTF-8, or links outside the workspace.")
        }
    }

    private var connectorsRow: some View {
        button(help: "Manage connectors") {
            chatStore.setRoute(.connectors)
        } label: {
            row("powerplug", "Connectors") {
                value(connectorNames.isEmpty
                    ? "None"
                    : connectorNames.joined(separator: ", "))
                chevron
            }
        }
    }

    private var chevron: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(.tertiary)
    }

    private func value(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
    }

    private func button(
        help: String,
        action: @escaping () -> Void,
        @ViewBuilder label: () -> some View
    ) -> some View {
        Button(action: action) {
            label().contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func row(
        _ symbol: String,
        _ title: String,
        @ViewBuilder trailing: () -> some View = { EmptyView() }
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(.secondary)
                .frame(width: 18)
                .accessibilityHidden(true)
            Text(title)
                .lineLimit(1)
                .layoutPriority(1)
            Spacer(minLength: 8)
            trailing()
        }
        .frame(minHeight: 32)
    }
}

/// Read-only view of the instructions a Coding session sends to its model.
private struct WorkspaceInstructionsSheet: View {
    let instructions: WorkspaceInstructions
    let workspaceRoot: String

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Label(instructions.relativePath, systemImage: "doc.text")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([
                        URL(fileURLWithPath: workspaceRoot)
                            .appendingPathComponent(instructions.relativePath)
                    ])
                }
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(14)

            Divider()

            ScrollView {
                Text(instructions.content)
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
        }
        .frame(minWidth: 620, idealWidth: 720, minHeight: 460, idealHeight: 600)
    }
}

extension WorkspaceInstructions: Identifiable {
    var id: String { revision }
}
