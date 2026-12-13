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

// --- [MODELS] --------------------------------------------------------------------------

public struct ScrollPrefetchState<Generation: Equatable & Sendable, Cursor: Hashable & Sendable>: Equatable, Sendable {
    // --- [TYPES]

    public struct Request: Equatable, Sendable {
        public let attachment: UInt
        public let generation: Generation
        public let cursor: Cursor

        public init(attachment: UInt, generation: Generation, cursor: Cursor) {
            self.attachment = attachment
            self.generation = generation
            self.cursor = cursor
        }
    }

    // --- [STATE]

    public private(set) var attachment: UInt = 0
    public private(set) var nearEdges: Set<Edge> = []
    public private(set) var activeRequest: Request?
    public private(set) var completedGeneration: Generation?
    public private(set) var completedCursors: Set<Cursor> = []

    public init() {}

    public var isNear: Bool { !nearEdges.isEmpty }

    // --- [TRANSITIONS]

    public mutating func setNear(_ near: Bool, edge: Edge, attachment: UInt) {
        let updated = near ? nearEdges.union([edge]) : nearEdges.subtracting([edge])
        setNearEdges(updated, attachment: attachment)
    }

    public mutating func setNearEdges(_ edges: Set<Edge>, attachment: UInt) {
        switch self.attachment {
        case attachment: nearEdges = edges
        default: break
        }
    }

    public func currentRequest(generation: Generation, cursor: Cursor?) -> Request? { cursor.map { Request(attachment: attachment, generation: generation, cursor: $0) } }

    public func candidate(generation: Generation, cursor: Cursor?, isLoading: Bool) -> Request? {
        currentRequest(generation: generation, cursor: cursor).flatMap { request in
            let eligible = isNear && !isLoading && (completedGeneration != generation || !completedCursors.contains(request.cursor))
            return request == activeRequest || eligible ? request : nil
        }
    }

    public mutating func canBegin(_ request: Request, current: Request?, isLoading: Bool) -> Bool {
        let completed = completedGeneration == request.generation && completedCursors.contains(request.cursor)
        switch (activeRequest, current) {
        case (nil, let current?) where current == request && request.attachment == attachment && isNear && !isLoading && !completed:
            completedCursors = completedGeneration == request.generation ? completedCursors : []
            completedGeneration = request.generation
            activeRequest = request
            return true
        default: return false
        }
    }

    public mutating func complete(_ request: Request, current: Request?, succeeded: Bool) -> Bool {
        let wasActive = activeRequest == request
        cancel(request)
        let matches = wasActive && current == request && request.attachment == attachment
        switch (matches, succeeded) {
        case (true, true): _ = completedCursors.insert(request.cursor)
        case (false, _), (_, false): break
        }
        return matches
    }

    public mutating func cancel(_ request: Request) { activeRequest = activeRequest == request ? nil : activeRequest }

    public mutating func invalidateOnDisappear() {
        attachment &+= 1
        nearEdges = []
        activeRequest = nil
        completedGeneration = nil
        completedCursors = []
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public final class ScrollToken: Sendable {
    package struct Request: Sendable {
        package let target: ScrollTargetOffset
        let motion: MotionScale.Token
    }

    private let request = Mutex<(generation: UInt64, request: Request?)>((0, nil))
    private let observers = Mutex<[UUID: @MainActor @Sendable () -> Void]>([:])

    public init() {}

    public var currentGeneration: UInt64 { request.withLock { pending in pending.generation } }

    public func scrollTo(_ target: ScrollTargetOffset, motion: MotionScale.Token = .instant) {
        request.withLock { pending in
            pending.generation &+= 1
            pending.request = Request(target: target, motion: motion)
        }
        let activeObservers = observers.withLock { entries in Array(entries.values) }
        switch activeObservers {
        case []: break
        case let handlers: _ = Task { @MainActor in handlers.forEach { $0() } }
        }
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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ScrollGeometry {
    public func isNear(_ edge: Edge, within screens: CGFloat, layoutDirection: LayoutDirection = .leftToRight) -> Bool {
        let visible = visibleRect
        let (remaining, axisLength): (CGFloat, CGFloat) =
            switch (edge, layoutDirection) {
            case (.top, _): (visible.minY, visible.height)
            case (.bottom, _): (contentSize.height - visible.maxY, visible.height)
            case (.leading, .leftToRight), (.trailing, .rightToLeft): (visible.minX, visible.width)
            case (.trailing, .leftToRight), (.leading, .rightToLeft): (contentSize.width - visible.maxX, visible.width)
            @unknown default: (.infinity, 0)
            }
        return axisLength > 0 && axisLength.isFinite && remaining.isFinite && screens.isFinite && remaining / axisLength <= max(0, screens)
    }
}

extension View {
    public func fittedScrollHeight(maxHeight: CGFloat? = nil) -> some View {
        FittedScrollHeightLayout(maxHeight: maxHeight) { self }
    }

    public func scrollPrefetch<Generation: Equatable & Sendable, Cursor: Hashable & Sendable, Page, Failure: Error>(
        next: @escaping @MainActor () -> (generation: Generation, cursor: Cursor?), toward edge: Edge = .bottom, within screens: CGFloat = 2, isLoading: @escaping @MainActor () -> Bool = { false },
        load: @escaping @MainActor (Cursor) async throws(Failure) -> Page, apply: @escaping @MainActor (Cursor, Result<Page, Failure>) -> Void
    ) -> some View { modifier(ScrollPrefetchModifier(next: next, edges: [edge], screens: screens, isLoading: isLoading, load: load, apply: apply)) }

    public func scrollPrefetch<Generation: Equatable & Sendable, Cursor: Hashable & Sendable, Page, Failure: Error>(
        next: @escaping @MainActor () -> (generation: Generation, cursor: Cursor?), toward edges: Set<Edge>, within screens: CGFloat = 2, isLoading: @escaping @MainActor () -> Bool = { false },
        load: @escaping @MainActor (Cursor) async throws(Failure) -> Page, apply: @escaping @MainActor (Cursor, Result<Page, Failure>) -> Void
    ) -> some View { modifier(ScrollPrefetchModifier(next: next, edges: edges, screens: screens, isLoading: isLoading, load: load, apply: apply)) }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct FittedScrollHeightLayout: Layout {
    let maxHeight: CGFloat?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        switch subviews.first {
        case let subview?:
            let width = proposal.width
            let ideal = subview.sizeThatFits(ProposedViewSize(width: width, height: nil))
            let resolvedWidth = width ?? (ideal.width.isFinite ? ideal.width : 0)
            let resolvedIdeal = ideal.height.isFinite ? max(0, ideal.height) : 0
            let limit = [maxHeight, proposal.height].compactMap { value in value.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } }.min()
            return CGSize(width: max(0, resolvedWidth), height: limit.map { min(resolvedIdeal, $0) } ?? resolvedIdeal)
        case nil: return .zero
        }
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
    }
}

private struct ScrollPrefetchModifier<Generation: Equatable & Sendable, Cursor: Hashable & Sendable, Page, Failure: Error>: ViewModifier {
    private struct ProximitySnapshot: Equatable, Sendable {
        let attachment: UInt
        let nearEdges: Set<Edge>
    }

    private enum Flight {
        case idle
        case loading(waiting: AsyncStream<Void>.Continuation?)
    }

    let next: @MainActor () -> (generation: Generation, cursor: Cursor?)
    let edges: Set<Edge>
    let screens: CGFloat
    let isLoading: @MainActor () -> Bool
    let load: @MainActor (Cursor) async throws(Failure) -> Page
    let apply: @MainActor (Cursor, Result<Page, Failure>) -> Void

    @Environment(\.layoutDirection) private var direction
    @State private var state = ScrollPrefetchState<Generation, Cursor>()
    @State private var flight = Flight.idle

    private func prefetch(_ request: ScrollPrefetchState<Generation, Cursor>.Request) async {
        switch flight {
        case .loading(let waiting):
            let (completion, continuation) = AsyncStream<Void>.makeStream()
            flight = .loading(waiting: continuation)
            waiting?.finish()
            var iterator = completion.makeAsyncIterator()
            _ = await iterator.next()
        case .idle: break
        }

        let latest = next()
        let current = state.currentRequest(generation: latest.generation, cursor: latest.cursor)
        let admitted = !Task.isCancelled && state.canBegin(request, current: current, isLoading: isLoading()) ? request : nil
        switch admitted {
        case nil: break
        case let request?:
            flight = .loading(waiting: nil)
            defer {
                state.cancel(request)
                releaseFlight()
            }
            let result = await Result { () async throws(Failure) in try await load(request.cursor) }
            let finished = next()
            let latest = state.currentRequest(generation: finished.generation, cursor: finished.cursor)
            let succeeded =
                switch result {
                case .success: true
                case .failure: false
                }
            let delivery = !Task.isCancelled && state.complete(request, current: latest, succeeded: succeeded) ? result : nil
            switch delivery {
            case let outcome?: apply(request.cursor, outcome)
            case nil: break
            }
        }
    }

    private func releaseFlight() {
        switch flight {
        case .loading(let waiting):
            flight = .idle
            waiting?.finish()
        case .idle: break
        }
    }

    func body(content: Content) -> some View {
        let attachment = state.attachment
        let snapshot = next()
        let candidate = state.candidate(generation: snapshot.generation, cursor: snapshot.cursor, isLoading: isLoading())
        return content.onScrollGeometryChange(for: ProximitySnapshot.self) { geometry in
            let active = Set(edges.filter { edge in geometry.isNear(edge, within: screens, layoutDirection: direction) })
            return ProximitySnapshot(attachment: attachment, nearEdges: active)
        } action: { _, measured in
            state.setNearEdges(measured.nearEdges, attachment: measured.attachment)
        }.task(id: candidate) {
            switch (Task.isCancelled, candidate) {
            case (false, let request?): await prefetch(request)
            default: break
            }
        }.onDisappear {
            state.invalidateOnDisappear()
            switch flight {
            case .loading(let waiting):
                flight = .loading(waiting: nil)
                waiting?.finish()
            case .idle: break
            }
        }
    }
}
