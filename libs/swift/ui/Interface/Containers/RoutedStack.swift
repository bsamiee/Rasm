public import Foundation
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum NavigationDirection: Sendable {
    case back
    case forward
}

public struct NavigationPlan<Route: Hashable & Sendable>: Equatable, Sendable {
    public let path: [Route]
    public let presentation: Route?

    public init(path: [Route] = [], presentation: Route? = nil) {
        self.path = path
        self.presentation = presentation
    }
}

extension NavigationPlan: Codable where Route: Codable {
    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let saved = try fields.decode([SavedRoute<Route>].self, forKey: .path)
        let known = saved.prefix { $0.route != nil }.compactMap(\.route)
        let sheet = try fields.decodeIfPresent(SavedRoute<Route>.self, forKey: .presentation)
        self.init(path: known, presentation: known.count == saved.count ? sheet?.route : nil)
    }
}

extension NavigationPlan {
    func keeping(_ admitted: (Route) -> Bool) -> Self {
        let kept = Array(path.prefix(while: admitted))
        return Self(path: kept, presentation: kept.count == path.count ? presentation.flatMap { admitted($0) ? $0 : nil } : nil)
    }
}

private struct SavedRoute<Route: Decodable>: Decodable {
    let route: Route?

    init(from decoder: any Decoder) throws(any Error) {
        switch Result(catching: { try Route(from: decoder) }) {
        case .success(let known): route = known
        case .failure: route = nil
        }
    }
}

struct NavigationHistory<Value: Equatable & Sendable>: Equatable, Sendable {
    var path: [Value] = []
    var forward: [Value] = []

    func replacingPath(_ updated: [Value]) -> Self { Self(path: updated, forward: path.starts(with: updated) ? Array(path.dropFirst(updated.count)) + forward : []) }

    func stepping(_ direction: NavigationDirection, by count: Int = 1) -> Self? {
        switch direction {
        case .back where (0...path.count).contains(count): replacingPath(Array(path.dropLast(count)))
        case .forward where (0...forward.count).contains(count): Self(path: path + forward.prefix(count), forward: Array(forward.dropFirst(count)))
        case .back, .forward: nil
        }
    }
}

@MainActor @Observable public final class NavigationRoutes<Route: Hashable & Sendable> {
    struct Entry: Hashable, Identifiable, Sendable {
        let id = UUID()
        let route: Route
    }

    private struct State: Equatable {
        var history: NavigationHistory<Entry>
        var presentation: Entry?
    }

    private var state: State
    private let rootID = UUID()
    private let localRegistry = NavigationCheckpointRegistry()
    var parent: NavigationContext?
    @ObservationIgnored private(set) var hasNavigated = false

    public init(_ plan: NavigationPlan<Route> = NavigationPlan()) { state = State(history: NavigationHistory(path: plan.path.map(Entry.init)), presentation: plan.presentation.map(Entry.init)) }

    public var plan: NavigationPlan<Route> { NavigationPlan(path: state.history.path.map(\.route), presentation: state.presentation?.route) }
    var entries: [Entry] { state.history.path }
    var presented: Entry? { state.presentation }
    var pathAddress: [UUID] { root + entries.map(\.id) }
    private var registry: NavigationCheckpointRegistry { parent?.registry ?? localRegistry }
    private var root: [UUID] { (parent?.address ?? []) + [rootID] }

    // --- [TRANSITIONS]

    @discardableResult public func open(_ plan: NavigationPlan<Route>) -> Bool {
        let sharedDepth = zip(entries, plan.path).prefix { entry, route in entry.route == route }.count
        let path = Array(entries.prefix(sharedDepth)) + plan.path.dropFirst(sharedDepth).map(Entry.init)
        let samePath = path == entries
        let presentation = samePath && presented?.route == plan.presentation ? presented : plan.presentation.map(Entry.init)
        return commit(State(history: samePath ? state.history : NavigationHistory(path: path), presentation: presentation))
    }

    @discardableResult public func push(_ route: Route) -> Bool { commit(State(history: state.history.replacingPath(entries + [Entry(route: route)]), presentation: nil)) }

    @discardableResult public func present(_ route: Route) -> Bool { commit(State(history: state.history, presentation: Entry(route: route))) }

    public func canStep(_ direction: NavigationDirection, by count: Int = 1) -> Bool {
        parent?.isActive() != false && successor(direction, by: count).map { registry.blockingLock(removing: removed(by: $0)) == nil } == true
    }

    @discardableResult public func step(_ direction: NavigationDirection, by count: Int = 1) -> Bool { successor(direction, by: count).map { commit($0) } ?? false }

    private func successor(_ direction: NavigationDirection, by count: Int) -> State? {
        switch direction {
        case .back where count > 0: state.history.stepping(.back, by: presented == nil ? count : count - 1).map { State(history: $0, presentation: nil) }
        case .forward where count > 0 && presented == nil:
            state.history.stepping(.forward, by: count).map { history in
                let path = entries + history.path.suffix(count).map { entry in Entry(route: entry.route) }
                return State(history: NavigationHistory(path: path, forward: history.forward), presentation: nil)
            }
        case .back, .forward: nil
        }
    }

    func replacePath(_ updated: [Entry], from rendered: [Entry]?, presenting sheet: Entry?) {
        switch rendered {
        case let path? where path == entries && presented?.id == sheet?.id && path.starts(with: updated) && updated.count < path.count:
            _ = commit(State(history: state.history.replacingPath(updated), presentation: nil))
        default: break
        }
    }

    func dismiss(_ entry: Entry) {
        switch presented {
        case let current? where current == entry: _ = commit(State(history: state.history, presentation: nil))
        default: break
        }
    }

    func retainRoutes(above base: Route?, admitting: (Route) -> Bool) {
        let path = retaining(entries, after: base, admitting: admitting)
        let forward = retaining(state.history.forward, after: path.last?.route ?? base, admitting: admitting)
        let common = zip(entries, path).prefix { current, updated in current == updated }.count
        let refreshed = Array(path.prefix(common)) + path.dropFirst(common).map { entry in Entry(route: entry.route) }
        let sheet = presented.flatMap { entry in admitting(entry.route) && refreshed == entries ? entry : nil }
        _ = commit(State(history: NavigationHistory(path: refreshed, forward: forward), presentation: sheet), ignoringLocks: true)
    }

    private func retaining(_ entries: [Entry], after base: Route?, admitting: (Route) -> Bool) -> [Entry] {
        let valid = entries.filter { entry in admitting(entry.route) }
        let predecessors: [Route?] = [base] + valid.map(\.route)
        return zip(predecessors, valid).compactMap { previous, entry -> Entry? in previous == entry.route ? nil : entry }
    }

    private func commit(_ updated: State, ignoringLocks: Bool = false) -> Bool {
        let addresses = removed(by: updated)
        let removedScope = addresses.first
        let lock = ignoringLocks || removedScope == nil ? nil : registry.blockingLock(removing: addresses)
        switch (parent?.isActive(), lock) {
        case (false?, _), (_, _?): return false
        case (_, nil) where updated == state: return true
        case (_, nil):
            state = updated
            hasNavigated = true
            switch removedScope {
            case _?: registry.invalidate(addresses)
            case nil: break
            }
            return true
        }
    }

    private func removed(by updated: State) -> [[UUID]] {
        let old = entries.map(\.id)
        let sharedDepth = zip(old, updated.history.path).prefix { id, entry in id == entry.id }.count
        let removedPath = sharedDepth < old.count ? [root + old.prefix(sharedDepth + 1)] : []
        let removedSheet = presented.flatMap { entry in entry.id == updated.presentation?.id ? nil : [root + old + [entry.id]] } ?? []
        return removedPath + removedSheet
    }

    // --- [SCOPES]

    func context(for entry: Entry? = nil, isPresentation: Bool = false, lifetime: @escaping @MainActor () -> Bool = { true }) -> NavigationContext? {
        let path = entries
        let prefix = entry.flatMap { sought in path.firstIndex { $0 == sought }.map { Array(path.prefix(through: $0)) } }
        let anchor: [Entry]? = isPresentation ? path : entry == nil ? [] : prefix
        return anchor.map { anchor in
            let sheet = isPresentation ? entry : nil
            let address = root + anchor.map(\.id) + (sheet.map { entry in [entry.id] } ?? [])
            let parentAddress = parent?.address
            let parentIsActive = parent?.isActive
            let parentIsCurrent = parent?.isCurrent
            let parentUnwindChildren = parent?.unwindChildren
            let isActive: @MainActor () -> Bool = { [weak self] in
                lifetime() && parentIsActive?() != false && self?.parent?.address == parentAddress && self?.entries.starts(with: anchor) == true && (sheet == nil || self?.presented == sheet)
            }
            let isCurrent: @MainActor () -> Bool = { [weak self] in isActive() && parentIsCurrent?() != false && self?.entries == anchor && self?.presented == sheet }
            return NavigationContext(registry: registry, address: address, isActive: isActive, isCurrent: isCurrent) { [weak self] in
                isActive() ? self?.unwind(to: anchor, retaining: sheet) : nil
            } unwindChildren: { [weak self] target in
                switch (self, parentAddress, isActive()) {
                case (let model?, let owner?, true) where owner == target: return [model.unwind(to: [], retaining: nil)]
                case (let model?, let owner?, true):
                    let upstream = parentUnwindChildren?(target) ?? []
                    let ownerSurvives = !upstream.isEmpty && !upstream.flatMap(\.removed).contains { owner.starts(with: $0) }
                    return ownerSurvives ? upstream + [model.unwind(to: [], retaining: nil)] : upstream
                default: return []
                }
            }
        }
    }

    private func unwind(to path: [Entry], retaining sheet: Entry?) -> NavigationUnwind {
        let updated = State(history: state.history.replacingPath(path), presentation: sheet)
        return NavigationUnwind(removed: removed(by: updated)) { [weak self] in _ = self?.commit(updated, ignoringLocks: true) }
    }
}

public struct RoutedStack<Route: Hashable & Sendable, Root: View, Destination: View>: View {
    private let routes: NavigationRoutes<Route>
    private let root: Root
    private let destination: (Route) -> Destination
    private let routeURL: (URL) -> NavigationPlan<Route>?
    private let showsNativeBackButton: Bool

    @Environment(\.navigationContext) private var parent
    @State private var lifetime = NavigationStackLifetime()

    public init(
        _ routes: NavigationRoutes<Route>, showsNativeBackButton: Bool = true, routeURL: @escaping @MainActor (URL) -> NavigationPlan<Route>? = { _ in nil }, @ContentBuilder root: () -> Root,
        @ContentBuilder destination: @escaping (Route) -> Destination
    ) {
        self.routes = routes
        self.root = root()
        self.destination = destination
        self.routeURL = routeURL
        self.showsNativeBackButton = showsNativeBackButton
    }

    public var body: some View {
        let renderedPath = routes.entries
        let renderedSheet = routes.presented
        let parentAddress = parent?.address
        let alive: @MainActor () -> Bool = { [weak lifetime, weak routes] in lifetime != nil && routes?.parent?.address == parentAddress }
        let path = Binding(
            get: { routes.entries }, set: { updated, transaction in withTransaction(transaction) { routes.replacePath(updated, from: alive() ? renderedPath : nil, presenting: renderedSheet) } })
        let sheet = Binding<NavigationRoutes<Route>.Entry?>(
            get: { routes.presented },
            set: { updated, transaction in
                switch (alive(), updated, renderedSheet) {
                case (true, nil, let entry?): withTransaction(transaction) { routes.dismiss(entry) }
                default: break
                }
            })

        return NavigationStack(path: path) {
            root.environment(\.navigationContext, routes.context(lifetime: alive)).navigationDestination(for: NavigationRoutes<Route>.Entry.self) { entry in
                let context = routes.context(for: entry, lifetime: alive)
                let locked = context.flatMap { scope in scope.registry.blockingLock(removing: [scope.address]) } != nil
                destination(entry.route).environment(\.navigationContext, context).navigationBarBackButtonHidden(!showsNativeBackButton || locked)
            }
        }.sheet(item: sheet) { entry in
            let context = routes.context(for: entry, isPresentation: true, lifetime: alive)
            let locked = context.flatMap { scope in scope.registry.blockingLock(removing: [scope.address]) } != nil
            destination(entry.route).environment(\.navigationContext, context).interactiveDismissDisabled(locked)
        }.onChange(of: parentAddress, initial: true) { routes.parent = parent }.onOpenURL { url in
            switch alive() ? routeURL(url) : nil {
            case let plan?: _ = routes.open(plan)
            case nil: break
            }
        }
    }
}

@MainActor private final class NavigationStackLifetime {}

private struct NavigationRestoration<Route: Hashable & Codable & Sendable>: ViewModifier {
    let routes: NavigationRoutes<Route>
    @Binding var saved: Data?
    let admitting: @MainActor (Route) -> Bool

    @State private var settled: NavigationPlan<Route>?

    func body(content: Content) -> some View {
        content.onChange(of: routes.plan, initial: true) { _, plan in
            switch settled {
            case nil where !routes.hasNavigated:
                switch saved.flatMap(decode) {
                case let restored?: routes.open(restored.keeping(admitting))
                case nil: break
                }
                settled = routes.plan
            case let kept? where kept == plan: break
            case .some, nil:
                settled = plan
                saved = encode(plan) ?? saved
            }
        }
    }

    private func decode(_ data: Data) -> NavigationPlan<Route>? {
        switch Result(catching: { try JSONDecoder().decode(NavigationPlan<Route>.self, from: data) }) {
        case .success(let plan): plan
        case .failure: nil
        }
    }

    private func encode(_ plan: NavigationPlan<Route>) -> Data? {
        switch Result(catching: { try JSONEncoder().encode(plan) }) {
        case .success(let data): data
        case .failure: nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func restoringNavigation<Route: Codable>(_ routes: NavigationRoutes<Route>, from saved: Binding<Data?>, admitting: @escaping @MainActor (Route) -> Bool = { _ in true }) -> some View {
        modifier(NavigationRestoration(routes: routes, saved: saved, admitting: admitting))
    }
}
