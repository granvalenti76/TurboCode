import SwiftUI

/// The description a text-only model received in place of the user's image.
/// Shown so the user can tell a wrong answer from a wrong reading.
struct ImageReadingDisclosure: View {
    let readings: [ChatImageReading]
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) { isExpanded.toggle() }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "eye")
                        .accessibilityHidden(true)
                    Text("Read by \(readings.first?.reader ?? "")")
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .accessibilityHidden(true)
                }
                .font(AppTypography.metadata)
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(isExpanded ? "Hides the image description" : "Shows the image description")

            if isExpanded {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(readings.enumerated()), id: \.offset) { _, reading in
                        VStack(alignment: .leading, spacing: 3) {
                            if readings.count > 1 {
                                Text(reading.fileName).font(AppTypography.metadata).bold()
                            }
                            Text(reading.text)
                                .font(AppTypography.metadata)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
        }
    }
}
