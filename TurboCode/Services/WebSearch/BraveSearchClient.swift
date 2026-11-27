import Foundation

/// The monthly quota Brave reports in its `X-RateLimit-*` headers.
nonisolated struct BraveSearchQuota: Sendable, Equatable {
    /// Requests allowed per month; `nil` when the plan reports none (0).
    var monthlyLimit: Int?
    var monthlyRemaining: Int?
}

nonisolated enum BraveSearchError: Error, Equatable, LocalizedError {
    case missingKey
    case invalidKey
    case rateLimited(retryAfterSeconds: Int?)
    case http(status: Int, message: String)
    case invalidResponse
    case transport(String)

    var errorDescription: String? {
        switch self {
        case .missingKey:
            "No Brave Search key is saved."
        case .invalidKey:
            "Brave rejected the key."
        case .rateLimited(let seconds):
            seconds.map { "Brave's rate limit was reached; retry in \($0) s." }
                ?? "Brave's rate limit was reached."
        case .http(let status, let message):
            message.isEmpty ? "Brave returned HTTP \(status)." : "Brave returned HTTP \(status): \(message)"
        case .invalidResponse:
            "Brave returned a response TurboCode could not read."
        case .transport(let message):
            "Brave could not be reached: \(message)"
        }
    }
}

/// The part of Brave's LLM Context response TurboCode uses.
///
/// `poi` and `map` (local recall) are ignored: TurboCode sends no location
/// headers, so Brave does not produce them.
nonisolated struct BraveLLMContextResponse: Decodable, Sendable, Equatable {
    struct Grounding: Decodable, Sendable, Equatable {
        var generic: [Entry]?
    }

    struct Entry: Decodable, Sendable, Equatable {
        var url: String
        var title: String?
        /// Text chunks; Brave may also put JSON-serialized tables or code here.
        var snippets: [String]?
    }

    struct Source: Decodable, Sendable, Equatable {
        var title: String?
        var hostname: String?
        /// Four fixed positions: full date, YYYY-MM-DD, relative, ISO 8601.
        var age: [String]?
    }

    var grounding: Grounding?
    var sources: [String: Source]?
}

/// What one search returned.
nonisolated struct BraveSearchResult: Sendable, Equatable {
    var response: BraveLLMContextResponse
    var quota: BraveSearchQuota?
}

/// HTTP client for Brave Search's LLM Context API.
///
/// It talks to one fixed host and nothing else: the model supplies only the
/// query and two filters, never a URL. The key is read from the Keychain at
/// call time, sent only in the `X-Subscription-Token` header, and never
/// appears in a tool result, a log, or the Studio VM.
nonisolated struct BraveSearchClient: Sendable {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    static let endpoint = URL(string: "https://api.search.brave.com/res/v1/llm/context")!
    /// Brave's documented recommendation for this endpoint.
    static let timeout: TimeInterval = 30

    let token: @Sendable () -> String?
    let transport: Transport

    init(
        token: @escaping @Sendable () -> String?,
        transport: @escaping Transport = BraveSearchClient.urlSessionTransport
    ) {
        self.token = token
        self.transport = transport
    }

    /// Reads the saved key on each call, so a key changed in Settings applies
    /// to the next search without rebuilding the session.
    static let live = BraveSearchClient(
        token: { CredentialStore.value(for: WebSearchFeature.credentialAccount) }
    )

    /// Ephemeral: no cookies, cache, or credential storage on disk.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        return URLSession(configuration: configuration)
    }()

    static let urlSessionTransport: Transport = { request in
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw BraveSearchError.invalidResponse
        }
        return (data, http)
    }

    func search(_ query: WebSearchQuery) async throws -> BraveSearchResult {
        guard let key = token()?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else {
            throw BraveSearchError.missingKey
        }
        let request = try Self.request(for: query, key: key)
        let data: Data
        let http: HTTPURLResponse
        do {
            (data, http) = try await transport(request)
        } catch let error as BraveSearchError {
            throw error
        } catch {
            throw BraveSearchError.transport(error.localizedDescription)
        }
        return try Self.result(data: data, response: http)
    }

    /// POST keeps the query out of the URL, where proxies and logs keep it.
    static func request(for query: WebSearchQuery, key: String) throws -> URLRequest {
        var body: [String: Any] = [
            "q": query.query,
            "maximum_number_of_tokens": query.maximumTokens
        ]
        if let freshness = query.freshness { body["freshness"] = freshness }
        if let country = query.country { body["country"] = country }
        var request = URLRequest(url: endpoint, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(key, forHTTPHeaderField: "X-Subscription-Token")
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return request
    }

    /// Maps the HTTP status to a result or a typed error.
    static func result(data: Data, response: HTTPURLResponse) throws -> BraveSearchResult {
        let quota = quota(from: response)
        switch response.statusCode {
        case 200..<300:
            guard let decoded = try? JSONDecoder().decode(BraveLLMContextResponse.self, from: data) else {
                throw BraveSearchError.invalidResponse
            }
            return BraveSearchResult(response: decoded, quota: quota)
        case 401, 403:
            throw BraveSearchError.invalidKey
        case 429:
            throw BraveSearchError.rateLimited(
                retryAfterSeconds: headerValues(response, "X-RateLimit-Reset").first
            )
        default:
            // A short excerpt is enough to explain a plan or parameter error.
            // The body never contains the key: Brave does not echo headers.
            let message = String(decoding: data.prefix(300), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw BraveSearchError.http(status: response.statusCode, message: message)
        }
    }

    /// Reads the monthly window from `X-RateLimit-Limit` and `-Remaining`.
    ///
    /// Each header lists one value per window, per-second first; the second
    /// value is the monthly one. A limit of 0 means unlimited.
    static func quota(from response: HTTPURLResponse) -> BraveSearchQuota? {
        let limits = headerValues(response, "X-RateLimit-Limit")
        let remaining = headerValues(response, "X-RateLimit-Remaining")
        guard limits.count > 1 || remaining.count > 1 else { return nil }
        let limit = limits.count > 1 ? limits[1] : nil
        // Unlimited monthly window: there is no quota worth showing.
        if limit == 0 { return nil }
        return BraveSearchQuota(
            monthlyLimit: limit,
            monthlyRemaining: remaining.count > 1 ? remaining[1] : nil
        )
    }

    private static func headerValues(_ response: HTTPURLResponse, _ name: String) -> [Int] {
        (response.value(forHTTPHeaderField: name) ?? "")
            .split(separator: ",")
            .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
    }
}

nonisolated extension BraveSearchClient: WebSearchProvider {
    var providerName: String { "Brave Search" }

    /// Maps LLM Context grounding to the shared shape; Brave's extracted page
    /// chunks become the hit's snippets.
    func webResults(for query: WebSearchQuery) async throws -> [WebSearchHit] {
        let response = try await search(query).response
        return (response.grounding?.generic ?? []).map { entry in
            let source = response.sources?[entry.url]
            // Position 1 of `age` is YYYY-MM-DD.
            let date = source?.age.flatMap { $0.count > 1 && !$0[1].isEmpty ? $0[1] : nil }
            return WebSearchHit(
                url: entry.url,
                title: entry.title ?? source?.title ?? entry.url,
                snippets: entry.snippets ?? [],
                hostname: source?.hostname,
                date: date
            )
        }
    }
}
