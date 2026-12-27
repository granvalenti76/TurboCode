import Foundation
import Testing
@testable import TurboCode

@MainActor
@Suite("Remote reasoning requests")
struct RemoteReasoningRequestTests {
    @Test("Server-managed configuration leaves the request without a directive")
    func serverManagedConfigurationOmitsDirective() {
        let configuration = RemoteReasoningConfiguration.serverManaged

        #expect(configuration.requestDirective(for: .low) == nil)
        #expect(configuration.requestDirective(for: .xhigh) == nil)
    }

    @Test("Request budgets map every product level including unlimited maximum")
    func requestBudgetsMapProductLevels() {
        let configuration = RemoteReasoningConfiguration(
            mode: .requestTokenBudget,
            lowTokenBudget: 256,
            mediumTokenBudget: 1_024,
            highTokenBudget: 4_096,
            maximumTokenBudget: nil
        )

        #expect(configuration.requestDirective(for: nil) == .disabled)
        #expect(configuration.requestDirective(for: .low) == .tokenBudget(256))
        #expect(configuration.requestDirective(for: .medium) == .tokenBudget(1_024))
        #expect(configuration.requestDirective(for: .high) == .tokenBudget(4_096))
        #expect(configuration.requestDirective(for: .xhigh) == .tokenBudget(-1))
    }

    @Test("Request adaptation preserves template arguments and adds the selected budget")
    func requestAdaptationMergesTemplateArguments() throws {
        let input: [String: Any] = [
            "model": "configured-model",
            "messages": [["role": "user", "content": "Hello"]],
            "chat_template_kwargs": ["custom_option": "keep"],
        ]
        let data = try JSONSerialization.data(withJSONObject: input)

        let adapted = try RemoteReasoningRequestBody.adapt(
            data,
            directive: .tokenBudget(2_048)
        )
        let object = try #require(
            JSONSerialization.jsonObject(with: adapted) as? [String: Any]
        )
        let templateArguments = try #require(
            object["chat_template_kwargs"] as? [String: Any]
        )

        #expect(templateArguments["custom_option"] as? String == "keep")
        #expect(templateArguments["enable_thinking"] as? Bool == true)
        #expect(object["thinking_budget_tokens"] as? Int == 2_048)
    }

    @Test("Disabled reasoning removes a stale budget")
    func disabledReasoningRemovesBudget() throws {
        let input: [String: Any] = [
            "model": "configured-model",
            "thinking_budget_tokens": 8_192,
        ]
        let data = try JSONSerialization.data(withJSONObject: input)

        let adapted = try RemoteReasoningRequestBody.adapt(data, directive: .disabled)
        let object = try #require(
            JSONSerialization.jsonObject(with: adapted) as? [String: Any]
        )
        let templateArguments = try #require(
            object["chat_template_kwargs"] as? [String: Any]
        )

        #expect(templateArguments["enable_thinking"] as? Bool == false)
        #expect(object["thinking_budget_tokens"] == nil)
    }

    @Test("Legacy model records default to server-managed reasoning")
    func legacyModelConfigurationIsServerManaged() throws {
        let data = Data(
            #"{"id":"local","name":"Local","url":"http://127.0.0.1:8080/v1","modelName":"configured-model"}"#.utf8
        )

        let decoded = try JSONDecoder().decode(RemoteModelConfig.self, from: data)

        #expect(decoded.reasoningConfiguration == .serverManaged)
    }

    @Test("Reasoning configuration persists with the model catalog")
    func reasoningConfigurationPersists() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TurboCodeConfig(rootURL: root)
        let model = RemoteModelConfig(
            id: "local",
            name: "Local",
            url: "http://127.0.0.1:8080/v1",
            modelName: "configured-model",
            temperature: 0.6,
            reasoningConfiguration: RemoteReasoningConfiguration(
                mode: .requestTokenBudget,
                lowTokenBudget: 128,
                mediumTokenBudget: 512,
                highTokenBudget: 2_048,
                maximumTokenBudget: 4_096
            )
        )

        try store.saveRemoteModels([model])
        let restored = try #require(store.loadRemoteModels().first)

        #expect(restored.reasoningConfiguration == model.reasoningConfiguration)
    }

    // MARK: - Server-declared effort levels

    private static let effortConfiguration = RemoteReasoningConfiguration(
        mode: .requestEffortLevel,
        serverEffortLevels: ["low", "medium", "xhigh"]
    )

    @Test("Props effort levels are read only when the template declares support")
    func propsEffortLevelsRequireDeclaredSupport() {
        let supported: [String: Any] = [
            "chat_template_caps": [
                "supports_reasoning_effort": true,
                "reasoning_effort_levels": ["low", "medium", "xhigh"],
            ],
        ]
        let unsupported: [String: Any] = [
            "chat_template_caps": [
                "supports_reasoning_effort": false,
                "reasoning_effort_levels": ["low"],
            ],
        ]

        #expect(LlamaServerRuntimeProbe.reasoningEffortLevels(inProps: supported)
            == ["low", "medium", "xhigh"])
        #expect(LlamaServerRuntimeProbe.reasoningEffortLevels(inProps: unsupported) == nil)
        #expect(LlamaServerRuntimeProbe.reasoningEffortLevels(inProps: [:]) == nil)
    }

    @Test("Effort-level mode offers only levels the server declared")
    func effortLevelModeOffersDeclaredLevels() {
        let configuration = Self.effortConfiguration

        #expect(configuration.supportedEfforts == [.low, .medium, .xhigh])
        #expect(configuration.requestDirective(for: .low) == .effortLevel("low"))
        #expect(configuration.requestDirective(for: .xhigh) == .effortLevel("xhigh"))
        #expect(configuration.requestDirective(for: nil) == .disabled)
    }

    @Test("An undeclared stored preference resolves to the nearest lower level")
    func undeclaredPreferenceResolvesToNearestLowerLevel() {
        let configuration = Self.effortConfiguration
        let onlyHigh = RemoteReasoningConfiguration(
            mode: .requestEffortLevel,
            serverEffortLevels: ["xhigh"]
        )

        #expect(configuration.resolvedEffort(.high) == .medium)
        #expect(configuration.requestDirective(for: .high) == .effortLevel("medium"))
        #expect(onlyHigh.resolvedEffort(.low) == .xhigh)
    }

    @Test("Effort-level mode without detected levels sends nothing and fails validation")
    func effortLevelModeWithoutLevelsIsInert() {
        let configuration = RemoteReasoningConfiguration(mode: .requestEffortLevel)

        #expect(configuration.requestDirective(for: .medium) == nil)
        #expect(throws: (any Error).self) { try configuration.validated() }
        #expect((try? Self.effortConfiguration.validated()) != nil)
    }

    @Test("Effort-level adaptation sends reasoning_effort and drops a stale budget")
    func effortLevelAdaptationSendsTemplateArgument() throws {
        let input: [String: Any] = [
            "model": "configured-model",
            "thinking_budget_tokens": 8_192,
            "chat_template_kwargs": ["custom_option": "keep"],
        ]
        let data = try JSONSerialization.data(withJSONObject: input)

        let adapted = try RemoteReasoningRequestBody.adapt(
            data,
            directive: .effortLevel("medium")
        )
        let object = try #require(
            JSONSerialization.jsonObject(with: adapted) as? [String: Any]
        )
        let templateArguments = try #require(
            object["chat_template_kwargs"] as? [String: Any]
        )

        #expect(templateArguments["custom_option"] as? String == "keep")
        #expect(templateArguments["enable_thinking"] as? Bool == true)
        #expect(templateArguments["reasoning_effort"] as? String == "medium")
        #expect(object["thinking_budget_tokens"] == nil)
    }

    @Test("Fermion receives its own field names at the root of the body")
    func fermionAdaptationUsesRootFields() throws {
        let data = try JSONSerialization.data(withJSONObject: ["model": "neutrino-2"])
        func adapted(_ directive: RemoteReasoningRequestDirective) throws -> [String: Any] {
            let body = try RemoteReasoningRequestBody.adapt(data, directive: directive, format: .fermion)
            return try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        }

        #expect(try adapted(.effortLevel("high"))["reasoning_effort"] as? String == "high")
        #expect(try adapted(.effortLevel("high"))["chat_template_kwargs"] == nil)
        #expect(try adapted(.disabled)["reasoning_effort"] as? String == "none")
        #expect(try adapted(.tokenBudget(2_048))["thinking_budget"] as? Int == 2_048)
        // Fermion answers 400 to a negative budget.
        #expect(try adapted(.tokenBudget(-1))["thinking_budget"] == nil)
    }

    @Test("The request format survives models.json and stays unset for older records")
    func requestFormatRoundTrips() throws {
        let fermion = RemoteReasoningConfiguration(
            mode: .requestEffortLevel, serverEffortLevels: ["low"], requestFormat: .fermion
        )
        let decoded = try JSONDecoder().decode(
            RemoteReasoningConfiguration.self, from: JSONEncoder().encode(fermion)
        )
        #expect(decoded == fermion)
        let older = try JSONDecoder().decode(
            RemoteReasoningConfiguration.self, from: Data(#"{"mode":"requestEffortLevel"}"#.utf8)
        )
        #expect(older.requestFormat == nil)
    }

    @Test("Composer options follow the server-declared levels")
    func composerOptionsFollowServerLevels() {
        let model = RemoteModelConfig(
            id: ProfileBaseModelID.llama.rawValue,
            name: "Local",
            url: "http://127.0.0.1:8080/v1",
            modelName: "configured-model",
            temperature: 0.6,
            reasoningConfiguration: Self.effortConfiguration
        )

        #expect(ComposerProfileMenu.reasoningOptions(for: .llama, models: [model])
            == [.low, .medium, .xhigh])
    }

    @Test("Detected effort levels persist with the model catalog")
    func effortLevelsPersist() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TurboCodeConfig(rootURL: root)
        let model = RemoteModelConfig(
            id: "local",
            name: "Local",
            url: "http://127.0.0.1:8080/v1",
            modelName: "configured-model",
            temperature: 0.6,
            reasoningConfiguration: Self.effortConfiguration
        )

        try store.saveRemoteModels([model])
        let restored = try #require(store.loadRemoteModels().first)

        #expect(restored.reasoningConfiguration == Self.effortConfiguration)
    }

    @Test("Off disables server thinking and an explicit level re-enables it")
    func serverReasoningOffIsClearedByLevelSelection() throws {
        let suite = "RemoteReasoningRequestTests.\(UUID().uuidString)"
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let model = RemoteModelConfig(
            id: ProfileBaseModelID.llama.rawValue,
            name: "Local",
            url: "http://127.0.0.1:8080/v1",
            modelName: "configured-model",
            temperature: 0.6,
            reasoningConfiguration: Self.effortConfiguration
        )
        let store = ModelRuntimeStore(
            models: [model],
            profiles: [],
            preferences: preferences,
            dynamicRoutingAssetsPrepared: false
        )

        store.selectServerReasoningOff(for: .llama)
        #expect(store.reasoningEffort == nil)
        #expect(model.reasoningConfiguration.requestDirective(for: store.reasoningEffort)
            == .disabled)

        store.setReasoningEffort(.low)
        #expect(store.serverReasoningOff == false)
        #expect(store.reasoningEffort == .low)
    }

    // MARK: Server levels by name

    /// The levels an Inkling GGUF template declares through llama-server.
    private static let inklingLevels = ["none", "minimal", "low", "medium", "high", "max"]

    private static func inklingModel() -> RemoteModelConfig {
        RemoteModelConfig(
            id: ProfileBaseModelID.llama.rawValue,
            name: "Local",
            url: "http://127.0.0.1:8080/v1",
            modelName: "configured-model",
            temperature: 0.6,
            reasoningConfiguration: RemoteReasoningConfiguration(
                mode: .requestEffortLevel,
                serverEffortLevels: inklingLevels
            )
        )
    }

    private static func store(
        models: [RemoteModelConfig]
    ) throws -> (ModelRuntimeStore, UserDefaults, String) {
        let suite = "RemoteReasoningRequestTests.\(UUID().uuidString)"
        let preferences = try #require(UserDefaults(suiteName: suite))
        let store = ModelRuntimeStore(
            models: models,
            profiles: [],
            preferences: preferences,
            dynamicRoutingAssetsPrepared: false
        )
        return (store, preferences, suite)
    }

    @Test("The composer lists the server's levels in its order and spelling")
    func composerListsServerLevelsVerbatim() {
        let levels = ComposerProfileMenu.serverLevels(for: .llama, models: [Self.inklingModel()])

        #expect(levels == Self.inklingLevels)
        #expect(levels.map(ComposerProfileMenu.displayName(forServerLevel:))
            == ["None", "Minimal", "Low", "Medium", "High", "Max"])
        #expect(ComposerProfileMenu.serverLevels(for: .onDevice, models: [Self.inklingModel()]).isEmpty)
    }

    @Test("Levels without a product counterpart are sent verbatim and move the shared preference")
    func unsharedServerLevelsAreSentVerbatim() throws {
        let model = Self.inklingModel()
        let (store, preferences, suite) = try Self.store(models: [model])
        defer { preferences.removePersistentDomain(forName: suite) }

        store.selectServerReasoningLevel("max", for: .llama)
        #expect(store.serverLevel(for: model) == "max")
        // The product snapshot names the nearest level this template shares;
        // the wire carries the server's own "max".
        #expect(store.reasoningEffort == .high)
        var sent = model.reasoningConfiguration
        sent.selectedServerLevel = store.serverLevel(for: model)
        #expect(sent.requestDirective(for: store.reasoningEffort) == .effortLevel("max"))

        store.selectServerReasoningLevel("minimal", for: .llama)
        #expect(store.serverLevel(for: model) == "minimal")
        #expect(store.reasoningEffort == .low)

        // A product level chosen elsewhere clears the server-named choice.
        store.setReasoningEffort(.medium)
        #expect(store.serverLevel(for: model) == "medium")
    }

    @Test("None turns thinking off through both template arguments")
    func noneLevelTurnsThinkingOff() throws {
        let model = Self.inklingModel()
        let (store, preferences, suite) = try Self.store(models: [model])
        defer { preferences.removePersistentDomain(forName: suite) }

        store.selectServerReasoningLevel("none", for: .llama)
        #expect(store.serverReasoningOff)
        #expect(store.serverLevel(for: model) == "none")

        let adapted = try RemoteReasoningRequestBody.adapt(
            JSONSerialization.data(withJSONObject: ["model": "configured-model"]),
            directive: .effortLevel("none")
        )
        let object = try #require(JSONSerialization.jsonObject(with: adapted) as? [String: Any])
        let arguments = try #require(object["chat_template_kwargs"] as? [String: Any])
        #expect(arguments["reasoning_effort"] as? String == "none")
        #expect(arguments["enable_thinking"] as? Bool == false)
    }

    @Test("A level another server declared falls back to the nearest shared level")
    func undeclaredServerLevelFallsBack() throws {
        let inkling = Self.inklingModel()
        var other = inkling
        other.reasoningConfiguration.serverEffortLevels = ["low", "medium", "xhigh"]
        let (store, preferences, suite) = try Self.store(models: [inkling])
        defer { preferences.removePersistentDomain(forName: suite) }

        store.selectServerReasoningLevel("max", for: .llama)

        // "max" is unknown there; the shared preference (X-High) is used.
        #expect(store.serverLevel(for: other) == "xhigh")
        var sent = other.reasoningConfiguration
        sent.selectedServerLevel = "max"
        #expect(sent.requestDirective(for: .xhigh) == .effortLevel("xhigh"))
    }

    @Test("The chosen server level is never written to the model catalog")
    func selectedServerLevelIsNotPersisted() throws {
        var model = Self.inklingModel()
        model.reasoningConfiguration.selectedServerLevel = "max"

        let data = try JSONEncoder().encode(model)
        let restored = try JSONDecoder().decode(RemoteModelConfig.self, from: data)

        #expect(!String(decoding: data, as: UTF8.self).contains("selectedServerLevel"))
        #expect(restored.reasoningConfiguration.selectedServerLevel == nil)
    }
}
