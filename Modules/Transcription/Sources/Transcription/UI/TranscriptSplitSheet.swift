import SwiftUI

/// Chooses where one turn becomes two.
///
/// The words are laid out as they read, and clicking a word puts the break in
/// front of it. The two halves are previewed with the times they will get, so
/// an estimated boundary is visible before it is committed.
struct TranscriptSplitSheet: View {
    let viewModel: TranscriptViewModel
    let segment: TranscriptSegment

    @State private var splitIndex: Int?
    @Environment(\.dismiss) private var dismiss

    private var tokens: [TranscriptSplitToken] { viewModel.splitTokens(for: segment) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Split this turn").font(.title3)
            Text(tokens.contains { !$0.isTimed }
                 ? "Click the first word of the second half. This turn has no word timings, so the boundary will be estimated from where the break falls in the text and both halves marked as estimated timing."
                 : "Click the first word of the second half. Each half keeps the recognizer's timing for its own words.")
                .font(.caption)
                .foregroundStyle(.secondary)

            ScrollView {
                FlowLayout(spacing: 4, lineSpacing: 4) {
                    ForEach(tokens) { token in
                        Button {
                            splitIndex = token.index == 0 ? nil : token.index
                        } label: {
                            HStack(spacing: 0) {
                                if let splitIndex, splitIndex == token.index {
                                    Rectangle()
                                        .fill(Color.accentColor)
                                        .frame(width: 2, height: 18)
                                        .padding(.trailing, 3)
                                }
                                Text(token.text)
                                    .foregroundStyle(token.index == 0 ? Color.secondary : Color.primary)
                            }
                            .padding(.horizontal, 5)
                            .padding(.vertical, 3)
                            .background(background(for: token), in: RoundedRectangle(cornerRadius: 5))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(token.index == 0)
                        .help(token.index == 0 ? "The first word always starts the first half." : "Begin the second half here")
                    }
                }
                .padding(8)
            }
            .frame(minHeight: 120, maxHeight: 260)
            .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))

            if let splitIndex {
                let head = tokens[..<splitIndex]
                let tail = tokens[splitIndex...]
                VStack(alignment: .leading, spacing: 6) {
                    preview(number: 1, tokens: Array(head), startMs: segment.startMs, endMs: head.last?.endMs ?? segment.endMs)
                    preview(number: 2, tokens: Array(tail), startMs: tail.first?.startMs ?? segment.startMs, endMs: segment.endMs)
                }
            } else {
                Text("No break chosen yet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Split") {
                    guard let splitIndex else { return }
                    viewModel.split(segmentID: segment.id, beforeToken: splitIndex)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(splitIndex == nil)
            }
        }
        .padding(16)
        .frame(width: 560)
    }

    private func background(for token: TranscriptSplitToken) -> Color {
        guard let splitIndex else { return .clear }
        return token.index >= splitIndex ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.08)
    }

    @ViewBuilder
    private func preview(number: Int, tokens: [TranscriptSplitToken], startMs: Int, endMs: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(number). \(TranscriptTimecode.string(fromMilliseconds: startMs)) – \(TranscriptTimecode.string(fromMilliseconds: endMs)) · \(segment.speakerLabel)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            Text(tokens.map(\.text).joined(separator: " "))
                .lineLimit(3)
        }
    }
}
