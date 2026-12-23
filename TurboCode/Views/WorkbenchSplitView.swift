import SwiftUI

// MARK: - WorkbenchSplitView — native macOS navigation shell

struct WorkbenchSplitView: View {
    @Environment(ChatStore.self) private var chatStore
    @Environment(SettingsStore.self) private var settings
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    private let sidebarWidth: Double = 268
    private let mainMinWidth: Double = 520
    /// Width shared by the chat and the inspector, to keep the chat usable.
    @State private var detailWidth: CGFloat = .infinity

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView()
                .navigationSplitViewColumnWidth(
                    min: sidebarWidth,
                    ideal: sidebarWidth,
                    max: sidebarWidth
                )
        } detail: {
            // A plain stack with its own resize handle: `HSplitView` ignores
            // the ideal width and opens the inspector at about half the space.
            // Keeping both panes in one SwiftUI hierarchy preserves every
            // environment value and avoids the constraint-looping SwiftUI
            // inspector path.
            HStack(spacing: 0) {
                workbenchCanvas
                    .frame(minWidth: mainMinWidth, maxWidth: .infinity)
                    .layoutPriority(1)
                    // A soft edge lets the chat scroll under the transparent
                    // Liquid Glass toolbar with no divider line; `.hard` would
                    // restore an opaque band with a rule. The visible fade
                    // comes from TimelineTopFade in the chat timeline.
                    .scrollEdgeEffectStyle(.soft, for: .top)
                    .background {
                        AppSurface.canvas
                            .ignoresSafeArea(edges: .top)
                    }

                if chatStore.rightPanelVisible {
                    let width = InspectorWidth.clamped(
                        chatStore.rightSidebarWidth,
                        available: detailWidth - mainMinWidth
                    )
                    InspectorResizeHandle(currentWidth: width) { proposed in
                        chatStore.rightSidebarWidth = InspectorWidth.clamped(
                            proposed,
                            available: detailWidth - mainMinWidth
                        )
                    }
                    InspectorPanelView()
                        .frame(width: width)
                        .frame(maxHeight: .infinity)
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: {
                detailWidth = $0
            }
        }
        .navigationSplitViewStyle(.balanced)
        //.containerBackground(Color.white, for: .window)
        // The unified toolbar otherwise paints its own white titlebar band,
        // which reads as a strip against the #FAFAFA canvas. Hiding it lets
        // the canvas (which extends into the top safe area) show through, so
        // only the Liquid Glass button groups float over the chat surface.
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .sheet(isPresented: customProfilesPresented) {
            CustomProfilesSheet()
        }
        // TurboCode runs one chat at a time: a new chat stops the running
        // reply, so it is never done silently.
        .alert(
            "Stop the running reply?",
            isPresented: Binding(
                get: { chatStore.pendingNewChatInterruption != nil },
                set: { if !$0 { chatStore.pendingNewChatInterruption = nil } }
            )
        ) {
            Button("Stop and Start New Chat", role: .destructive) {
                Task { await chatStore.confirmNewChatInterruption() }
            }
            Button("Keep Working", role: .cancel) {}
        } message: {
            Text("TurboCode is still answering in another chat. Starting a new chat stops that reply.")
        }
        // First launch: shown only while ~/.turbocode/models.json is missing.
        .sheet(isPresented: Binding(
            get: { chatStore.firstLaunchOnboarding != nil },
            set: { if !$0 { chatStore.firstLaunchOnboarding = nil } }
        )) {
            if let onboarding = chatStore.firstLaunchOnboarding {
                FirstLaunchOnboardingSheet(store: onboarding)
            }
        }
        // Keep the editorial feature behind one reversible integration point:
        // removing the module only removes this toolbar action and its sheet.
        .sheet(item: editorialDeskPresentationBinding) { presentation in
            EditorialDeskSheet(
                workspaceRoot: chatStore.workspaceRoot,
                initialOpening: presentation.opening,
                dependencies: chatStore.editorialDeskAssembly.dependencies(
                    for: chatStore.workspaceRoot
                )
            )
        }
        // Keep this sheet on the stable workbench root. A receipt row lives in
        // a LazyVStack and may be rebuilt while a response or session changes.
        .sheet(item: diffPatchReviewBinding) { presentation in
            DiffPatchReviewSheet(
                patch: presentation.patch,
                commentReceiptID: presentation.id
            )
        }
        // Cowork deliverables reach the Mac only through this review.
        .sheet(item: Binding(
            get: { chatStore.coworkExportPresentation },
            set: { chatStore.coworkExportPresentation = $0 }
        )) { presentation in
            CoworkExportSheet(presentation: presentation)
        }
        // Transcript inspection belongs to the window-level conversation
        // document, not to a recycled row inside the lazy message timeline.
        .sheet(item: transcriptSheetBinding) { presentation in
            TranscriptSheet(threadID: presentation.id)
        }
        .onChange(of: chatStore.leftSidebarCollapsed, initial: true) { _, collapsed in
            let target: NavigationSplitViewVisibility = collapsed ? .detailOnly : .all
            guard columnVisibility != target else { return }
            withAnimation(.easeInOut(duration: 0.2)) {
                columnVisibility = target
            }
        }
        .onChange(of: columnVisibility) { _, visibility in
            chatStore.leftSidebarCollapsed = visibility == .detailOnly
        }
        .onChange(of: settings.projectTerminalEnabled) { _, enabled in
            // Turning the terminal off in Settings closes an open panel, which
            // dismantles the view and terminates its shell.
            if !enabled { chatStore.terminalPresented = false }
        }
        .onChange(of: chatStore.workspaceRoot) { previousRoot, workspaceRoot in
            // A pseudo-terminal belongs to exactly one workspace. Closing the
            // project also tears down its utility area and child shell.
            if workspaceRoot.isEmpty {
                chatStore.terminalPresented = false
            }
            // Draft paths are workspace-relative. A project switch invalidates
            // the active presentation even when both roots are non-empty.
            if previousRoot != workspaceRoot {
                chatStore.dismissEditorialDesk()
            }
        }
        .toolbar {
            // Expose each control to the native toolbar so macOS owns symbol
            // sizing, spacing, and Liquid Glass grouping. Fixed label frames
            // and outer padding inflate the group inside the unified title bar.
            ToolbarItemGroup(placement: .principal) {
                // Editorial Desk and the project terminal work in the Mac
                // workspace, so a Cowork session leaves the centre empty; its
                // shared folder is chosen in the composer footer instead.
                if chatStore.activeDomain != .cowork {
                if settings.editorialDeskEnabled {
                    Button {
                        chatStore.presentEditorialDesk()
                    } label: {
                        Label("Editorial desk", systemImage: "doc.richtext")
                    }
                    .labelStyle(.iconOnly)
                    .disabled(chatStore.workspaceRoot.isEmpty)
                    .help(chatStore.workspaceRoot.isEmpty
                        ? "Choose a workspace to open the editorial desk"
                        : "Open editorial desk")
                }

                // The terminal can remain open independently of the inspector.
                // A native toggle expresses its state without a custom
                // selection background.
                if settings.projectTerminalEnabled {
                    Toggle(isOn: Binding(
                        get: { chatStore.terminalPresented },
                        set: { isPresented in
                            if isPresented != chatStore.terminalPresented {
                                withAnimation(.easeInOut(duration: 0.18)) {
                                    chatStore.toggleTerminal()
                                }
                            }
                        }
                    )) {
                        Label("Project terminal", systemImage: "terminal")
                    }
                    .toggleStyle(.button)
                    .labelStyle(.iconOnly)
                    .disabled(chatStore.workspaceRoot.isEmpty || chatStore.route != .chat)
                    .help(chatStore.workspaceRoot.isEmpty
                        ? "Choose a workspace to open its terminal"
                        : chatStore.terminalPresented
                            ? "Close project terminal"
                            : "Open project terminal")
                }
                }
            }

            // Match the central group with native sizing and glass. Transcript
            // opens a sheet; Changes is a persistent inspector visibility state.
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    chatStore.presentTranscript()
                } label: {
                    Label("Show transcript", systemImage: "text.document")
                }
                .labelStyle(.iconOnly)
                .disabled(chatStore.activeThreadId == nil || chatStore.route != .chat)
                .help(chatStore.activeThreadId == nil
                    ? "Start a conversation to inspect its transcript"
                    : "Show transcript")

                // Delegated task activity opens in the right inspector, so it
                // sits with the other inspector toggles rather than in the
                // centre group. Delegation is not offered in Cowork sessions,
                // so the toggle stays hidden there as before.
                if chatStore.activeDomain != .cowork {
                    Toggle(isOn: Binding(
                        get: { chatStore.rightPanelMode == .activity },
                        set: { isPresented in
                            if isPresented != (chatStore.rightPanelMode == .activity) {
                                chatStore.toggleRightPanel(.activity)
                            }
                        }
                    )) {
                        Label("Delegated task activity", systemImage: "point.3.connected.trianglepath.dotted")
                    }
                    .toggleStyle(.button)
                    .labelStyle(.iconOnly)
                    .help(chatStore.rightPanelMode == .activity
                        ? "Hide delegated task activity"
                        : "Show delegated task activity")
                }

                // Artifacts exist only for Cowork sessions, whose results live
                // in the VM outbox rather than in a Mac workspace.
                if chatStore.activeDomain == .cowork {
                    Toggle(isOn: Binding(
                        // Lit while expanded too: the preview is still shown,
                        // and pressing it returns the preview to the inspector.
                        get: { chatStore.rightPanelMode == .artifacts || chatStore.coworkArtifactsExpanded },
                        set: { isPresented in
                            if chatStore.coworkArtifactsExpanded
                                || isPresented != (chatStore.rightPanelMode == .artifacts) {
                                chatStore.toggleRightPanel(.artifacts)
                            }
                        }
                    )) {
                        Label("Artifacts", systemImage: "square.stack.3d.up")
                    }
                    .toggleStyle(.button)
                    .labelStyle(.iconOnly)
                    .disabled(chatStore.route != .chat)
                    .help(chatStore.rightPanelMode == .artifacts
                        ? "Hide artifacts"
                        : "Show the files this session put in /out")
                }

                Toggle(isOn: Binding(
                    get: { chatStore.presentedInspectorMode == .changes },
                    set: { isPresented in
                        if isPresented != (chatStore.presentedInspectorMode == .changes) {
                            chatStore.toggleRightPanel(.changes)
                        }
                    }
                )) {
                    Label("Inspector", systemImage: "sidebar.right")
                }
                .toggleStyle(.button)
                .labelStyle(.iconOnly)
                .help(chatStore.presentedInspectorMode == .changes
                    ? "Hide inspector"
                    : "Show inspector")
            }
        }
        // The workbench is the reusable UI composition boundary used by the
        // app, previews, and hosted layout tests. Child views observe narrow
        // projections even when no TurboCodeApp scene constructed the shell.
        .environment(chatStore.composerCommandRouter)
        .environment(chatStore.composerViewModel)
        .environment(chatStore.presentationViewModel)
    }

    /// Keeps the terminal at the workbench-layout level rather than embedding
    /// it in the composer. `VSplitView` supplies the same native, draggable
    /// horizontal divider used by macOS utility and debug areas.
    @ViewBuilder
    private var workbenchCanvas: some View {
        if chatStore.terminalPresented,
           let configuration = EmbeddedTerminalLaunchConfiguration.resolve(
               isEnabled: settings.projectTerminalEnabled,
               workspacePath: chatStore.workspaceRoot
           ) {
            VSplitView {
                MainStageView()
                    .frame(minHeight: 280, maxHeight: .infinity)
                    .layoutPriority(1)

                EmbeddedTerminalPanel(configuration: configuration) {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        chatStore.terminalPresented = false
                    }
                }
                .id(configuration.workingDirectory)
                .frame(minHeight: 140, idealHeight: 250, maxHeight: 600)
            }
        } else {
            MainStageView()
        }
    }

    private var customProfilesPresented: Binding<Bool> {
        Binding(
            get: { chatStore.isCustomProfilesPresented },
            set: { chatStore.isCustomProfilesPresented = $0 }
        )
    }

    private var diffPatchReviewBinding: Binding<DiffPatchReviewPresentation?> {
        Binding(
            get: { chatStore.diffPatchReviewPresentation },
            set: { newValue in
                if newValue == nil {
                    chatStore.dismissDiffPatchReview()
                } else {
                    chatStore.diffPatchReviewPresentation = newValue
                }
            }
        )
    }

    private var editorialDeskPresentationBinding: Binding<EditorialDeskPresentation?> {
        Binding(
            get: { chatStore.editorialDeskPresentation },
            set: { newValue in
                if newValue == nil {
                    chatStore.dismissEditorialDesk()
                } else {
                    chatStore.editorialDeskPresentation = newValue
                }
            }
        )
    }

    private var transcriptSheetBinding: Binding<TranscriptSheetPresentation?> {
        Binding(
            get: { chatStore.transcriptSheetPresentation },
            set: { newValue in
                if newValue == nil {
                    chatStore.dismissTranscript()
                } else {
                    chatStore.transcriptSheetPresentation = newValue
                }
            }
        )
    }

}

private struct CustomProfilesSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Label("Custom Profiles", systemImage: "person.crop.rectangle.stack")
                    .font(.system(size: 20, weight: .semibold))
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .background(Color(nsColor: .windowBackgroundColor))

            Divider()
            SkillsView()
        }
        .frame(
            minWidth: 1_160,
            idealWidth: 1_280,
            minHeight: 640,
            idealHeight: 760
        )
    }
}

/// Limits of the inspector. It opens at the minimum and the user widens it.
nonisolated enum InspectorWidth {
    static let minimum: CGFloat = 300
    static let maximum: CGFloat = 720

    /// `available` is what the chat can give up; the minimum wins when the
    /// window is too narrow for both.
    static func clamped(_ width: CGFloat, available: CGFloat) -> CGFloat {
        max(minimum, min(width, maximum, available))
    }
}

/// The divider before the inspector, draggable like a split view's.
private struct InspectorResizeHandle: View {
    let currentWidth: CGFloat
    let onResize: (CGFloat) -> Void

    @State private var startWidth: CGFloat?

    var body: some View {
        Divider()
            .ignoresSafeArea(edges: .top)
            // Wider than the hairline, so it can be grabbed.
            .overlay {
                Color.clear
                    .frame(width: 9)
                    .contentShape(Rectangle())
                    .pointerStyle(.columnResize)
                    .gesture(
                        // Global space: the handle itself moves while dragged.
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { drag in
                                let start = startWidth ?? currentWidth
                                startWidth = start
                                onResize(start - drag.translation.width)
                            }
                            .onEnded { _ in startWidth = nil }
                    )
            }
            .zIndex(1)
            .accessibilityElement()
            .accessibilityLabel("Inspector width")
            .accessibilityAdjustableAction { direction in
                onResize(currentWidth + (direction == .increment ? 40 : -40))
            }
    }
}
