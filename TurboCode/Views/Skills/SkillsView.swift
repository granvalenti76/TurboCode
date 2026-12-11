import AppKit
import FoundationModels
import SwiftUI

struct SkillsView: View {
    @Environment(ChatStore.self) private var chatStore
    @Environment(SettingsStore.self) private var settings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var viewModel = SkillsViewModel()
    @State private var pluginRuntime = TypeScriptPluginRuntimeStore.shared
    @State private var newProfilePresented = false
    @State private var suggestedBaseModel: ProfileBaseModelID = .onDevice
    @State private var suggestedDelegationEnabled = false
    @State private var suggestedCopyDefaults = false
    @State private var deleteConfirmationPresented = false
    @State private var capabilityKind: CapabilityKind = .tools
    /// Which session type the capability editors show. Studio has its own
    /// tool surface (the VM tools), so the same profile is shown twice
    /// rather than mixing host and VM tools in one list.
    @State private var capabilityDomain: CapabilityDomain = .coding
    @State private var includedDropTargeted = false
    @State private var availableDropTargeted = false
    @State private var hoveredTool: ToolHoverPresentation?
    @State private var pendingToolHover: Task<Void, Never>?
    @State private var selectedAgentNode: ProfileAgentNodeID = .primary

    private enum CapabilityKind: String, CaseIterable, Identifiable {
        case tools = "Tools"
        case skills = "Skills"
        var id: String { rawValue }
    }

    private enum CapabilityDomain: String, CaseIterable, Identifiable {
        case coding = "Coding"
        case studio = "Studio"
        var id: String { rawValue }
    }

    var body: some View {
        HStack(spacing: 0) {
            profileLibrary
                .frame(width: 230)
            Divider()
            agentTeam
                .frame(width: 300)
            Divider()
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .windowBackgroundColor))
        }
        .task {
            settings.reloadRemoteModels()
            viewModel.reload()
            if let requestedRole = chatStore.consumeProfileCreationRequest() {
                // Defer the nested sheet until the profile library itself has
                // joined the presented hierarchy.
                suggestedDelegationEnabled = requestedRole == .coordinatorWorker
                suggestedBaseModel = suggestedDelegationEnabled
                    ? .deepseek
                    : .onDevice
                suggestedCopyDefaults = false
                await Task.yield()
                newProfilePresented = true
            }
        }
        .onDisappear {
            pendingToolHover?.cancel()
        }
        .onChange(of: viewModel.draft?.usesDelegation) { _, usesDelegation in
            if usesDelegation != true, selectedWorkerID != nil {
                selectedAgentNode = .primary
            }
        }
        .sheet(isPresented: $newProfilePresented) {
            NewDynamicProfileSheet(
                initialBaseModel: suggestedBaseModel,
                initialDelegationEnabled: suggestedDelegationEnabled,
                initialCopyDefaults: suggestedCopyDefaults,
                modelOptions: viewModel.profileModelOptions(settings: settings),
                delegationOptions: viewModel.delegationOptions(settings: settings),
                workerOptions: viewModel.workerOptions(settings: settings),
                codexModels: chatStore.codexModels,
                codexDefaultReasoningOptions: chatStore.codexReasoningOptions,
                initialCodexModelID: chatStore.codexPreferredModel?.id,
                initialCodexReasoningEffort: chatStore.codexReasoningEffort
            ) {
                name,
                summary,
                model,
                worker,
                codexModel,
                codexReasoning,
                delegationEnabled,
                copyDefaults in
                let created = viewModel.create(
                    name: name,
                    summary: summary,
                    baseModelID: model,
                    workerModelID: worker,
                    codexModelID: codexModel,
                    codexReasoningEffort: codexReasoning,
                    includeDelegation: delegationEnabled,
                    copyDefaults: copyDefaults,
                    settings: settings
                )
                if created,
                   case .custom(let profileID) = viewModel.selection {
                    Task {
                        await chatStore.reloadDynamicProfiles(selecting: profileID)
                    }
                }
                return created
            }
        }
        .alert("Delete Profile?", isPresented: $deleteConfirmationPresented) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                viewModel.deleteSelected()
                Task { await chatStore.reloadDynamicProfiles() }
            }
                .disabled(chatStore.busy)
        } message: {
            Text("This removes the custom profile. Models, tools, and installed skills are not deleted.")
        }
        .alert("Profile Error", isPresented: errorPresented) {
            Button("OK", role: .cancel) { viewModel.errorMessage = nil }
        } message: {
            Text(viewModel.errorMessage ?? "The profile could not be updated.")
        }
    }

    private var agentTeam: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Agent Team")
                        .font(.system(size: 16, weight: .semibold))
                    Text(agentTeamSummary)
                        .font(AppTypography.metadata)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.top, 16)
            .padding(.bottom, 10)

            List(selection: $selectedAgentNode) {
                switch viewModel.selection {
                case .builtIn(let modelID):
                    agentNodeRow(
                        ProfileAgentNode(
                            id: .primary,
                            title: ComposerProfileMenu.name(for: modelID, models: settings.remoteModels),
                            subtitle: "Built-in agent",
                            systemImage: modelID.systemImage,
                            depth: 0
                        )
                    )
                    .tag(ProfileAgentNodeID.primary)
                case .custom:
                    if let draft = viewModel.draft {
                        ForEach(
                            viewModel.agentNodes(
                                for: draft,
                                fallbackWorkerID: settings.agentTuning
                                    .orchestrator.delegateModelID
                            )
                        ) { node in
                            agentNodeRow(node)
                                .tag(node.id)
                                .contextMenu {
                                    if case .worker(let workerID) = node.id {
                                        Button("Remove Subagent", role: .destructive) {
                                            viewModel.removeWorker(id: workerID)
                                            selectedAgentNode = .primary
                                        }
                                        .disabled(chatStore.busy)
                                    }
                                }
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)

            Divider()
            VStack(alignment: .leading, spacing: 6) {
                if case .custom = viewModel.selection,
                   let draft = viewModel.draft {
                    Button {
                        if draft.usesDelegation {
                            if let workerID = viewModel.addWorker(
                                fallbackModelID: ProfileBaseModelID.llama.rawValue
                            ) {
                                selectedAgentNode = .worker(workerID)
                            }
                        } else {
                            viewModel.setTool(.delegateTask, included: true)
                            if let workerID = viewModel.draft?.workers.first?.id {
                                selectedAgentNode = .worker(workerID)
                            }
                        }
                    } label: {
                        Label("Add Subagent…", systemImage: "plus")
                    }
                    .disabled(
                        draft.workers.count
                            >= ProfileWorkerConfiguration.maximumCount
                            || chatStore.busy
                    )
                    .help(
                        "Add an independent worker slot. Repeated Llama workers may run concurrently when llama-server has matching parallel capacity."
                    )
                    if draft.usesDelegation {
                        Text("Up to \(ProfileWorkerConfiguration.maximumCount) workers. Match repeated Llama slots to the server's parallel capacity.")
                            .font(AppTypography.metadata)
                            .foregroundStyle(.secondary)
                        if draft.workers.count > 1 {
                            Text(
                                settings.agentTuning.orchestrator.runsDelegatedTasksInBackground
                                    ? "Parallel workers are active. Give them independent file scopes to avoid conflicting edits."
                                    : "Enable background delegated tasks in Settings > Agents to let these workers run concurrently."
                            )
                            .font(AppTypography.metadata)
                            .foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Text("Built-in profiles cannot be edited.")
                        .font(AppTypography.metadata)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var agentTeamSummary: String {
        guard case .custom = viewModel.selection,
              let draft = viewModel.draft else {
            return "Built-in configuration"
        }
        let count = draft.usesDelegation
            ? draft.resolvedWorkers(
                fallback: settings.agentTuning.orchestrator.delegateModelID
            ).count
            : 0
        return count == 1 ? "1 subagent" : "\(count) subagents"
    }

    private var selectedWorkerID: UUID? {
        guard case .worker(let id) = selectedAgentNode else { return nil }
        return id
    }

    private func agentNodeRow(_ node: ProfileAgentNode) -> some View {
        HStack(spacing: 9) {
            if node.depth > 0 {
                Image(systemName: "arrow.turn.down.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .frame(width: 16)
            }
            Image(systemName: node.systemImage)
                .foregroundStyle(.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(node.title)
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
                Text(node.subtitle)
                    .font(AppTypography.metadata)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
        }
        .padding(.leading, node.depth > 0 ? 12 : 0)
        .padding(.vertical, 4)
    }

    private var profileLibrary: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Profiles")
                        .font(.system(size: 19, weight: .semibold))
                    Text("\(viewModel.profiles.count) custom")
                        .font(AppTypography.metadata)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    suggestedBaseModel = .onDevice
                    suggestedDelegationEnabled = false
                    suggestedCopyDefaults = false
                    newProfilePresented = true
                } label: {
                    Image(systemName: "plus")
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(.borderless)
                .help("New Profile")
                .accessibilityLabel("New Profile")
            }
            .padding(.horizontal, 14)
            .padding(.top, 16)
            .padding(.bottom, 10)

            List(selection: selectionBinding) {
                Section("Default Profiles") {
                    ForEach(ProfileBaseModelID.builtInCases) { modelID in
                        profileRow(
                            title: ComposerProfileMenu.name(for: modelID, models: settings.remoteModels),
                            subtitle: "Built in",
                            icon: modelID.systemImage,
                            active: chatStore.activeDynamicProfileID == nil
                                && chatStore.activeBaseModelID == modelID
                        )
                        .tag(ProfileLibrarySelection.builtIn(modelID))
                    }
                }
                Section("Custom Profiles") {
                    ForEach(viewModel.profiles) { profile in
                        profileRow(
                            title: profile.name,
                            subtitle: profile.baseModelID.displayName,
                            icon: "person.crop.rectangle.stack",
                            active: chatStore.activeDynamicProfileID == profile.id
                        )
                        .tag(ProfileLibrarySelection.custom(profile.id))
                        .contextMenu {
                            Button("Use Profile") {
                                Task { await chatStore.selectDynamicProfile(profile.id) }
                            }
                                .disabled(chatStore.busy)
                            Divider()
                            Button("Delete", role: .destructive) {
                                viewModel.select(.custom(profile.id))
                                deleteConfirmationPresented = true
                            }
                            .disabled(chatStore.busy)
                        }
                    }
                    if viewModel.profiles.isEmpty {
                        Text("No custom profiles")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)

            Divider()
            HStack {
                Text("\(viewModel.installedSkills.count) installed skills")
                    .font(AppTypography.metadata)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    revealSkillsDirectory()
                } label: {
                    Image(systemName: "folder")
                }
                .buttonStyle(.borderless)
                .help("Reveal Skills in Finder")
                Button {
                    viewModel.reload()
                    Task {
                        await chatStore.reloadSkills()
                        await chatStore.reloadDynamicProfiles()
                    }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Reload Profiles and Skills")
            }
            .padding(10)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func profileRow(
        title: String,
        subtitle: String,
        icon: String,
        active: Bool
    ) -> some View {
        HStack(spacing: 9) {
            Image(systemName: icon)
                .foregroundStyle(.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
                Text(subtitle)
                    .font(AppTypography.metadata)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if active {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.tint)
                    .accessibilityLabel("Active profile")
            }
        }
        .padding(.vertical, 3)
    }

    @ViewBuilder
    private var detail: some View {
        switch viewModel.selection {
        case .builtIn(let modelID):
            builtInDetail(modelID)
        case .custom:
            if let draft = viewModel.draft {
                if let workerID = selectedWorkerID, draft.usesDelegation {
                    workerDetail(draft, workerID: workerID)
                } else {
                    customDetail(draft)
                }
            } else {
                ContentUnavailableView("Profile Unavailable", systemImage: "exclamationmark.triangle")
            }
        }
    }

    private func builtInDetail(_ modelID: ProfileBaseModelID) -> some View {
        let option = viewModel.modelOption(for: modelID, settings: settings)
        let defaultTools = ModelToolCatalog.descriptors.filter { option.defaultToolIDs.contains($0.id) }
        return ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(alignment: .top, spacing: 16) {
                    VStack(alignment: .leading, spacing: 5) {
                        Label(ComposerProfileMenu.name(for: modelID, models: settings.remoteModels), systemImage: modelID.systemImage)
                            .font(.system(size: 27, weight: .semibold))
                        Text(option.subtitle)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Create Override") {
                        suggestedBaseModel = modelID
                        suggestedCopyDefaults = true
                        newProfilePresented = true
                    }
                    Button("Use Default") {
                        Task { await chatStore.selectBuiltInProfile(modelID) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!option.isAvailable || chatStore.busy)
                }

                infoBanner(
                    icon: "lock.shield",
                    title: "Built-in profile",
                    text: "Default capabilities are managed by TurboCode. Create an override to customize tools and skills."
                )

                if modelID == .llama,
                   let model = settings.remoteModels.first(where: { $0.id == modelID.remoteModelID }) {
                    sectionCard(title: "Display name", subtitle: "Choose the name shown in Profiles and the composer.") {
                        BuiltInProfileNameEditor(currentName: model.name) { name in
                            try settings.updateRemoteModelDisplayName(name, for: model.id)
                            if let saved = settings.remoteModels.first(where: { $0.id == model.id }) {
                                chatStore.updateRemoteModelDisplayName(id: saved.id, name: saved.name)
                            }
                        }
                    }
                }

                if modelID == .codex {
                    sectionCard(title: "Default model", subtitle: "Choose the model used by the built-in Codex profile.") {
                        if chatStore.codexModels.isEmpty {
                            Button("Connect and use Codex") {
                                chatStore.requestCodexProfileSelection()
                            }
                        } else {
                            Picker("Model", selection: Binding(
                                get: { chatStore.codexPreferredModel?.id ?? "" },
                                set: { chatStore.configureCodexDefaultModel(id: $0) }
                            )) {
                                if chatStore.codexPreferredModel == nil {
                                    Text("Choose a model").tag("")
                                }
                                ForEach(chatStore.codexModels) { model in
                                    Text(model.displayName).tag(model.id)
                                }
                            }
                        }
                    }
                    .disabled(chatStore.busy)
                }

                sectionCard(
                    title: "Default Capabilities",
                    subtitle: modelID == .codex
                        ? "TurboCode tools added to Codex. Create an override and enable Delegate Task to configure up to four workers. Codex also manages its own built-in tools."
                        : showsStudio(for: modelID)
                            ? "Studio runs these inside the isolated Linux VM. Create an override to turn off the optional ones."
                            : "These capabilities are managed by TurboCode and may evolve with the model.",
                    accessory: {
                        if supportsStudio(modelID) { capabilityDomainPicker }
                    }
                ) {
                    if showsStudio(for: modelID) {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), spacing: 8)], spacing: 8) {
                            ForEach(studioDescriptors) { tool in
                                capabilityBadge(icon: tool.systemImage, title: tool.name, subtitle: tool.id.runtimeName)
                                    .toolInformationHoverCard(
                                        tool,
                                        availability: "Included in every Studio session by default",
                                        isAvailable: true
                                    )
                            }
                        }
                        Divider()
                        Text("Studio skills are available on demand. Connectors are enabled per session.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), spacing: 8)], spacing: 8) {
                        ForEach(defaultTools) { tool in
                            capabilityBadge(icon: tool.systemImage, title: tool.name, subtitle: tool.id.runtimeName)
                                .toolInformationHoverCard(
                                    tool,
                                    availability: "Included in the \(modelID.displayName) default profile",
                                    isAvailable: true
                                )
                        }
                    }
                    if !viewModel.installedSkills.isEmpty, option.defaultToolIDs.contains(.loadSkill) {
                        Divider()
                        Text("All installed skills are available on demand.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    }
                }

                if !viewModel.discoveredTypeScriptPlugins.isEmpty || !pluginRuntime.orderedSnapshots.isEmpty {
                    typeScriptPluginSection()
                }
            }
            .padding(28)
            .frame(maxWidth: 1120, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .top)
        }
    }

    private func customDetail(_ draft: UserDynamicProfile) -> some View {
        let option = viewModel.modelOption(for: draft.baseModelID, settings: settings)
        let workerOptions = viewModel.workerOptions(settings: settings)
        let unavailableWorkers = draft.usesDelegation
            ? draft.resolvedWorkers(
                fallback: settings.agentTuning.orchestrator.delegateModelID
            ).filter { worker in
                workerOptions.first(where: { $0.id == worker.modelID })?
                    .isAvailable != true
            }
            : []
        let routeIsAvailable = option.isAvailable
            && unavailableWorkers.isEmpty
            && codexConfigurationIsAvailable(for: draft)
        return ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(alignment: .top, spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Label(
                            draft.name,
                            systemImage: "person.crop.rectangle.stack"
                        )
                        .font(.system(size: 27, weight: .semibold))
                        Text(
                            draft.usesDelegation
                                ? "Coordinator agent"
                                : "Custom agent"
                        )
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    profileActions(
                        draft: draft,
                        routeIsAvailable: routeIsAvailable
                    )
                }

                if !option.isAvailable {
                    infoBanner(
                        icon: "exclamationmark.triangle",
                        title: "Model unavailable",
                        text: "Enable and configure \(draft.baseModelID.displayName) before using this profile."
                    )
                } else if let unavailableWorker = unavailableWorkers.first {
                    infoBanner(
                        icon: "exclamationmark.triangle",
                        title: "Worker unavailable",
                        text: "Enable and configure \(unavailableWorker.name) before using this profile."
                    )
                } else if !codexConfigurationIsAvailable(for: draft) {
                    infoBanner(
                        icon: "exclamationmark.triangle",
                        title: "Codex configuration unavailable",
                        text: "Choose a Codex model and reasoning level that are available to the signed-in account."
                    )
                }

                sectionCard(
                    title: "Agent",
                    subtitle: "Identity and model for the primary agent."
                ) {
                    Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 12) {
                        GridRow {
                            Text("Name").foregroundStyle(.secondary)
                            TextField("Profile name", text: nameBinding)
                                .textFieldStyle(.roundedBorder)
                        }
                        GridRow {
                            Text("Description").foregroundStyle(.secondary)
                            TextField("What is this profile for?", text: summaryBinding)
                                .textFieldStyle(.roundedBorder)
                        }
                        GridRow {
                            Text("Role").foregroundStyle(.secondary)
                            Text(draft.usesDelegation ? "Coordinator" : "Agent")
                        }
                        GridRow {
                            Text("Model").foregroundStyle(.secondary)
                            HStack(spacing: 14) {
                                Picker("Model", selection: baseModelBinding) {
                                    ForEach(viewModel.profileModelOptions(settings: settings)) { model in
                                        Label(model.id.displayName, systemImage: model.id.systemImage)
                                            .tag(model.id)
                                            .disabled(
                                                draft.usesDelegation
                                                    && !ProfileBaseModelID.delegationCases.contains(model.id)
                                            )
                                    }
                                }
                                .labelsHidden()
                                .frame(maxWidth: 280, alignment: .leading)
                                Toggle("Greedy mode", isOn: greedyModeBinding)
                                    .toggleStyle(.checkbox)
                                    .disabled(!draft.baseModelID.supportsGreedyMode || draft.usesDelegation)
                                Text(draft.baseModelID == .deepseek
                                        ? "Unavailable with DeepSeek Thinking."
                                        : draft.baseModelID == .anthropic
                                            ? "Unavailable with Anthropic models."
                                        : draft.usesDelegation
                                            ? "Delegated profiles use the selected worker."
                                            : "Always pick the most likely token.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if draft.baseModelID == .codex {
                            GridRow {
                                Text("Codex model").foregroundStyle(.secondary)
                                Picker("Codex model", selection: codexModelBinding) {
                                    Text("Codex Default").tag("")
                                    if let savedID = draft.codexModelID,
                                       !chatStore.codexModels.contains(where: { $0.id == savedID }) {
                                        Text(savedID).tag(savedID)
                                    }
                                    ForEach(chatStore.codexModels) { model in
                                        Text(model.displayName).tag(model.id)
                                    }
                                }
                                .labelsHidden()
                                .frame(maxWidth: 280, alignment: .leading)
                            }
                            GridRow {
                                Text("Reasoning").foregroundStyle(.secondary)
                                Picker("Reasoning", selection: codexReasoningBinding) {
                                    Text("Model Default").tag("")
                                    if let savedEffort = draft.codexReasoningEffort,
                                       !codexReasoningOptions(for: draft.codexModelID).contains(where: {
                                           $0.reasoningEffort == savedEffort
                                       }) {
                                        Text("\(savedEffort.displayName) (Unavailable)")
                                            .tag(savedEffort.rawValue)
                                            .disabled(true)
                                    }
                                    ForEach(
                                        codexReasoningOptions(for: draft.codexModelID),
                                        id: \.reasoningEffort.rawValue
                                    ) { option in
                                        Text(option.reasoningEffort.displayName)
                                            .tag(option.reasoningEffort.rawValue)
                                    }
                                }
                                .labelsHidden()
                                .frame(maxWidth: 280, alignment: .leading)
                            }
                        }
                    }
                }

                if !viewModel.discoveredTypeScriptPlugins.isEmpty || !pluginRuntime.orderedSnapshots.isEmpty {
                    typeScriptPluginSection(draft: draft)
                }

                sectionCard(
                    title: "Included Capabilities",
                    subtitle: "The saved list is explicit: everything outside Included is excluded."
                ) {
                    HStack {
                        Picker("Capability", selection: $capabilityKind) {
                            ForEach(CapabilityKind.allCases) { kind in Text(kind.rawValue).tag(kind) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(maxWidth: 320)
                        Spacer()
                        if supportsStudio(draft.baseModelID) { capabilityDomainPicker }
                    }

                    capabilityComposer(option: option)

                    Divider()
                    contextEstimateRow(contextEstimate(for: draft))
                }
            }
            .padding(28)
            .frame(maxWidth: 1120, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .top)
        }
    }

    private func workerDetail(
        _ draft: UserDynamicProfile,
        workerID: UUID
    ) -> some View {
        let option = viewModel.modelOption(
            for: draft.baseModelID,
            settings: settings
        )
        let resolvedWorkers = draft.resolvedWorkers(
            fallback: settings.agentTuning.orchestrator.delegateModelID
        )
        let worker = resolvedWorkers.first(where: { $0.id == workerID })
            ?? resolvedWorkers[0]
        let workerOption = viewModel.workerOptions(settings: settings).first {
            $0.id == worker.modelID
        }
        let allWorkersAvailable = resolvedWorkers.allSatisfy { candidate in
            viewModel.workerOptions(settings: settings).first(where: {
                $0.id == candidate.modelID
            })?.isAvailable == true
        }
        let routeIsAvailable = option.isAvailable
            && allWorkersAvailable
            && codexConfigurationIsAvailable(for: draft)
        return ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(alignment: .top, spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Label(worker.name, systemImage: worker.modelID.systemImage)
                            .font(.system(size: 27, weight: .semibold))
                        Text("Subagent of \(draft.name)")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    profileActions(
                        draft: draft,
                        routeIsAvailable: routeIsAvailable
                    )
                }

                if workerOption?.isAvailable != true {
                    infoBanner(
                        icon: "exclamationmark.triangle",
                        title: "Worker unavailable",
                        text: "Enable and configure the selected worker before using this profile."
                    )
                }

                sectionCard(
                    title: "Model & Role",
                    subtitle: "The worker executes bounded tasks delegated by the primary agent."
                ) {
                    Grid(
                        alignment: .leading,
                        horizontalSpacing: 14,
                        verticalSpacing: 12
                    ) {
                        GridRow {
                            Text("Name").foregroundStyle(.secondary)
                            TextField(
                                "Worker name",
                                text: workerNameBinding(workerID: worker.id)
                            )
                            .textFieldStyle(.roundedBorder)
                        }
                        GridRow {
                            Text("Role").foregroundStyle(.secondary)
                            TextField(
                                "Responsibilities and when to choose this worker",
                                text: workerRoleBinding(workerID: worker.id),
                                axis: .vertical
                            )
                            .lineLimit(2...4)
                            .textFieldStyle(.roundedBorder)
                        }
                        GridRow {
                            Text("Model").foregroundStyle(.secondary)
                            Picker(
                                "Worker",
                                selection: workerModelBinding(workerID: worker.id)
                            ) {
                                ForEach(
                                    viewModel.workerOptions(settings: settings)
                                ) { model in
                                    Label(
                                        model.id.displayName,
                                        systemImage: model.id.systemImage
                                    )
                                    .tag(model.id.rawValue)
                                    .disabled(!model.isAvailable)
                                }
                            }
                            .labelsHidden()
                            .frame(maxWidth: 280, alignment: .leading)
                        }
                    }
                }

                sectionCard(
                    title: "Worker Capabilities",
                    subtitle: "Drag tools between Available and Included, just like a profile override."
                ) {
                    if let workerOption {
                        workerCapabilityComposer(
                            worker: worker,
                            option: workerOption
                        )
                    }
                }

                Button(role: .destructive) {
                    viewModel.removeWorker(id: worker.id)
                    selectedAgentNode = .primary
                } label: {
                    Label("Remove Subagent", systemImage: "minus.circle")
                }
                .disabled(chatStore.busy)
            }
            .padding(28)
            .frame(maxWidth: 920, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .top)
        }
    }

    @ViewBuilder
    private func profileActions(
        draft: UserDynamicProfile,
        routeIsAvailable: Bool
    ) -> some View {
        Button(role: .destructive) {
            deleteConfirmationPresented = true
        } label: {
            Image(systemName: "trash")
        }
        .help("Delete Profile")
        .disabled(chatStore.busy)

        Button("Revert") { viewModel.discardChanges() }
            .disabled(!viewModel.isDirty)
        Button("Save") {
            if viewModel.save() {
                Task { await chatStore.reloadDynamicProfiles() }
            }
        }
        .keyboardShortcut("s", modifiers: .command)
        .disabled(!viewModel.canSave || chatStore.busy)
        Button("Use Profile") {
            if !viewModel.isDirty || viewModel.save() {
                Task {
                    await chatStore.reloadDynamicProfiles()
                    await chatStore.selectDynamicProfile(draft.id)
                }
            }
        }
        .buttonStyle(.borderedProminent)
        .disabled(!routeIsAvailable || chatStore.busy)
    }

    private func typeScriptPluginSection(draft: UserDynamicProfile? = nil) -> some View {
        sectionCard(
            title: "TypeScript plugins",
            subtitle: "Installed extensions are discovered automatically and shown separately from TurboCode tools."
        ) {
            VStack(alignment: .leading, spacing: 10) {
                if !settings.agentTuning.experimental.thirdPartyPluginsEnabled {
                    Label(
                        "Enable third-party plugins in Settings > Agents to load these tools.",
                        systemImage: "info.circle"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                ForEach(viewModel.discoveredTypeScriptPlugins, id: \.manifest.id) { plugin in
                    DisclosureGroup {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(plugin.manifest.tools, id: \.name) { tool in
                                let toolID = TypeScriptPluginToolID(
                                    pluginID: plugin.manifest.id,
                                    toolName: tool.name
                                )
                                HStack(alignment: .top, spacing: 10) {
                                    Image(systemName: "wrench.and.screwdriver")
                                        .foregroundStyle(.secondary)
                                        .frame(width: 18)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(tool.name)
                                            .font(.callout.weight(.medium))
                                        Text(tool.description)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                    Spacer(minLength: 8)
                                    Image(systemName: "info.circle")
                                        .foregroundStyle(.secondary)
                                        .help(
                                            "\(tool.name)\n"
                                                + "\(tool.description)\n"
                                                + "ID: \(toolID.rawValue)"
                                        )
                                    Text(pluginToolStatus(toolID, draft: draft))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.vertical, 7)
                                .contentShape(Rectangle())
                                .help("\(tool.name): \(tool.description)")
                            }
                        }
                        .padding(.top, 6)
                    } label: {
                        HStack(spacing: 8) {
                            Label(plugin.manifest.name, systemImage: "puzzlepiece.extension")
                                .font(.callout.weight(.semibold))
                            Text("v\(plugin.manifest.version)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Image(systemName: "info.circle")
                                .foregroundStyle(.secondary)
                                .help(
                                    "\(plugin.manifest.name)\n"
                                        + "ID: \(plugin.manifest.id)\n"
                                        + "Version: \(plugin.manifest.version)"
                                )
                            Spacer()
                            if let lifecycle = pluginRuntime.snapshots[plugin.manifest.id] {
                                Label(
                                    lifecycleLabel(lifecycle.stage),
                                    systemImage: lifecycleIcon(lifecycle.stage)
                                )
                                .font(.caption)
                                .foregroundStyle(lifecycleColor(lifecycle.stage))
                                .help(
                                    "\(lifecycle.detail)\n"
                                        + "Path: \(lifecycle.rootURL.path)"
                                )
                            }
                            Text("\(plugin.manifest.tools.count) \(plugin.manifest.tools.count == 1 ? "tool" : "tools")")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .help("\(plugin.manifest.name) (\(plugin.manifest.id))\n\(plugin.manifest.tools.count) available tools")
                }

                ForEach(failedPluginSnapshots) { plugin in
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(plugin.name)
                                .font(.callout.weight(.semibold))
                            Text(plugin.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                            Text(plugin.rootURL.path)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: 8)
                        Text("Failed")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                    .padding(.vertical, 6)
                }
            }
        }
    }

    private var failedPluginSnapshots: [TypeScriptPluginLifecycleSnapshot] {
        let discoveredIDs = Set(viewModel.discoveredTypeScriptPlugins.map(\.manifest.id))
        return pluginRuntime.orderedSnapshots.filter {
            $0.stage == .failed && !discoveredIDs.contains($0.id)
        }
    }

    private func lifecycleLabel(_ stage: TypeScriptPluginLifecycleStage) -> String {
        switch stage {
        case .discovered: "Discovered"
        case .validating: "Validating"
        case .building: "Building"
        case .awaitingAuthorization: "Authorization"
        case .installed: "Installed"
        case .activating: "Loading"
        case .ready: "Ready"
        case .denied: "Denied"
        case .failed: "Failed"
        }
    }

    private func lifecycleIcon(_ stage: TypeScriptPluginLifecycleStage) -> String {
        switch stage {
        case .ready: "checkmark.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        case .denied: "hand.raised.fill"
        case .building, .validating, .activating, .awaitingAuthorization: "clock"
        case .discovered, .installed: "circle"
        }
    }

    private func lifecycleColor(_ stage: TypeScriptPluginLifecycleStage) -> Color {
        switch stage {
        case .ready: .green
        case .failed: .red
        case .denied: .orange
        default: .secondary
        }
    }

    private func pluginToolStatus(
        _ id: TypeScriptPluginToolID,
        draft: UserDynamicProfile?
    ) -> String {
        if !settings.agentTuning.experimental.thirdPartyPluginsEnabled {
            return "Off"
        }
        guard let draft else { return "Available" }
        if draft.pluginToolIDs.isEmpty || draft.resolvedPluginToolIDs.contains(id) {
            return "Available"
        }
        return "Excluded"
    }

    /// Worker capability editing deliberately shares the override interaction
    /// model: the selected worker owns an Available/Included composition area,
    /// including drag targets and the same descriptive hover card.
    @ViewBuilder
    private func workerCapabilityComposer(
        worker: ProfileWorkerConfiguration,
        option: ProfileModelOption
    ) -> some View {
        if let plan = viewModel.workerToolPlan(
            workerModelID: worker.modelID.rawValue,
            settings: settings
        ) {
            let defaultIDs = plan.registeredIDs
            let selectedIDs = worker.resolvedToolIDs ?? defaultIDs
            let search = viewModel.capabilitySearch.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            HStack(alignment: .top, spacing: 12) {
                capabilityColumn(title: "Available", targeted: availableDropTargeted) {
                    TextField(
                        "Filter tools",
                        text: $viewModel.capabilitySearch
                    )
                    .textFieldStyle(.roundedBorder)
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(plan.assignments.filter { assignment in
                                !selectedIDs.contains(assignment.id)
                                    && (search.isEmpty
                                        || ModelToolCatalog.descriptor(for: assignment.id)
                                            .name.localizedCaseInsensitiveContains(search)
                                        || assignment.id.rawValue
                                            .localizedCaseInsensitiveContains(search))
                            }) { assignment in
                                workerCapabilityRow(
                                    assignment,
                                    worker: worker,
                                    option: option,
                                    included: false,
                                    defaultIDs: defaultIDs
                                )
                            }
                        }
                    }
                }
                .dropDestination(for: String.self) { values, _ in
                    setWorkerTools(
                        values,
                        included: false,
                        workerID: worker.id,
                        defaultIDs: defaultIDs
                    )
                    return true
                } isTargeted: { availableDropTargeted = $0 }

                capabilityColumn(title: "Included", targeted: includedDropTargeted) {
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(
                                ModelToolCatalog.descriptors.filter {
                                    selectedIDs.contains($0.id)
                                }
                            ) { descriptor in
                                let id = descriptor.id
                                let assignment = plan.assignment(for: id)
                                    ?? ModelToolAssignment(
                                        id: id,
                                        isRegistered: false,
                                        unavailableReason: "Unavailable for \(option.id.displayName)"
                                    )
                                workerCapabilityRow(
                                    assignment,
                                    worker: worker,
                                    option: option,
                                    included: true,
                                    defaultIDs: defaultIDs
                                )
                            }
                            if selectedIDs.isEmpty {
                                ContentUnavailableView(
                                    "No Tools",
                                    systemImage: "arrow.left.arrow.right",
                                    description: Text(
                                        "Drag tools here or use the add buttons."
                                    )
                                )
                                .frame(maxWidth: .infinity)
                                .padding(.top, 36)
                            }
                        }
                    }
                }
                .dropDestination(for: String.self) { values, _ in
                    setWorkerTools(
                        values,
                        included: true,
                        workerID: worker.id,
                        defaultIDs: defaultIDs
                    )
                    return true
                } isTargeted: { includedDropTargeted = $0 }
            }
            .frame(height: 350)
            .overlay {
                if let hoveredTool {
                    ToolInformationCard(
                        tool: hoveredTool.tool,
                        availability: hoveredTool.availability,
                        isAvailable: hoveredTool.isAvailable
                    )
                    .frame(
                        maxWidth: .infinity,
                        maxHeight: .infinity,
                        alignment: hoveredTool.column == .available
                            ? .topTrailing
                            : .topLeading
                    )
                    .padding(.horizontal, 14)
                    .padding(.top, 42)
                    .transition(
                        .opacity.combined(
                            with: .scale(scale: 0.98, anchor: .top)
                        )
                    )
                    .allowsHitTesting(false)
                    .zIndex(20)
                }
            }
            .animation(.easeOut(duration: 0.12), value: hoveredTool)
        }
    }

    private func workerCapabilityRow(
        _ assignment: ModelToolAssignment,
        worker: ProfileWorkerConfiguration,
        option: ProfileModelOption,
        included: Bool,
        defaultIDs: Set<ToolCapabilityID>
    ) -> some View {
        let descriptor = ModelToolCatalog.descriptor(for: assignment.id)
        return capabilityRow(
            icon: assignment.isRegistered
                ? descriptor.systemImage
                : "exclamationmark.triangle",
            title: descriptor.name,
            subtitle: assignment.isRegistered
                ? assignment.id.runtimeName
                : (assignment.unavailableReason ?? "Unavailable"),
            compatible: assignment.isRegistered,
            actionIcon: included ? "minus.circle" : "plus.circle"
        ) {
            setWorkerTools(
                [assignment.id.rawValue],
                included: !included,
                workerID: worker.id,
                defaultIDs: defaultIDs
            )
        }
        .draggable(assignment.id.rawValue)
        .opacity(assignment.isRegistered || included ? 1 : 0.55)
        .onHover { hovering in
            updateToolHover(
                descriptor,
                availability: assignment.isRegistered
                    ? "\(included ? "Included" : "Available") for \(option.id.displayName)"
                    : (assignment.unavailableReason ?? "Unavailable"),
                isAvailable: assignment.isRegistered,
                column: included ? .included : .available,
                hovering: hovering
            )
        }
    }

    private func setWorkerTools(
        _ rawIDs: [String],
        included: Bool,
        workerID: UUID,
        defaultIDs: Set<ToolCapabilityID>
    ) {
        let ids = Set(rawIDs.compactMap(ToolCapabilityID.init(rawValue:)))
        viewModel.updateDraft { value in
            value.materializeWorkers(fallback: ProfileBaseModelID.llama.rawValue)
            guard let index = value.workers.firstIndex(where: {
                $0.id == workerID
            }) else { return }
            var selected = value.workers[index].resolvedToolIDs ?? defaultIDs
            if included {
                selected.formUnion(ids.intersection(defaultIDs))
            } else {
                selected.subtract(ids)
            }
            value.workers[index].toolIDs = selected == defaultIDs
                ? nil
                : selected.map(\.rawValue).sorted()
            value.synchronizeLegacyWorkerProjection()
        }
    }

    @ViewBuilder
    private func capabilityComposer(option: ProfileModelOption) -> some View {
        let search = viewModel.capabilitySearch.trimmingCharacters(in: .whitespacesAndNewlines)
        HStack(alignment: .top, spacing: 12) {
            capabilityColumn(title: "Available", targeted: availableDropTargeted) {
                TextField("Filter \(capabilityKind.rawValue.lowercased())", text: $viewModel.capabilitySearch)
                    .textFieldStyle(.roundedBorder)
                ScrollView {
                    LazyVStack(spacing: 4) {
                        if capabilityKind == .tools {
                            ForEach(availableTools(option: option, search: search)) { tool in
                                availableToolRow(tool, option: option)
                            }
                        } else {
                            ForEach(availableSkills(search: search)) { skill in
                                availableSkillRow(skill)
                            }
                        }
                    }
                }
            }
            .dropDestination(for: String.self) { values, _ in
                remove(values: values)
            } isTargeted: { availableDropTargeted = $0 }

            capabilityColumn(title: "Included", targeted: includedDropTargeted) {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        if capabilityKind == .tools {
                            ForEach(includedTools()) { tool in includedToolRow(tool, option: option) }
                            ForEach(missingToolIDs(), id: \.self) { toolID in
                                missingCapabilityRow(toolID) {
                                    if editsStudio {
                                        viewModel.updateDraft { $0.studioToolIDs?.removeAll { $0 == toolID } }
                                    } else if let id = ToolCapabilityID(rawValue: toolID) {
                                        viewModel.setTool(id, included: false)
                                    } else {
                                        viewModel.updateDraft { $0.toolIDs.removeAll { $0 == toolID } }
                                    }
                                }
                            }
                        } else {
                            ForEach(includedSkills()) { skill in includedSkillRow(skill) }
                            ForEach(missingSkillIDs(), id: \.self) { skillID in
                                missingCapabilityRow(skillID) {
                                    setSkill(skillID, included: false)
                                }
                            }
                        }
                        if includedCount == 0 {
                            ContentUnavailableView(
                                "No \(capabilityKind.rawValue)",
                                systemImage: "arrow.left.arrow.right",
                                description: Text("Drag items here or use the add buttons.")
                            )
                            .frame(maxWidth: .infinity)
                            .padding(.top, 36)
                        }
                    }
                }
            }
            .dropDestination(for: String.self) { values, _ in
                include(values: values, option: option)
            } isTargeted: { includedDropTargeted = $0 }
        }
        .frame(height: 350)
        .overlay {
            if let hoveredTool {
                ToolInformationCard(
                    tool: hoveredTool.tool,
                    availability: hoveredTool.availability,
                    isAvailable: hoveredTool.isAvailable
                )
                .frame(
                    maxWidth: .infinity,
                    maxHeight: .infinity,
                    alignment: hoveredTool.column == .available ? .topTrailing : .topLeading
                )
                .padding(.horizontal, 14)
                .padding(.top, 42)
                .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
                .allowsHitTesting(false)
                .zIndex(20)
            }
        }
        .animation(.easeOut(duration: 0.12), value: hoveredTool)
    }

    private func availableTools(option: ProfileModelOption, search: String) -> [ToolCapabilityDescriptor] {
        if editsStudio {
            return studioDescriptors.filter {
                !containsTool($0.id) && matches(search, $0.name, $0.id.rawValue)
            }
        }
        return ModelToolCatalog.descriptors.filter {
            // Loading skills is derived from the selected skill set and legacy
            // delegation is not authorable. Structured delegate_task remains
            // visible because it is a supported override capability.
            $0.id != .loadSkill
                && $0.id != .callPowerfulModel
                && !viewModel.containsTool($0.id)
                && (search.isEmpty || $0.name.localizedCaseInsensitiveContains(search)
                    || $0.id.rawValue.localizedCaseInsensitiveContains(search))
        }
    }

    private func includedTools() -> [ToolCapabilityDescriptor] {
        (editsStudio ? studioDescriptors : ModelToolCatalog.descriptors).filter { containsTool($0.id) }
    }

    private func availableSkills(search: String) -> [TurboCodeSkillDefinition] {
        skillCandidates.filter {
            !containsSkill($0.name) && matches(search, $0.name, $0.description)
        }
    }

    private func includedSkills() -> [TurboCodeSkillDefinition] {
        skillCandidates.filter { containsSkill($0.name) }
    }

    private func missingToolIDs() -> [String] {
        let known = Set(ModelToolCatalog.allDescriptors.map { $0.id.rawValue })
        let stored = editsStudio ? viewModel.draft?.studioToolIDs : viewModel.draft?.toolIDs
        return stored?.filter { !known.contains($0) } ?? []
    }

    private func missingSkillIDs() -> [String] {
        let known = Set(skillCandidates.map(\.name))
        let stored = editsStudio ? viewModel.draft?.studioSkillIDs : viewModel.draft?.skillIDs
        return stored?.filter { !known.contains($0) } ?? []
    }

    private var includedCount: Int {
        capabilityKind == .tools
            ? includedTools().count + missingToolIDs().count
            : includedSkills().count + missingSkillIDs().count
    }

    private func matches(_ search: String, _ first: String, _ second: String) -> Bool {
        search.isEmpty
            || first.localizedCaseInsensitiveContains(search)
            || second.localizedCaseInsensitiveContains(search)
    }

    // MARK: Studio editing
    //
    // Studio reuses the Coding editor's columns, rows, drag and drop, and hover
    // cards; only the data source and the persisted fields differ. Every
    // mutation below goes through `studioToolIDs` / `studioSkillIDs`, which
    // can only narrow Studio's default surface (see `coworkPlan`).

    // MARK: Context estimate

    /// What the editor's current selection costs before the first message.
    /// It follows the Coding/Studio switch, not the Tools/Skills tab, so the
    /// number does not jump while the user moves between the two lists.
    private func contextEstimate(for draft: UserDynamicProfile) -> CapabilityContextEstimate {
        let tools: [ToolCapabilityDescriptor]
        if editsStudio {
            tools = studioDescriptors.filter { draft.containsStudioTool($0.id) }
        } else {
            // `resolvedToolIDs` adds load_skill when skills are selected, as
            // the runtime does.
            let ids = draft.resolvedToolIDs
            tools = ModelToolCatalog.descriptors.filter { ids.contains($0.id) }
        }
        return CapabilityContextEstimate(
            tools: tools,
            skills: includedSkills(),
            measuredToolTokens: ToolDefinitionSizeStore.shared.tokensByToolName,
            contextSize: contextWindow(for: draft.baseModelID)
        )
    }

    /// The window the profile's model reports or is configured with; nil
    /// when unknown (Codex, or an on-device model still loading).
    private func contextWindow(for modelID: ProfileBaseModelID) -> Int? {
        switch modelID {
        case .codex:
            return nil
        case .onDevice:
            let size = SystemLanguageModel.default.contextSize
            return size > 0 ? size : nil
        default:
            return settings.remoteModels
                .first { $0.id == modelID.remoteModelID }?
                .contextWindowTokens
        }
    }

    private func contextEstimateRow(_ estimate: CapabilityContextEstimate) -> some View {
        let total = estimate.totalTokens.formatted(.number.notation(.compactName))
        let tools = estimate.toolTokens.formatted(.number.notation(.compactName))
        let skills = estimate.skillTokens.formatted(.number.notation(.compactName))
        return HStack(spacing: 12) {
            Image(systemName: "gauge.with.dots.needle.33percent")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text("Context before the first message: ≈ \(total) tokens")
                    .font(.system(size: 12.5, weight: .semibold))
                Text("Tools \(tools) · Skills \(skills)")
                    .font(AppTypography.metadata)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if let fraction = estimate.fraction, let size = estimate.contextSize {
                ProgressView(value: fraction)
                    .frame(width: 140)
                    .tint(fraction > 0.5 ? .orange : .accentColor)
                Text("\(Int((fraction * 100).rounded()))% of \(size.formatted(.number.notation(.compactName)))")
                    .font(AppTypography.metadata)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .help(
            estimate.isApproximate
                ? "Estimated at four characters per token. Some tools have not been used in a session yet, so their size is approximate."
                : "Estimated at four characters per token from the tool definitions the model last received."
        )
        .accessibilityElement(children: .combine)
    }

    /// Codex never runs Studio sessions, so its profiles show no switch.
    private func supportsStudio(_ modelID: ProfileBaseModelID) -> Bool {
        modelID != .codex
    }

    private func showsStudio(for modelID: ProfileBaseModelID) -> Bool {
        capabilityDomain == .studio && supportsStudio(modelID)
    }

    private var editsStudio: Bool {
        guard let draft = viewModel.draft else { return false }
        return showsStudio(for: draft.baseModelID)
    }

    private var capabilityDomainPicker: some View {
        Picker("Session type", selection: $capabilityDomain) {
            ForEach(CapabilityDomain.allCases) { domain in Text(domain.rawValue).tag(domain) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .help("Show the capabilities used in Coding or in Studio sessions")
    }

    private var studioDescriptors: [ToolCapabilityDescriptor] {
        ModelToolCatalog.studioSelectableToolOrder.map(ModelToolCatalog.descriptor(for:))
    }

    private var bundledStudioSkills: [TurboCodeSkillDefinition] {
        StudioSkillCatalog.skills(for: .cowork)
    }

    /// Skills shipped with the app for the active editor: the Studio ones
    /// (which include the core skills) in Studio, the core `plan` and `tasks`
    /// in Coding. All of them are locked on.
    private var bundledEditorSkills: [TurboCodeSkillDefinition] {
        editsStudio ? bundledStudioSkills : CoreSkillCatalog.skills()
    }

    /// Every skill the active editor can offer: installed skills plus the
    /// bundled ones a user skill of the same name does not override.
    private var skillCandidates: [TurboCodeSkillDefinition] {
        guard editsStudio else { return CoreSkillCatalog.adding(to: viewModel.installedSkills) }
        return DynamicProfileRuntimeSelection.studioSkills(
            from: viewModel.installedSkills,
            bundled: bundledStudioSkills,
            profile: nil
        )
    }

    /// The user skills this profile offers in Studio before its first Studio
    /// edit. Locked skills are left out: they are never stored.
    private var studioDefaultSkillNames: [String] {
        guard var profile = viewModel.draft else { return [] }
        profile.studioSkillIDs = nil
        let locked = DynamicProfileRuntimeSelection.lockedStudioSkillNames(bundled: bundledStudioSkills)
        return DynamicProfileRuntimeSelection.studioSkills(
            from: viewModel.installedSkills,
            bundled: bundledStudioSkills,
            profile: profile
        ).map(\.name).filter { !locked.contains($0) }
    }

    private func isBundledStudioSkill(_ skill: TurboCodeSkillDefinition) -> Bool {
        !viewModel.installedSkills.contains { $0.name == skill.name }
            && bundledEditorSkills.contains { $0.name == skill.name }
    }

    /// Core Studio tools cannot be removed (see `studioOptionalToolIDs`);
    /// `task_list` is always on in Coding too (see `ModelToolCatalog.plan`).
    private func isLockedTool(_ id: ToolCapabilityID) -> Bool {
        editsStudio
            ? ModelToolCatalog.studioRequiredToolIDs.contains(id)
            : id == .taskList
    }

    /// Bundled skills, or a user skill overriding one, cannot be removed.
    private func isLockedSkill(_ name: String) -> Bool {
        DynamicProfileRuntimeSelection.lockedStudioSkillNames(bundled: bundledEditorSkills).contains(name)
    }

    private func containsTool(_ id: ToolCapabilityID) -> Bool {
        if isLockedTool(id) { return true }
        return editsStudio
            ? viewModel.draft?.containsStudioTool(id) == true
            : viewModel.containsTool(id)
    }

    private func setTool(_ id: ToolCapabilityID, included: Bool) {
        guard !isLockedTool(id) else { return }
        if editsStudio {
            viewModel.updateDraft { $0.setStudioTool(id, included: included) }
        } else {
            viewModel.setTool(id, included: included)
        }
    }

    private func containsSkill(_ name: String) -> Bool {
        if isLockedSkill(name) { return true }
        return editsStudio
            ? viewModel.draft?.containsStudioSkill(name, defaultNames: studioDefaultSkillNames) == true
            : viewModel.containsSkill(name)
    }

    private func setSkill(_ name: String, included: Bool) {
        guard !isLockedSkill(name) else { return }
        if editsStudio {
            let defaults = studioDefaultSkillNames
            viewModel.updateDraft { $0.setStudioSkill(name, included: included, defaultNames: defaults) }
        } else {
            viewModel.setSkill(name, included: included)
        }
    }

    /// Studio tools are not filtered by the model's Coding compatibility:
    /// the VM tools are registered for every model Studio admits.
    private func isCompatible(_ id: ToolCapabilityID, option: ProfileModelOption) -> Bool {
        editsStudio || option.compatibleToolIDs.contains(id)
    }

    private func availableToolRow(_ tool: ToolCapabilityDescriptor, option: ProfileModelOption) -> some View {
        let compatible = isCompatible(tool.id, option: option)
        return capabilityRow(
            icon: tool.systemImage,
            title: tool.name,
            subtitle: compatible
                ? (tool.id == .delegateTask
                    ? "Enables the profile's agent team"
                    : tool.id.runtimeName)
                : "Unavailable for this model",
            compatible: compatible,
            actionIcon: compatible ? "plus.circle" : nil
        ) {
            setTool(tool.id, included: true)
        }
        .draggable(tool.id.rawValue)
        .opacity(compatible ? 1 : 0.55)
        .onHover { hovering in
            updateToolHover(
                tool,
                availability: compatible
                    ? (editsStudio ? "Available in Studio sessions" : "Available for \(option.id.displayName)")
                    : "Unavailable for \(option.id.displayName)",
                isAvailable: compatible,
                column: .available,
                hovering: hovering
            )
        }
    }

    private func includedToolRow(_ tool: ToolCapabilityDescriptor, option: ProfileModelOption) -> some View {
        let compatible = isCompatible(tool.id, option: option)
        let locked = isLockedTool(tool.id)
        return capabilityRow(
            icon: compatible ? tool.systemImage : "exclamationmark.triangle",
            title: tool.name,
            subtitle: compatible ? tool.id.runtimeName : "Not supported by \(option.id.displayName)",
            compatible: compatible,
            actionIcon: locked ? nil : "minus.circle",
            locked: locked
        ) {
            setTool(tool.id, included: false)
        }
        .draggable(tool.id.rawValue)
        .onHover { hovering in
            updateToolHover(
                tool,
                availability: compatible
                    ? (editsStudio
                        ? (isLockedTool(tool.id) ? "Always on in Studio sessions" : "Included in Studio sessions")
                        : (isLockedTool(tool.id) ? "Always on in Coding sessions" : "Included for \(option.id.displayName)"))
                    : "Not supported by \(option.id.displayName)",
                isAvailable: compatible,
                column: .included,
                hovering: hovering
            )
        }
    }

    private func availableSkillRow(_ skill: TurboCodeSkillDefinition) -> some View {
        capabilityRow(
            icon: "doc.text",
            title: skill.name,
            subtitle: skillSubtitle(skill),
            compatible: true,
            actionIcon: "plus.circle"
        ) { setSkill(skill.name, included: true) }
        .draggable(skill.name)
    }

    private func includedSkillRow(_ skill: TurboCodeSkillDefinition) -> some View {
        let locked = isLockedSkill(skill.name)
        return capabilityRow(
            icon: "doc.text",
            title: skill.name,
            subtitle: skillSubtitle(skill),
            compatible: true,
            actionIcon: locked ? nil : "minus.circle",
            locked: locked
        ) { setSkill(skill.name, included: false) }
        .draggable(skill.name)
    }

    private func skillSubtitle(_ skill: TurboCodeSkillDefinition) -> String {
        isBundledStudioSkill(skill) ? "Built in · \(skill.description)" : skill.description
    }

    private func missingCapabilityRow(_ id: String, remove: @escaping () -> Void) -> some View {
        capabilityRow(
            icon: "exclamationmark.triangle",
            title: id,
            subtitle: "Not currently installed",
            compatible: false,
            actionIcon: "minus.circle",
            action: remove
        )
    }

    private func capabilityRow(
        icon: String,
        title: String,
        subtitle: String,
        compatible: Bool,
        actionIcon: String?,
        locked: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(compatible ? Color.secondary : Color.orange)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 11.5, weight: .medium)).lineLimit(1)
                Text(subtitle).font(AppTypography.metadata).foregroundStyle(.tertiary).lineLimit(2)
            }
            Spacer()
            if locked {
                Image(systemName: "lock.fill")
                    .foregroundStyle(.tertiary)
                    .help("Always on in Studio sessions")
                    .accessibilityLabel("Always on")
            } else if let actionIcon {
                Button(action: action) { Image(systemName: actionIcon) }
                    .buttonStyle(.borderless)
                    .disabled(!compatible && actionIcon == "plus.circle")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(.quaternary.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
    }

    private func capabilityColumn<Content: View>(
        title: String,
        targeted: Bool,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 12, weight: .semibold))
            content()
        }
        .padding(11)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(
            targeted ? Color.accentColor.opacity(0.1) : Color.secondary.opacity(0.04),
            in: RoundedRectangle(cornerRadius: 10)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .stroke(targeted ? Color.accentColor : Color(nsColor: .separatorColor), lineWidth: 1)
        }
    }

    private func include(values: [String], option: ProfileModelOption) -> Bool {
        var changed = false
        if capabilityKind == .tools {
            for value in values {
                guard let id = ToolCapabilityID(rawValue: value), isCompatible(id, option: option),
                      !editsStudio || ModelToolCatalog.studioSelectableToolIDs.contains(id) else { continue }
                setTool(id, included: true)
                changed = true
            }
        } else {
            let names = Set(skillCandidates.map(\.name))
            for value in values where names.contains(value) {
                setSkill(value, included: true)
                changed = true
            }
        }
        return changed
    }

    private func remove(values: [String]) -> Bool {
        var changed = false
        if capabilityKind == .tools {
            for value in values {
                guard let id = ToolCapabilityID(rawValue: value), containsTool(id) else { continue }
                setTool(id, included: false)
                changed = true
            }
        } else {
            for value in values where containsSkill(value) {
                setSkill(value, included: false)
                changed = true
            }
        }
        return changed
    }

    private func sectionCard<Content: View>(
        title: String,
        subtitle: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        sectionCard(title: title, subtitle: subtitle, accessory: { EmptyView() }, content: content)
    }

    /// A card whose `accessory` sits at the trailing end of the title row,
    /// used for the Coding/Studio switch.
    private func sectionCard<Accessory: View, Content: View>(
        title: String,
        subtitle: String,
        @ViewBuilder accessory: () -> Accessory,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: 16, weight: .semibold))
                    Text(subtitle).font(.callout).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                accessory()
            }
            content()
        }
        .padding(16)
        .background(.quaternary.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color(nsColor: .separatorColor).opacity(0.55), lineWidth: 1)
        }
    }

    private func infoBanner(icon: String, title: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12.5, weight: .semibold))
                Text(text).font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
    }

    private func capabilityBadge(icon: String, title: String, subtitle: String) -> some View {
        HStack(spacing: 9) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 11.5, weight: .medium))
                Text(subtitle).font(AppTypography.metadata).foregroundStyle(.tertiary)
            }
            Spacer()
        }
        .padding(9)
        .background(.background.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
    }

    private var selectionBinding: Binding<ProfileLibrarySelection?> {
        Binding(
            get: { viewModel.selection },
            set: {
                if let value = $0 {
                    viewModel.select(value)
                    selectedAgentNode = .primary
                }
            }
        )
    }

    private var nameBinding: Binding<String> {
        Binding(
            get: { viewModel.draft?.name ?? "" },
            set: { value in viewModel.updateDraft { $0.name = value } }
        )
    }

    private var summaryBinding: Binding<String> {
        Binding(
            get: { viewModel.draft?.summary ?? "" },
            set: { value in viewModel.updateDraft { $0.summary = value } }
        )
    }

    private var baseModelBinding: Binding<ProfileBaseModelID> {
        Binding(
            get: { viewModel.draft?.baseModelID ?? .onDevice },
            set: { value in
                let update = {
                    viewModel.updateDraft {
                        $0.baseModelID = value
                        if !value.supportsGreedyMode {
                            $0.greedyMode = false
                        } else if value == .codex {
                            // Seed a reproducible route when the App Server
                            // catalog is known; otherwise Default remains a
                            // valid login-independent fallback.
                            $0.codexModelID =
                                $0.codexModelID
                                    ?? chatStore.codexPreferredModel?.id
                            $0.codexReasoningEffort =
                                $0.codexReasoningEffort
                                    ?? chatStore.codexReasoningEffort
                        }
                    }
                }
                if reduceMotion {
                    update()
                } else {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        update()
                    }
                }
            }
        )
    }

    private var greedyModeBinding: Binding<Bool> {
        Binding(
            get: { viewModel.draft?.greedyMode ?? false },
            set: { value in viewModel.updateDraft { $0.greedyMode = value } }
        )
    }

    private func workerRoleBinding(workerID: UUID) -> Binding<String> {
        Binding(
            get: { viewModel.draft?.workers.first { $0.id == workerID }?.roleDescription ?? "" },
            set: { value in
                viewModel.updateDraft { profile in
                    guard let index = profile.workers.firstIndex(where: { $0.id == workerID }) else { return }
                    profile.workers[index].roleDescription = value.isEmpty ? nil : value
                }
            }
        )
    }

    private func workerNameBinding(workerID: UUID) -> Binding<String> {
        Binding(
            get: {
                viewModel.draft?.workers.first(where: { $0.id == workerID })?
                    .name ?? ""
            },
            set: { value in
                viewModel.updateDraft { profile in
                    guard let index = profile.workers.firstIndex(where: {
                        $0.id == workerID
                    }) else { return }
                    profile.workers[index].name = value
                    profile.synchronizeLegacyWorkerProjection()
                }
            }
        )
    }

    private func workerModelBinding(workerID: UUID) -> Binding<String> {
        Binding(
            get: {
                viewModel.draft?.workers.first(where: { $0.id == workerID })?
                    .modelID.rawValue ?? ProfileBaseModelID.llama.rawValue
            },
            set: { rawValue in
                guard let modelID = ProfileBaseModelID(rawValue: rawValue),
                      ProfileBaseModelID.workerCases.contains(modelID) else {
                    return
                }
                viewModel.updateDraft { profile in
                    guard let index = profile.workers.firstIndex(where: {
                        $0.id == workerID
                    }) else { return }
                    profile.workers[index].modelID = modelID
                    profile.synchronizeLegacyWorkerProjection()
                }
            }
        )
    }

    private var codexModelBinding: Binding<String> {
        Binding(
            get: { viewModel.draft?.codexModelID ?? "" },
            set: { value in
                viewModel.updateDraft {
                    $0.codexModelID = value.isEmpty ? nil : value
                    guard let effort = $0.codexReasoningEffort else { return }
                    if !codexReasoningOptions(for: $0.codexModelID).contains(
                        where: { $0.reasoningEffort == effort }
                    ) {
                        // A model change cannot retain an effort that the App
                        // Server says is unsupported.
                        $0.codexReasoningEffort = nil
                    }
                }
            }
        )
    }

    private var codexReasoningBinding: Binding<String> {
        Binding(
            get: {
                viewModel.draft?.codexReasoningEffort?.rawValue ?? ""
            },
            set: { value in
                viewModel.updateDraft {
                    $0.codexReasoningEffort = value.isEmpty
                        ? nil
                        : CodexReasoningEffort(rawValue: value)
                }
            }
        )
    }

    private func codexReasoningOptions(
        for modelID: String?
    ) -> [CodexReasoningOption] {
        chatStore.codexModels.first(where: { $0.id == modelID })?
            .supportedReasoningEfforts
            ?? chatStore.codexReasoningOptions
    }

    /// An unloaded catalog is not an error because authentication can happen
    /// after selection. Once loaded, stale explicit values fail visibly instead
    /// of silently running a different profile configuration.
    private func codexConfigurationIsAvailable(
        for profile: UserDynamicProfile
    ) -> Bool {
        guard profile.baseModelID == .codex,
              !chatStore.codexModels.isEmpty else {
            return true
        }
        let selectedModel: CodexModelDescriptor?
        if let modelID = profile.codexModelID {
            selectedModel = chatStore.codexModels.first {
                $0.id == modelID
            }
            guard selectedModel != nil else { return false }
        } else {
            selectedModel = chatStore.codexPreferredModel
        }
        guard let effort = profile.codexReasoningEffort else {
            return true
        }
        return selectedModel?.supportedReasoningEfforts.contains {
            $0.reasoningEffort == effort
        } == true
    }

    private var errorPresented: Binding<Bool> {
        Binding(
            get: { viewModel.errorMessage != nil },
            set: { if !$0 { viewModel.errorMessage = nil } }
        )
    }

    private func revealSkillsDirectory() {
        NSWorkspace.shared.open(TurboCodeConfig.shared.skillsDirectoryURL)
    }

    private func updateToolHover(
        _ tool: ToolCapabilityDescriptor,
        availability: String,
        isAvailable: Bool,
        column: ToolHoverColumn,
        hovering: Bool
    ) {
        pendingToolHover?.cancel()

        guard hovering else {
            if hoveredTool?.tool.id == tool.id {
                hoveredTool = nil
            }
            return
        }

        let presentation = ToolHoverPresentation(
            tool: tool,
            availability: availability,
            isAvailable: isAvailable,
            column: column
        )
        pendingToolHover = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            hoveredTool = presentation
        }
    }
}

private enum ToolHoverColumn: Equatable {
    case available
    case included
}

private struct ToolHoverPresentation: Equatable {
    let tool: ToolCapabilityDescriptor
    let availability: String
    let isAvailable: Bool
    let column: ToolHoverColumn
}

private extension View {
    func toolInformationHoverCard(
        _ tool: ToolCapabilityDescriptor,
        availability: String,
        isAvailable: Bool
    ) -> some View {
        modifier(
            ToolInformationHoverCardModifier(
                tool: tool,
                availability: availability,
                isAvailable: isAvailable
            )
        )
    }
}

private struct ToolInformationHoverCardModifier: ViewModifier {
    let tool: ToolCapabilityDescriptor
    let availability: String
    let isAvailable: Bool

    @State private var isPresented = false
    @State private var pendingPresentation: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .onHover { hovering in
                pendingPresentation?.cancel()
                if hovering {
                    pendingPresentation = Task {
                        try? await Task.sleep(for: .milliseconds(250))
                        guard !Task.isCancelled else { return }
                        isPresented = true
                    }
                } else {
                    isPresented = false
                }
            }
            .onDisappear { pendingPresentation?.cancel() }
            .overlay(alignment: .topTrailing) {
                if isPresented {
                    ToolInformationCard(
                        tool: tool,
                        availability: availability,
                        isAvailable: isAvailable
                    )
                        .offset(x: -8, y: 34)
                        .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .topTrailing)))
                        .allowsHitTesting(false)
                }
            }
            .zIndex(isPresented ? 10 : 0)
            .animation(.easeOut(duration: 0.12), value: isPresented)
    }
}

private struct ToolInformationCard: View {
    let tool: ToolCapabilityDescriptor
    let availability: String
    let isAvailable: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(tool.name, systemImage: tool.systemImage)
                .font(.headline)

            Text(tool.summary)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 7) {
                metadataRow("Tool call", value: tool.id.runtimeName, monospaced: true)
                metadataRow("Category", value: tool.category.rawValue)
                metadataRow(
                    "Interface",
                    value: tool.hasNativePresentation ? "Native result view" : "Text result"
                )
            }

            Label(
                availability,
                systemImage: isAvailable ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
            )
            .font(.caption)
            .foregroundStyle(isAvailable ? Color.green : Color.orange)
        }
        .padding(16)
        .frame(width: 300, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.18), radius: 12, y: 6)
    }

    @ViewBuilder
    private func metadataRow(_ title: String, value: String, monospaced: Bool = false) -> some View {
        GridRow {
            Text(title)
                .font(.caption)
                .foregroundStyle(.tertiary)
            Text(value)
                .font(monospaced ? .system(.caption, design: .monospaced) : .caption)
                .foregroundStyle(.secondary)
        }
    }
}

private struct NewDynamicProfileSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let modelOptions: [ProfileModelOption]
    let delegationOptions: [ProfileModelOption]
    let workerOptions: [ProfileModelOption]
    let codexModels: [CodexModelDescriptor]
    let codexDefaultReasoningOptions: [CodexReasoningOption]
    let onCreate: (
        String,
        String,
        ProfileBaseModelID,
        String?,
        String?,
        CodexReasoningEffort?,
        Bool,
        Bool
    ) -> Bool
    @State private var name = ""
    @State private var summary = ""
    @State private var baseModelID: ProfileBaseModelID
    @State private var workerModelID = ProfileBaseModelID.llama.rawValue
    @State private var codexModelID: String
    @State private var codexReasoningEffort: String
    @State private var delegationEnabled: Bool
    @State private var copyDefaults = false
    @FocusState private var nameFocused: Bool

    init(
        initialBaseModel: ProfileBaseModelID,
        initialDelegationEnabled: Bool,
        initialCopyDefaults: Bool,
        modelOptions: [ProfileModelOption],
        delegationOptions: [ProfileModelOption],
        workerOptions: [ProfileModelOption],
        codexModels: [CodexModelDescriptor],
        codexDefaultReasoningOptions: [CodexReasoningOption],
        initialCodexModelID: String?,
        initialCodexReasoningEffort: CodexReasoningEffort?,
        onCreate: @escaping (
            String,
            String,
            ProfileBaseModelID,
            String?,
            String?,
            CodexReasoningEffort?,
            Bool,
            Bool
        ) -> Bool
    ) {
        self.modelOptions = modelOptions
        self.delegationOptions = delegationOptions
        self.workerOptions = workerOptions
        self.codexModels = codexModels
        self.codexDefaultReasoningOptions = codexDefaultReasoningOptions
        self.onCreate = onCreate
        _baseModelID = State(initialValue: initialBaseModel)
        _delegationEnabled = State(initialValue: initialDelegationEnabled)
        _copyDefaults = State(initialValue: initialCopyDefaults)
        _codexModelID = State(initialValue: initialCodexModelID ?? "")
        let initialModel = codexModels.first {
            $0.id == initialCodexModelID
        }
        let initialEffort = initialCodexReasoningEffort.flatMap { effort in
            initialModel?.supportedReasoningEfforts.contains(where: {
                $0.reasoningEffort == effort
            }) == false ? initialModel?.defaultReasoningEffort : effort
        }
        _codexReasoningEffort = State(
            initialValue: initialEffort?.rawValue ?? ""
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 4) {
                Text("New Profile").font(.system(size: 21, weight: .semibold))
                Text("Choose what the profile does. Advanced capabilities can be composed next.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 13) {
                GridRow {
                    Text("Name")
                    TextField("GitHub PR Assistant", text: $name)
                        .textFieldStyle(.roundedBorder)
                        .focused($nameFocused)
                }
                GridRow {
                    Text("Description")
                    TextField("Focused purpose", text: $summary)
                        .textFieldStyle(.roundedBorder)
                }
                GridRow {
                    Text("Model")
                    Picker("Model", selection: $baseModelID) {
                        ForEach(modelOptions) { option in
                                Label(option.id.displayName, systemImage: option.id.systemImage)
                                    .tag(option.id)
                                .disabled(
                                    !option.isAvailable
                                        || (delegationEnabled
                                            && !delegationOptions.contains(where: {
                                                $0.id == option.id
                                            }))
                                )
                        }
                    }
                    .labelsHidden()
                }
                if baseModelID == .codex {
                    GridRow {
                        Text("Codex model")
                        Picker("Codex model", selection: codexModelBinding) {
                            Text("Codex Default").tag("")
                            if !codexModelID.isEmpty,
                               !codexModels.contains(where: { $0.id == codexModelID }) {
                                Text(codexModelID).tag(codexModelID)
                            }
                            ForEach(codexModels) { model in
                                Text(model.displayName).tag(model.id)
                            }
                        }
                        .labelsHidden()
                    }
                    GridRow {
                        Text("Reasoning")
                        Picker("Reasoning", selection: codexReasoningBinding) {
                            Text("Model Default").tag("")
                            ForEach(codexReasoningOptions, id: \.reasoningEffort.rawValue) { option in
                                Text(option.reasoningEffort.displayName)
                                    .tag(option.reasoningEffort.rawValue)
                            }
                        }
                        .labelsHidden()
                    }
                }
                if delegationOptions.contains(where: { $0.id == baseModelID }) {
                    GridRow {
                        Text("Delegation")
                        Toggle("Delegate implementation tasks", isOn: $delegationEnabled)
                            .toggleStyle(.checkbox)
                    }
                    if delegationEnabled {
                        GridRow {
                            Text("Worker")
                            Picker("Worker", selection: $workerModelID) {
                                ForEach(workerOptions) { option in
                                    Label(option.id.displayName, systemImage: option.id.systemImage)
                                        .tag(option.id.rawValue)
                                        .disabled(!option.isAvailable)
                                }
                            }
                            .labelsHidden()
                        }
                    }
                }
                GridRow {
                    Text("Start with")
                    Picker("Starting point", selection: $copyDefaults) {
                        Text("Empty").tag(false)
                        Text("Model Defaults").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
            }

            Text(delegationEnabled
                 ? "Delegate Task will be included with \(baseModelID.displayName) and use the selected worker."
                 : (copyDefaults
                    ? "Copies the model's current tools and installed skills into an explicit list."
                    : "Starts with no tools or skills, ideal for a focused workflow."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .contentTransition(.opacity)

            HStack {
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Create") {
                    if onCreate(
                        name,
                        summary,
                        baseModelID,
                        delegationEnabled ? workerModelID : nil,
                        baseModelID == .codex && !codexModelID.isEmpty
                            ? codexModelID
                            : nil,
                        baseModelID == .codex
                            ? CodexReasoningEffort(
                                rawValue: codexReasoningEffort
                            )
                            : nil,
                        delegationEnabled,
                        copyDefaults
                    ) {
                        dismiss()
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(
                    name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || !selectionIsAvailable
                )
            }
        }
        .padding(24)
        .frame(width: 510)
        .onAppear { nameFocused = true }
        .animation(
            reduceMotion ? nil : .easeInOut(duration: 0.16),
            value: delegationEnabled
        )
        .animation(
            reduceMotion ? nil : .easeInOut(duration: 0.16),
            value: baseModelID
        )
    }

    private var codexReasoningOptions: [CodexReasoningOption] {
        codexModels.first(where: { $0.id == codexModelID })?
            .supportedReasoningEfforts
            ?? codexDefaultReasoningOptions
    }

    private var codexReasoningBinding: Binding<String> {
        Binding(
            get: { codexReasoningEffort },
            set: { codexReasoningEffort = $0 }
        )
    }

    private var codexModelBinding: Binding<String> {
        Binding(
            get: { codexModelID },
            set: { value in
                codexModelID = value
                guard let effort = CodexReasoningEffort(
                    rawValue: codexReasoningEffort
                ) else { return }
                if !codexReasoningOptions.contains(where: {
                    $0.reasoningEffort == effort
                }) {
                    codexReasoningEffort = ""
                }
            }
        )
    }

    /// Prevents saving a profile whose selected delegation dependencies are
    /// unavailable while leaving all configuration choices visible.
    private var selectionIsAvailable: Bool {
        if delegationEnabled {
            return delegationOptions.first(where: {
                $0.id == baseModelID
            })?.isAvailable == true
                && workerOptions.first(where: {
                    $0.id.rawValue == workerModelID
                })?.isAvailable == true
        }
        return modelOptions.first(where: {
            $0.id == baseModelID
        })?.isAvailable == true
    }
}

/// Name edits are explicit saves; typing must not persist provider metadata.
private struct BuiltInProfileNameEditor: View {
    let currentName: String
    let onSave: (String) throws -> Void
    @State private var draft: String
    @State private var errorMessage: String?

    init(currentName: String, onSave: @escaping (String) throws -> Void) {
        self.currentName = currentName
        self.onSave = onSave
        _draft = State(initialValue: currentName)
    }

    private var normalizedName: String {
        draft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("Display name", text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { save() }
                Button("Save") { save() }
                    .disabled(normalizedName.isEmpty || normalizedName == currentName)
            }
            if let errorMessage {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
            }
        }
        .onChange(of: currentName) { _, name in
            draft = name
            errorMessage = nil
        }
    }

    private func save() {
        guard !normalizedName.isEmpty, normalizedName != currentName else { return }
        do {
            try onSave(normalizedName)
            draft = normalizedName
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
