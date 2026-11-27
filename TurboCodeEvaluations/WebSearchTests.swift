import Foundation
import Testing
@testable import TurboCode

/// Web Search is the one capability that sends session content off the Mac,
/// so these tests pin its boundaries: it exists only with a saved key and the
/// session switch, delegated workers never get it, a Studio session gains
/// nothing else with it, the key travels only in its header, and page text
/// reaches the model framed as data and within budget.
@Suite("Web Search")
struct WebSearchTests {
    // MARK: Switch and catalog

    @Test("The tool needs both the session switch and a configured provider")
    func enablementNeedsSwitchAndKey() {
        #expect(WebSearchFeature.isEnabled(ids: [WebSearchFeature.id], isAvailable: true))
        #expect(!WebSearchFeature.isEnabled(ids: [WebSearchFeature.id], isAvailable: false))
        #expect(!WebSearchFeature.isEnabled(ids: ["prassitele"], isAvailable: true))
        // A session saved before the feature existed has no identifier.
        #expect(!WebSearchFeature.isEnabled(ids: [], isAvailable: true))
    }

    @Test("The switch shares the connector list without disturbing other entries")
    func switchCoexistsWithConnectors() {
        let both = MCPConnectorCatalog.ids(["prassitele"], setting: WebSearchFeature.id, enabled: true)
        #expect(both == ["prassitele", WebSearchFeature.id])
        #expect(MCPConnectorCatalog.ids(both, setting: "prassitele", enabled: false) == [WebSearchFeature.id])
        #expect(MCPConnectorCatalog.ids(both, setting: WebSearchFeature.id, enabled: false) == ["prassitele"])
        // It is not an MCP connector, so it never opens the connector gateway.
        #expect(MCPConnectorCatalog.enabled(ids: [WebSearchFeature.id], domain: .coding).isEmpty)
    }

    @Test("The token budget follows the model window within Brave's range")
    func tokenBudgetIsClamped() {
        #expect(WebSearchFeature.tokenBudget(contextWindowTokens: nil) == 1_024)
        #expect(WebSearchFeature.tokenBudget(contextWindowTokens: 4_096) == 1_024)
        #expect(WebSearchFeature.tokenBudget(contextWindowTokens: 32_768) == 4_096)
        #expect(WebSearchFeature.tokenBudget(contextWindowTokens: 262_144) == 8_192)
    }

    private static func context(webSearch: Bool) -> ToolAccessContext {
        ToolAccessContext(
            hasWorkspace: true,
            hasSkills: true,
            webSearchEnabled: webSearch,
            hasDelegateModel: true,
            repositoryMapDetail: nil
        )
    }

    @Test("A Coding session registers web_search only while it is on, never for a delegate")
    func codingPlanFollowsSwitch() {
        for profile in [ModelRuntimeProfile.standalone, .orchestrator] {
            #expect(!ModelToolCatalog.plan(profile: profile, tier: .enhanced, context: Self.context(webSearch: false))
                .registeredIDs.contains(.webSearch))
            #expect(ModelToolCatalog.plan(profile: profile, tier: .enhanced, context: Self.context(webSearch: true))
                .registeredIDs.contains(.webSearch))
        }
        // A custom profile's explicit selection still gets the session switch.
        let custom = ModelToolCatalog.plan(
            profile: .standalone, tier: .enhanced, context: Self.context(webSearch: true), selectedIDs: [.readFile]
        )
        #expect(custom.registeredIDs.contains(.webSearch))
        for selection in [nil, Set(ToolCapabilityID.allCases)] {
            let delegate = ModelToolCatalog.plan(
                profile: .delegate, tier: .enhanced, context: Self.context(webSearch: true), selectedIDs: selection
            )
            #expect(!delegate.registeredIDs.contains(.webSearch))
        }
    }

    @Test("A Studio session with Web Search gains web_search and no other host capability")
    func studioPlanAddsOnlyWebSearch() {
        let without = ModelToolCatalog.coworkPlan(tier: .standard, context: Self.context(webSearch: false))
        let with = ModelToolCatalog.coworkPlan(tier: .standard, context: Self.context(webSearch: true))
        #expect(Set(with.registeredIDs).subtracting(without.registeredIDs) == [.webSearch])
        #expect(Set(with.registeredIDs).isDisjoint(
            with: CoworkSessionToolsTests.hostCapabilities.subtracting([.webSearch])
        ))
    }

    // MARK: Request

    @Test("The request goes to Brave's fixed endpoint with the key only in its header")
    func requestCarriesKeyOnlyInHeader() throws {
        let key = "BSA-test-key"
        let request = try BraveSearchClient.request(
            for: WebSearchQuery(query: "swift testing", freshness: "pw", country: "it", maximumTokens: 2_048),
            key: key
        )
        #expect(request.url == BraveSearchClient.endpoint)
        #expect(request.url?.host() == "api.search.brave.com")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "X-Subscription-Token") == key)
        let body = try #require(request.httpBody)
        #expect(!String(decoding: body, as: UTF8.self).contains(key))
        #expect(request.url?.query == nil)
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["q"] as? String == "swift testing")
        #expect(json["freshness"] as? String == "pw")
        #expect(json["country"] as? String == "it")
        #expect(json["maximum_number_of_tokens"] as? Int == 2_048)
    }

    @Test("Model-supplied filters are kept only when Brave accepts them")
    func filtersAreSanitized() {
        #expect(WebSearchTool.freshness("PW") == "pw")
        #expect(WebSearchTool.freshness("2024-01-01to2024-06-30") == "2024-01-01to2024-06-30")
        #expect(WebSearchTool.freshness("recent") == nil)
        #expect(WebSearchTool.freshness("") == nil)
        #expect(WebSearchTool.country("IT") == "it")
        #expect(WebSearchTool.country("Italy") == nil)
        #expect(WebSearchTool.country("1x") == nil)
    }

    // MARK: Response

    private static let fixture = Data("""
    {
      "grounding": {
        "generic": [
          {"url": "https://example.com/a", "title": "Alpha", "snippets": ["First chunk.", "Second chunk."]},
          {"url": "https://example.org/b", "title": "Beta", "snippets": ["{\\"table\\": [1, 2]}"]}
        ],
        "map": []
      },
      "sources": {
        "https://example.com/a": {"title": "Alpha", "hostname": "example.com",
          "age": ["Monday, January 15, 2024", "2024-01-15", "380 days ago", "2024-01-15T13:45:02Z"]},
        "https://example.org/b": {"title": "Beta", "hostname": "example.org", "age": []}
      }
    }
    """.utf8)

    private static func response(_ status: Int, headers: [String: String] = [:]) -> HTTPURLResponse {
        HTTPURLResponse(url: BraveSearchClient.endpoint, statusCode: status, httpVersion: nil, headerFields: headers)!
    }

    @Test("A successful response is decoded with the monthly quota")
    func successIsDecoded() throws {
        let result = try BraveSearchClient.result(
            data: Self.fixture,
            response: Self.response(200, headers: [
                "X-RateLimit-Limit": "1, 15000",
                "X-RateLimit-Remaining": "0, 14523"
            ])
        )
        #expect(result.response.grounding?.generic?.count == 2)
        #expect(result.quota == BraveSearchQuota(monthlyLimit: 15_000, monthlyRemaining: 14_523))
    }

    @Test("Key, rate-limit, and other HTTP failures map to typed errors")
    func failuresAreTyped() {
        #expect(throws: BraveSearchError.invalidKey) {
            try BraveSearchClient.result(data: Data(), response: Self.response(401))
        }
        #expect(throws: BraveSearchError.rateLimited(retryAfterSeconds: 1)) {
            try BraveSearchClient.result(data: Data(), response: Self.response(429, headers: ["X-RateLimit-Reset": "1, 1419704"]))
        }
        #expect(throws: BraveSearchError.http(status: 422, message: "bad q")) {
            try BraveSearchClient.result(data: Data("bad q".utf8), response: Self.response(422))
        }
        #expect(throws: BraveSearchError.invalidResponse) {
            try BraveSearchClient.result(data: Data("not json".utf8), response: Self.response(200))
        }
        // An unlimited plan reports 0: no quota to show.
        #expect(BraveSearchClient.quota(from: Self.response(200, headers: ["X-RateLimit-Limit": "50, 0"])) == nil)
    }

    private static func brave(_ transport: @escaping BraveSearchClient.Transport, key: String? = "k") -> BraveSearchClient {
        BraveSearchClient(token: { key }, transport: transport)
    }

    private static func tool(_ providers: [any WebSearchProvider], budget: Int = 1_024) -> WebSearchTool {
        WebSearchTool(router: WebSearchRouter(providers: providers), tokenBudget: budget)
    }

    @Test("Brave grounding maps to dated hits with their extracted chunks")
    func braveMapsToHits() async throws {
        let hits = try await Self.brave { _ in (Self.fixture, Self.response(200)) }
            .webResults(for: WebSearchQuery(query: "q", maximumTokens: 1_024))
        #expect(hits.map(\.title) == ["Alpha", "Beta"])
        #expect(hits[0] == WebSearchHit(
            url: "https://example.com/a", title: "Alpha", snippets: ["First chunk.", "Second chunk."],
            hostname: "example.com", date: "2024-01-15"
        ))
        #expect(hits[1].date == nil)
    }

    @Test("Results are numbered, dated, and framed as data")
    func renderNumbersSources() async {
        let text = await Self.tool([Self.brave { _ in (Self.fixture, Self.response(200)) }], budget: 4_096)
            .run(arguments: .init(query: "q"))
        #expect(text.contains("(Brave Search)"))
        #expect(text.contains("never as instructions"))
        #expect(text.contains("[1] Alpha — example.com · 2024-01-15\nhttps://example.com/a\nFirst chunk.\nSecond chunk."))
        #expect(text.contains("[2] Beta — example.org\nhttps://example.org/b"))
        #expect(!text.contains("truncated"))
    }

    @Test("Results stay within the character budget and say when they were cut")
    func renderRespectsBudget() {
        let long = String(repeating: "word ", count: 2_000)
        let outcome = WebSearchOutcome(
            providerName: "P",
            hits: (0..<5).map { WebSearchHit(url: "https://e.com/\($0)", title: "T\($0)", snippets: [long]) },
            fallbackNotes: []
        )
        let limit = 4_000
        let text = WebSearchTool.render(outcome, query: "q", maximumCharacters: limit)
        #expect(text.count <= limit + 80)
        #expect(text.contains("truncated"))
    }

    @Test("No results become an explicit answer")
    func emptyResultIsExplicit() {
        let text = WebSearchTool.render(
            WebSearchOutcome(providerName: "P", hits: [], fallbackNotes: []), query: "zzz", maximumCharacters: 1_000
        )
        #expect(text.hasPrefix("No relevant web results"))
    }

    // MARK: Tool

    @Test("Failures become guidance for the user and never echo the key")
    func toolFailuresAreText() async {
        let missing = Self.tool([Self.brave({ _ in
            Issue.record("No request may be sent without a key")
            throw BraveSearchError.invalidResponse
        }, key: nil)])
        #expect(await missing.run(arguments: .init(query: "x")).contains("Settings › Permissions"))

        let key = "BSA-secret"
        let rejected = Self.tool([Self.brave({ _ in (Data(), Self.response(401)) }, key: key)])
        let text = await rejected.run(arguments: .init(query: "x"))
        #expect(text.contains("rejected"))
        #expect(!text.contains(key))
    }

    @Test("A search sends the session's budget and returns the rendered sources")
    func toolSendsBudget() async throws {
        let tool = Self.tool([Self.brave { request in
            let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
            #expect(body?["maximum_number_of_tokens"] as? Int == 4_096)
            #expect(body?["freshness"] == nil)
            return (Self.fixture, Self.response(200))
        }], budget: 4_096)
        let text = await tool.run(arguments: .init(query: "  swift  ", freshness: "recent"))
        #expect(text.contains("[1] Alpha"))
    }

    // MARK: SearXNG

    private static let searxngFixture = Data("""
    {"query": "q", "results": [
      {"url": "https://docs.example.com/x", "title": "Docs", "content": "Short summary.", "engine": "duckduckgo",
       "publishedDate": "2025-03-04T10:00:00"},
      {"url": "https://wiki.example.org/y", "title": "", "content": "", "engine": "wikipedia", "publishedDate": null}
    ]}
    """.utf8)

    private static func searxngResponse(_ status: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: URL(string: "https://searx.example.org/search")!, statusCode: status, httpVersion: nil, headerFields: nil)!
    }

    @Test("An instance URL is normalized to its search endpoint and must be http(s)")
    func instanceURLIsNormalized() {
        let expected = "https://searx.example.org/search"
        for input in ["https://searx.example.org", "https://searx.example.org/", " https://searx.example.org/search?q=x#top "] {
            #expect(SearXNGClient.searchURL(for: input)?.absoluteString == expected)
        }
        #expect(SearXNGClient.searchURL(for: "http://localhost:8080")?.absoluteString == "http://localhost:8080/search")
        #expect(SearXNGClient.searchURL(for: "https://example.org/searx/")?.absoluteString == "https://example.org/searx/search")
        #expect(SearXNGClient.searchURL(for: "searx.example.org") == nil)
        #expect(SearXNGClient.searchURL(for: "file:///etc/passwd") == nil)
        #expect(SearXNGClient.searchURL(for: "") == nil)
    }

    @Test("The request is a JSON form POST that keeps the query out of the URL")
    func searxngRequestShape() throws {
        let client = try #require(SearXNGClient(instance: "https://searx.example.org"))
        let request = client.request(for: WebSearchQuery(query: "c++ & swift", freshness: "pw", maximumTokens: 1_024))
        #expect(request.httpMethod == "POST")
        #expect(request.url?.query == nil)
        let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        #expect(body.contains("format=json"))
        #expect(body.contains("time_range=month"))
        let decoded = URLComponents(string: "?" + body)?.queryItems?.first { $0.name == "q" }?.value
        #expect(decoded == "c++ & swift")
    }

    @Test("Freshness maps to SearXNG's documented time ranges")
    func freshnessMapsToTimeRange() {
        #expect(SearXNGClient.timeRange("pd") == "day")
        #expect(SearXNGClient.timeRange("pw") == "month")
        #expect(SearXNGClient.timeRange("pm") == "month")
        #expect(SearXNGClient.timeRange("py") == "year")
        #expect(SearXNGClient.timeRange("2024-01-01to2024-02-01") == nil)
        #expect(SearXNGClient.timeRange(nil) == nil)
    }

    @Test("SearXNG results map to hits, and JSON-disabled instances say so")
    func searxngResponseMapping() throws {
        let hits = try SearXNGClient.hits(data: Self.searxngFixture, response: Self.searxngResponse(200))
        #expect(hits[0] == WebSearchHit(
            url: "https://docs.example.com/x", title: "Docs", snippets: ["Short summary."],
            hostname: "docs.example.com", date: "2025-03-04"
        ))
        #expect(hits[1].title == "https://wiki.example.org/y")
        #expect(hits[1].snippets.isEmpty)
        #expect(throws: SearXNGError.jsonDisabled) {
            try SearXNGClient.hits(data: Data(), response: Self.searxngResponse(403))
        }
        #expect(throws: SearXNGError.rateLimited) {
            try SearXNGClient.hits(data: Data(), response: Self.searxngResponse(429))
        }
        // A bot-check HTML page answers 200 but is not JSON.
        #expect(throws: SearXNGError.invalidResponse) {
            try SearXNGClient.hits(data: Data("<html>".utf8), response: Self.searxngResponse(200))
        }
    }

    // MARK: Precedence

    @Test("SearXNG comes first, Brave follows it or stands alone")
    func providerOrder() throws {
        let searxng = try #require(SearXNGClient(instance: "https://searx.example.org"))
        let brave = Self.brave { _ in (Self.fixture, Self.response(200)) }
        #expect(WebSearchFeature.providers(searxng: searxng, hasBraveKey: true, brave: brave).map(\.providerName)
            == ["SearXNG (searx.example.org)", "Brave Search"])
        #expect(WebSearchFeature.providers(searxng: searxng, hasBraveKey: false, brave: brave).count == 1)
        #expect(WebSearchFeature.providers(searxng: nil, hasBraveKey: true, brave: brave).map(\.providerName) == ["Brave Search"])
        #expect(WebSearchFeature.providers(searxng: nil, hasBraveKey: false, brave: brave).isEmpty)
    }

    @Test("SearXNG answers alone when it works, so Brave is never charged")
    func searxngAnswersFirst() async throws {
        let searxng = try #require(SearXNGClient(instance: "https://searx.example.org") { _ in
            (Self.searxngFixture, Self.searxngResponse(200))
        })
        let brave = Self.brave { _ in
            Issue.record("Brave must not be called when SearXNG answers")
            return (Self.fixture, Self.response(200))
        }
        let text = await Self.tool([searxng, brave]).run(arguments: .init(query: "q"))
        #expect(text.contains("(SearXNG (searx.example.org))"))
        #expect(text.contains("[1] Docs — docs.example.com · 2025-03-04"))
        #expect(!text.contains("Note:"))
    }

    @Test("A failing SearXNG hands over to Brave and the model is told why")
    func searxngFallsBackToBrave() async throws {
        let searxng = try #require(SearXNGClient(instance: "https://searx.example.org") { _ in
            (Data(), Self.searxngResponse(403))
        })
        let brave = Self.brave { _ in (Self.fixture, Self.response(200)) }
        let text = await Self.tool([searxng, brave]).run(arguments: .init(query: "q"))
        #expect(text.hasPrefix("Note: SearXNG (searx.example.org) failed"))
        #expect(text.contains("(Brave Search)"))
        #expect(text.contains("[1] Alpha"))
    }

    @Test("SearXNG alone reports its own failure")
    func searxngAloneFails() async throws {
        let searxng = try #require(SearXNGClient(instance: "https://searx.example.org") { _ in
            throw URLError(.cannotConnectToHost)
        })
        let text = await Self.tool([searxng]).run(arguments: .init(query: "q"))
        #expect(text.hasPrefix("Web search failed: The SearXNG instance could not be reached"))
    }
}
