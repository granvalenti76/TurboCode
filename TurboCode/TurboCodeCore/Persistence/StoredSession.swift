import Foundation
import FoundationModels

// MARK: - Stored Session

/// A full persisted session: metadata, structured timeline blocks, and the
/// optional semantic transcript required to rebuild a provider session.
///
/// Schema 1 only grows through optional keys. Older sessions must decode
/// without migration, and an older TurboCode ignores keys it does not know.
/// A downgrade is not lossless, however: a new enum case (mode, domain,
/// steering state) makes the older decoder reject the value, and a release
/// that predates a key silently ignores its meaning (0.61 has no `domain`).
///
/// Metadata and timeline blocks are required: if they cannot be decoded the
/// whole session is unreadable and its file must be left untouched. The
/// provider-side fields (`transcript`, `contextProjection`, `steering`,
/// `statistics`) are recoverable: an undecodable value falls back to empty so
/// the visible history still opens, and the field is listed in
/// `recoveredFields`. Foundation Models owns the `Transcript` encoding, so an
/// OS update must never be able to make a whole conversation unreadable.
nonisolated public struct StoredSession: Codable, Hashable, Sendable, Identifiable {
    public static let currentSchemaVersion = 1

    /// Versioning lets new catalog metadata be added without making older
    /// session files unreadable during app upgrades.
    public var schemaVersion: Int
    public let id: String
    public var title: String
    public var projectName: String
    public var workspacePath: String?
    public var createdAt: Date
    public var updatedAt: Date
    public var isPinned: Bool
    public var isArchived: Bool
    public var mode: ConversationMode
    /// Added in 0.62. Sessions written before Cowork have no key and decode
    /// as `.coding`, which is exactly how they ran in 0.61.
    public let domain: SessionDomain
    /// Added in 0.62 for Cowork sessions; absent for everything else.
    public var coworkFolder: String?
    /// Connectors enabled for the session. Optional so sessions written
    /// before connectors existed decode unchanged and enable none.
    public var connectors: [String]?
    /// The saved system prompt a "Try" chat runs. Absent for every other
    /// session, so their files keep their shape.
    public var promptTrial: PromptTrial?
    public var modelBackend: String
    public var blocks: [StoredBlock]
    /// Optional so sessions written before transcript persistence remain
    /// decodable and can still open as timeline-only history.
    public var transcript: Transcript?
    /// A reversible context view over `transcript`. Older sessions decode an
    /// empty projection and therefore retain their previous runtime behavior.
    public var contextProjection: TranscriptContextProjection
    /// Optional so sessions saved before composer statistics remain readable.
    var statistics: ComposerSessionStatistics?
    /// Pending steering survives relaunch as recoverable metadata. The runtime
    /// must explicitly rebind it before any provider delivery is attempted.
    var steering: SteeringQueueSnapshot
    /// Coding keys of recoverable fields that were present but undecodable
    /// and therefore fell back to their empty value. Never persisted: the next
    /// save writes the recovered values, replacing the undecodable originals.
    public private(set) var recoveredFields: [String] = []

    public init(id: String = UUID().uuidString, title: String,
                projectName: String, workspacePath: String? = nil,
                createdAt: Date = .now, updatedAt: Date = .now,
                isPinned: Bool = false, isArchived: Bool = false,
                mode: ConversationMode = .agent,
                domain: SessionDomain = .coding,
                modelBackend: String = "Llama-server",
                blocks: [StoredBlock] = [], transcript: Transcript? = nil,
                contextProjection: TranscriptContextProjection = .empty,
                steering: SteeringQueueSnapshot = .empty) {
        self.schemaVersion = Self.currentSchemaVersion
        self.id = id; self.title = title; self.projectName = projectName
        self.workspacePath = workspacePath; self.createdAt = createdAt
        self.updatedAt = updatedAt; self.modelBackend = modelBackend
        self.isPinned = isPinned; self.isArchived = isArchived; self.mode = mode
        self.domain = domain
        self.blocks = blocks
        self.transcript = transcript
        self.contextProjection = contextProjection
        self.steering = steering
        self.statistics = nil
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, id, title, projectName, workspacePath
        case createdAt, updatedAt, isPinned, isArchived, mode, domain, coworkFolder, connectors
        case promptTrial
        case modelBackend, blocks, transcript, contextProjection
        case steering, statistics
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try values.decodeIfPresent(Int.self, forKey: .schemaVersion)
            ?? Self.currentSchemaVersion
        // A newer schema may carry meaning this build cannot represent.
        // Rejecting it makes the file "unreadable", which the catalog skips
        // and every write path refuses, instead of a lossy downgrade rewrite.
        guard schemaVersion <= Self.currentSchemaVersion else {
            throw DecodingError.dataCorruptedError(
                forKey: .schemaVersion,
                in: values,
                debugDescription: "Session schema \(schemaVersion) is newer than "
                    + "the supported schema \(Self.currentSchemaVersion)."
            )
        }
        id = try values.decode(String.self, forKey: .id)
        title = try values.decode(String.self, forKey: .title)
        projectName = try values.decode(String.self, forKey: .projectName)
        workspacePath = try values.decodeIfPresent(String.self, forKey: .workspacePath)
        createdAt = try values.decode(Date.self, forKey: .createdAt)
        updatedAt = try values.decode(Date.self, forKey: .updatedAt)
        isPinned = try values.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        isArchived = try values.decodeIfPresent(Bool.self, forKey: .isArchived) ?? false
        mode = try values.decodeIfPresent(ConversationMode.self, forKey: .mode) ?? .agent
        domain = try values.decodeIfPresent(SessionDomain.self, forKey: .domain) ?? .coding
        coworkFolder = try values.decodeIfPresent(String.self, forKey: .coworkFolder)
        connectors = try values.decodeIfPresent([String].self, forKey: .connectors)
        // A malformed trial only loses the trial; the chat itself opens.
        promptTrial = try? values.decodeIfPresent(PromptTrial.self, forKey: .promptTrial)
        modelBackend = try values.decode(String.self, forKey: .modelBackend)
        blocks = try values.decodeIfPresent([StoredBlock].self, forKey: .blocks) ?? []
        var recovered: [String] = []
        transcript = Self.decodeRecoverable(
            Transcript.self,
            forKey: .transcript,
            in: values,
            recovered: &recovered
        )
        contextProjection = Self.decodeRecoverable(
            TranscriptContextProjection.self,
            forKey: .contextProjection,
            in: values,
            recovered: &recovered
        ) ?? .empty
        steering = Self.decodeRecoverable(
            SteeringQueueSnapshot.self,
            forKey: .steering,
            in: values,
            recovered: &recovered
        ) ?? .empty
        statistics = Self.decodeRecoverable(
            ComposerSessionStatistics.self,
            forKey: .statistics,
            in: values,
            recovered: &recovered
        )
        recoveredFields = recovered
    }

    /// Decodes a provider-side field without letting its failure reject the
    /// session. A missing key is the normal legacy case and is not recorded.
    private static func decodeRecoverable<Value: Decodable>(
        _ type: Value.Type,
        forKey key: CodingKeys,
        in values: KeyedDecodingContainer<CodingKeys>,
        recovered: inout [String]
    ) -> Value? {
        do {
            return try values.decodeIfPresent(type, forKey: key)
        } catch {
            recovered.append(key.stringValue)
            return nil
        }
    }

    public func hash(into hasher: inout Hasher) {
        // The stable session identity is sufficient for collection hashing;
        // Transcript is Equatable and Codable but intentionally not Hashable.
        hasher.combine(id)
    }
}

// MARK: - Stored Block

/// Codable representation of a `ChatBlock`. Structured tool receipts remain
/// typed so hosts can recreate rich widgets instead of parsing display text.
nonisolated public struct StoredBlock: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let kind: String
    public let text: String
    public let createdAt: Date
    public var model: String?
    public var providerId: String?
    public var diffPatch: DiffPatchBlock?
    public var gitCommit: GitCommitBlock?
    public var gitStatus: GitStatusBlock?
    public var productGuide: ProductGuideBlock?
    public var workspaceListing: WorkspaceListingBlock?
    public var pluginWidget: TypeScriptPluginWidgetReceipt?
    public var editorialPublication: EditorialPublicationBlock?
    /// Optional, so sessions saved before task lists decode unchanged (v1).
    public var taskList: TaskListBlock?
    /// Optional like `taskList`, so earlier sessions decode unchanged (v1).
    public var commandRuns: [CommandRun]?
    /// Optional like `taskList`, so earlier sessions decode unchanged (v1).
    var imageReadings: [ChatImageReading]?
    var steeringDelivery: SteeringDeliveryMetadata?

    public init(id: String = UUID().uuidString, kind: String, text: String,
                createdAt: Date = .now, model: String? = nil, providerId: String? = nil,
                diffPatch: DiffPatchBlock? = nil, gitCommit: GitCommitBlock? = nil,
                gitStatus: GitStatusBlock? = nil,
                productGuide: ProductGuideBlock? = nil,
                workspaceListing: WorkspaceListingBlock? = nil,
                pluginWidget: TypeScriptPluginWidgetReceipt? = nil,
                editorialPublication: EditorialPublicationBlock? = nil) {
        self.id = id; self.kind = kind; self.text = text
        self.createdAt = createdAt; self.model = model; self.providerId = providerId
        self.diffPatch = diffPatch
        self.gitCommit = gitCommit
        self.gitStatus = gitStatus
        self.productGuide = productGuide
        self.workspaceListing = workspaceListing
        self.pluginWidget = pluginWidget
        self.editorialPublication = editorialPublication
        self.steeringDelivery = nil
    }
}
