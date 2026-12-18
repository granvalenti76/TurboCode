import Foundation

/// Wire constants shared by every request TurboCode sends to Anthropic.
nonisolated enum AnthropicAPI {
    /// The `anthropic-version` header. `2026-10-21` rejects `temperature`,
    /// `top_p` and `top_k` on Messages requests, so the Messages client must
    /// never forward the sampling values stored in `models.json`. The Models
    /// endpoint behaves the same on every version.
    static let version = "2026-10-21"
    /// Beta that allows `thinking.block_binding` on Messages requests.
    static let thinkingBindingBeta = "thinking-binding-controls-2026-08-01"

    /// Resolves an endpoint against the record's `url`, accepting both the
    /// bare host and a URL that already ends in `/v1`.
    static func endpoint(_ path: String, baseURL: String) -> URL? {
        var base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        if base.hasSuffix("/v1") { base.removeLast(3) }
        return URL(string: base + "/v1/" + path)
    }
}

/// One entry of `GET /v1/models`, reduced to what model selection needs.
///
/// Capabilities come from the API, never from the model name: the effort
/// levels a model accepts are read from `capabilities.effort`, so a new model
/// needs no table update in the app.
nonisolated struct AnthropicModelDescriptor: Decodable, Sendable, Hashable, Identifiable {
    let id: String
    let displayName: String
    let maxInputTokens: Int?
    let maxOutputTokens: Int?
    /// Supported `output_config.effort` values, weakest first.
    let effortLevels: [String]
    let supportsAdaptiveThinking: Bool
    let supportsImageInput: Bool
    /// Keys under `capabilities.thinking.types` marked supported, such as
    /// `adaptive`; read to decide how, or whether, Off can be sent.
    let thinkingTypes: [String]

    /// The levels the API documents, in increasing order. Unknown levels a
    /// later model declares are kept after these, so they stay selectable.
    static let knownEffortOrder = ["low", "medium", "high", "xhigh", "max"]

    private enum CodingKeys: String, CodingKey {
        case id
        case displayName = "display_name"
        case maxInputTokens = "max_input_tokens"
        case maxOutputTokens = "max_tokens"
        case capabilities
    }

    init(
        id: String,
        displayName: String,
        maxInputTokens: Int? = nil,
        maxOutputTokens: Int? = nil,
        effortLevels: [String] = [],
        supportsAdaptiveThinking: Bool = false,
        supportsImageInput: Bool = false,
        thinkingTypes: [String] = []
    ) {
        self.id = id
        self.displayName = displayName
        self.maxInputTokens = maxInputTokens
        self.maxOutputTokens = maxOutputTokens
        self.effortLevels = effortLevels
        self.supportsAdaptiveThinking = supportsAdaptiveThinking
        self.supportsImageInput = supportsImageInput
        self.thinkingTypes = thinkingTypes
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        displayName = try values.decodeIfPresent(String.self, forKey: .displayName) ?? id
        maxInputTokens = try values.decodeIfPresent(Int.self, forKey: .maxInputTokens)
        maxOutputTokens = try values.decodeIfPresent(Int.self, forKey: .maxOutputTokens)
        // The capability tree is open-ended and grows with new features.
        // Decoding it loosely keeps one unexpected branch from hiding the
        // whole catalog; a missing leaf reads as unsupported.
        let capabilities = try values.decodeIfPresent(JSONValue.self, forKey: .capabilities)
        supportsAdaptiveThinking = capabilities?["thinking"]?["types"]?["adaptive"]?.isSupported ?? false
        supportsImageInput = capabilities?["image_input"]?.isSupported ?? false
        let types = capabilities?["thinking"]?["types"]
        thinkingTypes = (types?.objectKeys ?? []).filter { types?[$0]?.isSupported == true }.sorted()
        let declared = capabilities?["effort"]?.objectKeys.filter {
            capabilities?["effort"]?[$0]?.isSupported == true
        } ?? []
        effortLevels = Self.knownEffortOrder.filter(declared.contains)
            + declared.filter { !Self.knownEffortOrder.contains($0) }.sorted()
    }
}

extension AnthropicModelDescriptor {
    /// The reasoning contract a record of this model gets in `models.json`.
    ///
    /// Effort levels go through the same `requestEffortLevel` path that
    /// llama-server's `/props` levels use, so the composer lists them as the
    /// API spells them. Off is offered only when the catalog says how to send
    /// it; a model that reports neither type keeps Off hidden rather than
    /// risking a rejected request.
    var reasoningConfiguration: RemoteReasoningConfiguration {
        let offMode: RemoteThinkingOffMode =
            thinkingTypes.contains("disabled") ? .disabled
            : thinkingTypes.contains(RemoteThinkingOffMode.betweenTools.rawValue) ? .betweenTools
            : .unavailable
        // `validated()` requires a product-mapped level in this mode; a model
        // without one (no effort control) stays server-managed.
        let levels = RemoteReasoningConfiguration(
            mode: .requestEffortLevel,
            serverEffortLevels: effortLevels,
            thinkingOffMode: offMode
        )
        return levels.supportedEfforts.isEmpty
            ? RemoteReasoningConfiguration(thinkingOffMode: offMode)
            : levels
    }
}

/// Reads the account's model list from `GET /v1/models`.
///
/// The key is passed in by the caller for one refresh and is not retained.
/// The transport is injectable so tests never reach the network.
nonisolated struct AnthropicModelCatalogClient: Sendable {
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

    /// Fetches every page, newest models first as the API orders them.
    func fetchModels() async throws -> [AnthropicModelDescriptor] {
        var models: [AnthropicModelDescriptor] = []
        var afterID: String?
        // A page cap keeps a server that always answers `has_more` from
        // looping forever; real accounts fit in the first page.
        for _ in 0..<20 {
            let page = try await fetchPage(after: afterID)
            models += page.data
            guard page.hasMore, let last = page.lastID, last != afterID else { break }
            afterID = last
        }
        return models
    }

    private func fetchPage(after afterID: String?) async throws -> Page {
        guard let endpoint = AnthropicAPI.endpoint("models", baseURL: baseURL),
              var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw AnthropicCatalogError.invalidURL(baseURL)
        }
        components.queryItems = [URLQueryItem(name: "limit", value: "1000")]
            + (afterID.map { [URLQueryItem(name: "after_id", value: $0)] } ?? [])
        guard let url = components.url else { throw AnthropicCatalogError.invalidURL(baseURL) }

        var request = URLRequest(url: url)
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue(AnthropicAPI.version, forHTTPHeaderField: "anthropic-version")
        let (data, response) = try await transport(request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw AnthropicCatalogError.http(
                status: http.statusCode,
                message: (try? JSONDecoder().decode(ErrorBody.self, from: data))?.error.message
            )
        }
        return try JSONDecoder().decode(Page.self, from: data)
    }

    private struct Page: Decodable {
        let data: [AnthropicModelDescriptor]
        let hasMore: Bool
        let lastID: String?

        private enum CodingKeys: String, CodingKey {
            case data
            case hasMore = "has_more"
            case lastID = "last_id"
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            data = try values.decode([AnthropicModelDescriptor].self, forKey: .data)
            hasMore = try values.decodeIfPresent(Bool.self, forKey: .hasMore) ?? false
            lastID = try values.decodeIfPresent(String.self, forKey: .lastID)
        }
    }

    private struct ErrorBody: Decodable {
        struct Detail: Decodable { let message: String }
        let error: Detail
    }
}

nonisolated enum AnthropicCatalogError: LocalizedError, Equatable {
    case invalidURL(String)
    case http(status: Int, message: String?)

    var errorDescription: String? {
        switch self {
        case .invalidURL(let value):
            "Invalid Anthropic URL in models.json: \(value)"
        case .http(401, _):
            "Anthropic rejected the API key."
        case .http(let status, let message):
            "Anthropic answered \(status)" + (message.map { ": \($0)" } ?? ".")
        }
    }
}

/// Minimal JSON tree for reading the open-ended capabilities object.
nonisolated private enum JSONValue: Decodable {
    case object([String: JSONValue])
    case other(Bool?)

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let object = try? container.decode([String: JSONValue].self) {
            self = .object(object)
        } else {
            self = .other(try? container.decode(Bool.self))
        }
    }

    subscript(key: String) -> JSONValue? {
        if case .object(let object) = self { return object[key] }
        return nil
    }

    var objectKeys: [String] {
        if case .object(let object) = self { return Array(object.keys) }
        return []
    }

    /// A capability leaf is an object whose `supported` field is true.
    var isSupported: Bool {
        if case .other(let value)? = self["supported"] { return value == true }
        return false
    }
}
