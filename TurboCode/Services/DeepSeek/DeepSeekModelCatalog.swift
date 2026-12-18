import Foundation

/// One model DeepSeek's `GET /models` lists for the account. The endpoint
/// returns ids only, with no display name, window or capabilities, so the
/// name is derived from the id and nothing else is read from it.
nonisolated struct DeepSeekModelDescriptor: Decodable, Identifiable, Hashable, Sendable {
    let id: String

    /// "deepseek-v4-flash" reads as "DeepSeek V4 Flash", the form the
    /// built-in record already uses in menus.
    var displayName: String {
        id.split(separator: "-").map { part in
            switch part.lowercased() {
            case "deepseek": "DeepSeek"
            case let word where word.first == "v" && word.dropFirst().allSatisfy(\.isNumber):
                word.uppercased()
            default: part.prefix(1).uppercased() + part.dropFirst()
            }
        }.joined(separator: " ")
    }
}

/// Reads DeepSeek's model list with the account key. Kept apart from the
/// Anthropic catalog on purpose: each provider has its own endpoint, headers
/// and payload, and neither should bend to fit the other.
nonisolated struct DeepSeekModelCatalogClient: Sendable {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    let baseURL: String
    let apiKey: String
    let transport: Transport

    init(
        baseURL: String,
        apiKey: String,
        transport: @escaping Transport = { try await URLSession.shared.data(for: $0) }
    ) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.transport = transport
    }

    /// `models` under the record's URL, which may or may not end in `/v1`:
    /// DeepSeek serves the same API at both.
    static func modelsURL(baseURL: String) -> URL? {
        var trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard let base = URL(string: trimmed), base.scheme != nil else { return nil }
        return base.appendingPathComponent("models")
    }

    /// The list arrives in one response; DeepSeek does not page it.
    func fetchModels() async throws -> [DeepSeekModelDescriptor] {
        guard let url = Self.modelsURL(baseURL: baseURL) else {
            throw DeepSeekCatalogError.invalidURL(baseURL)
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await transport(request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw DeepSeekCatalogError.http(
                status: http.statusCode,
                message: (try? JSONDecoder().decode(ErrorBody.self, from: data))?.error.message
            )
        }
        return try JSONDecoder().decode(Page.self, from: data).data
    }

    private struct Page: Decodable {
        let data: [DeepSeekModelDescriptor]
    }

    private struct ErrorBody: Decodable {
        struct Detail: Decodable { let message: String? }
        let error: Detail
    }
}

nonisolated enum DeepSeekCatalogError: LocalizedError, Equatable {
    case invalidURL(String)
    case http(status: Int, message: String?)

    var errorDescription: String? {
        switch self {
        case .invalidURL(let value):
            "Invalid DeepSeek URL in models.json: \(value)"
        case .http(401, _):
            "DeepSeek rejected the API key."
        case .http(let status, let message):
            "DeepSeek answered \(status)" + (message.map { ": \($0)" } ?? ".")
        }
    }
}
