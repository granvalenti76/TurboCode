import Foundation

/// The built-in Web Search switch, backed by a SearXNG instance the user
/// chose, Brave Search's LLM Context API, or both.
///
/// Unlike an MCP connector, web search reaches a remote host, so it cannot
/// live in `MCPConnectorCatalog`, whose endpoints are loopback by
/// construction. It borrows the connectors' per-session switch instead: the
/// identifier is stored in `Conversation.connectors` next to the MCP ids, as
/// `SystemPromptBuilderFeature` does, so no session schema change is needed.
///
/// Boundary (see PRODUCT.md): the tool runs on the Mac in both Coding and
/// Studio sessions. Only the model's query leaves the Mac, to Brave's fixed
/// host or to the SearXNG URL the user typed in Settings, never to one the
/// model chose. The Brave key stays in the Keychain and never enters the
/// Studio VM, and the switch is off in every new session because turning it
/// on is what lets content leave.
nonisolated enum WebSearchFeature {
    /// Stored in `Conversation.connectors`. Never reuse it for another feature.
    static let id = "web-search"
    /// Keychain account of the Brave Search subscription token.
    static let credentialAccount = "brave-search"
    static let displayName = "Web Search"
    static let systemImage = "globe"
    static let summary = "Search the web through SearXNG or Brave and read what the results say."

    /// UserDefaults keys. The instance URL is not a secret, so it is not in
    /// the Keychain; the switch keeps the URL when SearXNG is turned off.
    static let searxngEnabledKey = "webSearch.searxngEnabled"
    static let searxngURLKey = "webSearch.searxngURL"

    /// Whether a session with these stored identifiers receives `web_search`.
    /// Both session domains may use it; a provider must also be configured.
    static func isEnabled(ids: [String], isAvailable: Bool) -> Bool {
        isAvailable && ids.contains(id)
    }

    /// Whether any provider is configured: the switch appears only then.
    static var isAvailable: Bool {
        searxngClient() != nil || hasCredential
    }

    /// The SearXNG instance, when the user turned it on with a valid URL.
    static func searxngClient(defaults: UserDefaults = .standard) -> SearXNGClient? {
        guard defaults.bool(forKey: searxngEnabledKey),
              let instance = defaults.string(forKey: searxngURLKey) else { return nil }
        return SearXNGClient(instance: instance)
    }

    /// Providers in the order `web_search` tries them: SearXNG first because
    /// it is free, Brave after it, or alone, when a key is saved.
    static func providers(
        searxng: SearXNGClient? = searxngClient(),
        hasBraveKey: Bool = hasCredential,
        brave: BraveSearchClient = .live
    ) -> [any WebSearchProvider] {
        var providers: [any WebSearchProvider] = []
        if let searxng { providers.append(searxng) }
        if hasBraveKey { providers.append(brave) }
        return providers
    }

    /// Whether the user saved a key. Presence only: never loads the secret,
    /// so views and session construction can ask without Keychain prompts.
    static var hasCredential: Bool {
        CredentialStore.contains(account: credentialAccount)
    }

    /// The context budget asked of Brave for one search.
    ///
    /// Brave accepts 1024–32768 and defaults to 8192. One search should take
    /// about an eighth of the model's window, so a small local model is not
    /// flooded and a large one still gets Brave's tuned default at most.
    /// `nil` means the window is unknown (Apple's on-device model): use the
    /// minimum, which is the safe choice for its small window.
    static func tokenBudget(contextWindowTokens: Int?) -> Int {
        guard let window = contextWindowTokens, window > 0 else { return 1_024 }
        return min(max(window / 8, 1_024), 8_192)
    }
}
