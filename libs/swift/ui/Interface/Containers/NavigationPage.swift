internal import Algorithms
public import CasePaths
internal import Concurrency
internal import ConcurrencyExtras
public import Encoding
public import Foundation
internal import Observation
internal import OrderedCollections
public import SwiftUI
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @DomainError public enum NavigationError: Equatable {
    case locked
    case inactive
    case historyEnded
    case checkpointNotFound
    case unanswered

    public var recoverySuggestion: String? {
        switch self {
        case .locked: String(localized: "Finish or cancel the work on this page first.", bundle: .module)
        case .inactive, .historyEnded, .checkpointNotFound, .unanswered: underlyingRecoverySuggestion
        }
    }
}

public struct NavigationCheckpoint<Value: Sendable>: Hashable, Sendable {
    private let id: ConcurrencyExtras.AnyHashableSendable

    public init<ID: Hashable & Sendable>(_ id: ID = UUID()) { self.id = ConcurrencyExtras.AnyHashableSendable(Tagged<Self, ID>(rawValue: id)) }
}

@MainActor protocol NavigationStackModel: AnyObject {
    var parent: NavigationPage? { get }
    var root: NavigationPage { get }
    var top: NavigationPage { get }
    var pages: [NavigationPage] { get }
    var sheet: NavigationPage? { get }

    func unwind(to page: NavigationPage)
    func detach(from owner: UUID)
}

extension NavigationStackModel { func pages(above page: NavigationPage) -> [NavigationPage] { Array(pages.drop { $0 !== page }.dropFirst()) } }

@MainActor @Observable public final class NavigationPage {
    private struct Child { weak var stack: (any NavigationStackModel)? }

    private struct WindowClaim {
        let id: UUID
        let attachmentID: UUID
        weak var attachment: WindowAttachment?
    }

    enum Place: Equatable {
        case stack
        case standalone
        case window(UUID)
        case retired
    }

    private struct Receiver {
        let page: NavigationPage
        let token: UUID
    }

    @ObservationIgnored private(set) weak var stack: (any NavigationStackModel)?

    private let isWindow: Bool
    private var windowClaim: WindowClaim??
    private var children: [Child] = []
    private var locks: Set<UUID> = []
    private var checkpoints: OrderedDictionary<UUID, (id: AnyHashable, deliver: @MainActor (any Sendable) -> Void)> = [:]
    private var receivers: OrderedDictionary<UUID, (route: ObjectIdentifier, perform: @MainActor (any Sendable) async throws(any Error) -> Void)> = [:]

    public init() { isWindow = true }

    init(in stack: any NavigationStackModel) {
        isWindow = false
        self.stack = stack
    }

    // --- [PLACE]

    var trail: [NavigationPage] {
        sequence(first: self) { $0.stack?.parent }.flatMap { page in
            let pages = page.stack?.pages ?? []
            let position = pages.firstIndex { $0 === page } ?? pages.startIndex
            return chain(CollectionOfOne(page), pages[..<position].reversed())
        }
    }

    var isActive: Bool { isPlaced(under: \.isActive) { pages in pages.contains { $0 === self } } }
    var isCurrent: Bool { isPlaced(under: \.isCurrent) { pages in pages.last === self } }
    var isHeld: Bool { !locks.isEmpty || children.contains { child in child.stack?.pages.contains { $0.isHeld } == true } }

    private var place: Place {
        switch windowClaim {
        case _ where !isWindow: .stack
        case nil: .standalone
        case .some(let claim?) where claim.attachment?.id == claim.attachmentID: .window(claim.id)
        case .some: .retired
        }
    }

    private var windowPages: some Sequence<(page: NavigationPage, depth: Int)> {
        let roots = isActive ? stack?.pages ?? [self] : []
        let pages = roots.enumerated().reversed().map { offset, page in (page: page, depth: offset + 1) }
        return sequence(state: pages) { pending in
            pending.popLast().map { next in
                pending += next.page.children.reversed().flatMap { child in (child.stack?.pages ?? []).enumerated().map { offset, page in (page: page, depth: next.depth + offset + 1) }.reversed() }
                return next
            }
        }
    }

    func claimWindow(_ attachment: WindowAttachment) -> UUID? {
        attachment.id.map { attachmentID in
            let claim = WindowClaim(id: UUID(), attachmentID: attachmentID, attachment: attachment)
            windowClaim = claim
            return claim.id
        }
    }

    func releaseWindow(_ id: UUID?) {
        switch windowClaim {
        case .some(let claim?) where claim.id == id: windowClaim = .some(nil)
        case .some, nil: ()
        }
    }

    func add(_ stack: any NavigationStackModel) {
        remove(stack)
        children.append(Child(stack: stack))
    }

    func remove(_ stack: any NavigationStackModel) { children.removeAll { child in child.stack == nil || child.stack === stack } }

    private func isPlaced(under parent: KeyPath<NavigationPage, Bool>, where isAdmitted: ([NavigationPage]) -> Bool) -> Bool {
        switch place {
        case .stack: stack.map { stack in isAdmitted(stack.pages) && stack.parent?[keyPath: parent] != false } == true
        case .standalone, .window: true
        case .retired: false
        }
    }

    // --- [CLAIMS]

    func lock(_ isLocked: Bool, by token: UUID) { locks = isLocked ? locks.union([token]) : locks.subtracting([token]) }

    func register<Value: Sendable>(_ checkpoint: NavigationCheckpoint<Value>, by token: UUID, deliver: @escaping @MainActor (Value) -> Void) {
        let delivering: @MainActor (any Sendable) -> Void = { value in
            switch value as? Value {
            case let typed?: deliver(typed)
            case nil: ()
            }
        }
        checkpoints[token] = (AnyHashable(checkpoint), delivering)
    }

    func receive<Route: Hashable & Sendable>(_ type: Route.Type, by token: UUID, perform: @escaping @MainActor (Route) async throws(any Error) -> Void) {
        let performing: @MainActor (any Sendable) async throws(any Error) -> Void = { value async throws(any Error) in
            switch value as? Route {
            case let route?: try await perform(route)
            case nil: ()
            }
        }
        receivers[token] = (ObjectIdentifier(type), performing)
    }

    func release(_ token: UUID) {
        lock(false, by: token)
        checkpoints[token] = nil
        receivers[token] = nil
    }

    // --- [RETURNING]

    @discardableResult public func returnTo<Value: Sendable>(_ checkpoint: NavigationCheckpoint<Value>, value: Value, ignoringLocks: Bool = false) -> Result<Void, NavigationError> {
        way(to: checkpoint, ignoringLocks: ignoringLocks).map { way in
            way.unwinds.forEach { stack, page in stack.unwind(to: page) }
            way.deliver(value)
        }
    }

    @discardableResult public func returnTo(_ checkpoint: NavigationCheckpoint<Void>, ignoringLocks: Bool = false) -> Result<Void, NavigationError> {
        returnTo(checkpoint, value: (), ignoringLocks: ignoringLocks)
    }

    public func canReturn<Value: Sendable>(to checkpoint: NavigationCheckpoint<Value>, ignoringLocks: Bool = false) -> Bool { way(to: checkpoint, ignoringLocks: ignoringLocks).success != nil }

    private func way<Value: Sendable>(
        to checkpoint: NavigationCheckpoint<Value>, ignoringLocks: Bool
    ) -> Result<(unwinds: [(stack: any NavigationStackModel, page: NavigationPage)], deliver: @MainActor (any Sendable) -> Void), NavigationError> {
        let key = AnyHashable(checkpoint)
        let path = trail
        let found = path.firstNonNil { page in page.checkpoints.values.last { $0.id == key }.map { (page: page, deliver: $0.deliver) } }
        switch (isActive, found) {
        case (false, _): return .failure(.inactive)
        case (true, nil): return .failure(.checkpointNotFound)
        case (true, let target?):
            let pages = unwinds(to: target.page, along: path)
            let isLocked = !ignoringLocks && pages.contains { stack, page in stack.pages(above: page).contains { $0.isHeld } }
            return isLocked ? .failure(.locked) : .success((pages, target.deliver))
        }
    }

    private func unwinds(to target: NavigationPage, along path: [NavigationPage]) -> [(stack: any NavigationStackModel, page: NavigationPage)] {
        let nested = path.prefix { $0 !== target }.reversed().compactMap { $0.stack }.uniqued { ObjectIdentifier($0) }.filter { $0 !== target.stack }
        let hosts = [target] + nested.map { $0.root }
        let emptied = zip(nested, hosts).prefix { stack, host in stack.parent === host }.map { stack, _ in (stack: stack, page: stack.root) }
        return [target.stack.map { stack in (stack: stack, page: target) }].compactMap(\.self) + emptied
    }

    // --- [OPENING]

    public func open<each Route: Hashable & Sendable, Timing: Clock<Duration>>(
        _ routes: repeat each Route, waiting limit: Duration = .seconds(5), on clock: Timing = SuspendingClock()
    ) async throws(any Error) { try await open(repeat each routes, until: clock.now.advanced(by: limit), on: clock) }

    public func open<each Route: Hashable & Sendable, Timing: Clock<Duration>>(_ routes: repeat each Route, until deadline: Timing.Instant, on clock: Timing) async throws(any Error) {
        let window = try (isActive ? Result<NavigationPage, NavigationError>.success(trail.last ?? self) : .failure(.inactive)).get()
        let place = window.place
        _ = (repeat try await deliver(each routes, in: window, at: place, until: deadline, on: clock))
    }

    private func deliver<Route: Hashable & Sendable, Timing: Clock<Duration>>(
        _ route: Route, in window: NavigationPage, at place: Place, until deadline: Timing.Instant, on clock: Timing
    ) async throws(any Error) {
        let type = ObjectIdentifier(Route.self)
        let receiver = try await receiver(of: type, in: window, at: place, until: deadline, on: clock)
        try Task.checkCancellation()
        let sheets = window.sheets(covering: receiver.page)
        switch sheets.first(where: \.isHeld) {
        case _ where window.place != place: throw NavigationError.inactive
        case .some: throw NavigationError.locked
        case nil:
            sheets.lazy.compactMap { $0.stack }.forEach { stack in stack.unwind(to: stack.top) }
            switch receiver.page.receivers[receiver.token] {
            case let answer? where answer.route == type && receiver.page.isActive && receiver.page.trail.last === window && window.place == place: try await answer.perform(route)
            default: try await deliver(route, in: window, at: place, until: deadline, on: clock)
            }
        }
    }

    private func receiver<Timing: Clock<Duration>>(
        of type: ObjectIdentifier, in window: NavigationPage, at place: Place, until deadline: Timing.Instant, on clock: Timing
    ) async throws(any Error) -> Receiver {
        try Task.checkCancellation()
        switch receiver(of: type, in: window) {
        case _ where window.place != place: throw NavigationError.inactive
        case let ready?: return ready
        case nil:
            let isChanged = await Task.withDeadline(at: deadline, clock: clock) { [self] in
                await Observations { @MainActor in self.receiver(of: type, in: window) != nil || window.place != place }.contains(true)
            }
            try Task.checkCancellation()
            switch isChanged {
            case nil: throw window.place == place ? NavigationError.unanswered : .inactive
            case .some: return try await receiver(of: type, in: window, at: place, until: deadline, on: clock)
            }
        }
    }

    private func receiver(of type: ObjectIdentifier, in window: NavigationPage) -> Receiver? {
        let answering = { (page: NavigationPage) -> Receiver? in page.receivers.elements.last { $0.value.route == type }.map { Receiver(page: page, token: $0.key) } }
        let path = isActive ? trail : []
        let above = path.last === window ? path.firstNonNil(answering) : nil
        let candidates = window.windowPages.enumerated().lazy.compactMap { order, entry -> (receiver: Receiver, rank: (Int, Int))? in
            answering(entry.page).map { (receiver: $0, rank: (entry.depth, -order)) }
        }
        return above ?? candidates.min { first, second in first.rank < second.rank }?.receiver
    }

    private func sheets(covering page: NavigationPage) -> [NavigationPage] {
        let kept = page.trail
        return windowPages.lazy.map(\.page).filter { sheet in sheet.stack?.sheet === sheet && !kept.contains { $0 === sheet } }
    }
}

public struct RouteLink<Route: Hashable & Sendable, Label: View>: View {
    private let route: Route
    private let onFailure: (@MainActor (any Error) -> Void)?
    private let label: Label

    @Environment(\.navigationPage) private var page

    public init(to route: Route, onFailure: (@MainActor (any Error) -> Void)? = nil, @ContentBuilder label: () -> Label) {
        self.route = route
        self.onFailure = onFailure
        self.label = label()
    }

    public var body: some View {
        AsyncActionButton(onFailure: onFailure) { () async throws(any Error) in
            try await page?.open(route)
        } label: {
            label
        }.disabled(page == nil).accessibilityAddTraits(.isLink).accessibilityRemoveTraits(.isButton)
    }
}

@MainActor private final class NavigationClaim<Handler> {
    let token = UUID()
    fileprivate(set) var handler: Reference<Handler>?
    private weak var page: NavigationPage?

    isolated deinit { page?.release(token) }

    func move(to next: NavigationPage?) {
        switch page {
        case let current? where current !== next: current.release(token)
        case .some, nil: ()
        }
        page = next
    }
}

private struct NavigationClaimModifier<Revision: Equatable, Handler>: ViewModifier {
    let revision: Revision
    let handler: Reference<Handler>?
    let register: @MainActor (NavigationPage, NavigationClaim<Handler>) -> Void

    @Environment(\.navigationPage) private var page

    @State private var claim = NavigationClaim<Handler>()

    func body(content: Content) -> some View {
        content.onChange(of: handler, initial: true) { claim.handler = handler }.onChange(of: page.map(ObjectIdentifier.init), initial: true) { update() }.onChange(of: revision) { update() }
    }

    private func update() {
        claim.move(to: page)
        switch page {
        case let page?: register(page, claim)
        case nil: ()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var navigationPage: NavigationPage? }

extension View {
    public func navigationCheckpoint<Value: Sendable>(_ checkpoint: NavigationCheckpoint<Value>, action: @escaping @MainActor (Value) -> Void) -> some View {
        modifier(
            NavigationClaimModifier(revision: checkpoint, handler: Reference(action)) { page, claim in page.register(checkpoint, by: claim.token) { [weak claim] value in claim?.handler?.value(value) }
            })
    }

    public func navigationLocked(_ isLocked: Bool) -> some View {
        modifier(NavigationClaimModifier<Bool, Void>(revision: isLocked, handler: nil) { page, claim in page.lock(isLocked, by: claim.token) })
    }

    public func onOpenRoute<Route: Hashable & Sendable>(_ type: Route.Type, perform: @escaping @MainActor (Route) async throws(any Error) -> Void) -> some View {
        modifier(
            NavigationClaimModifier(revision: ObjectIdentifier(type), handler: Reference(perform)) { page, claim in
                page.receive(type, by: claim.token) { [weak claim] route async throws(any Error) in
                    switch claim?.handler {
                    case let handler?: try await handler.value(route)
                    case nil: throw NavigationError.unanswered
                    }
                }
            })
    }
}
