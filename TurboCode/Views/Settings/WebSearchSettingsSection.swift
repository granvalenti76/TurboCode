import SwiftUI

/// Web Search providers in Settings › Permissions: a SearXNG instance and a
/// Brave Search key.
///
/// It lives in Permissions because a provider lets a session send queries off
/// the Mac. Configuring one does not turn anything on: it only makes the Web
/// Search switch appear next to the connectors when a session starts. With
/// both configured, SearXNG is tried first because it is free.
struct WebSearchSettingsSection: View {
    @Environment(SettingsStore.self) private var settings

    /// An entry field for replacing the key, never a mirror of the stored one.
    @State private var draft = ""
    @State private var status: Status?
    @State private var isVerifying = false
    @State private var searxngStatus: Status?
    @State private var isVerifyingSearXNG = false

    /// The public instance directory the user picks URLs from.
    private static let instanceDirectory = URL(string: "https://searx.space")!

    private enum Status: Equatable {
        case info(String)
        case failure(String)
    }

    var body: some View {
        let s = Bindable(settings)
        Section {
            Toggle(isOn: s.searxngEnabled) {
                Text("Use SearXNG first")
                Text("Free metasearch. Results are short summaries from several engines. Brave, when a key is saved, answers only if SearXNG fails.")
            }
            LabeledContent {
                HStack {
                    TextField("https://searx.example.org", text: s.searxngURL)
                        .textFieldStyle(.roundedBorder)
                        .labelsHidden()
                        .autocorrectionDisabled()
                    Button("Verify") { Task { await verifySearXNG() } }
                        .disabled(isVerifyingSearXNG || SearXNGClient(instance: settings.searxngURL) == nil)
                }
            } label: {
                Text("SearXNG instance")
                HStack(spacing: 4) {
                    Text("The instance must allow JSON results.")
                    Link("Public instances", destination: Self.instanceDirectory)
                }
            }
            if !settings.searxngURL.isEmpty, SearXNGClient(instance: settings.searxngURL) == nil {
                Label("Enter an http or https URL.", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            statusView(searxngStatus, isWorking: isVerifyingSearXNG)

            LabeledContent {
                HStack {
                    SecureField("Subscription token", text: $draft)
                        .textFieldStyle(.roundedBorder)
                        .labelsHidden()
                        .onSubmit(save)
                    Button("Save", action: save)
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } label: {
                Text("Brave Search API key")
                Text("Paid, with pages' relevant text extracted. Searches send only the query to Brave; the key stays in the Keychain.")
            }

            if settings.webSearchCredentialConfigured {
                HStack {
                    Label("Key saved", systemImage: "checkmark.circle")
                        .foregroundStyle(.green)
                    Spacer()
                    if isVerifying {
                        ProgressView().controlSize(.small)
                    }
                    Button("Verify") { Task { await verify() } }
                        .disabled(isVerifying)
                        .help("Runs one search, which counts against your Brave quota.")
                    Button("Remove Key", role: .destructive, action: remove)
                }
            } else {
                Label("No key saved", systemImage: "key.slash")
                    .foregroundStyle(.secondary)
            }

            statusView(status, isWorking: false)
        } header: {
            Text("Web Search")
        } footer: {
            Text("Either provider adds a Web Search switch to new Coding and Studio sessions. It is off until you turn it on.")
        }
    }

    @ViewBuilder
    private func statusView(_ status: Status?, isWorking: Bool) -> some View {
        if isWorking {
            ProgressView().controlSize(.small)
        }
        switch status {
        case .info(let text):
            Text(text).font(.caption).foregroundStyle(.secondary)
        case .failure(let text):
            Label(text, systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.red)
        case nil:
            EmptyView()
        }
    }

    /// One real search: proves the instance answers and allows JSON, which
    /// many public instances do not.
    private func verifySearXNG() async {
        guard let client = SearXNGClient(instance: settings.searxngURL) else { return }
        isVerifyingSearXNG = true
        defer { isVerifyingSearXNG = false }
        do {
            let hits = try await client.webResults(for: WebSearchQuery(query: "SearXNG", maximumTokens: 1_024))
            searxngStatus = .info("The instance works: \(hits.count) results.")
        } catch {
            searxngStatus = .failure(error.localizedDescription)
        }
    }

    private func save() {
        do {
            try settings.saveWebSearchKey(draft)
            draft = ""
            status = .info("Saved. Turn on Web Search from a new session's connector row.")
        } catch {
            status = .failure(error.localizedDescription)
        }
    }

    private func remove() {
        do {
            try settings.removeWebSearchKey()
            status = nil
        } catch {
            status = .failure(error.localizedDescription)
        }
    }

    /// One real search at Brave's minimum budget: the cheapest call that
    /// proves the key works and returns the quota headers.
    private func verify() async {
        isVerifying = true
        defer { isVerifying = false }
        do {
            let result = try await BraveSearchClient.live.search(
                WebSearchQuery(query: "Brave Search API", maximumTokens: 1_024)
            )
            if let remaining = result.quota?.monthlyRemaining,
               let limit = result.quota?.monthlyLimit {
                status = .info("The key works. \(remaining) of \(limit) searches left this month.")
            } else {
                status = .info("The key works.")
            }
        } catch {
            status = .failure(error.localizedDescription)
        }
    }
}
