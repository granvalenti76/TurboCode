import Foundation
import Testing
@testable import TurboCode

/// The DeepSeek model picker's catalog. Requests go through a fake transport
/// and writes go to a temporary folder, never `~/.turbocode`.
@MainActor
@Suite("DeepSeek model catalog")
struct DeepSeekModelCatalogTests {
    nonisolated private static func response(_ body: String, status: Int, for request: URLRequest) -> (Data, URLResponse) {
        (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }

    @Test("The list is read with a bearer key from the record's URL")
    func listIsFetchedWithBearerKey() async throws {
        let recorder = DeepSeekRequestRecorder()
        let client = DeepSeekModelCatalogClient(baseURL: "https://api.deepseek.com/", apiKey: "test-key") { request in
            await recorder.record(request)
            return Self.response(
                #"{"object": "list", "data": [{"id": "example-flash", "object": "model", "owned_by": "deepseek"}, {"id": "example-pro", "object": "model", "owned_by": "deepseek"}]}"#,
                status: 200, for: request
            )
        }

        let models = try await client.fetchModels()
        let request = try #require(await recorder.requests.first)

        #expect(models.map(\.id) == ["example-flash", "example-pro"])
        #expect(request.url?.absoluteString == "https://api.deepseek.com/models")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-key")
    }

    @Test("The models URL works with or without /v1")
    func modelsURLKeepsTheVersionPath() {
        #expect(DeepSeekModelCatalogClient.modelsURL(baseURL: "https://api.deepseek.com/v1")?.absoluteString
            == "https://api.deepseek.com/v1/models")
        #expect(DeepSeekModelCatalogClient.modelsURL(baseURL: "not a url") == nil)
    }

    @Test("A rejected key surfaces as a readable error")
    func rejectedKeyIsReported() async {
        let client = DeepSeekModelCatalogClient(baseURL: "https://api.deepseek.com", apiKey: "bad") { request in
            Self.response(#"{"error": {"message": "Authentication Fails", "type": "authentication_error"}}"#, status: 401, for: request)
        }

        await #expect(throws: DeepSeekCatalogError.http(status: 401, message: "Authentication Fails")) {
            try await client.fetchModels()
        }
        #expect(DeepSeekCatalogError.http(status: 401, message: nil).errorDescription == "DeepSeek rejected the API key.")
    }

    @Test("Ids read as the names the menus already use")
    func displayNamesFollowTheBuiltInRecord() {
        #expect(DeepSeekModelDescriptor(id: "deepseek-v4-flash").displayName == "DeepSeek V4 Flash")
        #expect(DeepSeekModelDescriptor(id: "deepseek-reasoner").displayName == "DeepSeek Reasoner")
    }

    @Test("Choosing a model keeps the record's window and reasoning")
    func choosingAModelKeepsTheRest() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DeepSeekCatalog-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let config = TurboCodeConfig(rootURL: root)
        let defaults = RemoteModelConfig.defaults.filter { $0.id != "anthropic" }
        try config.saveRemoteModels(defaults)
        let saved = try #require(try config.loadRemoteModels().first { $0.id == "deepseek" })

        let updated = try config.updateRemoteModelName("example-pro", displayName: "Example Pro", for: "deepseek")

        var expected = saved
        expected.modelName = "example-pro"
        expected.name = "Example Pro"
        #expect(updated.first { $0.id == "deepseek" } == expected)
        #expect(try config.loadRemoteModels() == updated)
    }
}

private actor DeepSeekRequestRecorder {
    private(set) var requests: [URLRequest] = []
    func record(_ request: URLRequest) { requests.append(request) }
}
