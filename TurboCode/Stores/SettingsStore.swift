import Foundation
import Observation
import SwiftUI

// MARK: - SettingsStore

@MainActor
@Observable
public final class SettingsStore {
    let anchorSignalAssets = AnchorSignalAssetManager()
    /// Owns the single Cowork VM; created once with the app's settings.
    let cowork = CoworkStore()

    public var theme: ThemePreference = .system {
        didSet { UserDefaults.standard.set(theme.rawValue, forKey: "theme") }
    }
    /// How the sidebar column is painted. Persisted on change, like `theme`.
    public var sidebarBackdrop: SidebarBackdropPreference = .translucent {
        didSet {
            UserDefaults.standard.set(sidebarBackdrop.rawValue, forKey: SidebarBackdropPreference.defaultsKey)
        }
    }
    public var language: String = "en"
    public var fontSize: Double = 17.0 {
        didSet { UserDefaults.standard.set(fontSize, forKey: "fontSize") }
    }
    public var maxChatWidth: Double = 1440.0 {
        didSet { UserDefaults.standard.set(maxChatWidth, forKey: "maxChatWidth") }
    }
    /// Shows the project terminal button in Coding sessions. Off by default:
    /// few users need a shell inside TurboCode, and the button was noise.
    /// The shell itself starts only when the panel opens, so this setting
    /// affects the toolbar, not idle memory.
    public var projectTerminalEnabled = false {
        didSet { UserDefaults.standard.set(projectTerminalEnabled, forKey: Self.projectTerminalKey) }
    }
    nonisolated static let projectTerminalKey = "projectTerminalEnabled"
    /// Experimental: lists Apple PCC in the composer. Requests go to the
    /// `fm serve` the user starts; TurboCode never starts it.
    public var experimentalPCCEnabled = false {
        didSet {
            UserDefaults.standard.set(
                experimentalPCCEnabled,
                forKey: RemoteModelConfig.experimentalPCCKey
            )
        }
    }
    /// Lets an Apple model describe images for chat models without vision.
    /// Off by default because PCC sends the image off the Mac.
    var imageReaderEnabled = false {
        didSet { UserDefaults.standard.set(imageReaderEnabled, forKey: ImageReaderPreferences.enabledKey) }
    }
    /// The default reader; the composer can override it for one message.
    var imageReaderEngine = ImageReaderEngine.pcc {
        didSet { UserDefaults.standard.set(imageReaderEngine.rawValue, forKey: ImageReaderPreferences.engineKey) }
    }
    /// Offers Editorial Desk in the toolbar, file previews, and file lists.
    /// Off by default because most users never write articles here. It only
    /// hides the ways in: drafts, the catalog, and publication receipts stay,
    /// and an open desk is not closed because it may hold unsaved text.
    public var editorialDeskEnabled = false {
        didSet { UserDefaults.standard.set(editorialDeskEnabled, forKey: Self.editorialDeskKey) }
    }
    nonisolated static let editorialDeskKey = "editorialDeskEnabled"
    /// Posts a system notification when a reply finishes while TurboCode is
    /// in the background or another chat is on screen. On by default: it is
    /// the only signal that a background reply is done.
    public var replyNotificationsEnabled = true {
        didSet { UserDefaults.standard.set(replyNotificationsEnabled, forKey: Self.replyNotificationsKey) }
    }
    nonisolated static let replyNotificationsKey = "replyNotificationsEnabled"
    /// Includes a short excerpt of the reply. Notifications can appear on the
    /// lock screen and in Notification Center, so the excerpt can be hidden.
    public var replyNotificationExcerptEnabled = true {
        didSet {
            UserDefaults.standard.set(replyNotificationExcerptEnabled, forKey: Self.replyNotificationExcerptKey)
        }
    }
    nonisolated static let replyNotificationExcerptKey = "replyNotificationExcerptEnabled"
    public var workspacePaths: [String] = []
    /// The agent's name and sidebar icon. Saved with the system prompts
    /// (`identity.json`) because the name is part of what the model reads;
    /// the caller reloads the prompts after a change, once per commit.
    var agentIdentity: AgentIdentity = SystemPromptLibrary.live.agentIdentity() {
        didSet {
            guard agentIdentity != oldValue else { return }
            try? SystemPromptLibrary.live.saveAgentIdentity(agentIdentity)
        }
    }
    /// The newsroom taxonomy used by Editorial Desk metadata menus and
    /// persisted independently from provider and agent configuration.
    public var editorialDeskCatalog: EditorialDeskCatalog = .default {
        didSet {
            guard !isLoadingEditorialDeskCatalog else { return }
            saveEditorialDeskCatalog()
        }
    }

    public var agentTuning: AgentTuningConfig = .default {
        didSet {
            guard !isLoadingAgentTuning else { return }
            do {
                let validated = try agentTuning.validated()
                try TurboCodeConfig.shared.saveAgentTuning(validated)
                agentTuningError = nil
            } catch {
                agentTuningError = error.localizedDescription
            }
        }
    }
    public private(set) var agentTuningError: String?
    public private(set) var remoteModels: [RemoteModelConfig] = RemoteModelConfig.defaults

    public var orchestratorModelOptions: [RemoteModelConfig] {
        remoteModels.filter(\.enabled)
    }

    public var selectedOrchestratorModel: RemoteModelConfig? {
        remoteModels.first(where: { $0.id == agentTuning.orchestrator.delegateModelID })
    }

    public private(set) var deepSeekCredentialConfigured = false
    public var deepseekAPIKey: String = "" {
        didSet {
            guard !isLoadingCredentials else { return }
            if let configured = saveProviderKey(deepseekAPIKey, account: "deepseek") {
                deepSeekCredentialConfigured = configured
            }
        }
    }
    /// Keychain account the Anthropic model records name in `credential`.
    nonisolated static let anthropicCredentialAccount = "anthropic"
    public private(set) var anthropicCredentialConfigured = false
    /// Entry field for replacing the Anthropic key, written per keystroke like
    /// the DeepSeek field. The endpoint is not a setting: it lives in
    /// `models.json` together with the model name.
    public var anthropicAPIKey: String = "" {
        didSet {
            guard !isLoadingCredentials else { return }
            if let configured = saveProviderKey(anthropicAPIKey, account: Self.anthropicCredentialAccount) {
                anthropicCredentialConfigured = configured
            }
        }
    }
    /// Last Keychain failure from either provider field.
    public private(set) var credentialError: String?

    /// Writes a provider key, or deletes it when the field is emptied, then
    /// reloads the model catalog so availability follows the Keychain.
    /// Returns whether a key is now stored, or nil when the write failed.
    private func saveProviderKey(_ key: String, account: String) -> Bool? {
        do {
            try CredentialStore.set(key, for: account)
            credentialError = nil
            reloadRemoteModels()
            return !key.isEmpty
        } catch {
            credentialError = error.localizedDescription
            return nil
        }
    }

    /// Whether a Brave Search key is saved. Observed by the home connector
    /// row, which shows the Web Search switch only when the key exists. The
    /// check reads presence, never the secret, and cannot prompt.
    public private(set) var webSearchCredentialConfigured = WebSearchFeature.hasCredential

    /// Whether `web_search` tries the user's SearXNG instance first. Stored in
    /// UserDefaults, where `WebSearchFeature` reads it off the main actor.
    public var searxngEnabled = UserDefaults.standard.bool(forKey: WebSearchFeature.searxngEnabledKey) {
        didSet { UserDefaults.standard.set(searxngEnabled, forKey: WebSearchFeature.searxngEnabledKey) }
    }

    /// The SearXNG instance the user picked; kept when SearXNG is turned off,
    /// so switching between instances and back costs no retyping.
    public var searxngURL = UserDefaults.standard.string(forKey: WebSearchFeature.searxngURLKey) ?? "" {
        didSet { UserDefaults.standard.set(searxngURL, forKey: WebSearchFeature.searxngURLKey) }
    }

    /// Whether any web search provider is ready; the home switch shows then.
    public var webSearchAvailable: Bool {
        webSearchCredentialConfigured
            || (searxngEnabled && SearXNGClient.searchURL(for: searxngURL) != nil)
    }

    /// Saves the Brave key on explicit confirmation, unlike the DeepSeek field
    /// which writes per keystroke: a half-typed key would show the switch.
    func saveWebSearchKey(_ key: String) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try CredentialStore.set(trimmed, for: WebSearchFeature.credentialAccount)
        webSearchCredentialConfigured = true
    }

    /// Deletes the key. Sessions that had the switch on lose `web_search` at
    /// their next rebuild; until then the tool answers that no key is saved.
    func removeWebSearchKey() throws {
        try CredentialStore.set("", for: WebSearchFeature.credentialAccount)
        webSearchCredentialConfigured = false
    }

    // Write settings
    public var writeWorkspaceRoot: String = ""
    public var inlineCompletionEnabled: Bool = true

    // Shortcuts (stored as dictionary of command → key equivalent)
    public var keyboardShortcuts: [String: String] = [:]

    private var isLoadingCredentials = false
    private var isLoadingAgentTuning = false
    private var isLoadingEditorialDeskCatalog = false

    public init() {}

    public func loadFromUserDefaults() {
        let defaults = UserDefaults.standard
        theme = ThemePreference(rawValue: defaults.string(forKey: "theme") ?? "system") ?? .system
        sidebarBackdrop = SidebarBackdropPreference(
            storedValue: defaults.string(forKey: SidebarBackdropPreference.defaultsKey)
        )
        language = defaults.string(forKey: "language") ?? "en"
        let savedFontSize = defaults.double(forKey: "fontSize")
        let typographyVersion = defaults.integer(forKey: "chatTypographyVersion")
        if typographyVersion < 3 {
            // Version 3 restores the reference reading scale. The values 15,
            // 16, and 17 were defaults across earlier typography revisions;
            // other slider values remain explicit user choices.
            fontSize = savedFontSize == 0
                || savedFontSize == 15
                || savedFontSize == 16
                || savedFontSize == 17
                ? 17
                : savedFontSize
            defaults.set(fontSize, forKey: "fontSize")
            defaults.set(3, forKey: "chatTypographyVersion")
        } else {
            fontSize = savedFontSize == 0 ? 17 : savedFontSize
        }
        let savedMaxWidth = defaults.double(forKey: "maxChatWidth")
        let layoutWidthVersion = defaults.integer(forKey: "chatLayoutWidthVersion")
        if layoutWidthVersion < 1 {
            // TurboCode is a workbench: migrate the old article-like column to
            // a desktop width while keeping the preference adjustable.
            maxChatWidth = max(savedMaxWidth, 1440.0)
            defaults.set(maxChatWidth, forKey: "maxChatWidth")
            defaults.set(1, forKey: "chatLayoutWidthVersion")
        } else {
            maxChatWidth = savedMaxWidth == 0 ? 1440.0 : savedMaxWidth
        }
        // Absent means off: existing users also start without these buttons.
        projectTerminalEnabled = defaults.bool(forKey: Self.projectTerminalKey)
        experimentalPCCEnabled = defaults.bool(forKey: RemoteModelConfig.experimentalPCCKey)
        imageReaderEnabled = defaults.bool(forKey: ImageReaderPreferences.enabledKey)
        imageReaderEngine = defaults.string(forKey: ImageReaderPreferences.engineKey)
            .flatMap(ImageReaderEngine.init(rawValue:)) ?? .pcc
        editorialDeskEnabled = defaults.bool(forKey: Self.editorialDeskKey)
        // Absent means on, for existing users too.
        replyNotificationsEnabled = defaults.object(forKey: Self.replyNotificationsKey) as? Bool ?? true
        replyNotificationExcerptEnabled =
            defaults.object(forKey: Self.replyNotificationExcerptKey) as? Bool ?? true
        reloadAgentTuning()
        reloadRemoteModels()
        loadEditorialDeskCatalog()
        anchorSignalAssets.refreshStatus()
        // Do not read provider secrets while restoring general settings. The
        // Provider pane loads this value only when the user opens it.
    }

    /// Loads only credential state for the provider pane.
    ///
    /// The existing secret stays in the Keychain and is never copied into the
    /// observable settings model. The field is intentionally an entry field
    /// for replacing the secret, not a mirror of the stored credential.
    public func loadProviderCredentialsForSettings() {
        guard !isLoadingCredentials else { return }
        isLoadingCredentials = true
        let defaults = UserDefaults.standard
        if let legacy = defaults.string(forKey: "deepseekAPIKey"), !legacy.isEmpty {
            // Migrate the legacy value only when the user opens provider
            // settings; normal launch remains free of credential access.
            try? CredentialStore.set(legacy, for: "deepseek")
            defaults.removeObject(forKey: "deepseekAPIKey")
        }
        deepseekAPIKey = ""
        deepSeekCredentialConfigured = CredentialStore.contains(account: "deepseek")
        anthropicAPIKey = ""
        anthropicCredentialConfigured = CredentialStore.contains(
            account: Self.anthropicCredentialAccount
        )
        isLoadingCredentials = false
        credentialError = nil
    }

    public func reloadRemoteModels() {
        remoteModels = (try? TurboCodeConfig.shared.loadRemoteModels())
            .flatMap { $0.isEmpty ? nil : $0 }
            ?? RemoteModelConfig.defaults
        // PCC-RETIREMENT: remove this defensive filter with the legacy model
        // role once old settings files no longer need compatibility handling.
        remoteModels.removeAll { $0.isRetiredPCC }
    }

    func updateRemoteModelDisplayName(_ name: String, for id: String) throws {
        remoteModels = try TurboCodeConfig.shared.updateRemoteModelDisplayName(name, for: id)
    }

    // MARK: Anthropic model catalog

    /// Models the account can use, from the last successful refresh. Kept in
    /// memory only: `models.json` stores the chosen model, not the catalog.
    private(set) var anthropicModels: [AnthropicModelDescriptor] = []
    public private(set) var anthropicCatalogError: String?
    public private(set) var isRefreshingAnthropicModels = false

    /// The record the Providers picker edits. With several Anthropic records
    /// the first one is the built-in default; the others are edited by hand.
    public var anthropicModelRecord: RemoteModelConfig? {
        remoteModels.first { $0.provider == .anthropic }
    }

    /// Reloads the catalog with the stored key. The secret is read here, off
    /// the view, only because the user opened Providers or asked to refresh.
    ///
    /// When the record's model reports different reasoning capabilities than
    /// `models.json` holds (a record written before this existed, or a model
    /// whose levels changed), the record is brought in line, as llama-server
    /// levels are re-read from `/props`. Returns whether `models.json` changed,
    /// so the caller can reload the chat runtime.
    @discardableResult
    func refreshAnthropicModels() async -> Bool {
        guard let record = anthropicModelRecord,
              let key = record.credential.flatMap(CredentialStore.value(for:)),
              !key.isEmpty else {
            anthropicModels = []
            anthropicCatalogError = nil
            return false
        }
        isRefreshingAnthropicModels = true
        defer { isRefreshingAnthropicModels = false }
        do {
            anthropicModels = try await AnthropicModelCatalogClient(
                baseURL: record.url,
                apiKey: key
            ).fetchModels()
            anthropicCatalogError = nil
        } catch is CancellationError {
            return false
        } catch {
            anthropicCatalogError = error.localizedDescription
            return false
        }
        return syncAnthropicReasoning()
    }

    private func syncAnthropicReasoning() -> Bool {
        guard let record = anthropicModelRecord,
              let model = anthropicModels.first(where: { $0.id == record.modelName }) else { return false }
        let expected = model.reasoningConfiguration
        let current = record.reasoningConfiguration
        guard current.mode != expected.mode
                || current.serverEffortLevels != expected.serverEffortLevels
                || current.thinkingOffMode != expected.thinkingOffMode else { return false }
        do {
            remoteModels = try TurboCodeConfig.shared.updateRemoteModelName(
                record.modelName,
                displayName: record.name,
                reasoningConfiguration: expected,
                for: record.id
            )
            return true
        } catch {
            anthropicCatalogError = error.localizedDescription
            return false
        }
    }

    /// Writes the chosen model into the Anthropic record of `models.json`.
    /// Callers reload the chat runtime afterwards, as for a key change.
    func selectAnthropicModel(_ id: String) throws {
        guard let record = anthropicModelRecord,
              let model = anthropicModels.first(where: { $0.id == id }) else {
            throw SettingsStoreError.remoteModelUnavailable
        }
        remoteModels = try TurboCodeConfig.shared.updateRemoteModelName(
            model.id,
            displayName: model.displayName,
            reasoningConfiguration: model.reasoningConfiguration,
            for: record.id
        )
    }

    // MARK: DeepSeek model catalog

    /// Models the DeepSeek account lists, from the last successful refresh.
    /// In memory only, like the Anthropic catalog.
    private(set) var deepSeekModels: [DeepSeekModelDescriptor] = []
    public private(set) var deepSeekCatalogError: String?
    public private(set) var isRefreshingDeepSeekModels = false

    /// The record the DeepSeek picker edits: the first DeepSeek record, the
    /// built-in default; any other is edited by hand.
    public var deepSeekModelRecord: RemoteModelConfig? {
        remoteModels.first { $0.provider == .deepseek }
    }

    /// Reloads the list with the stored key, read only because the user
    /// opened Providers or asked to refresh. Unlike Anthropic, DeepSeek lists
    /// no capabilities, so the record's reasoning contract is never touched.
    func refreshDeepSeekModels() async {
        guard let record = deepSeekModelRecord,
              let key = record.credential.flatMap(CredentialStore.value(for:)),
              !key.isEmpty else {
            deepSeekModels = []
            deepSeekCatalogError = nil
            return
        }
        isRefreshingDeepSeekModels = true
        defer { isRefreshingDeepSeekModels = false }
        do {
            deepSeekModels = try await DeepSeekModelCatalogClient(
                baseURL: record.url,
                apiKey: key
            ).fetchModels()
            deepSeekCatalogError = nil
        } catch is CancellationError {
            return
        } catch {
            deepSeekCatalogError = error.localizedDescription
        }
    }

    /// Writes the chosen model into the DeepSeek record of `models.json`,
    /// keeping its window and reasoning settings. Callers reload the chat
    /// runtime afterwards, as for a key change.
    func selectDeepSeekModel(_ id: String) throws {
        guard let record = deepSeekModelRecord,
              let model = deepSeekModels.first(where: { $0.id == id }) else {
            throw SettingsStoreError.remoteModelUnavailable
        }
        remoteModels = try TurboCodeConfig.shared.updateRemoteModelName(
            model.id,
            displayName: model.displayName,
            for: record.id
        )
    }

    /// Window sizes the Anthropic section offers. 100,000 is listed because
    /// Haiku bills a prompt above it at a higher tier; autocompaction runs at
    /// a percentage of the chosen value, so it bounds every request's cost.
    nonisolated static let anthropicContextWindowSteps = [50_000, 100_000, 150_000, 200_000]

    /// The steps the model accepts, plus the saved value so a hand-written
    /// window stays visible instead of being silently replaced.
    nonisolated static func anthropicContextWindowChoices(
        current: Int,
        maxInputTokens: Int?
    ) -> [Int] {
        var choices = anthropicContextWindowSteps.filter { $0 <= (maxInputTokens ?? .max) }
        if !choices.contains(current) { choices.append(current) }
        return choices.sorted()
    }

    /// Writes the chosen window into the Anthropic record of `models.json`.
    /// Callers reload the chat runtime afterwards, as for a model change.
    func setAnthropicContextWindow(_ tokens: Int) throws {
        guard let record = anthropicModelRecord else {
            throw SettingsStoreError.remoteModelUnavailable
        }
        remoteModels = try TurboCodeConfig.shared.updateRemoteContextWindow(tokens, for: record.id)
    }

    /// Points the local model at a server chosen in Settings → Providers.
    /// Reloading immediately before the atomic write preserves hand edits
    /// made to `models.json` while Settings was open; only the connection
    /// fields of the local entry change (see `applyingLocalServer`).
    func updateLocalServer(
        baseURL: String,
        kind: LocalModelServerKind,
        modelID: String,
        contextWindow: Int
    ) throws {
        let persistedModels = try TurboCodeConfig.shared.loadRemoteModels()
        let updatedModels = OnboardingModelConfiguration.applyingLocalServer(
            baseURL: baseURL,
            kind: kind,
            modelID: modelID,
            contextWindow: contextWindow,
            to: persistedModels.isEmpty ? remoteModels : persistedModels
        )
        try TurboCodeConfig.shared.saveRemoteModels(updatedModels)
        remoteModels = updatedModels
    }

    /// Replaces only the reasoning request contract for one configured model.
    /// Reloading immediately before the atomic write preserves endpoint edits
    /// made directly in `models.json` while Settings was open.
    public func updateReasoningConfiguration(
        _ configuration: RemoteReasoningConfiguration,
        for modelID: String
    ) throws {
        let persistedModels = try TurboCodeConfig.shared.loadRemoteModels()
        var updatedModels = persistedModels.isEmpty ? remoteModels : persistedModels
        guard let index = updatedModels.firstIndex(where: { $0.id == modelID }) else {
            throw SettingsStoreError.remoteModelUnavailable
        }
        updatedModels[index].reasoningConfiguration = try configuration.validated()
        try TurboCodeConfig.shared.saveRemoteModels(updatedModels)
        remoteModels = updatedModels
    }

    public func isConfigured(_ model: RemoteModelConfig) -> Bool {
        guard let credential = model.credential else { return true }
        return CredentialStore.contains(account: credential)
    }

    public func reloadAgentTuning() {
        isLoadingAgentTuning = true
        defer { isLoadingAgentTuning = false }
        do {
            let loaded = try TurboCodeConfig.shared.loadAgentTuning()
            agentTuning = loaded
            agentTuningError = nil
        } catch {
            agentTuningError = error.localizedDescription
        }
    }

    public func saveToUserDefaults() {
        let defaults = UserDefaults.standard
        defaults.set(theme.rawValue, forKey: "theme")
        defaults.set(sidebarBackdrop.rawValue, forKey: SidebarBackdropPreference.defaultsKey)
        defaults.set(language, forKey: "language")
        defaults.set(fontSize, forKey: "fontSize")
        defaults.set(maxChatWidth, forKey: "maxChatWidth")
        defaults.set(projectTerminalEnabled, forKey: Self.projectTerminalKey)
        defaults.set(editorialDeskEnabled, forKey: Self.editorialDeskKey)
        defaults.set(replyNotificationsEnabled, forKey: Self.replyNotificationsKey)
        defaults.set(replyNotificationExcerptEnabled, forKey: Self.replyNotificationExcerptKey)
    }

    private func loadEditorialDeskCatalog() {
        isLoadingEditorialDeskCatalog = true
        defer { isLoadingEditorialDeskCatalog = false }

        guard let data = UserDefaults.standard.data(forKey: "editorialDeskCatalog"),
              let catalog = try? JSONDecoder().decode(
                  EditorialDeskCatalog.self,
                  from: data
              ) else {
            editorialDeskCatalog = .default
            saveEditorialDeskCatalog()
            return
        }
        if isLegacyEditorialMockCatalog(catalog) {
            editorialDeskCatalog = .default
            saveEditorialDeskCatalog()
        } else {
            let merged = catalogByAddingDefaults(to: catalog)
            editorialDeskCatalog = merged
            if merged != catalog {
                saveEditorialDeskCatalog()
            }
        }
    }

    /// Seeds newly shipped defaults without replacing or reordering entries
    /// that the user already configured in Settings.
    private func catalogByAddingDefaults(
        to catalog: EditorialDeskCatalog
    ) -> EditorialDeskCatalog {
        var merged = catalog
        for section in EditorialDeskCatalog.default.sections where !merged.sections.contains(where: {
            $0.name.caseInsensitiveCompare(section.name) == .orderedSame
        }) {
            merged.sections.append(section)
        }
        for type in EditorialDeskCatalog.default.types where !merged.types.contains(where: {
            $0.name.caseInsensitiveCompare(type.name) == .orderedSame
        }) {
            merged.types.append(type)
        }
        return merged
    }

    private func saveEditorialDeskCatalog() {
        guard let data = try? JSONEncoder().encode(editorialDeskCatalog) else { return }
        UserDefaults.standard.set(data, forKey: "editorialDeskCatalog")
    }

    private func isLegacyEditorialMockCatalog(_ catalog: EditorialDeskCatalog) -> Bool {
        guard catalog.sections.count == 1,
              catalog.types.count == 1,
              catalog.sections[0].name == "Politica",
              catalog.sections[0].systemImage == "building.columns",
              catalog.types[0].name == "Breaking",
              catalog.types[0].systemImage == "bolt.fill",
              catalog.types[0].colorHex.caseInsensitiveCompare("#FF3B30") == .orderedSame else {
            return false
        }
        return true
    }
}

private enum SettingsStoreError: LocalizedError {
    case remoteModelUnavailable

    var errorDescription: String? {
        switch self {
        case .remoteModelUnavailable:
            "The selected remote model is no longer available."
        }
    }
}

/// The surface behind the sidebar column.
///
/// `translucent` samples the desktop through the system sidebar material;
/// `solid` paints an opaque neutral surface for users who prefer a calm,
/// wallpaper-independent column. Translucent stays the default so existing
/// installations keep their appearance until the user chooses otherwise.
public enum SidebarBackdropPreference: String, Sendable, Hashable, CaseIterable {
    case translucent
    case solid

    nonisolated static let defaultsKey = "sidebarBackdrop"

    /// Decodes a persisted raw value. A missing or unknown value (first
    /// launch, or a preference written by a newer build) falls back to the
    /// default instead of failing.
    nonisolated init(storedValue: String?) {
        self = storedValue.flatMap(SidebarBackdropPreference.init(rawValue:)) ?? .translucent
    }
}

public enum ThemePreference: String, Sendable, Hashable, CaseIterable {
    case system
    case light
    case dark

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}
