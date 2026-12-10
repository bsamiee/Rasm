public import CoreGraphics
public import SwiftUI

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
        guard self.attachment == attachment else { return }
        if near {
            nearEdges.insert(edge)
        } else {
            nearEdges.remove(edge)
        }
    }

    public mutating func setNearEdges(_ edges: Set<Edge>, attachment: UInt) {
        guard self.attachment == attachment else { return }
        nearEdges = edges
    }

    public func currentRequest(generation: Generation, cursor: Cursor?) -> Request? {
        cursor.map { value in Request(attachment: attachment, generation: generation, cursor: value) }
    }

    public func candidate(generation: Generation, cursor: Cursor?, isLoading: Bool) -> Request? {
        guard let request = currentRequest(generation: generation, cursor: cursor) else { return nil }
        if request == activeRequest {
            return request
        }
        guard isNear, !isLoading else { return nil }
        if completedGeneration == generation, completedCursors.contains(request.cursor) {
            return nil
        }
        return request
    }

    public mutating func canBegin(_ request: Request, current: Request?, isLoading: Bool) -> Bool {
        guard activeRequest == nil, isNear, current == request, !isLoading else { return false }
        if completedGeneration != request.generation {
            completedGeneration = request.generation
            completedCursors = []
        }
        guard !completedCursors.contains(request.cursor) else { return false }
        activeRequest = request
        return true
    }

    public mutating func complete(_ request: Request, current: Request?, succeeded: Bool) -> Bool {
        if activeRequest == request {
            activeRequest = nil
        }
        guard current == request else { return false }
        if succeeded {
            if completedGeneration != request.generation {
                completedGeneration = request.generation
                completedCursors = [request.cursor]
            } else {
                completedCursors.insert(request.cursor)
            }
        }
        return true
    }

    public mutating func cancel(_ request: Request) {
        if activeRequest == request {
            activeRequest = nil
        }
    }

    public mutating func invalidateOnDisappear() {
        attachment &+= 1
        nearEdges = []
        activeRequest = nil
        completedGeneration = nil
        completedCursors = []
    }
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
        return axisLength > 0
            && axisLength.isFinite
            && remaining.isFinite
            && screens.isFinite
            && remaining / axisLength <= max(0, screens)
    }
}

extension View {
    public func scrollPrefetch<Generation: Equatable & Sendable, Cursor: Hashable & Sendable, Page, Failure: Error>(
        next: @escaping @MainActor () -> (generation: Generation, cursor: Cursor?),
        toward edge: Edge = .bottom,
        within screens: CGFloat = 2,
        isLoading: @escaping @MainActor () -> Bool = { false },
        load: @escaping @MainActor (Cursor) async throws(Failure) -> Page,
        apply: @escaping @MainActor (Cursor, Result<Page, Failure>) -> Void,
    ) -> some View {
        scrollPrefetch(next: next, toward: [edge], within: screens, isLoading: isLoading, load: load, apply: apply)
    }

    public func scrollPrefetch<Generation: Equatable & Sendable, Cursor: Hashable & Sendable, Page, Failure: Error>(
        next: @escaping @MainActor () -> (generation: Generation, cursor: Cursor?),
        toward edges: Set<Edge>,
        within screens: CGFloat = 2,
        isLoading: @escaping @MainActor () -> Bool = { false },
        load: @escaping @MainActor (Cursor) async throws(Failure) -> Page,
        apply: @escaping @MainActor (Cursor, Result<Page, Failure>) -> Void,
    ) -> some View {
        modifier(
            ScrollPrefetchModifier(
                next: next,
                edges: edges,
                screens: screens,
                isLoading: isLoading,
                load: load,
                apply: apply,
            )
        )
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct ScrollPrefetchModifier<Generation: Equatable & Sendable, Cursor: Hashable & Sendable, Page, Failure: Error>: ViewModifier {
    private struct ProximitySnapshot: Equatable, Sendable {
        let attachment: UInt
        let nearEdges: Set<Edge>
    }

    private struct Flight {
        let request: ScrollPrefetchState<Generation, Cursor>.Request
        var waiting: AsyncStream<Void>.Continuation?
    }

    let next: @MainActor () -> (generation: Generation, cursor: Cursor?)
    let edges: Set<Edge>
    let screens: CGFloat
    let isLoading: @MainActor () -> Bool
    let load: @MainActor (Cursor) async throws(Failure) -> Page
    let apply: @MainActor (Cursor, Result<Page, Failure>) -> Void

    @Environment(\.layoutDirection) private var direction
    @State private var state = ScrollPrefetchState<Generation, Cursor>()
    @State private var flight: Flight?

    private func prefetch(_ request: ScrollPrefetchState<Generation, Cursor>.Request) async {
        if let active = flight {
            let (completion, continuation) = AsyncStream<Void>.makeStream()
            flight?.waiting = continuation
            active.waiting?.finish()
            var iterator = completion.makeAsyncIterator()
            _ = await iterator.next()
        }

        let latest = next()
        let current = state.currentRequest(generation: latest.generation, cursor: latest.cursor)
        guard !Task.isCancelled, state.canBegin(request, current: current, isLoading: isLoading()) else { return }

        var completed = false
        flight = Flight(request: request)
        defer {
            if !completed {
                state.cancel(request)
            }
            let waiting = flight?.waiting
            flight = nil
            waiting?.finish()
        }

        let result: Result<Page, Failure>
        do throws(Failure) {
            result = .success(try await load(request.cursor))
        } catch {
            result = .failure(error)
        }

        let finished = next()
        let latestRequest = state.currentRequest(generation: finished.generation, cursor: finished.cursor)
        let succeeded =
            switch result {
                case .success: true
                case .failure: false
            }
        guard !Task.isCancelled, state.complete(request, current: latestRequest, succeeded: succeeded) else { return }
        completed = true
        apply(request.cursor, result)
    }

    func body(content: Content) -> some View {
        let attachment = state.attachment
        let snapshot = next()
        let candidate = state.candidate(generation: snapshot.generation, cursor: snapshot.cursor, isLoading: isLoading())
        content
            .onScrollGeometryChange(for: ProximitySnapshot.self) { geometry in
                let active = Set(edges.filter { edge in geometry.isNear(edge, within: screens, layoutDirection: direction) })
                return ProximitySnapshot(attachment: attachment, nearEdges: active)
            } action: { _, measured in
                state.setNearEdges(measured.nearEdges, attachment: measured.attachment)
            }
            .task(id: candidate) {
                guard !Task.isCancelled, let candidate else { return }
                await prefetch(candidate)
            }
            .onDisappear {
                state.invalidateOnDisappear()
                flight?.waiting.take()?.finish()
            }
    }
}
