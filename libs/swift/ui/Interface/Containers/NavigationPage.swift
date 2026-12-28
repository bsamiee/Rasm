internal import Algorithms
public import CasePaths
internal import Concurrency
internal import ConcurrencyExtras
public import Encoding
public import Foundation
internal import Observation
internal import OrderedCollections
public import SwiftUI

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

    public init(_ id: some Hashable & Sendable = UUID()) { self.id = ConcurrencyExtras.AnyHashableSendable(id) }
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

    private let isWindow: Bool
    @ObservationIgnored private(set) weak var stack: (any NavigationStackModel)?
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

    var isActive: Bool { isWindow || stack.map { stack in stack.pages.contains { $0 === self } && (stack.parent?.isActive ?? true) } == true }

    var isCurrent: Bool { isWindow || stack.map { stack in stack.pages.last === self && (stack.parent?.isCurrent ?? true) } == true }

    var isHeld: Bool { !locks.isEmpty || children.contains { child in child.stack?.pages.contains { $0.isHeld } == true } }

    private var windowPages: [NavigationPage] {
        let roots = isActive ? stack?.pages ?? [self] : []
        return Array(
            sequence(state: Array(roots.reversed())) { pending in
                pending.popLast().map { page in
                    pending += page.children.reversed().flatMap { child in child.stack?.pages.reversed() ?? [] }
                    return page
                }
            })
    }

    func add(_ stack: any NavigationStackModel) {
        remove(stack)
        children.append(Child(stack: stack))
    }

    func remove(_ stack: any NavigationStackModel) { children.removeAll { child in child.stack == nil || child.stack === stack } }

    // --- [CLAIMS]

    func lock(_ isLocked: Bool, by token: UUID) {
        switch (isLocked, locks.contains(token)) {
        case (true, false): locks.insert(token)
        case (false, true): locks.remove(token)
        case (true, true), (false, false): break
        }
    }

    func register<Value: Sendable>(_ checkpoint: NavigationCheckpoint<Value>, by token: UUID, deliver: @escaping @MainActor (Value) -> Void) {
        let delivering: @MainActor (any Sendable) -> Void = { value in
            switch value as? Value {
            case let typed?: deliver(typed)
            case nil: break
            }
        }
        checkpoints[token] = (AnyHashable(checkpoint), delivering)
    }

    func receive<Route: Hashable & Sendable>(_ type: Route.Type, by token: UUID, perform: @escaping @MainActor (Route) async throws(any Error) -> Void) {
        let performing: @MainActor (any Sendable) async throws(any Error) -> Void = { value async throws(any Error) in
            switch value as? Route {
            case let route?: try await perform(route)
            case nil: break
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

    public func canReturn<Value: Sendable>(to checkpoint: NavigationCheckpoint<Value>, ignoringLocks: Bool = false) -> Bool {
        switch way(to: checkpoint, ignoringLocks: ignoringLocks) {
        case .success: true
        case .failure: false
        }
    }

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

    public func open<each Route: Hashable & Sendable>(_ routes: repeat each Route, waiting limit: Duration = .seconds(5)) async throws(any Error) {
        let place: Result<NavigationPage, NavigationError> = isActive ? .success(trail.last ?? self) : .failure(.inactive)
        let window = try place.get()
        _ = (repeat try await deliver(each routes, in: window, waiting: limit))
    }

    private func deliver<Route: Hashable & Sendable>(_ route: Route, in window: NavigationPage, waiting limit: Duration) async throws(any Error) {
        let type = ObjectIdentifier(Route.self)
        let ready = receiver(of: type, in: window)
        switch ready {
        case .some: break
        case nil: _ = await Task.withDeadline(in: limit) { [self] in await Observations { @MainActor in self.receiver(of: type, in: window) != nil }.contains(true) }
        }
        try Task.checkCancellation()
        let target = ready ?? receiver(of: type, in: window)
        let sheets = target.map { window.sheets(covering: $0.page) } ?? []
        switch target {
        case nil: throw window.isActive ? NavigationError.unanswered : .inactive
        case .some where sheets.contains(where: { $0.isHeld }): throw NavigationError.locked
        case let receiver?:
            sheets.lazy.compactMap { $0.stack }.forEach { stack in stack.unwind(to: stack.top) }
            try await receiver.perform(route)
        }
    }

    private func receiver(of type: ObjectIdentifier, in window: NavigationPage) -> (page: NavigationPage, perform: @MainActor (any Sendable) async throws(any Error) -> Void)? {
        let answering = { (page: NavigationPage) in page.receivers.values.last { $0.route == type }.map { (page: page, perform: $0.perform) } }
        let path = isActive ? trail : []
        let above = path.last === window ? path.firstNonNil(answering) : nil
        return above ?? window.windowPages.reversed().compactMap(answering).min { lhs, rhs in lhs.page.trail.count < rhs.page.trail.count }
    }

    private func sheets(covering page: NavigationPage) -> [NavigationPage] {
        let kept = page.trail
        return windowPages.filter { sheet in sheet.stack?.sheet === sheet && !kept.contains { $0 === sheet } }
    }
}

// --- [CONTENT]

@MainActor private final class NavigationClaim<Handler> {
    let token = UUID()
    var handler: Handler?
    private weak var page: NavigationPage?

    isolated deinit { page?.release(token) }

    func move(to next: NavigationPage?) {
        (page === next ? nil : page)?.release(token)
        page = next
    }
}

private struct NavigationClaimModifier<Revision: Equatable, Handler>: ViewModifier {
    let revision: Revision
    let handler: Handler
    let register: @MainActor (NavigationPage, NavigationClaim<Handler>) -> Void

    @Environment(\.navigationPage) private var page
    @State private var claim = NavigationClaim<Handler>()

    func body(content: Content) -> some View {
        claim.handler = handler
        return content.onChange(of: page.map(ObjectIdentifier.init), initial: true) { update() }.onChange(of: revision) { update() }
    }

    private func update() {
        claim.move(to: page)
        switch page {
        case let page?: register(page, claim)
        case nil: break
        }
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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var navigationPage: NavigationPage? }

extension View {
    public func navigationCheckpoint<Value: Sendable>(_ checkpoint: NavigationCheckpoint<Value>, action: @escaping @MainActor (Value) -> Void) -> some View {
        modifier(NavigationClaimModifier(revision: checkpoint, handler: action) { page, claim in page.register(checkpoint, by: claim.token) { [weak claim] value in claim?.handler?(value) } })
    }

    public func navigationLocked(_ isLocked: Bool) -> some View { modifier(NavigationClaimModifier(revision: isLocked, handler: ()) { page, claim in page.lock(isLocked, by: claim.token) }) }

    public func onOpenRoute<Route: Hashable & Sendable>(_ type: Route.Type, perform: @escaping @MainActor (Route) async throws(any Error) -> Void) -> some View {
        modifier(
            NavigationClaimModifier(revision: ObjectIdentifier(type), handler: perform) { page, claim in
                page.receive(type, by: claim.token) { [weak claim] route async throws(any Error) in try await claim?.handler?(route) }
            })
    }
}
