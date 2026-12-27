import Foundation

// MARK: - Engine

/// Which Apple model describes an image for a chat model that cannot see it.
///
/// The user always chooses: PCC has a daily limit Apple does not publish and
/// sends the image off the Mac, so TurboCode never switches engine by itself.
nonisolated enum ImageReaderEngine: String, CaseIterable, Identifiable, Sendable {
    /// The raw values are the model names `fm serve` expects.
    case pcc
    case system

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .pcc: "Apple PCC"
        case .system: "Apple on-device"
        }
    }
}

/// UserDefaults keys behind Settings › Providers › Images.
nonisolated enum ImageReaderPreferences {
    static let enabledKey = "imageReader.enabled"
    static let engineKey = "imageReader.engine"
}

// MARK: - Status

/// What `fm serve` reports for one engine.
nonisolated enum ImageReaderStatus: Equatable, Sendable {
    case ready
    /// PCC still answers, but today's limit is close.
    case approachingLimit
    case limitReached
    /// `fm serve` refuses PCC unless Apple's Terminal app started it.
    case unavailable
    case notRunning

    init(health data: Data, engine: ImageReaderEngine) {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let models = object["models"] as? [[String: Any]],
              let model = models.first(where: { $0["name"] as? String == engine.rawValue }) else {
            // Something else answers on this port.
            self = .notRunning
            return
        }
        let quota = model["quota"] as? [String: Any]
        if quota?["limit_reached"] as? Bool == true {
            self = .limitReached
        } else if model["available"] as? Bool != true {
            self = .unavailable
        } else if quota?["approaching_limit"] as? Bool == true {
            self = .approachingLimit
        } else {
            self = .ready
        }
    }
}

nonisolated enum ImageReaderError: LocalizedError, Equatable {
    case notRunning
    case unavailable(ImageReaderEngine)
    case limitReached
    case failed

    var errorDescription: String? {
        switch self {
        case .notRunning:
            "Run fm serve in Terminal to read images."
        case .unavailable(.pcc):
            "Apple PCC needs fm serve started from Apple's Terminal app."
        case .unavailable(.system):
            "Apple on-device isn't available on this Mac right now."
        case .limitReached:
            "Apple PCC's limit is reached. Choose Apple on-device or try later."
        case .failed:
            "The image couldn't be read. Try again."
        }
    }
}

// MARK: - Reader

/// Describes images through the `fm serve` the user keeps running in Terminal.
/// TurboCode never starts that process: PCC works only when Terminal did.
nonisolated struct AppleImageReader: Sendable {
    /// Seam for tests, so they never depend on a running `fm serve`.
    typealias Transport = @Sendable (URLRequest) async throws -> (body: Data, status: Int)

    /// `fm serve` listens here by default. Loopback only: the image must not
    /// reach another machine except through the engine the user chose.
    static let baseURL = URL(string: "http://127.0.0.1:1976")!

    let transport: Transport

    init(transport: @escaping Transport = Self.urlSessionTransport) {
        self.transport = transport
    }

    func status(of engine: ImageReaderEngine) async -> ImageReaderStatus {
        var request = URLRequest(url: Self.baseURL.appendingPathComponent("health"))
        request.timeoutInterval = 2
        guard let response = try? await transport(request), response.status == 200 else {
            return .notRunning
        }
        return ImageReaderStatus(health: response.body, engine: engine)
    }

    /// Returns the attachments in order, each with its description. One failure
    /// fails the whole send: a model told about only some of the images would
    /// answer as if the others did not exist.
    func read(
        _ attachments: [ComposerImageAttachment],
        request: String,
        engine: ImageReaderEngine
    ) async throws -> [ComposerImageAttachment] {
        try await withThrowingTaskGroup(of: (Int, ComposerImageAttachment).self) { group in
            for (index, attachment) in attachments.enumerated() {
                group.addTask {
                    var read = attachment
                    read.reading = ChatImageReading(
                        fileName: attachment.fileName,
                        reader: engine.displayName,
                        text: try await describe(attachment, request: request, engine: engine)
                    )
                    return (index, read)
                }
            }
            var results = attachments
            for try await (index, attachment) in group { results[index] = attachment }
            return results
        }
    }

    private func describe(
        _ attachment: ComposerImageAttachment,
        request userRequest: String,
        engine: ImageReaderEngine
    ) async throws -> String {
        var request = URLRequest(url: Self.baseURL.appendingPathComponent("v1/chat/completions"))
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try Self.body(for: attachment, request: userRequest, engine: engine)

        let response: (body: Data, status: Int)
        do {
            response = try await transport(request)
        } catch let error as URLError where error.code == .cannotConnectToHost
            || error.code == .networkConnectionLost {
            throw ImageReaderError.notRunning
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ImageReaderError.failed
        }
        switch response.status {
        case 200: break
        case 429: throw ImageReaderError.limitReached
        case 503: throw ImageReaderError.unavailable(engine)
        default: throw ImageReaderError.failed
        }
        guard let text = Self.content(of: response.body) else { throw ImageReaderError.failed }
        return text
    }

    // MARK: Wire format

    static let instructions = """
    You are the eyes of an assistant that cannot see. You write complete descriptions of images. \
    Quote visible text exactly in its original language, never translated, and say so when some \
    text cannot be read.
    """

    /// Two parts, because PCC otherwise either answers only the user's message,
    /// leaving nothing for later questions, or describes everything and misses
    /// the detail asked about. English keeps the wording predictable whatever
    /// language the user writes; the chat model replies in the user's own.
    static func prompt(for message: String) -> String {
        """
        The user asked the assistant this about the image:
        <message>
        \(message)
        </message>

        Write two parts in English, as plain prose, not JSON.

        Part 1: the evidence in the image for that message. Quote all the visible text near it \
        and give the state of the controls involved.

        Part 2: the whole image, from top to bottom and left to right: every area, all the \
        visible text including descriptions and notes, and every control. The assistant relies \
        on this part for later questions, so write it in full even if part 1 seems enough.
        """
    }

    static func body(
        for attachment: ComposerImageAttachment,
        request: String,
        engine: ImageReaderEngine
    ) throws -> Data {
        let image = "data:image/jpeg;base64," + attachment.modelJPEGData.base64EncodedString()
        return try JSONSerialization.data(withJSONObject: [
            "model": engine.rawValue,
            "stream": false,
            "messages": [
                ["role": "system", "content": instructions],
                ["role": "user", "content": [
                    ["type": "text", "text": prompt(for: request)],
                    ["type": "image_url", "image_url": ["url": image]],
                ]],
            ],
        ] as [String: Any])
    }

    static func content(of data: Data) -> String? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let choices = object["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let text = (message["content"] as? String)?
                  .trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return text
    }

    static let urlSessionTransport: Transport = { request in
        let (data, response) = try await URLSession.shared.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }
}
