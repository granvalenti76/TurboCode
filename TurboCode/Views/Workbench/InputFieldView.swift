import SwiftUI

// MARK: - InputFieldView — Composer input card

struct InputFieldView: View {
    @Environment(ChatStore.self) private var chatStore
    @Environment(SettingsStore.self) private var settings
    @Environment(ComposerCommandRouter.self) private var commandRouter
    @Environment(ComposerViewModel.self) private var composer
    @Environment(ChatPresentationViewModel.self) private var presentation
    @Environment(\.chatFontSize) private var chatFontSize
    @FocusState private var isFocused: Bool
    @State private var composerSelection: TextSelection?
    @State private var selectedSlashCommandIndex = 0
    @State private var showsDynamicRouting = false
    @State private var coworkDeliverableCount = 0
    @State private var isSubmittingImages = false
    /// Set while an Apple model describes the draft's images.
    @State private var readingEngine: ImageReaderEngine?
    @State private var imageSubmission: Task<Void, Never>?
    /// Whether the active model needs the draft's images described.
    @State private var needsImageReader = false
    /// True while a steering submission waits for the progress-question
    /// classifier. The draft stays visible during that wait, so without this
    /// a second Return would queue the same instruction twice.
    @State private var isSubmittingSteering = false

    let compact: Bool

    // Persisted preferences
    @AppStorage("reasoningEffort") private var reasoningEffort: ReasoningEffort = .medium

    init(compact: Bool = false) {
        self.compact = compact
    }

    var body: some View {
        VStack(spacing: 0) {
            TurnStatusCardView()
            SteeringQueueView()
            if let notice = composer.imageNotice {
                Label(notice, systemImage: "photo")
                    .font(AppTypography.metadata)
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 6)
                    .transition(.opacity)
            }
            composerCard
                .background(
                    AppSurface.card,
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(.separator, lineWidth: 0.5)
                }
                .shadow(color: .black.opacity(0.06), radius: 6, y: 2)
        }
        .background(AppSurface.canvas)
        .padding(.horizontal, 24)
        .padding(.top, 6)
        .padding(.bottom, compact ? 16 : 12)
        .animation(.easeInOut(duration: 0.2), value: composer.imageNotice)
    }

    // MARK: - Composer Card

    private var composerCard: some View {
        VStack(spacing: 0) {
            // ── Top section: text field + controls ──
            VStack(alignment: .leading, spacing: compact ? 10 : 12) {
                textField

                HStack(spacing: 10) {
                    Spacer()

                    backendMenu
                    if chatStore.busy {
                        queueButton
                        stopButton
                    } else {
                        sendButton
                    }
                }
            }
            .padding(16)

            Divider()

            // ── Bottom info bar ──
            bottomInfoBar
        }
    }

    // MARK: - Text Field

    private var textField: some View {
        // Keep the invitation workspace-oriented; the active profile and tools
        // provide specialization without narrowing what users think they can ask.
        // A Studio session has no workspace (it may not even share a folder), so
        // it gets an equally open invitation that does not mention one. The
        // same holds for a Coding chat before a workspace is chosen.
        let placeholder: String
        if isCoworkSession {
            placeholder = "What would you like to make?"
        } else if chatStore.workspaceRoot.isEmpty {
            placeholder = "What would you like to do?"
        } else {
            placeholder = "What would you like to do in this workspace?"
        }
        return VStack(alignment: .leading, spacing: 8) {
            if !composer.imageAttachments.isEmpty {
                imageAttachmentRow
            }

            TextField(
                placeholder,
                text: Binding(
                    get: { composer.messageText },
                    set: { composer.messageText = $0 }
                ),
                selection: $composerSelection,
                axis: .vertical
            )
                .textFieldStyle(.plain)
                .font(AppTypography.chatBody(size: chatFontSize))
                .lineLimit(1...10)
                .focused($isFocused)
                .padding(.bottom, compact ? 12 : 18)
                .contentShape(Rectangle())
                .simultaneousGesture(
                    TapGesture().onEnded {
                        isFocused = true
                    }
                )
                .onChange(of: composer.messageText) { oldValue, newValue in
                    // A changed query describes a new result set; keeping the
                    // previous row selected could execute the wrong command.
                    selectedSlashCommandIndex = 0
                    if newValue.isEmpty {
                        composerSelection = nil
                    }
                    // Inspector recovery actions prepare a reviewable draft
                    // rather than executing work immediately. Focus only when
                    // text is inserted externally, not while the user types.
                    if oldValue.isEmpty && !newValue.isEmpty && !isFocused {
                        isFocused = true
                        // Focusing selects the whole text, so the first key
                        // would erase the draft. Wait for that selection, then
                        // leave the caret at the end, ready to add words.
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(50))
                            guard composer.messageText == newValue else { return }
                            composerSelection = TextSelection(insertionPoint: newValue.endIndex)
                        }
                    }
                }
                .onChange(of: chatStore.busy) { _, isBusy in
                    guard !isBusy else { return }
                    // Responses disable the field while they stream. Restore
                    // the insertion point as soon as the response reaches a
                    // terminal state so the next prompt needs no extra click.
                    isFocused = true
                }
                .onKeyPress(keys: [.upArrow, .downArrow, .return]) { press in
                    handleComposerKeyPress(press)
                }

            if isFocused && !chatStore.busy && !slashSuggestions.isEmpty {
                slashCommandMenu
            }
        }
    }

    /// A SwiftUI `TextField` cannot host inline images, so thumbnails sit in
    /// their own row inside the same card, directly above the text.
    private var imageAttachmentRow: some View {
        HStack(spacing: 8) {
            ForEach(composer.imageAttachments) { attachment in
                ImageThumbnailView(thumbnail: attachment.thumbnail, size: 56)
                    .overlay(alignment: .topTrailing) {
                        Button {
                            composer.removeImage(id: attachment.id)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, .black.opacity(0.6))
                        }
                        .buttonStyle(.plain)
                        .padding(3)
                        .accessibilityLabel("Remove image \(attachment.fileName)")
                    }
            }
            if let readingEngine {
                ProgressView().controlSize(.small)
                Text("Reading with \(readingEngine.displayName)…")
                    .font(AppTypography.metadata)
                    .foregroundStyle(.secondary)
                Button("Cancel") { imageSubmission?.cancel() }
                    .controlSize(.small)
            } else if needsImageReader, chatStore.canReadImages(enabled: settings.imageReaderEnabled) {
                // The choice sits here because PCC's limit is unknown until it
                // is reached, and only the user can weigh it for this image.
                Picker("Read with", selection: Binding(
                    get: { composer.imageReaderEngine ?? settings.imageReaderEngine },
                    set: { composer.imageReaderEngine = $0 }
                )) {
                    ForEach(ImageReaderEngine.allCases) { Text($0.displayName).tag($0) }
                }
                .controlSize(.small)
                .fixedSize()
            }
        }
        .task(id: "\(chatStore.activeBackend.rawValue)-\(chatStore.activeRemoteModel?.id ?? "")-\(chatStore.activeRemoteModel?.modelName ?? "")") {
            needsImageReader = !(await chatStore.activeModelSupportsImages())
        }
    }

    private var slashCommandMenu: some View {
        VStack(spacing: 0) {
            ForEach(Array(slashSuggestions.enumerated()), id: \.element.id) { index, suggestion in
                if index > 0 {
                    Divider()
                        .padding(.leading, 34)
                }

                Button {
                    composer.messageText = suggestion.insertion
                    isFocused = true
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: suggestion.icon)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .frame(width: 16)

                        Text(suggestion.command)
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .foregroundStyle(AppTypography.chatForeground)

                        Text(suggestion.description)
                            .font(AppTypography.metadata)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)

                        Spacer(minLength: 0)
                    }
                    .background(
                        index == selectedSlashCommandIndex
                            ? Color.accentColor.opacity(0.14)
                            : .clear
                    )
                    .padding(.horizontal, 9)
                    .frame(height: 30)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(
                    index == selectedSlashCommandIndex ? .isSelected : []
                )
            }
        }
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(.separator, lineWidth: 0.5)
        }
    }

    private func handleComposerKeyPress(_ press: KeyPress) -> KeyPress.Result {
        if press.key == .return,
           press.modifiers.contains(.shift),
           press.modifiers.intersection([.command, .control, .option]).isEmpty {
            insertComposerNewline()
            return .handled
        }

        if press.key == .return,
           press.modifiers.intersection([.command, .control, .option]).isEmpty {
            if !chatStore.busy, !slashSuggestions.isEmpty {
                executeSelectedSlashCommand()
                return .handled
            }
            sendComposerInput()
            return .handled
        }

        guard !slashSuggestions.isEmpty, !chatStore.busy else { return .ignored }

        switch press.key {
        case .upArrow:
            moveSlashSelection(by: -1)
            return .handled
        case .downArrow:
            moveSlashSelection(by: 1)
            return .handled
        case .return:
            executeSelectedSlashCommand()
            return .handled
        default:
            return .ignored
        }
    }

    private func insertComposerNewline() {
        let currentText = composer.messageText
        let replacementRange: Range<String.Index>

        switch composerSelection?.indices {
        case .selection(let range):
            replacementRange = range
        case .multiSelection(let ranges):
            // A plain composer normally has one selection. If SwiftUI exposes
            // multiple ranges, use the first instead of losing the key press.
            replacementRange = ranges.ranges.first
                ?? currentText.endIndex..<currentText.endIndex
        case nil:
            replacementRange = currentText.endIndex..<currentText.endIndex
        @unknown default:
            // Future SwiftUI selection forms must degrade to insertion at the
            // end instead of making the composer uncompilable after an SDK bump.
            replacementRange = currentText.endIndex..<currentText.endIndex
        }

        let insertionOffset = currentText.distance(
            from: currentText.startIndex,
            to: replacementRange.lowerBound
        )
        var updatedText = currentText
        updatedText.replaceSubrange(replacementRange, with: "\n")
        let insertionPoint = updatedText.index(
            updatedText.startIndex,
            offsetBy: insertionOffset + 1
        )

        composer.messageText = updatedText
        composerSelection = TextSelection(insertionPoint: insertionPoint)
    }

    private func moveSlashSelection(by offset: Int) {
        guard !slashSuggestions.isEmpty else { return }
        let count = slashSuggestions.count
        selectedSlashCommandIndex = (selectedSlashCommandIndex + offset + count) % count
    }

    /// Executes a selected complete slash command. `/skill` and `/task` remain
    /// insertion steps because both require a parameter before execution.
    private func executeSelectedSlashCommand() {
        let suggestion = slashSuggestions[
            min(max(selectedSlashCommandIndex, 0), slashSuggestions.count - 1)
        ]
        guard suggestion.command != "/skill", suggestion.command != "/task" else {
            composer.messageText = suggestion.insertion
            isFocused = true
            return
        }

        let command = suggestion.command
        composer.reset()
        isFocused = false
        Task {
            if await commandRouter.execute(command) == false {
                await chatStore.sendMessage(command)
            }
        }
    }

    private var slashSuggestions: [SlashCommandSuggestion] {
        let input = composer.messageText
        guard input.hasPrefix("/"), !input.contains("\n") else { return [] }

        if input.hasPrefix("/skill ") {
            let query = String(input.dropFirst("/skill ".count)).lowercased()
            return chatStore.availableSkills
                .filter { query.isEmpty || $0.name.contains(query) }
                .prefix(6)
                .map {
                    SlashCommandSuggestion(
                        command: "/skill \($0.name)",
                        insertion: "/skill \($0.name) ",
                        description: $0.description,
                        icon: "bolt"
                    )
                }
        }

        guard !input.contains(" ") else { return [] }
        let query = input.lowercased()
        let commands = [
            SlashCommandSuggestion(
                command: "/task",
                insertion: "/task ",
                description: "Run an independent worker task",
                icon: "person.2"
            ),
            SlashCommandSuggestion(
                command: "/documentation",
                insertion: "/documentation",
                description: "Open TurboCode documentation",
                icon: "book.closed"
            ),
            SlashCommandSuggestion(
                command: "/skills",
                insertion: "/skills",
                description: "List Markdown skills",
                icon: "square.stack.3d.up"
            ),
            SlashCommandSuggestion(
                command: "/mcp",
                insertion: "/mcp",
                description: "List on-demand MCP integrations",
                icon: "network"
            ),
            SlashCommandSuggestion(
                command: "/skill",
                insertion: "/skill ",
                description: "Choose a skill for this request",
                icon: "bolt"
            ),
            SlashCommandSuggestion(
                command: "/compact",
                insertion: "/compact",
                description: "Compact conversation context for local models",
                icon: "arrow.triangle.2.circle.clockwise"
            ),
            SlashCommandSuggestion(
                command: "/reload",
                insertion: "/reload",
                description: "Reload profiles and TypeScript plugins",
                icon: "arrow.clockwise"
            )
        ] + chatStore.availableSkills.map {
            SlashCommandSuggestion(
                command: "/\($0.name)",
                insertion: "/\($0.name) ",
                description: $0.description,
                icon: "bolt"
            )
        }

        return Array(commands.filter {
            query == "/" || $0.command.lowercased().hasPrefix(query)
        }.prefix(6))
    }

    // MARK: - Backend Menu

    private var backendMenu: some View {
        Menu {
            ForEach(ComposerProfileMenu.entries(models: chatStore.remoteModels)) { id in
                // Codex executes on the Mac, so it cannot serve a Cowork
                // session; message admission rejects it as a second barrier.
                defaultProfileMenu(id)
                    .disabled(isCoworkSession && id == .codex)
            }
            if !chatStore.dynamicProfiles.isEmpty {
                Divider()
                ForEach(chatStore.dynamicProfiles.sorted {
                    $0.name.localizedStandardCompare($1.name) == .orderedAscending
                }) { profile in
                    Button {
                        Task { await chatStore.selectDynamicProfile(profile.id) }
                    } label: {
                        if chatStore.activeDynamicProfileID == profile.id,
                           chatStore.orchestratorMode == .standalone {
                            Label(profile.name, systemImage: "checkmark")
                        } else {
                            Text(profile.name)
                        }
                    }
                }
            }
        } label: {
            if chatStore.activeModelOffersReasoningControl {
                Text("\(chatStore.composerModel) · \(activeReasoningLabel)")
            } else {
                Text(chatStore.composerModel)
            }
        }
        .menuStyle(.borderlessButton)
        .font(AppTypography.controlEmphasized)
        .fixedSize()
        .disabled(chatStore.busy || chatStore.isDynamicRouting)
    }

    /// Native submenus support hover and keyboard navigation without changing
    /// the provider until a reasoning option is explicitly chosen.
    private func defaultProfileMenu(_ id: ProfileBaseModelID) -> some View {
        let isSelected = chatStore.activeDynamicProfileID == nil
            && chatStore.activeBaseModelID == id
            && chatStore.orchestratorMode == .standalone
        let options = ComposerProfileMenu.reasoningOptions(for: id, models: chatStore.remoteModels)
        let serverLevels = ComposerProfileMenu.serverLevels(for: id, models: chatStore.remoteModels)
        let available = id.remoteModelID.map { remoteID in
            chatStore.remoteModels.contains { $0.id == remoteID && $0.enabled }
        } ?? true
        return Menu {
            if id == .codex {
                // Until a catalog has been loaded, Automatic selects the
                // provider default instead of inventing supported levels.
                let codexOptions = chatStore.codexPreferredModel?.supportedReasoningEfforts ?? []
                if codexOptions.isEmpty {
                    Button("Automatic") {
                        Task { await chatStore.selectBuiltInProfile(.codex) }
                    }
                } else {
                    ForEach(codexOptions, id: \.reasoningEffort) { option in
                        Button {
                            Task {
                                await chatStore.selectBuiltInProfile(.codex, codexReasoning: option.reasoningEffort)
                            }
                        } label: {
                            reasoningOptionLabel(
                                option.reasoningEffort.displayName,
                                selected: isSelected && chatStore.codexReasoningEffort == option.reasoningEffort
                            )
                        }
                    }
                }
            } else if !serverLevels.isEmpty {
                // The template's own levels, spelled as it declares them and
                // sent verbatim, so the menu matches the server ("Minimal",
                // "Max"); "None" takes the place of Off.
                // A model that cannot turn thinking off (Anthropic models whose
                // catalog reports no off type) gets no Off entry at all.
                let offersOff = id.remoteModelID.flatMap { remoteID in
                    chatStore.remoteModels.first { $0.id == remoteID }
                }?.reasoningConfiguration.offersThinkingOff ?? true
                if offersOff, !serverLevels.contains(RemoteReasoningConfiguration.serverLevelOff) {
                    Button {
                        Task { await chatStore.selectBuiltInProfileWithReasoningOff(id) }
                    } label: {
                        reasoningOptionLabel(
                            "Off",
                            selected: isSelected && chatStore.activeServerReasoningOff
                        )
                    }
                }
                ForEach(serverLevels, id: \.self) { level in
                    Button {
                        Task { await chatStore.selectBuiltInProfile(id, serverReasoningLevel: level) }
                    } label: {
                        reasoningOptionLabel(
                            ComposerProfileMenu.displayName(forServerLevel: level),
                            selected: isSelected && chatStore.activeServerReasoningLevel == level
                        )
                    }
                }
            } else if options.isEmpty {
                Button {
                    Task { await chatStore.selectBuiltInProfile(id) }
                } label: {
                    reasoningOptionLabel("Automatic", selected: isSelected)
                }
            } else {
                // Only templates that declared levels in `/props` accept
                // `enable_thinking: false` as an explicit choice.
                let offersOff = id.remoteModelID.flatMap { remoteID in
                    chatStore.remoteModels.first { $0.id == remoteID }
                }.map { !$0.reasoningConfiguration.supportedEfforts.isEmpty } ?? false
                if offersOff {
                    Button {
                        Task { await chatStore.selectBuiltInProfileWithReasoningOff(id) }
                    } label: {
                        reasoningOptionLabel(
                            "Off",
                            selected: isSelected && chatStore.activeServerReasoningOff
                        )
                    }
                }
                ForEach(options, id: \.self) { effort in
                    Button {
                        Task { await chatStore.selectBuiltInProfile(id, reasoning: effort) }
                    } label: {
                        reasoningOptionLabel(
                            effort.rawValue,
                            selected: isSelected
                                && !chatStore.activeServerReasoningOff
                                && effectiveReasoningEffort == effort
                        )
                    }
                }
            }
        } label: {
            reasoningOptionLabel(
                ComposerProfileMenu.name(for: id, models: chatStore.remoteModels),
                selected: isSelected
            )
        }
        .disabled(!available)
        .help(available ? "Choose a reasoning level" : "Enable this provider in Settings")
    }

    @ViewBuilder
    private func reasoningOptionLabel(_ title: String, selected: Bool) -> some View {
        if selected {
            Label(title, systemImage: "checkmark")
        } else {
            Text(title)
        }
    }

    private var activeReasoningLabel: String {
        if chatStore.activeBackend == .codex {
            return chatStore.codexReasoningEffort.displayName
        }
        if let level = chatStore.activeServerReasoningLevel {
            return ComposerProfileMenu.displayName(forServerLevel: level)
        }
        if chatStore.activeServerReasoningOff { return "Off" }
        return effectiveReasoningEffort.rawValue
    }

    /// Preserve the local X-High preference while presenting the equivalent
    /// native High selection when the user temporarily switches providers.
    private var effectiveReasoningEffort: ReasoningEffort {
        // A server that declared its own levels shows the level actually sent.
        if chatStore.activeBackend == .llamaServer,
           let configuration = chatStore.activeRemoteModel?.reasoningConfiguration,
           !configuration.supportedEfforts.isEmpty {
            return configuration.resolvedEffort(reasoningEffort)
        }
        guard reasoningEffort == .xhigh else { return reasoningEffort }
        switch chatStore.activeBackend {
        case .llamaServer, .foundationApple:
            return .xhigh
        case .foundationServe, .premium, .codex:
            return .high
        }
    }

    // MARK: - Send Button

    private var sendButton: some View {
        Button {
            sendComposerInput()
        } label: {
            Image(systemName: "arrow.up")
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.regular)
        .clipShape(Circle())
        .disabled(
            chatStore.isDynamicRouting || composer.messageText
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty
                || (
                    commandRouter.isIncompleteSkillCommand(composer.messageText)
                    || commandRouter.isIncompleteTaskCommand(composer.messageText)
                    || (
                        !chatStore.activeProfileCanSend
                            && !commandRouter.isLocalCommand(composer.messageText)
                    )
                )
            )
        .help(sendButtonHelp)
    }

    private func sendComposerInput() {
        guard !chatStore.isDynamicRouting else { return }
        if chatStore.busy {
            let text = composer.messageText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !commandRouter.isLocalCommand(text),
                  !commandRouter.isIncompleteSkillCommand(text),
                  !commandRouter.isIncompleteTaskCommand(text) else {
                chatStore.showSteeringUnavailableMessage()
                return
            }
            enqueueComposerSteering()
            return
        }
        let text = composer.messageText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if commandRouter.isIncompleteSkillCommand(text) {
            composer.messageText = "/skill "
            isFocused = true
            return
        }
        if commandRouter.isIncompleteTaskCommand(text) {
            composer.messageText = "/task "
            isFocused = true
            return
        }
        if !composer.imageAttachments.isEmpty {
            sendComposerInputWithImages(text)
            return
        }
        // Clear the shared draft before starting inference so recovery drafts
        // and ordinary composer input follow the same lifecycle.
        composer.reset()
        Task {
            if await commandRouter.execute(text) == false,
               await chatStore.sendMessage(text) == false {
                restoreDraftAfterRefusedSend(text)
            }
        }
    }

    /// The draft is cleared before the send is admitted, and a send can still
    /// be refused: a failed tool-routing rebuild, the Studio admission check,
    /// or another operation taking the runtime first. The text was never
    /// sent, so it goes back unless the user has started typing something
    /// else. Images are not restored; they were already handed to the send.
    private func restoreDraftAfterRefusedSend(_ text: String) {
        guard composer.messageText.isEmpty else { return }
        composer.messageText = text
    }

    /// Rechecks vision before clearing anything: the model may have changed since
    /// the drop, and a refusal must leave both the text and the images in place.
    /// Local commands never reach the model, so they leave the images in the draft.
    ///
    /// When the model has no vision, an Apple model describes the images first.
    /// That takes seconds, so the draft stays untouched until it succeeds: a
    /// daily limit or a stopped `fm serve` must cost the user nothing.
    private func sendComposerInputWithImages(_ text: String) {
        guard !isSubmittingImages else { return }
        isSubmittingImages = true
        let generation = composer.editGeneration
        let threadID = chatStore.activeThreadId
        var images = composer.imageAttachments
        let imageIDs = images.map(\.id)
        imageSubmission = Task {
            defer {
                isSubmittingImages = false
                readingEngine = nil
                imageSubmission = nil
            }
            if ComposerCommandParser.parse(text) != nil {
                composer.reset()
                _ = await commandRouter.execute(text)
                return
            }
            if await chatStore.activeModelSupportsImages() == false {
                guard chatStore.canReadImages(enabled: settings.imageReaderEnabled) else {
                    composer.showImageNotice(
                        chatStore.canReadImages(enabled: true)
                            ? ComposerImageNotice.readerOff
                            : ComposerImageNotice.visionUnsupported
                    )
                    return
                }
                let engine = composer.imageReaderEngine ?? settings.imageReaderEngine
                readingEngine = engine
                do {
                    images = try await AppleImageReader().read(images, request: text, engine: engine)
                } catch is CancellationError {
                    return
                } catch {
                    composer.showImageNotice(error.localizedDescription, for: .seconds(8))
                    return
                }
            }
            guard !Task.isCancelled else { return }
            // Text typed or images changed meanwhile are not what the user
            // chose to send, and another chat must not receive the message.
            guard composer.editGeneration == generation,
                  composer.imageAttachments.map(\.id) == imageIDs,
                  chatStore.activeThreadId == threadID else {
                composer.showImageNotice(ComposerImageNotice.draftChanged, for: .seconds(5))
                return
            }
            composer.reset()
            _ = composer.takeImages()
            if await chatStore.sendMessage(text, images: images) == false {
                restoreDraftAfterRefusedSend(text)
            }
        }
    }

    private func enqueueComposerSteering() {
        let text = composer.messageText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isSubmittingSteering else { return }
        isSubmittingSteering = true
        let generation = composer.editGeneration
        Task {
            defer { isSubmittingSteering = false }
            guard await chatStore.submitDuringTurn(text),
                  composer.editGeneration == generation else { return }
            composer.reset()
        }
    }

    private var stopButton: some View {
        Button {
            Task { await chatStore.interrupt() }
        } label: {
            Image(systemName: "stop.fill")
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
        .clipShape(Circle())
        .help("Stop response")
    }

    private var queueButton: some View {
        Button("Queue") {
            enqueueComposerSteering()
        }
        .buttonStyle(.borderless)
        .disabled(
            composer.messageText
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty
        )
        .help("Queue steering for the next controlled step")
    }

    private var sendButtonHelp: String {
        if chatStore.busy { return "Queue steering" }
        if !chatStore.activeProfileCanSend
            && !commandRouter.isLocalCommand(composer.messageText) {
            return "Wait for Codex to connect or sign in first"
        }
        return "Send message"
    }

    // MARK: - Bottom Info Bar

    private var bottomInfoBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 20) {
                sessionContextControls
                Spacer(minLength: 20)
                ComposerStatisticsView(
                    statistics: presentation.composerSessionStatistics
                )
                .fixedSize(horizontal: true, vertical: false)
            }

            // Give the statistics their own row before compressing their
            // contents; an open inspector must not clip usage or the branch.
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    sessionContextControls
                    Spacer(minLength: 0)
                }
                ComposerStatisticsView(
                    statistics: presentation.composerSessionStatistics
                )
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .font(AppTypography.control)
        .padding(.horizontal, compact ? 16 : 20)
        .padding(.vertical, compact ? 7 : 8)
        .animation(.easeInOut(duration: 0.18), value: chatStore.dynamicRoutingSupported)
    }

    private var isCoworkSession: Bool { chatStore.activeDomain == .cowork }

    private var deliverablesRefreshKey: String {
        "\(chatStore.activeThreadId ?? "")|\(chatStore.busy)|\(chatStore.coworkExportPresentation == nil)"
    }

    /// Coding shows the workspace branch and tool routing. A Cowork session has
    /// neither: it works in the VM with a fixed tool set.
    @ViewBuilder
    private var sessionContextControls: some View {
        if isCoworkSession {
            HStack(spacing: 14) {
                Label("Studio VM", systemImage: "shippingbox")
                    .foregroundStyle(.secondary)
                    .help("This session works inside the isolated Studio virtual machine")
                // The optional read-only shared folder, next to the VM it is
                // mounted in.
                CoworkFolderMenu()
                // Always-visible entry to the reviewed export; it never copies
                // anything by itself.
                if coworkDeliverableCount > 0 {
                    Button {
                        chatStore.presentCoworkExport()
                    } label: {
                        Label(
                            "\(coworkDeliverableCount) in /out · Review & Export",
                            systemImage: "square.and.arrow.down.on.square"
                        )
                    }
                    // The only tinted control in the footer: waiting deliverables
                    // are the one thing here that needs the user, so they must
                    // not read as another passive status label.
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                    .tint(.accentColor)
                    .help("Review the session's deliverables and copy approved files to your Mac")
                }
            }
            // Recount when the session changes, when a turn ends, and when the
            // export review closes (it may have cleared the outbox).
            .task(id: deliverablesRefreshKey) {
                coworkDeliverableCount = await chatStore.coworkDeliverableCount()
            }
        } else {
            workspaceIndicator
            // Without a workspace the missing repository is not the fact the
            // user needs; the indicator already offers to choose a folder.
            if !chatStore.workspaceRoot.isEmpty {
                branchMenu
            }
            dynamicRoutingControl
        }
    }

    /// Names the folder the agent will work in, next to where the request is
    /// written. It is deliberately not a workspace switcher: the sidebar stays
    /// the single path for changing workspace, because a switch rebuilds the
    /// model session. Only the empty state acts, by opening the folder picker.
    @ViewBuilder
    private var workspaceIndicator: some View {
        if chatStore.workspaceRoot.isEmpty {
            Button {
                chatStore.chooseWorkspace()
            } label: {
                Label("Choose workspace…", systemImage: "folder.badge.plus")
            }
            .buttonStyle(.borderless)
            .help("No workspace is selected. Choose the folder this chat should work in")
        } else {
            Label(
                URL(fileURLWithPath: chatStore.workspaceRoot).lastPathComponent,
                systemImage: "folder"
            )
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(chatStore.workspaceRoot)
        }
    }

    @ViewBuilder
    private var dynamicRoutingControl: some View {
        if chatStore.dynamicRoutingSupported {
            // Treat the router controls as one fixed-size unit so their
            // transition cannot change the info bar's height or split them
            // across the wide and compact ViewThatFits arrangements.
            HStack(spacing: 12) {
                HStack(spacing: 7) {
                    Text("Tools")
                        .foregroundStyle(.secondary)

                    Picker("Tool selection", selection: Binding(
                        get: { chatStore.dynamicRoutingEnabled },
                        set: { enabled in
                            Task { await chatStore.setDynamicRoutingEnabled(enabled) }
                        }
                    )) {
                        Text("Profile").tag(false)
                        Text("Auto").tag(true)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 126)
                }

                if chatStore.dynamicRoutingEnabled {
                    Button {
                        showsDynamicRouting.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            if chatStore.isDynamicRouting {
                                ProgressView().controlSize(.mini)
                                Text("Routing…")
                            } else {
                                Image(systemName: chatStore.dynamicRoutingDecision?.source == .fallback
                                      ? "exclamationmark.triangle" : "square.grid.2x2")
                                Text("\(chatStore.dynamicRoutingPresentedToolNames.count) tools")
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Show the latest routing decision and loaded tools")
                    .accessibilityLabel("Automatic tool selection details")
                    .popover(isPresented: $showsDynamicRouting, arrowEdge: .bottom) {
                        dynamicRoutingDetails
                    }
                }
            }
            .controlSize(.small)
            .fixedSize(horizontal: true, vertical: false)
            .disabled(chatStore.busy || chatStore.isDynamicRouting)
            .help("Use profile tools or choose tools automatically for each request")
            .accessibilityHint("Profile uses the configured tool set. Auto selects tools for each request.")
            .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .leading)))
        }
    }

    private var dynamicRoutingDetails: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Automatic tool selection · Experimental", systemImage: "square.grid.2x2")
                .font(.headline)
            if chatStore.isDynamicRouting {
                Text("Classifying your request before sending it to the model…")
            } else if let decision = chatStore.dynamicRoutingDecision {
                Text(decision.title).font(.title3.bold())
                Text(decision.summary).foregroundStyle(.secondary)
                LabeledContent("Classifier", value: decision.source == .model ? "AnchorSignal" : "Profile defaults")
                LabeledContent("Routing time", value: "\(decision.latencyMilliseconds.formatted(.number.precision(.fractionLength(0)))) ms")
                if decision.source == .model {
                    LabeledContent("Similarity", value: decision.topScore.formatted(.number.precision(.fractionLength(3))))
                    LabeledContent("Margin", value: decision.margin.formatted(.number.precision(.fractionLength(3))))
                    Text("Similarity is a ranking score, not a confidence probability.")
                        .font(.caption).foregroundStyle(.secondary)
                } else if let reason = decision.fallbackReason {
                    Text("AnchorSignal unavailable: \(reason)")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Divider()
                Text("Selected tools (\(chatStore.dynamicRoutingPresentedToolNames.count))").font(.subheadline.bold())
                if chatStore.dynamicRoutingPresentedToolNames.isEmpty {
                    Text("No tools for this turn.").foregroundStyle(.secondary)
                } else {
                    ForEach(chatStore.dynamicRoutingPresentedToolNames, id: \.self) { name in
                        Text(name).font(.system(.caption, design: .monospaced))
                    }
                }
                Text("The session is reused when the tool set stays the same. Changing tools rebuilds the session.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Waiting for your first prompt. The session starts with no tools; a package is selected before each turn.")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .padding(18)
        .frame(width: 340)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var branchMenu: some View {
        if chatStore.workspaceRoot.isEmpty || !chatStore.isGitRepository {
            Label("No Git repository", systemImage: "arrow.triangle.branch")
                .foregroundStyle(.tertiary)
                .help("The selected workspace is not a Git repository")
        } else {
            let label = chatStore.currentBranch.isEmpty ? "Detached HEAD" : chatStore.currentBranch

            Menu {
                if chatStore.availableBranches.isEmpty {
                    Text(chatStore.currentBranch.isEmpty
                         ? "No branches available"
                         : "No commits yet on \(chatStore.currentBranch)")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                } else {
                    ForEach(chatStore.availableBranches, id: \.self) { branch in
                        Button {
                            Task { await chatStore.switchToBranch(branch) }
                        } label: {
                            HStack {
                                Text(branch)
                                if branch == chatStore.currentBranch {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
            } label: {
                Label(label, systemImage: "arrow.triangle.branch")
            }
            .menuStyle(.borderlessButton)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(label)
        }
    }
}

/// Compact usage summary for the composer footer. Context opens a popover with
/// what fills it; the other metrics are read-only.
///
/// The fallback keeps all metrics visible in narrow windows instead of
/// shrinking them into unreadable labels or hiding provider gaps.
private struct ComposerStatisticsView: View {
    let statistics: ComposerSessionStatistics?

    @State private var showsContextBreakdown = false

    var body: some View {
        ViewThatFits(in: .horizontal) {
            compactLayout
            stackedLayout
        }
        .font(AppTypography.control)
        .accessibilityElement(children: .contain)
    }

    private var compactLayout: some View {
        HStack(alignment: .firstTextBaseline, spacing: 20) {
            contextGroup
            metricGroup(label: "Cache hit", value: cacheHitText, detail: cacheDetail)
            metricGroup(
                label: "Session tokens",
                value: totalTokensText,
                detail: usageDetail
            )
        }
    }

    private var stackedLayout: some View {
        VStack(alignment: .leading, spacing: 10) {
            contextGroup
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 20) {
                    metricGroup(
                        label: "Cache hit",
                        value: cacheHitText,
                        detail: cacheDetail
                    )
                    metricGroup(
                        label: "Session tokens",
                        value: totalTokensText,
                        detail: usageDetail
                    )
                }
                VStack(alignment: .leading, spacing: 8) {
                    metricGroup(
                        label: "Cache hit",
                        value: cacheHitText,
                        detail: cacheDetail
                    )
                    metricGroup(
                        label: "Session tokens",
                        value: totalTokensText,
                        detail: usageDetail
                    )
                }
            }
        }
    }

    private var contextGroup: some View {
        Button {
            showsContextBreakdown.toggle()
        } label: {
            contextLabel
        }
        .buttonStyle(.plain)
        .help(contextHelp)
        .accessibilityLabel("Context")
        .accessibilityValue(contextAccessibilityText)
        .accessibilityHint("Shows what fills the context")
        .popover(isPresented: $showsContextBreakdown, arrowEdge: .top) {
            ContextBreakdownPopover(usage: statistics?.context) {
                showsContextBreakdown = false
            }
        }
    }

    private var contextLabel: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("Context")
                .foregroundStyle(.secondary)
            Text(contextPercentageText)
                .foregroundStyle(statistics?.context == nil ? .secondary : .primary)
                .fontWeight(.medium)
                .monospacedDigit()
            if let context = statistics?.context {
                Text(context.usedTokens.formatted(.number) + " / "
                     + context.contextSize.formatted(.number))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        // Reserve the same space with and without a sample so the text baseline
        // stays still. An overlay lets the text determine the track's width.
        .padding(.bottom, 8)
        .overlay(alignment: .bottomLeading) {
            if let context = statistics?.context {
                Gauge(value: context.fraction, in: 0...1) { Text("Context capacity") }
                    .gaugeStyle(ComposerCapacityGaugeStyle(color: contextColor(for: context.fraction)))
                    .accessibilityHidden(true)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .contentShape(Rectangle())
    }

    private func metricGroup(
        label: String,
        value: String,
        detail: String
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label)
                .foregroundStyle(.secondary)
            Text(value)
                .foregroundStyle(value == "—" ? .secondary : .primary)
                .fontWeight(.medium)
                .monospacedDigit()
        }
        .fixedSize(horizontal: true, vertical: false)
        .help(detail)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(label)
        .accessibilityValue(detail)
    }

    private var contextPercentageText: String {
        guard let context = statistics?.context else { return "—" }
        let percentage = Int((context.fraction * 100).rounded())
        return String(percentage) + "%"
    }

    private var contextAccessibilityText: String {
        guard let context = statistics?.context else {
            return "Not available from provider"
        }
        let percentage = Int((context.fraction * 100).rounded())
        return String(percentage) + " percent, "
            + context.usedTokens.formatted(.number) + " of "
            + context.contextSize.formatted(.number) + " tokens"
    }

    private var contextHelp: String {
        guard let statistics, statistics.context != nil else {
            return "Not available from provider"
        }
        return contextAccessibilityText
    }

    private var cacheHitText: String {
        guard let fraction = statistics?.cacheHitFraction else { return "—" }
        let value = String(Int((fraction * 100).rounded())) + "%"
        guard statistics?.hasPartialCacheCoverage == true else { return value }
        return value + " partial"
    }

    private var totalTokensText: String {
        guard let statistics, let total = statistics.totalTokens else { return "—" }
        let value = total.formatted(.number)
        return statistics.hasPartialUsage ? value + " partial" : value
    }

    private var cacheDetail: String {
        guard let statistics,
              let cached = statistics.cachedInputTokens,
              statistics.cacheHitFraction != nil else {
            return "Not available from provider"
        }
        let coverage = statistics.hasPartialCacheCoverage ? "; partial" : ""
        return cacheHitText + " cache hit, "
            + cached.formatted(.number) + " cached input tokens" + coverage
    }

    private var usageDetail: String {
        guard let statistics, let total = statistics.totalTokens else {
            return "Not available from provider"
        }
        let coverage = statistics.hasPartialUsage ? "; partial" : ""
        return total.formatted(.number) + " input and output tokens" + coverage
    }

    private func contextColor(for fraction: Double) -> Color {
        switch fraction {
        case ..<0.60: .green
        case ..<0.80: .orange
        default: .red
        }
    }
}

/// The native capacity style has an intrinsic height that a small frame does
/// not reduce. Draw the track at its actual height to avoid overlapping text,
/// while retaining Gauge's capacity semantics and system pressure colors.
private struct ComposerCapacityGaugeStyle: GaugeStyle {
    let color: Color

    func makeBody(configuration: Configuration) -> some View {
        GeometryReader { geometry in
            Capsule()
                .fill(.quaternary)
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(color)
                        .frame(width: geometry.size.width * configuration.value)
                }
        }
        .frame(height: 3)
    }
}

private struct SlashCommandSuggestion: Identifiable {
    let command: String
    let insertion: String
    let description: String
    let icon: String

    var id: String { command }
}
