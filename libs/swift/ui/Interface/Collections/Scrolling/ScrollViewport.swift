internal import CoreGraphics
public import Foundation
public import SwiftUI
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public enum ScrollTargetOffset: Equatable, Sendable {
    case top
    case bottom
    case leading
    case trailing
    case point(CGPoint)
    case rect(CGRect)
}

public final class ScrollToken: Sendable {
    package struct Request: Sendable {
        package let target: ScrollTargetOffset
        let motion: Motion.Timing
    }

    private let request = Mutex<(generation: UInt64, request: Request?)>((0, nil))
    private let observers = Mutex<[UUID: @MainActor @Sendable () -> Void]>([:])

    public init() {}

    public var currentGeneration: UInt64 { request.withLock { pending in pending.generation } }

    public func scrollTo(_ target: ScrollTargetOffset, motion: Motion.Timing = .instant) {
        request.withLock { pending in
            pending.generation &+= 1
            pending.request = Request(target: target, motion: motion)
        }
        let activeObservers = observers.withLock { entries in Array(entries.values) }
        _ = activeObservers.isEmpty ? nil : Task { @MainActor in activeObservers.forEach { $0() } }
    }

    package func consume(lastObserved: inout UInt64) -> Request? {
        request.withLock { pending in
            let request = pending.generation == lastObserved ? nil : pending.request
            lastObserved = pending.generation
            return request
        }
    }

    func addObserver(_ handler: @escaping @MainActor @Sendable () -> Void) -> UUID {
        let id = UUID()
        observers.withLock { entries in entries[id] = handler }
        return id
    }

    func removeObserver(_ id: UUID) { observers.withLock { entries in _ = entries.removeValue(forKey: id) } }
}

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
        let loading = shared.map(\.wrappedValue) ?? attempt?.cursor
        let wanted = isNear || loading == next ? next : nil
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

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ScrollGeometry {
    public func distance(to edge: Edge, layoutDirection: LayoutDirection = .leftToRight) -> CGFloat {
        switch edge.physical(in: layoutDirection) {
        case .top: contentOffset.y + contentInsets.top
        case .bottom: contentSize.height + contentInsets.bottom - contentOffset.y - containerSize.height
        case .leading: contentOffset.x + contentInsets.leading
        case .trailing: contentSize.width + contentInsets.trailing - contentOffset.x - containerSize.width
        }
    }

    public func overscroll(past edge: Edge, layoutDirection: LayoutDirection = .leftToRight) -> CGFloat {
        let past = -distance(to: edge, layoutDirection: layoutDirection)
        return switch edge {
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
