internal import Algorithms
public import CoreGraphics
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

enum FittedContent: Layout, Equatable {
    case limited(CGFloat)
    case bounded(width: Extent?, height: Extent?)
    case balanced(precision: CGFloat)
    case scrollHeight(CGFloat?)
    case report

    struct Measurement {
        let layout: FittedContent
        let room: ProposedViewSize
        let proposal: ProposedViewSize?
        let size: CGSize
        let idealWidth: CGFloat

        func placement(in bounds: CGRect) -> ProposedViewSize { proposal ?? ProposedViewSize(bounds.size) }
    }

    func makeCache(subviews _: Subviews) -> Measurement? { nil }

    func sizeThatFits(proposal room: ProposedViewSize, subviews: Subviews, cache: inout Measurement?) -> CGSize { measure(subviews, in: room, cache: &cache).size }

    func placeSubviews(in bounds: CGRect, proposal room: ProposedViewSize, subviews: Subviews, cache: inout Measurement?) {
        let measurement = measure(subviews, in: room, cache: &cache)
        subviews.first?.place(at: bounds.origin, proposal: measurement.placement(in: bounds))
        subviews.dropFirst().first?.place(at: bounds.origin, proposal: ProposedViewSize(width: measurement.idealWidth, height: 0))
    }

    func spacing(subviews: Subviews, cache _: inout Measurement?) -> ViewSpacing { subviews.first?.spacing ?? .zero }

    func explicitAlignment(of guide: HorizontalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Measurement?) -> CGFloat? {
        subviews.first?.dimensions(in: measure(subviews, in: proposal, cache: &cache).placement(in: bounds))[explicit: guide]
    }

    func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Measurement?) -> CGFloat? {
        subviews.first?.dimensions(in: measure(subviews, in: proposal, cache: &cache).placement(in: bounds))[explicit: guide]
    }

    private func measure(_ subviews: Subviews, in room: ProposedViewSize, cache: inout Measurement?) -> Measurement {
        let measurement = cache.flatMap { $0.layout == self && $0.room == room ? $0 : nil } ?? fitted(subviews, in: room)
        cache = measurement
        return measurement
    }

    private func fitted(_ subviews: Subviews, in room: ProposedViewSize) -> Measurement {
        let content = subviews.first
        func fit(_ proposal: ProposedViewSize, ideal: CGSize? = nil) -> Measurement {
            let size = (proposal == .unspecified ? ideal : nil) ?? content?.sizeThatFits(proposal) ?? .zero
            return Measurement(layout: self, room: room, proposal: proposal, size: size, idealWidth: ideal?.width.nonnegativeFinite ?? 0)
        }
        switch self {
        case .scrollHeight(let limit):
            let width = room.width?.nonnegativeFinite
            let natural = content?.sizeThatFits(ProposedViewSize(width: width, height: nil)) ?? .zero
            let height = min(natural.height.nonnegativeFinite ?? 0, limit?.nonnegativeFinite ?? .infinity, room.height?.nonnegativeFinite ?? .infinity)
            let size = content == nil ? .zero : CGSize(width: width ?? natural.width.nonnegativeFinite ?? 0, height: height)
            return Measurement(layout: self, room: room, proposal: nil, size: size, idealWidth: 0)
        case .report: return fit(room, ideal: subviews.count < 2 ? nil : content?.sizeThatFits(.unspecified))
        case .bounded(let width, let height):
            func bound(_ available: CGFloat?, by extent: Extent?, ideal: CGFloat?) -> CGFloat? {
                switch extent {
                case .points(let length)?: length.nonnegativeFinite.map { min($0, available ?? $0) } ?? available
                case .fraction?, .content?: available.flatMap { extent?.resolve(in: $0, content: ideal) } ?? available
                case nil: available
                }
            }
            let ideal = width == .content || height == .content ? content?.sizeThatFits(.unspecified) : nil
            let proposal = ProposedViewSize(width: bound(room.width, by: width, ideal: ideal?.width), height: bound(room.height, by: height, ideal: ideal?.height))
            return Measurement(layout: self, room: room, proposal: nil, size: fit(proposal, ideal: ideal).size, idealWidth: 0)
        case .limited(let limit):
            let ideal = content?.sizeThatFits(.unspecified)
            return fit(ProposedViewSize(width: min(ideal?.width ?? 0, room.width?.nonnegativeFinite ?? limit, limit), height: room.height), ideal: ideal)
        case .balanced(let precision):
            let ideal = content?.sizeThatFits(.unspecified)
            let wrapped = fit(ProposedViewSize(width: room.width?.nonnegativeFinite, height: nil), ideal: ideal)
            let lines = ideal?.height.positiveFinite.map { (wrapped.size.height / $0).rounded() } ?? 1
            let first = Int(exactly: (wrapped.idealWidth / lines / precision).rounded(.down))
            let last = Int(exactly: (wrapped.size.width / precision).rounded(.up))
            let range = first.flatMap { lower in last.flatMap { lines > 1 && lines.isFinite && lower >= 0 && lower < $0 ? lower..<$0 : nil } }
            return range.map { range in
                func candidate(_ step: Int) -> Measurement { fit(ProposedViewSize(width: CGFloat(step) * precision, height: nil), ideal: ideal) }
                let step = range.partitioningIndex { candidate($0).size.height <= wrapped.size.height }
                let chosen = step == range.endIndex ? wrapped : candidate(step)
                return chosen.size.height <= wrapped.size.height ? chosen : wrapped
            } ?? wrapped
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

public enum Extent: Hashable, Sendable {
    case points(CGFloat)
    case fraction(CGFloat)
    case content

    public func resolve(in limit: CGFloat, content: CGFloat? = nil) -> CGFloat? {
        let length: CGFloat? =
            switch self {
            case .points(let length): length
            case .fraction(let share): share <= 1 ? share * limit : nil
            case .content: content
            }
        return limit.positiveFinite.flatMap { limit in length?.positiveFinite.map { min($0, limit) } }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func fittedScrollHeight(maxHeight: CGFloat? = nil) -> some View {
        let layout = FittedContent.scrollHeight(maxHeight)
        return layout { self }
    }

    public func fittedWidth(maxWidth limit: CGFloat = .infinity) -> some View {
        let layout = FittedContent.limited(limit.isNaN ? .infinity : max(0, limit))
        return layout { self }
    }

    public func balancedLines(precision: CGFloat = 1) -> some View {
        let layout = FittedContent.balanced(precision: precision.positiveFinite ?? 1)
        return layout { self }
    }

    public func helpWhenTruncated(_ text: Text) -> some View { modifier(TruncationHelp(text: text)) }

    func reportsIdealWidth(_ report: @escaping (CGFloat) -> Void, enabled: Bool = true) -> some View {
        FittedContent.report {
            self
            enabled ? Color.clear.onGeometryChange(for: CGFloat.self, of: \.size.width, action: report).allowsHitTesting(false).accessibilityHidden(true) : nil
        }
    }
}
