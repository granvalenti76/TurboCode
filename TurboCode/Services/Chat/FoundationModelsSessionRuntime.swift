import FoundationModels
import FoundationModelsUtilities

/// Immutable provider selection used to bootstrap the first Foundation Models
/// session before workspace instructions and tools are loaded.
///
/// This value carries configuration only. The runtime creates and retains the
/// concrete model, session, and reasoning relay as one private ownership unit.
struct FoundationModelsBootstrapConfiguration {
    let backend: ModelBackend
    let usesSystemModel: Bool
    let remoteModel: RemoteModelConfig
    let reasoningEffort: ReasoningEffort?

    init(
        backend: ModelBackend,
        usesSystemModel: Bool,
        remoteModel: RemoteModelConfig,
        reasoningEffort: ReasoningEffort? = nil
    ) {
        self.backend = backend
        self.usesSystemModel = usesSystemModel
        self.remoteModel = remoteModel
        self.reasoningEffort = reasoningEffort
    }
}

/// Value-only history type exposed at persistence and navigation boundaries.
/// Naming it here keeps observable stores from importing Foundation Models just
/// to describe restoration input.
typealias FoundationModelsTranscriptEntry = Transcript.Entry

/// Owns the concrete Foundation Models session and its transport reasoning relay.
///
/// This type is deliberately not observable. UI-facing stores may project model
/// configuration and transcript snapshots, but provider objects live here so a
/// view update cannot replace or retain an in-flight session accidentally.
actor FoundationModelsSessionRuntime {
    private(set) var session: LanguageModelSession
    private var reasoningStreamRelay: ReasoningStreamRelay
    /// Canonical portable history remains independent from the context view
    /// materialized into the provider session. This is the invariant that
    /// makes exclusions reversible and prevents persistence from silently
    /// replacing the user's full transcript with a compacted projection.
    private var canonicalHistory: [Transcript.Entry] = []
    private var materializedSnapshot: [Transcript.Entry]
    private var contextProjection: TranscriptContextProjection = .empty

    init(
        configuration: FoundationModelsBootstrapConfiguration
    ) {
        let relay = ReasoningStreamRelay()
        reasoningStreamRelay = relay
        let model: any LanguageModel = configuration.usesSystemModel
            ? SystemLanguageModel.default
            : ProviderLanguageModel(
                configuration: configuration.remoteModel,
                credential: configuration.remoteModel.credential,
                reasoningStreamRelay: configuration.backend == .llamaServer
                    ? relay
                    : nil,
                reasoningEffort: configuration.reasoningEffort
            )
        session = LanguageModelSession(model: model)
        materializedSnapshot = Array(session.transcript)
    }

    /// Injection seam retained for focused ownership tests. Production hosts
    /// use the configuration initializer so provider construction stays here.
    init(
        backend: ModelBackend,
        modelBuilder: @Sendable (ReasoningStreamRelay?) -> any LanguageModel
    ) {
        let relay = ReasoningStreamRelay()
        reasoningStreamRelay = relay
        session = LanguageModelSession(
            model: modelBuilder(backend == .llamaServer ? relay : nil)
        )
        materializedSnapshot = Array(session.transcript)
    }

    /// Read-only checkpoint used by persistence and context-retention policy.
    /// Callers receive Foundation Models' value snapshot, never session ownership.
    var transcript: Transcript {
        session.transcript
    }

    /// Returns the unprojected history used by persistence and transcript
    /// inspection, recording what the provider appended since the last read.
    ///
    /// `turnInProgress` must be true while a turn is running on this session.
    /// The framework exposes the answer being streamed as an ordinary entry
    /// that keeps growing, so recording it then would leave the partial text
    /// in history next to the finished one. Such a read returns the running
    /// turn's entries without recording them; they enter history once, when
    /// the turn has ended.
    func canonicalTranscript(turnInProgress: Bool = false) -> Transcript {
        guard turnInProgress else {
            synchronizeCanonicalHistory()
            return Transcript(entries: canonicalHistory)
        }
        // A save made now is what a crash would leave on disk. A call still
        // waiting for its output is dropped because servers reject it.
        let runningTurn = SessionRebuildHistory.droppingIncompleteToolExchanges(
            unrecordedEntries(in: Array(session.transcript))
        )
        return Transcript(entries: canonicalHistory + runningTurn)
    }

    var transcriptContextProjection: TranscriptContextProjection {
        contextProjection
    }

    /// Borrows one coherent session generation. Returning the session and its
    /// relay together prevents an adapter from observing a rebuild between two
    /// independent actor reads.
    func resources(
        for backend: ModelBackend
    ) -> (session: LanguageModelSession, reasoningRelay: ReasoningStreamRelay?) {
        (
            session,
            backend == .llamaServer ? reasoningStreamRelay : nil
        )
    }

    /// Builds the next session and relay as one replacement unit.
    ///
    /// The old values remain retained by any admitted adapter until that turn
    /// unwinds. Assigning only after construction prevents configuration changes
    /// from pairing a new session with the previous session's reasoning relay.
    func rebuild(
        configuration: ModelSessionConfiguration,
        canonicalHistory: [Transcript.Entry],
        projection: TranscriptContextProjection,
        events: ModelSessionEvents
    ) {
        let nextRelay = ReasoningStreamRelay()
        let materializedHistory = projection.applying(to: canonicalHistory)
        let nextSession = ModelSessionFactory.makeSession(
            configuration: configuration,
            history: materializedHistory,
            events: events,
            reasoningStreamRelay: configuration.backend == .llamaServer
                ? nextRelay
                : nil
        )
        self.canonicalHistory = canonicalHistory
        contextProjection = projection
        materializedSnapshot = Array(nextSession.transcript)
        reasoningStreamRelay = nextRelay
        session = nextSession
    }

    /// Provider profile modifiers may remove older entries before generation.
    /// Instructions are profile-owned and may be rematerialized with a new
    /// identity after rebuild, so they must never participate in the portable
    /// history delta or enter canonical persistence.
    private func synchronizeCanonicalHistory() {
        let current = Array(session.transcript)
        canonicalHistory.append(contentsOf: unrecordedEntries(in: current))
        materializedSnapshot = current
    }

    private func unrecordedEntries(
        in current: [Transcript.Entry]
    ) -> [Transcript.Entry] {
        // Steering injected at a tool boundary sits inside its tool exchange
        // in the live session (see `SteeringBoundaryModifier`). Durable
        // history stores it after the output, so the Transcript sheet, context
        // exclusion and session rebuilds see ordinary, contiguous exchanges.
        Transcript.deferringPromptsPastToolOutputs(
            FoundationModelsTranscriptDelta.newEntries(
                previous: materializedSnapshot,
                current: current
            )
        )
    }
}

/// Computes the provider additions that belong in durable conversation history.
/// Keeping this transform value-only makes rebuild and pruning edge cases
/// testable without starting a model session.
nonisolated enum FoundationModelsTranscriptDelta {
    static func newEntries(
        previous: [Transcript.Entry],
        current: [Transcript.Entry]
    ) -> [Transcript.Entry] {
        let previousPortable = portableEntries(previous)
        let currentPortable = portableEntries(current)
        let newEntryStart = firstNewEntryIndex(
            previous: previousPortable,
            current: currentPortable
        )
        guard newEntryStart < currentPortable.endIndex else { return [] }
        return Array(currentPortable[newEntryStart...])
    }

    private static func portableEntries(
        _ entries: [Transcript.Entry]
    ) -> [Transcript.Entry] {
        entries.filter { entry in
            if case .instructions = entry { return false }
            return true
        }
    }

    private static func firstNewEntryIndex(
        previous: [Transcript.Entry],
        current: [Transcript.Entry]
    ) -> Int {
        guard !previous.isEmpty else { return 0 }
        var previousSearchStart = previous.startIndex
        var currentIndex = current.startIndex

        while currentIndex < current.endIndex,
              let match = previous[previousSearchStart...]
                .firstIndex(of: current[currentIndex]) {
            previousSearchStart = previous.index(after: match)
            current.formIndex(after: &currentIndex)
            if previousSearchStart == previous.endIndex {
                break
            }
        }
        return currentIndex
    }
}
