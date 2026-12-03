import SwiftUI

/// Lays its subviews out left to right at their ideal sizes, starting a new
/// line when the next one would not fit. Its ideal size is everything on
/// one line. A subview wider than the whole width gets that width, so a long
/// title truncates rather than overflowing.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 6

    struct Placement: Equatable {
        var origin: CGPoint
        var size: CGSize
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let placements = Self.arrange(sizes: subviews.map { $0.sizeThatFits(.unspecified) }, width: proposal.width, spacing: spacing, lineSpacing: lineSpacing)
        return Self.bounds(of: placements)
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        let placements = Self.arrange(sizes: subviews.map { $0.sizeThatFits(.unspecified) }, width: bounds.width, spacing: spacing, lineSpacing: lineSpacing)
        for (subview, placement) in zip(subviews, placements) {
            subview.place(
                at: CGPoint(x: bounds.minX + placement.origin.x, y: bounds.minY + placement.origin.y),
                proposal: ProposedViewSize(placement.size)
            )
        }
    }

    /// Where each subview goes, given its ideal size and the width available
    /// (nil or infinite: one line).
    static func arrange(sizes: [CGSize], width: CGFloat?, spacing: CGFloat, lineSpacing: CGFloat) -> [Placement] {
        let limit = width.flatMap { $0.isFinite ? max($0, 0) : nil } ?? .infinity
        var placements: [Placement] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        var lineIsEmpty = true
        for ideal in sizes {
            let size = CGSize(width: min(ideal.width, limit), height: ideal.height)
            if !lineIsEmpty, x + spacing + size.width > limit {
                x = 0
                y += lineHeight + lineSpacing
                lineHeight = 0
                lineIsEmpty = true
            }
            let originX = lineIsEmpty ? 0 : x + spacing
            placements.append(Placement(origin: CGPoint(x: originX, y: y), size: size))
            x = originX + size.width
            lineHeight = max(lineHeight, size.height)
            lineIsEmpty = false
        }
        return placements
    }

    static func bounds(of placements: [Placement]) -> CGSize {
        CGSize(
            width: placements.map { $0.origin.x + $0.size.width }.max() ?? 0,
            height: placements.map { $0.origin.y + $0.size.height }.max() ?? 0
        )
    }
}
