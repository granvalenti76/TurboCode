import Foundation
import FoundationModels
import FoundationModelsUtilities
import Testing
@testable import TurboCode

@MainActor
@Suite("Experimental Apple PCC")
struct ExperimentalPCCTests {
    private let local = RemoteModelConfig(
        id: "llama", name: "Local", url: "http://127.0.0.1:1234/v1",
        modelName: "local", temperature: 0.6
    )

    @Test("PCC is off by default, even when an old record is configured")
    func offByDefault() throws {
        try withPreferences { preferences in
            let old = RemoteModelConfig(
                id: "apple-pcc", name: "Old", url: "http://127.0.0.1:1/v1",
                modelName: "pcc", temperature: 0.6, role: .pcc
            )
            let store = ModelRuntimeStore(models: [local, old], profiles: [], preferences: preferences)
            #expect(store.remoteModels == [local])
            #expect(!store.selectBuiltInProfile(.pcc))
            #expect(ComposerProfileMenu.entries(models: store.remoteModels) == ComposerProfileMenu.defaults)
        }
    }

    @Test("The setting adds only PCC and makes it selectable")
    func settingAddsPCC() throws {
        try withPreferences { preferences in
            preferences.set(true, forKey: RemoteModelConfig.experimentalPCCKey)
            let store = ModelRuntimeStore(models: [local], profiles: [], preferences: preferences)
            #expect(store.remoteModels.map(\.id) == ["llama", "apple-pcc"])
            #expect(store.remoteModels.first == local)
            #expect(ComposerProfileMenu.entries(models: store.remoteModels)
                == ComposerProfileMenu.defaults + [.pcc])
            #expect(store.selectBuiltInProfile(.pcc))
            #expect(store.activeBackend == .foundationServe)
        }
    }

    @Test("Turning the setting off restores another model at the next launch")
    func disabledSelectionFallsBack() throws {
        try withPreferences { preferences in
            preferences.set(true, forKey: RemoteModelConfig.experimentalPCCKey)
            let store = ModelRuntimeStore(models: [local], profiles: [], preferences: preferences)
            #expect(store.selectBuiltInProfile(.pcc))
            preferences.set(false, forKey: RemoteModelConfig.experimentalPCCKey)
            let relaunched = ModelRuntimeStore(models: [local], profiles: [], preferences: preferences)
            #expect(relaunched.activeRemoteModelID == "llama")
            #expect(relaunched.activeBackend == .llamaServer)
        }
    }

    @Test("PCC failures say what to do, others stay unchanged")
    func failuresAreActionable() {
        typealias Client = ChatCompletionsLanguageModel
        #expect(PCCRequestError(Client.RequestError.httpError(statusCode: 429, data: Data())) == .dailyLimitReached)
        #expect(PCCRequestError(Client.APIError(message: "", code: "429")) == .dailyLimitReached)
        #expect(PCCRequestError(Client.RequestError.httpError(statusCode: 503, data: Data())) == .unavailable)
        #expect(PCCRequestError(URLError(.cannotConnectToHost)) == .serverNotRunning)
        #expect(PCCRequestError(Client.RequestError.httpError(statusCode: 400, data: Data())) == nil)
        #expect(PCCRequestError(URLError(.cancelled)) == nil)
        #expect(PCCRequestError(CancellationError()) == nil)
    }

    @Test("A session reports a stopped fm serve with the actionable message")
    func sessionKeepsTheMessage() async throws {
        // Port 9 (discard) has no listener on macOS, so the connection is refused.
        let model = RemoteModelConfig(
            id: "apple-pcc", name: "PCC", url: "http://127.0.0.1:9/v1",
            modelName: "pcc", temperature: 0.6, role: .pcc,
            reasoningTransport: .none, supportsReasoning: false
        )
        let session = LanguageModelSession(model: ProviderLanguageModel(configuration: model))
        let error = await #expect(throws: (any Error).self) {
            _ = try await session.respond(to: "Hello")
        }
        let message = ToolFailureMessage.describe(try #require(error))
        #expect(message == PCCRequestError.serverNotRunning.errorDescription)
    }

    private func withPreferences(_ body: (UserDefaults) throws -> Void) throws {
        let domain = "ExperimentalPCCTests.\(UUID().uuidString)"
        let preferences = try #require(UserDefaults(suiteName: domain))
        defer { preferences.removePersistentDomain(forName: domain) }
        try body(preferences)
    }
}
