public import CoreGraphics
public import SwiftUI

// --- [COMPOSITION] -----------------------------------------------------------------------

extension View {
    public func scrollPrefetch<Generation: Equatable & Sendable, Cursor: Hashable & Sendable, Page, Failure: Error>(
        next: @escaping @MainActor () -> (generation: Generation, cursor: Cursor?),
        toward edge: Edge = .bottom,
        within screens: CGFloat = 2,
        isLoading: @escaping @MainActor () -> Bool = { false },
        load: @escaping @MainActor (Cursor) async throws(Failure) -> Page,
        apply: @escaping @MainActor (Cursor, Result<Page, Failure>) -> Void,
    ) -> some View {
        modifier(ScrollPrefetch(next: next, edge: edge, screens: screens, isLoading: isLoading, load: load, apply: apply))
    }
}

private struct ScrollPrefetch<Generation: Equatable & Sendable, Cursor: Hashable & Sendable, Page, Failure: Error>: ViewModifier {
    // --- [DEMAND]

    struct Request: Equatable, Sendable {
        let attachment: UInt
        let generation: Generation
        let cursor: Cursor
    }

    let next: @MainActor () -> (generation: Generation, cursor: Cursor?)
    let edge: Edge
    let screens: CGFloat

    private var currentRequest: Request? {
        let (generation, cursor) = next()
        return cursor.map { Request(attachment: attachment, generation: generation, cursor: $0) }
    }

    // --- [VIEWPORT]

    struct Proximity: Equatable, Sendable {
        let attachment: UInt
        let isNear: Bool
    }

    @Environment(\.layoutDirection) private var direction
    @State private var attachment: UInt = 0
    @State private var proximity: Proximity?

    private var isNear: Bool {
        proximity == Proximity(attachment: attachment, isNear: true)
    }

    // --- [LOADING]

    struct Flight {
        let request: Request
        var waiting: AsyncStream<Void>.Continuation?
    }

    let isLoading: @MainActor () -> Bool
    let load: @MainActor (Cursor) async throws(Failure) -> Page
    let apply: @MainActor (Cursor, Result<Page, Failure>) -> Void
    @State private var flight: Flight?
    @State private var completed: (generation: Generation, cursors: Set<Cursor>)?

    private func prefetch(_ request: Request) async {
        if let active = flight {
            let (completion, continuation) = AsyncStream<Void>.makeStream()
            flight?.waiting = continuation
            active.waiting?.finish()
            var iterator = completion.makeAsyncIterator()
            _ = await iterator.next()
        }

        guard !Task.isCancelled, flight == nil, isNear, currentRequest == request, !isLoading() else { return }
        if completed?.generation != request.generation { completed = (request.generation, []) }
        guard completed?.cursors.contains(request.cursor) == false else { return }

        flight = Flight(request: request)
        defer {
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

        guard !Task.isCancelled, currentRequest == request else { return }
        if case .success = result { completed?.cursors.insert(request.cursor) }
        apply(request.cursor, result)
    }

    // --- [ATTACHMENT]

    func body(content: Content) -> some View {
        let attachment = self.attachment
        let request = currentRequest
        let candidate = request == flight?.request || (isNear && !isLoading()) ? request : nil
        content
            .onScrollGeometryChange(for: Proximity.self) { geometry in
                Proximity(attachment: attachment, isNear: geometry.isNear(edge, within: screens, layoutDirection: direction))
            } action: { _, measured in
                if self.attachment == measured.attachment { proximity = measured }
            }
            .task(id: candidate) {
                guard !Task.isCancelled, let candidate else { return }
                await prefetch(candidate)
            }
            .onDisappear {
                self.attachment &+= 1
                completed = nil
                flight?.waiting.take()?.finish()
            }
    }
}
