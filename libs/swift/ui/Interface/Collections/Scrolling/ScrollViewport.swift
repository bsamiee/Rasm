internal import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private struct ScrollPrefetch<Cursor: Hashable & Sendable, Page, Failure: Error>: ViewModifier {
    let next: Cursor?
    let edges: Edge.Set
    let screens: CGFloat
    let shared: Binding<Cursor?>?
    let load: @MainActor (Cursor) async throws(Failure) -> Page
    let apply: @MainActor (Cursor, Result<Page, Failure>) -> Void

    @Environment(\.layoutDirection) private var direction

    @State private var attempt: (id: UUID, cursor: Cursor)?
    @State private var isNear = false

    func body(content: Content) -> some View {
        let wanted = isNear || attempt?.cursor == next ? next : nil
        content.onScrollGeometryChange(for: Bool.self) { [edges, screens, direction] geometry in
            Edge.allCases.contains { edge in edges.contains(Edge.Set(edge)) && geometry.isNear(edge, within: screens, layoutDirection: direction) }
        } action: { _, near in
            isNear = near
        }.task(id: wanted) {
            switch (Task.isCancelled, wanted) {
            case (false, let cursor?): await fetch(cursor)
            case (false, nil): finish()
            case (true, _): break
            }
        }.onDisappear(perform: finish)
    }

    private func fetch(_ cursor: Cursor) async {
        let id = UUID()
        attempt = (id, cursor)
        shared?.wrappedValue = cursor
        let page = await Result { () async throws(Failure) in try await load(cursor) }
        switch attempt?.id {
        case id where !Task.isCancelled:
            finish()
            apply(cursor, page)
        case id: finish()
        default: break
        }
    }

    private func finish() {
        switch (attempt.take(), shared) {
        case (let ended?, let loading?) where loading.wrappedValue == ended.cursor: loading.wrappedValue = nil
        default: break
        }
    }
}

private struct FittedScrollHeightLayout: Layout {
    let maxHeight: CGFloat?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        switch subviews.first {
        case let subview?:
            let width = proposal.width?.nonnegativeFinite
            let ideal = subview.sizeThatFits(ProposedViewSize(width: width, height: nil))
            let height = min(ideal.height.nonnegativeFinite ?? 0, maxHeight?.nonnegativeFinite ?? .infinity, proposal.height?.nonnegativeFinite ?? .infinity)
            return CGSize(width: width ?? ideal.width.nonnegativeFinite ?? 0, height: height)
        case nil: return .zero
        }
    }

    func spacing(subviews: Subviews, cache _: inout ()) -> ViewSpacing { subviews.first?.spacing ?? .zero }

    func explicitAlignment(of guide: HorizontalAlignment, in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGFloat? {
        subviews.first?.dimensions(in: ProposedViewSize(bounds.size))[explicit: guide]
    }

    func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGFloat? {
        subviews.first?.dimensions(in: ProposedViewSize(bounds.size))[explicit: guide]
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ScrollGeometry {
    public func distance(to edge: Edge, layoutDirection: LayoutDirection = .leftToRight) -> CGFloat {
        let (left, right) = layoutDirection == .rightToLeft ? (contentInsets.trailing, contentInsets.leading) : (contentInsets.leading, contentInsets.trailing)
        return switch edge.physical(in: layoutDirection) {
        case .top: contentOffset.y + contentInsets.top
        case .bottom: contentSize.height + contentInsets.bottom - contentOffset.y - containerSize.height
        case .leading: contentOffset.x + left
        case .trailing: contentSize.width + right - contentOffset.x - containerSize.width
        }
    }

    public func overscroll(past edge: Edge, layoutDirection: LayoutDirection = .leftToRight) -> CGFloat {
        let past = -distance(to: edge, layoutDirection: layoutDirection)
        return switch edge.physical(in: layoutDirection) {
        case .top, .leading: max(0, past)
        case .bottom, .trailing: max(0, min(past, distance(to: edge.opposite, layoutDirection: layoutDirection)))
        }
    }

    public func isNear(_ edge: Edge, within screens: CGFloat, layoutDirection: LayoutDirection = .leftToRight) -> Bool {
        let viewport = edge.isHorizontal ? containerSize.width : containerSize.height
        return viewport > 0 && distance(to: edge, layoutDirection: layoutDirection) <= max(0, screens) * viewport
    }
}

extension View {
    public func fittedScrollHeight(maxHeight: CGFloat? = nil) -> some View { FittedScrollHeightLayout(maxHeight: maxHeight) { self } }

    public func scrollPrefetch<Cursor: Hashable & Sendable, Page, Failure: Error>(
        _ next: Cursor?, toward edges: Edge.Set = .bottom, within screens: CGFloat = 2, loading: Binding<Cursor?>? = nil, load: @escaping @MainActor (Cursor) async throws(Failure) -> Page,
        apply: @escaping @MainActor (Cursor, Result<Page, Failure>) -> Void
    ) -> some View { modifier(ScrollPrefetch(next: next, edges: edges, screens: screens, shared: loading, load: load, apply: apply)) }
}
