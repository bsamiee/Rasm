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
    @discardableResult func detach(from owner: UUID) -> Bool
}

extension NavigationStackModel {
    var top: NavigationPage { path.last ?? root }
    var pages: [NavigationPage] { [root] + path + [sheet].compactMap(\.self) }

    func holdsPages(above page: NavigationPage) -> Bool { pages.drop { $0 !== page }.dropFirst().contains(where: \.isHeld) }
}

@MainActor @Observable public final class NavigationPage {
    private struct Child { weak var stack: (any NavigationStackModel)? }

    fileprivate struct WindowRegistration {
        let id: UUID
        let attachmentID: UUID
        weak var attachment: WindowAttachment?
    }

    @CasePathable fileprivate enum Place {
        case stack
        case standalone
        case window(WindowRegistration)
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
    private var checkpoints: OrderedDictionary<UUID, (id: AnyHashable, delivery: AnyObject)> = [:]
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

    private var windowID: UUID? { place[case: \.window]?.id }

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

    func registerWindow(_ attachment: WindowAttachment) -> UUID? {
        switch (place, attachment.id) {
        case (.stack, _), (_, nil): return nil
        case (_, let attachmentID?):
            let registration = WindowRegistration(id: UUID(), attachmentID: attachmentID, attachment: attachment)
            place = .window(registration)
            return registration.id
        }
    }

    func releaseWindow(_ id: UUID?) { place = windowID != nil && windowID == id ? .retired : place }

    func add(_ stack: any NavigationStackModel) {
        remove(stack)
        children.append(Child(stack: stack))
    }

    func remove(_ stack: any NavigationStackModel) { children.removeAll { child in child.stack == nil || child.stack === stack } }

    private func isPlaced(under parent: KeyPath<NavigationPage, Bool>, where isAdmitted: (any NavigationStackModel) -> Bool) -> Bool {
        switch place {
        case .stack: stack.map { stack in isAdmitted(stack) && stack.parent?[keyPath: parent] != false } == true
        case .standalone: true
        case .window(let registration): registration.attachment?.id == registration.attachmentID
        case .retired: false
        }
    }

    // --- [REGISTRATIONS]

    func lock(_ isLocked: Bool, by token: UUID) { locks = isLocked ? locks.union([token]) : locks.subtracting([token]) }

    func register<Value: Sendable>(_ checkpoint: NavigationCheckpoint<Value>, by token: UUID, deliver: @escaping @MainActor (Value) -> Void) {
        checkpoints[token] = (AnyHashable(checkpoint), Reference(deliver))
    }

    func receive<Route: Hashable & Sendable>(_ type: Route.Type, by token: UUID, perform: @escaping @MainActor (Route) async throws(any Error) -> Void) {
        receivers[token] = (ObjectIdentifier(type), { @MainActor (value: any Sendable) async throws(any Error) in try await perform(NavigationError.require(value as? Route, or: .unanswered)) })
    }

    func release(_ token: UUID, unlessKeptBy next: NavigationPage? = nil) {
        let isKept = self === next
        lock(isKept && locks.contains(token), by: token)
        checkpoints[token] = isKept ? checkpoints[token] : nil
        receivers[token] = isKept ? receivers[token] : nil
    }

    // --- [RETURNING]

    @discardableResult public func returnTo<Value: Sendable>(_ checkpoint: NavigationCheckpoint<Value>, value: Value, ignoringLocks: Bool = false) -> Result<Void, NavigationError> {
        way(to: checkpoint, ignoringLocks: ignoringLocks).map { way in
            way.unwinds.forEach { stack, page in stack.unwind(to: page) }
            way.delivery?.value(value)
        }
    }

    @discardableResult public func returnTo(_ checkpoint: NavigationCheckpoint<Void>, ignoringLocks: Bool = false) -> Result<Void, NavigationError> {
        returnTo(checkpoint, value: (), ignoringLocks: ignoringLocks)
    }

    public func canReturn<Value: Sendable>(to checkpoint: NavigationCheckpoint<Value>, ignoringLocks: Bool = false) -> Bool { way(to: checkpoint, ignoringLocks: ignoringLocks).success != nil }

    private func way<Value: Sendable>(
        to checkpoint: NavigationCheckpoint<Value>, ignoringLocks: Bool
    ) -> Result<(unwinds: [(stack: any NavigationStackModel, page: NavigationPage)], delivery: Reference<@MainActor (Value) -> Void>?), NavigationError> {
        let key = AnyHashable(checkpoint)
        let path = isActive ? trail : []
        let found = path.firstNonNil { page in page.checkpoints.values.last { $0.id == key }.map { (page: page, delivery: $0.delivery as? Reference<@MainActor (Value) -> Void>) } }
        switch found {
        case nil: return .failure(path.isEmpty ? .inactive : .checkpointNotFound)
        case let target?:
            let pages = unwinds(to: target.page, along: path)
            let isLocked = !ignoringLocks && pages.contains { stack, page in stack.holdsPages(above: page) }
            return isLocked ? .failure(.locked) : .success((pages, target.delivery))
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
            case .some, nil: return .inactive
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

@MainActor private final class NavigationRegistration<Handler> {
    let token = UUID()
    var handler: Reference<Handler>?
    private weak var page: NavigationPage?

    var isCovered: Bool { page?.isCovered == true }

    isolated deinit { page?.release(token) }

    func move(to next: NavigationPage?) {
        page?.release(token, unlessKeptBy: next)
        page = next
    }
}

private struct NavigationRegistrationModifier<Revision: Equatable, Handler>: ViewModifier {
    let revision: Revision
    let handler: Reference<Handler>?
    let register: @MainActor (NavigationPage?, NavigationRegistration<Handler>) -> Void

    @Environment(\.navigationPage) private var page

    @State private var registration = NavigationRegistration<Handler>()

    func body(content: Content) -> some View {
        content.onAppear {
            registration.handler = handler
            update()
        }.onChange(of: handler) { registration.handler = handler }.onChange(of: page.map(ObjectIdentifier.init)) { update() }.onChange(of: revision) { update() }.onDisappear {
            registration = registration.isCovered ? registration : NavigationRegistration()
        }
    }

    private func update() {
        registration.move(to: page)
        register(page, registration)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var navigationPage: NavigationPage? }

extension View {
    public func navigationCheckpoint<Value: Sendable>(_ checkpoint: NavigationCheckpoint<Value>, action: @escaping @MainActor (Value) -> Void) -> some View {
        modifier(
            NavigationRegistrationModifier(revision: checkpoint, handler: Reference(action)) { page, registration in
                page?.register(checkpoint, by: registration.token) { [weak registration] value in registration?.handler?.value(value) }
            })
    }

    public func navigationLocked(_ isLocked: Bool) -> some View {
        modifier(NavigationRegistrationModifier<Bool, Void>(revision: isLocked, handler: nil) { page, registration in page?.lock(isLocked, by: registration.token) })
    }

    public func onOpenRoute<Route: Hashable & Sendable>(_ type: Route.Type, perform: @escaping @MainActor (Route) async throws(any Error) -> Void) -> some View {
        modifier(
            NavigationRegistrationModifier(revision: ObjectIdentifier(type), handler: Reference(perform)) { page, registration in
                page?.receive(type, by: registration.token) { [weak registration] route async throws(any Error) in
                    try await NavigationError.require(registration?.handler, or: .unanswered).value(route)
                }
            })
    }
}
