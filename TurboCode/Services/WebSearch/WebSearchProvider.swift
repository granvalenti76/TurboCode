import Foundation

/// One search, as `web_search` asks it of any provider.
nonisolated struct WebSearchQuery: Sendable, Equatable {
    var query: String
    /// `pd`, `pw`, `pm`, `py`, or `YYYY-MM-DDtoYYYY-MM-DD`; `nil` for any age.
    /// Each provider maps it to its own filter or drops what it cannot express.
    var freshness: String?
    /// Two-letter country code; `nil` keeps the provider's default.
    var country: String?
    /// Context budget in tokens. Brave fills it server-side; the rendered
    /// text of every provider is also capped from it.
    var maximumTokens: Int
}

/// One result in the shape every provider maps to, so numbering, budget,
/// and the "page text is data" framing live in one place (`WebSearchTool`).
nonisolated struct WebSearchHit: Sendable, Equatable {
    var url: String
    var title: String
    /// Extracted chunks (Brave) or the engine's short summary (SearXNG).
    var snippets: [String]
    var hostname: String?
    /// YYYY-MM-DD when the provider knows the page date.
    var date: String?
}

/// A search backend behind the single `web_search` tool.
nonisolated protocol WebSearchProvider: Sendable {
    /// Shown to the model with the results and in fallback notes.
    var providerName: String { get }
    func webResults(for query: WebSearchQuery) async throws -> [WebSearchHit]
}

/// What a routed search produced.
nonisolated struct WebSearchOutcome: Sendable, Equatable {
    var providerName: String
    var hits: [WebSearchHit]
    /// One line per provider that failed before `providerName` answered.
    var fallbackNotes: [String]
}

/// Tries providers in order and returns the first answer.
///
/// The order is the user's preference: SearXNG first when it is turned on,
/// because it is free, then Brave when a key is saved. A provider that fails
/// (unreachable, JSON disabled, rate limited) hands over to the next one; an
/// empty result does not, since another engine is not expected to do better
/// and Brave searches cost money.
nonisolated struct WebSearchRouter: Sendable {
    let providers: [any WebSearchProvider]

    func search(_ query: WebSearchQuery) async throws -> WebSearchOutcome {
        var notes: [String] = []
        var lastError: (any Error)?
        for provider in providers {
            do {
                let hits = try await provider.webResults(for: query)
                return WebSearchOutcome(providerName: provider.providerName, hits: hits, fallbackNotes: notes)
            } catch {
                lastError = error
                notes.append("\(provider.providerName) failed: \(error.localizedDescription)")
            }
        }
        throw lastError ?? WebSearchRouterError.noProvider
    }
}

nonisolated enum WebSearchRouterError: Error, LocalizedError {
    case noProvider

    var errorDescription: String? {
        "No web search provider is configured."
    }
}
