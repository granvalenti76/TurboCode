import SwiftUI

/// Offers to commit what the chat edited, under its latest receipt. Shown only
/// while Git still lists those files, so it goes away once they are committed.
struct CommitRequestBar: View {
    @Environment(ChatStore.self) private var chatStore
    /// Last known offers. A reload empties the diffs for a moment, and the
    /// buttons must not blink, nor the chat move, each time.
    @State private var offers: [CommitRequest] = []

    /// Nil while the diffs are loading.
    private var currentOffers: [CommitRequest]? {
        guard !chatStore.isLoadingDiffs else { return nil }
        let edited = ChatEditedFiles.paths(in: chatStore.blocks)
        let files = chatStore.diffSections.map(\.path)
        return CommitRequest.offers(
            chatFiles: files.filter {
                ChatEditedFiles.contains($0, in: edited, workspaceRoot: chatStore.workspaceRoot)
            },
            allFiles: files
        )
    }

    var body: some View {
        HStack(spacing: 8) {
            ForEach(offers) { offer in
                Button(offer.title) {
                    chatStore.composerViewModel.messageText = offer.draft(
                        addingTo: chatStore.composerViewModel.messageText,
                        replacing: offers
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .help("Prepare a commit request in the composer")
            }
            Spacer(minLength: 0)
        }
        .lineLimit(1)
        .onChange(of: currentOffers, initial: true) { _, current in
            if let current { offers = current }
        }
    }
}
