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
    var path: [NavigationPage] { get }
    var sheet: NavigationPage? { get }

    func attach(to page: NavigationPage?, by owner: UUID)
    func unwind(to page: NavigationPage)
    func detach(from owner: UUID)
}

extension NavigationStackModel {
    var top: NavigationPage { path.last ?? root }
    var pages: [NavigationPage] { [root] + path + [sheet].compactMap(\.self) }

    func holdsPages(above page: NavigationPage) -> Bool { pages.drop { $0 !== page }.dropFirst().contains(where: \.isHeld) }
}

@MainActor @Observable public final class NavigationPage {
    private struct Child { weak var stack: (any NavigationStackModel)? }

    private struct WindowClaim {
        let id: UUID
        let attachmentID: UUID
        weak var attachment: WindowAttachment?
    }

    private enum Place {
        case stack
        case standalone
        case window(WindowClaim)
        case retired
    }

    private struct Receiver: Sendable {
        let page: NavigationPage
        let token: UUID
    }

    @ObservationIgnored private(set) weak var stack: (any NavigationStackModel)?

    private var place: Place
    private var children: [Child] = []
    private var locks: Set<UUID> = []
    private var checkpoints: OrderedDictionary<UUID, (id: AnyHashable, deliver: @MainActor (any Sendable) -> Void)> = [:]
    private var receivers: OrderedDictionary<UUID, (route: ObjectIdentifier, perform: @MainActor (any Sendable) async throws(any Error) -> Void)> = [:]

    public init() { place = .standalone }

    init(in stack: any NavigationStackModel) {
        place = .stack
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

    var isActive: Bool { isPlaced(under: \.isActive) { stack in self === stack.sheet || self === stack.root || stack.path.contains { $0 === self } } }
    var isCurrent: Bool { isPlaced(under: \.isCurrent) { stack in self === (stack.sheet ?? stack.top) } }
    var isCovered: Bool { isActive && !isCurrent }
    var isHeld: Bool { !locks.isEmpty || children.contains { child in child.stack?.pages.contains { $0.isHeld } == true } }

    private var windowID: UUID? {
        switch place {
        case .window(let claim): claim.id
        case .stack, .standalone, .retired: nil
        }
    }

    private func ownsWindow(_ id: UUID?) -> Bool { windowID == id && stack?.parent == nil && isActive }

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
        switch (place, attachment.id) {
        case (.stack, _), (_, nil): return nil
        case (_, let attachmentID?):
            let claim = WindowClaim(id: UUID(), attachmentID: attachmentID, attachment: attachment)
            place = .window(claim)
            return claim.id
        }
    }

    func releaseWindow(_ id: UUID?) {
        switch place {
        case .window(let claim) where claim.id == id: place = .retired
        case .stack, .standalone, .window, .retired: ()
        }
    }

    func add(_ stack: any NavigationStackModel) {
        remove(stack)
        children.append(Child(stack: stack))
    }

    func remove(_ stack: any NavigationStackModel) { children.removeAll { child in child.stack == nil || child.stack === stack } }

    private func isPlaced(under parent: KeyPath<NavigationPage, Bool>, where isAdmitted: (any NavigationStackModel) -> Bool) -> Bool {
        switch place {
        case .stack: stack.map { stack in isAdmitted(stack) && stack.parent?[keyPath: parent] != false } == true
        case .standalone: true
        case .window(let claim): claim.attachment?.id == claim.attachmentID
        case .retired: false
        }
    }

    // --- [CLAIMS]

    func lock(_ isLocked: Bool, by token: UUID) {
        switch (isLocked, locks.contains(token)) {
        case (true, false): locks.insert(token)
        case (false, true): locks.remove(token)
        default: ()
        }
    }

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
            case nil: throw NavigationError.unanswered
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
        let path = isActive ? trail : []
        let found = path.firstNonNil { page in page.checkpoints.values.last { $0.id == key }.map { (page: page, deliver: $0.deliver) } }
        switch found {
        case nil: return .failure(path.isEmpty ? .inactive : .checkpointNotFound)
        case let target?:
            let pages = unwinds(to: target.page, along: path)
            let isLocked = !ignoringLocks && pages.contains { stack, page in stack.holdsPages(above: page) }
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
        let window = try NavigationError.require(isActive ? trail.last : nil, or: .inactive)
        let id = window.windowID
        _ = (repeat try await deliver(each routes, in: window, at: id, until: deadline, on: clock))
    }

    private func deliver<Route: Hashable & Sendable, Timing: Clock<Duration>>(
        _ route: Route, in window: NavigationPage, at id: UUID?, until deadline: Timing.Instant, on clock: Timing
    ) async throws(any Error) {
        let type = ObjectIdentifier(Route.self)
        try Task.checkCancellation()
        let target: Receiver
        switch receiver(of: type, in: window) {
        case let ready?: target = ready
        case nil:
            let arrivals = Observations<Receiver?, Never>.untilFinished { @MainActor in window.ownsWindow(id) ? .next(self.receiver(of: type, in: window)) : .finish }
            let answer = await Task.withDeadline(at: deadline, clock: clock) { () async -> Result<Receiver, NavigationError> in
                var matches = arrivals.compactMap { $0 }.makeAsyncIterator()
                let first = await matches.next(isolation: nil)
                return first.map(Result.success) ?? .failure(.inactive)
            }
            try Task.checkCancellation()
            target = try (answer ?? .failure(.unanswered)).get()
        }
        let perform = try window.uncover(target, for: type, at: id)
        try Task.checkCancellation()
        try await perform(route)
        try Task.checkCancellation()
        try NavigationError.require(window.ownsWindow(id), .inactive)
    }

    private func receiver(of type: ObjectIdentifier, in window: NavigationPage) -> Receiver? {
        let answering = { (page: NavigationPage) -> Receiver? in page.receivers.elements.last { $0.value.route == type }.map { Receiver(page: page, token: $0.key) } }
        let path = isActive ? trail : []
        let above = path.last === window ? path.firstNonNil(answering) : nil
        return above
            ?? window.windowPages.enumerated().lazy.compactMap { order, entry -> (receiver: Receiver, rank: (Int, Int))? in answering(entry.page).map { (receiver: $0, rank: (entry.depth, -order)) } }
            .min { first, second in first.rank < second.rank }?.receiver
    }

    private func uncover(_ target: Receiver, for type: ObjectIdentifier, at id: UUID?) throws(NavigationError) -> @MainActor (any Sendable) async throws(any Error) -> Void {
        func ownsRequest() -> Bool { ownsWindow(id) && target.page.isActive && target.page.receivers[target.token]?.route == type }
        let path = target.page.trail
        try NavigationError.require(path.last === self && ownsRequest(), .inactive)
        let kept = Set(path.map(ObjectIdentifier.init))
        let sheets: [NavigationPage] = windowPages.lazy.map(\.page).filter { sheet in sheet.stack?.sheet === sheet && !kept.contains(ObjectIdentifier(sheet)) }
        try NavigationError.require(!sheets.contains(where: \.isHeld), .locked)
        try sheets.reversed().firstNonNil { sheet -> NavigationError? in
            switch sheet.stack {
            case let stack? where stack.sheet === sheet && sheet.isActive && ownsRequest():
                stack.unwind(to: stack.top)
                return stack.sheet == nil ? nil : .inactive
            default: return .inactive
            }
        }?.raise()
        return try NavigationError.require(ownsRequest() ? target.page.receivers[target.token]?.perform : nil, or: .inactive)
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
    var handler: Reference<Handler>?
    private weak var page: NavigationPage?

    var isCovered: Bool { page?.isCovered == true }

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

    @State private var claim: NavigationClaim<Handler>?

    func body(content: Content) -> some View {
        content.onAppear {
            claim = claim ?? NavigationClaim()
            claim?.handler = handler
            update()
        }.onChange(of: handler) { claim?.handler = handler }.onChange(of: page.map(ObjectIdentifier.init)) { update() }.onChange(of: revision) { update() }.onDisappear {
            switch claim {
            case let held? where !held.isCovered:
                held.move(to: nil)
                claim = nil
            default: ()
            }
        }
    }

    private func update() {
        claim?.move(to: page)
        switch (claim, page) {
        case (let claim?, let page?): register(page, claim)
        default: ()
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
