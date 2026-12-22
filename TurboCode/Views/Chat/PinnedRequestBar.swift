import SwiftUI

/// The request an answer replies to, shown at the top of the chat once the
/// message itself has scrolled off.
nonisolated struct PinnedRequest: Equatable, Sendable {
    /// Block of the original message, which is also the identifier of its turn.
    let id: String
    /// First line with text; the bar has room for one.
    let title: String
    let createdAt: Date
    /// Steps of the turn's task list, such as `2 of 5`.
    let progress: String?

    /// The request that starts the turn `turnID`. For the live reply, which is
    /// drawn after all the turns, pass nil: it answers the latest request.
    init?(turnID: String?, blocks: [ChatBlock]) {
        let index = if let turnID {
            blocks.firstIndex { $0.id == turnID }
        } else {
            blocks.lastIndex { $0.kind == .user }
        }
        guard let index, blocks[index].kind == .user else { return nil }
        let block = blocks[index]
        let text = ChatImageReference.removing(
            fileNames: block.imageThumbnails.map(\.fileName),
            from: block.text
        )
        // The chat stores the user's answer to an approval as a user block. It
        // is drawn as a small event, not as a request.
        guard !text.hasPrefix("[User approved tool action]"),
              !text.hasPrefix("[User rejected tool action:") else { return nil }
        let title = text.split(separator: "\n").lazy
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
        guard let title else { return nil }
        id = block.id
        self.title = title
        createdAt = block.createdAt
        progress = blocks[(index + 1)...]
            .prefix { $0.kind != .user }
            .last { $0.taskList != nil }?.taskList
            .map { list in "\(list.steps.count { $0.state == .done }) of \(list.steps.count)" }
    }
}

struct PinnedRequestBar: View {
    /// Space an answer must still fill below the top edge. With less, the bar
    /// would cover the next request.
    nonisolated static let clearance: CGFloat = 56

    let request: PinnedRequest
    let showOriginal: () -> Void

    var body: some View {
        Button(action: showOriginal) {
            HStack(spacing: 10) {
                Text("You, \(request.createdAt, format: .dateTime.hour().minute())")
                    .font(AppTypography.metadata)
                    .foregroundStyle(.secondary)
                Text(request.title)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 8)
                if let progress = request.progress {
                    Text(progress)
                        .font(AppTypography.metadata)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Image(systemName: "arrow.up")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 38)
            .background(.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(.separator.opacity(0.7), lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.06), radius: 6, y: 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Go to this request")
        .accessibilityLabel("Your request: \(request.title)")
        .accessibilityHint("Scrolls to the original message")
    }
}

/// Tells the timeline when this item is what the reader sees at the top edge.
///
/// Whatever crosses the edge is always laid out, so the item can answer for
/// itself. Positions of the other items would be unknown: the stack is lazy.
struct TopEdgeReader: ViewModifier {
    nonisolated static let coordinateSpace = "message-timeline"

    let id: String
    /// Identifier of the item at the top edge, shared by the whole timeline.
    @Binding var topItemID: String?

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: Bool.self) { proxy in
                let frame = proxy.frame(in: .named(Self.coordinateSpace))
                return frame.minY < 0 && frame.maxY > PinnedRequestBar.clearance
            } action: { crossesTopEdge in
                if crossesTopEdge {
                    topItemID = id
                } else if topItemID == id {
                    topItemID = nil
                }
            }
            // A long jump can remove the item before it reports leaving.
            .onDisappear {
                if topItemID == id { topItemID = nil }
            }
    }
}
