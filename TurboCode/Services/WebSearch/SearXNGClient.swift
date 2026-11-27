import Foundation

nonisolated enum SearXNGError: Error, Equatable, LocalizedError {
    case jsonDisabled
    case rateLimited
    case http(status: Int)
    case invalidResponse
    case transport(String)

    var errorDescription: String? {
        switch self {
        case .jsonDisabled:
            "The SearXNG instance does not allow JSON results (format json is not enabled in its settings.yml)."
        case .rateLimited:
            "The SearXNG instance is rate limiting requests."
        case .http(let status):
            "The SearXNG instance returned HTTP \(status)."
        case .invalidResponse:
            "The SearXNG instance returned a page TurboCode could not read, often a bot check."
        case .transport(let message):
            "The SearXNG instance could not be reached: \(message)"
        }
    }
}

/// The part of a SearXNG JSON response TurboCode uses.
nonisolated struct SearXNGResponse: Decodable, Sendable, Equatable {
    struct Result: Decodable, Sendable, Equatable {
        var url: String
        var title: String?
        var content: String?
        /// ISO 8601 when the engine knows it; often missing or null.
        var publishedDate: String?
    }

    var results: [Result]
}

/// HTTP client for a SearXNG instance's Search API.
///
/// The instance URL is the user's choice in Settings, never the model's: a
/// local instance, their own server, or one picked from the public directory.
/// No key exists, so nothing secret is sent. SearXNG returns short engine
/// summaries, not page text, which is why its results are smaller than
/// Brave's for the same budget.
nonisolated struct SearXNGClient: WebSearchProvider {
    typealias Transport = BraveSearchClient.Transport

    /// Results kept per search. SearXNG merges many engines; past ten the
    /// summaries repeat and only spend the model's context.
    static let maximumResults = 10

    let searchURL: URL
    let transport: Transport

    /// `nil` when `instance` is not an http(s) URL with a host.
    init?(instance: String, transport: @escaping Transport = BraveSearchClient.urlSessionTransport) {
        guard let url = Self.searchURL(for: instance) else { return nil }
        self.searchURL = url
        self.transport = transport
    }

    var providerName: String { "SearXNG (\(searchURL.host() ?? "instance"))" }

    /// Accepts the instance root with or without a trailing `/search`, as the
    /// public directory and the user's browser show it, and drops any query.
    static func searchURL(for instance: String) -> URL? {
        let trimmed = instance.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = components.host, !host.isEmpty else { return nil }
        components.query = nil
        components.fragment = nil
        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        if path.hasSuffix("/search") { path.removeLast("/search".count) }
        components.path = path + "/search"
        return components.url
    }

    func webResults(for query: WebSearchQuery) async throws -> [WebSearchHit] {
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport(request(for: query))
        } catch let error as SearXNGError {
            throw error
        } catch {
            throw SearXNGError.transport(error.localizedDescription)
        }
        return try Self.hits(data: data, response: response)
    }

    /// POST form, as the API documents, so the query stays out of the URL.
    func request(for query: WebSearchQuery) -> URLRequest {
        var fields = [("q", query.query), ("format", "json")]
        if let range = Self.timeRange(query.freshness) {
            fields.append(("time_range", range))
        }
        var request = URLRequest(url: searchURL, timeoutInterval: BraveSearchClient.timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(Self.formBody(fields).utf8)
        return request
    }

    /// Strict form encoding: only unreserved characters stay literal, so a
    /// query containing `&`, `=`, or `+` reaches SearXNG unchanged.
    static func formBody(_ fields: [(String, String)]) -> String {
        // ASCII only: `.alphanumerics` would leave accented letters raw.
        let allowed = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
        )
        return fields.map { name, value in
            "\(name)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")"
        }.joined(separator: "&")
    }

    /// SearXNG documents `day`, `month`, and `year`. A week has no exact
    /// match, so it widens to a month rather than narrowing to a day.
    /// Custom date ranges are not supported and are dropped.
    static func timeRange(_ freshness: String?) -> String? {
        switch freshness {
        case "pd": "day"
        case "pw", "pm": "month"
        case "py": "year"
        default: nil
        }
    }

    static func hits(data: Data, response: HTTPURLResponse) throws -> [WebSearchHit] {
        switch response.statusCode {
        case 200..<300:
            guard let decoded = try? JSONDecoder().decode(SearXNGResponse.self, from: data) else {
                throw SearXNGError.invalidResponse
            }
            return decoded.results.prefix(maximumResults).map { result in
                WebSearchHit(
                    url: result.url,
                    title: result.title.flatMap { $0.isEmpty ? nil : $0 } ?? result.url,
                    snippets: result.content.map { [$0] }?.filter { !$0.isEmpty } ?? [],
                    hostname: URL(string: result.url)?.host(),
                    date: result.publishedDate.flatMap { $0.count >= 10 ? String($0.prefix(10)) : nil }
                )
            }
        case 403:
            throw SearXNGError.jsonDisabled
        case 429:
            throw SearXNGError.rateLimited
        default:
            throw SearXNGError.http(status: response.statusCode)
        }
    }
}
