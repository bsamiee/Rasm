internal import Algorithms
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private enum FittedWidth: Layout, Equatable {
    case limited(CGFloat)
    case balanced(precision: CGFloat)
    case report

    struct Measurement {
        let layout: FittedWidth
        let room: ProposedViewSize
        let proposal: ProposedViewSize
        let size: CGSize
        let idealWidth: CGFloat
    }

    func makeCache(subviews _: Subviews) -> Measurement? { nil }

    func sizeThatFits(proposal room: ProposedViewSize, subviews: Subviews, cache: inout Measurement?) -> CGSize { measure(subviews, in: room, cache: &cache).size }

    func placeSubviews(in bounds: CGRect, proposal room: ProposedViewSize, subviews: Subviews, cache: inout Measurement?) {
        let measurement = measure(subviews, in: room, cache: &cache)
        subviews.first?.place(at: bounds.origin, proposal: measurement.proposal)
        subviews.dropFirst().first?.place(at: bounds.origin, proposal: ProposedViewSize(width: measurement.idealWidth, height: 0))
    }

    func spacing(subviews: Subviews, cache _: inout Measurement?) -> ViewSpacing { subviews.first?.spacing ?? .zero }

    func explicitAlignment(of guide: HorizontalAlignment, in _: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Measurement?) -> CGFloat? {
        subviews.first?.dimensions(in: measure(subviews, in: proposal, cache: &cache).proposal)[explicit: guide]
    }

    func explicitAlignment(of guide: VerticalAlignment, in _: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Measurement?) -> CGFloat? {
        subviews.first?.dimensions(in: measure(subviews, in: proposal, cache: &cache).proposal)[explicit: guide]
    }

    private func measure(_ subviews: Subviews, in room: ProposedViewSize, cache: inout Measurement?) -> Measurement {
        switch cache {
        case let previous? where previous.layout == self && previous.room == room: return previous
        default:
            let measurement = fitted(subviews, in: room)
            cache = measurement
            return measurement
        }
    }

    private func fitted(_ subviews: Subviews, in room: ProposedViewSize) -> Measurement {
        let content = subviews.first
        let ideal = self == .report && subviews.count < 2 ? nil : content?.sizeThatFits(.unspecified)
        func fit(_ proposal: ProposedViewSize) -> Measurement {
            let size = (proposal == .unspecified ? ideal : nil) ?? content?.sizeThatFits(proposal) ?? .zero
            return Measurement(layout: self, room: room, proposal: proposal, size: size, idealWidth: ideal?.width.nonnegativeFinite ?? 0)
        }
        switch self {
        case .report: return fit(room)
        case .limited(let limit): return fit(ProposedViewSize(width: min(ideal?.width ?? 0, room.width?.nonnegativeFinite ?? limit, limit), height: room.height))
        case .balanced(let precision):
            let wrapped = fit(ProposedViewSize(width: room.width?.nonnegativeFinite, height: nil))
            let lines = ideal?.height.positiveFinite.map { (wrapped.size.height / $0).rounded() } ?? 1
            let first = Int(exactly: (wrapped.idealWidth / lines / precision).rounded(.down))
            let last = Int(exactly: (wrapped.size.width / precision).rounded(.up))
            switch (first, last) {
            case (let first?, let last?) where lines > 1 && lines.isFinite && first >= 0 && first < last:
                func candidate(_ step: Int) -> Measurement { fit(ProposedViewSize(width: CGFloat(step) * precision, height: nil)) }
                let step = (first..<last).partitioningIndex { candidate($0).size.height <= wrapped.size.height }
                let chosen = step == last ? wrapped : candidate(step)
                return chosen.size.height <= wrapped.size.height ? chosen : wrapped
            default: return wrapped
            }
        }
    }
}

private struct TruncationHelp: ViewModifier {
    let text: Text
    @State private var isCut = false

    func body(content: Content) -> some View {
        content.onPreferenceChange(Text.LayoutKey.self) { layouts in isCut = layouts.contains { $0.layout.isTruncated } }.background { isCut ? Color.clear.help(text).accessibilityHidden(true) : nil }
            .accessibilityHint(text, isEnabled: isCut)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func fittedWidth(maxWidth limit: CGFloat = .infinity) -> some View {
        let layout = FittedWidth.limited(limit.isNaN ? .infinity : max(0, limit))
        return layout { self }
    }

    public func balancedLines(precision: CGFloat = 1) -> some View {
        let layout = FittedWidth.balanced(precision: precision.positiveFinite ?? 1)
        return layout { self }
    }

    public func helpWhenTruncated(_ text: Text) -> some View { modifier(TruncationHelp(text: text)) }

    func reportsIdealWidth(_ report: @escaping (CGFloat) -> Void, enabled: Bool = true) -> some View {
        FittedWidth.report {
            self
            enabled ? Color.clear.onGeometryChange(for: CGFloat.self, of: \.size.width, action: report).allowsHitTesting(false).accessibilityHidden(true) : nil
        }
    }
}
