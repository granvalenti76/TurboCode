import AppKit
import SwiftUI

/// Settings › Providers › Images: which Apple model describes images for chat
/// models that cannot see them. Off by default, because PCC sends the image to
/// Apple. The engine chosen here is only the default; the composer offers the
/// same choice for each message.
struct ImageReaderSettingsSection: View {
    @Environment(SettingsStore.self) private var settings
    @State private var status: ImageReaderStatus?
    @State private var checkCount = 0
    @State private var didCopy = false

    private static let command = "fm serve"

    var body: some View {
        let s = Bindable(settings)
        Section {
            Toggle(isOn: s.imageReaderEnabled) {
                Text("Read images for models without vision")
                Text("Models that support images still receive them directly.")
            }
            if settings.imageReaderEnabled {
                Picker("Read with", selection: s.imageReaderEngine) {
                    ForEach(ImageReaderEngine.allCases) { Text($0.displayName).tag($0) }
                }
                LabeledContent("Status") {
                    HStack {
                        statusView
                        Button("Check Again") { checkCount += 1 }
                            .disabled(status == nil)
                    }
                }
                LabeledContent {
                    HStack {
                        Text(Self.command).font(.body.monospaced()).textSelection(.enabled)
                        Button(didCopy ? "Copied" : "Copy") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(Self.command, forType: .string)
                            didCopy = true
                        }
                    }
                } label: {
                    Text("Run in Terminal")
                    Text("Keep the window open while you use images.")
                }
            }
        } header: {
            Text("Images")
        } footer: {
            if settings.imageReaderEnabled {
                Text(settings.imageReaderEngine == .pcc
                    ? "Images are sent to Apple Private Cloud Compute, which has a daily limit. You can choose another reader for each message."
                    : "Images are read on this Mac. You can choose another reader for each message.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: "\(settings.imageReaderEnabled)-\(settings.imageReaderEngine.rawValue)-\(checkCount)") {
            guard settings.imageReaderEnabled else { return }
            status = nil
            let result = await AppleImageReader().status(of: settings.imageReaderEngine)
            guard !Task.isCancelled else { return }
            status = result
        }
    }

    @ViewBuilder
    private var statusView: some View {
        switch status {
        case nil:
            ProgressView().controlSize(.small)
        case .ready:
            Label("Ready", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .approachingLimit:
            Label("Close to the daily limit", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
        case .limitReached:
            Label("Daily limit reached", systemImage: "exclamationmark.triangle").foregroundStyle(.red)
        case .unavailable:
            Label(
                settings.imageReaderEngine == .pcc ? "Start fm serve from Apple's Terminal" : "Not available on this Mac",
                systemImage: "exclamationmark.triangle"
            )
            .foregroundStyle(.orange)
        case .notRunning:
            Label("fm serve is not running", systemImage: "xmark.circle").foregroundStyle(.secondary)
        }
    }
}
