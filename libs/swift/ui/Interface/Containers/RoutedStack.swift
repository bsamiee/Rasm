public import Foundation
internal import MemberwiseInit
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum NavigationDirection: Sendable {
    case back
    case forward
}

@MemberwiseInit(.public) public struct NavigationPlan<Route: Hashable & Sendable>: Equatable, Sendable {
    public var path: [Route] = []
    public var presentation: Route? = nil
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

    init(from decoder: any Decoder) { route = try? Route(from: decoder) }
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
        let page: NavigationPage
        let route: Route

        var id: ObjectIdentifier { ObjectIdentifier(page) }

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.page === rhs.page }

        func hash(into hasher: inout Hasher) { hasher.combine(id) }
    }

    private struct State: Equatable {
        var history = NavigationHistory<Entry>()
        var presentation: Entry?
    }

    private var state = State()
    private(set) weak var parent: NavigationPage?
    @ObservationIgnored private(set) lazy var root = NavigationPage(in: self)
    @ObservationIgnored fileprivate private(set) var owner: UUID?
    @ObservationIgnored private(set) var hasNavigated = false
    private let presents: @MainActor (Route) -> Bool

    public init(_ plan: NavigationPlan<Route> = NavigationPlan(), presents: @escaping @MainActor (Route) -> Bool = { _ in false }) {
        self.presents = presents
        state = State(history: NavigationHistory(path: plan.path.map(entry)), presentation: plan.presentation.map(entry))
        root.receive(Route.self, by: UUID()) { [weak self] route async throws(any Error) in try self?.show(route).get() }
    }

    public var plan: NavigationPlan<Route> { NavigationPlan(path: state.history.path.map(\.route), presentation: state.presentation?.route) }
    var entries: [Entry] { state.history.path }
    var presented: Entry? { state.presentation }
    var top: NavigationPage { entries.last?.page ?? root }

    private func entry(for route: Route) -> Entry { Entry(page: NavigationPage(in: self), route: route) }

    // --- [TRANSITIONS]

    @discardableResult public func open(_ plan: NavigationPlan<Route>) -> Result<Void, NavigationError> {
        let sharedDepth = zip(entries, plan.path).prefix { entry, route in entry.route == route }.count
        let path = Array(entries.prefix(sharedDepth)) + plan.path.dropFirst(sharedDepth).map(entry)
        let samePath = path == entries
        let presentation = samePath && presented?.route == plan.presentation ? presented : plan.presentation.map(entry)
        return commit(State(history: samePath ? state.history : NavigationHistory(path: path), presentation: presentation))
    }

    @discardableResult public func show(_ route: Route) -> Result<Void, NavigationError> { presents(route) ? present(route) : push(route) }

    @discardableResult public func push(_ route: Route) -> Result<Void, NavigationError> { commit(State(history: state.history.replacingPath(entries + [entry(for: route)]))) }

    @discardableResult public func present(_ route: Route) -> Result<Void, NavigationError> { commit(State(history: state.history, presentation: entry(for: route))) }

    public func canStep(_ direction: NavigationDirection, by count: Int = 1) -> Bool { successor(direction, by: count).map { refusal(of: $0) == nil } ?? false }

    @discardableResult public func step(_ direction: NavigationDirection, by count: Int = 1) -> Result<Void, NavigationError> {
        successor(direction, by: count).map { commit($0) } ?? .failure(.historyEnded)
    }

    private func successor(_ direction: NavigationDirection, by count: Int) -> State? {
        switch direction {
        case .back where count > 0: state.history.stepping(.back, by: presented == nil ? count : count - 1).map { State(history: $0) }
        case .forward where count > 0 && presented == nil:
            state.history.stepping(.forward, by: count).map { history in
                State(history: NavigationHistory(path: entries + history.path.suffix(count).map { entry(for: $0.route) }, forward: history.forward))
            }
        case .back, .forward: nil
        }
    }

    func replacePath(_ updated: [Entry], from rendered: [Entry]?, presenting sheet: Entry?) {
        switch rendered {
        case let path? where path == entries && presented == sheet && path.starts(with: updated) && updated.count < path.count: commit(State(history: state.history.replacingPath(updated)))
        default: break
        }
    }

    func dismiss(_ entry: Entry) {
        switch presented {
        case let current? where current == entry: commit(State(history: state.history))
        default: break
        }
    }

    func retainRoutes(above base: Route?, admitting: (Route) -> Bool) {
        let path = retaining(entries, after: base, admitting: admitting)
        let forward = retaining(state.history.forward, after: path.last?.route ?? base, admitting: admitting)
        let common = zip(entries, path).prefix { current, updated in current == updated }.count
        let refreshed = Array(path.prefix(common)) + path.dropFirst(common).map { entry(for: $0.route) }
        let sheet = presented.flatMap { shown in admitting(shown.route) && refreshed == entries ? shown : nil }
        commit(State(history: NavigationHistory(path: refreshed, forward: forward), presentation: sheet), ignoringLocks: true)
    }

    private func retaining(_ entries: [Entry], after base: Route?, admitting: (Route) -> Bool) -> [Entry] {
        let valid = entries.filter { entry in admitting(entry.route) }
        let predecessors: [Route?] = [base] + valid.map(\.route)
        return zip(predecessors, valid).compactMap { previous, entry -> Entry? in previous == entry.route ? nil : entry }
    }

    @discardableResult private func commit(_ updated: State, ignoringLocks: Bool = false) -> Result<Void, NavigationError> {
        switch refusal(of: updated, ignoringLocks: ignoringLocks) {
        case let refusal?: return .failure(refusal)
        case nil where updated == state: return .success(())
        case nil:
            state = updated
            hasNavigated = true
            return .success(())
        }
    }

    private func refusal(of updated: State, ignoringLocks: Bool = false) -> NavigationError? {
        let kept = Set((updated.history.path + [updated.presentation].compactMap(\.self)).map(\.id))
        let isHeld = !ignoringLocks && pages.dropFirst().contains { page in !kept.contains(ObjectIdentifier(page)) && page.isHeld }
        return switch (parent?.isActive ?? true, isHeld) {
        case (false, _): .inactive
        case (true, true): .locked
        case (true, false): nil
        }
    }

    // --- [TREE]

    func attach(to page: NavigationPage?, by owner: UUID) {
        let accepted = page.flatMap { page in page.trail.contains { $0.stack === self } ? nil : page }
        parent?.remove(self)
        parent = accepted
        accepted?.add(self)
        self.owner = owner
    }
}

extension NavigationRoutes: NavigationStackModel {
    var pages: [NavigationPage] { [root] + entries.map(\.page) + [sheet].compactMap(\.self) }
    var sheet: NavigationPage? { presented?.page }

    func unwind(to page: NavigationPage) {
        let depth = pages.prefix { $0 !== page }.count
        commit(State(history: state.history.replacingPath(Array(entries.prefix(depth))), presentation: page === sheet ? presented : nil), ignoringLocks: true)
    }

    func detach(from owner: UUID) {
        switch self.owner {
        case owner:
            parent?.remove(self)
            parent = nil
            self.owner = nil
        default: break
        }
    }
}

public struct RoutedStack<Route: Hashable & Sendable, Root: View, Destination: View>: View {
    private let routes: NavigationRoutes<Route>
    private let root: Root
    private let destination: (Route) -> Destination
    private let showsNativeBackButton: Bool

    @Environment(\.navigationPage) private var parent
    @State private var mount = NavigationMount()

    public init(_ routes: NavigationRoutes<Route>, showsNativeBackButton: Bool = true, @ContentBuilder root: () -> Root, @ContentBuilder destination: @escaping (Route) -> Destination) {
        self.routes = routes
        self.root = root()
        self.destination = destination
        self.showsNativeBackButton = showsNativeBackButton
    }

    public var body: some View {
        let (renderedPath, renderedSheet) = (routes.entries, routes.presented)
        let site = NavigationMount.Site(model: ObjectIdentifier(routes), parent: parent.map(ObjectIdentifier.init))
        let owner = mount.site == site ? mount.id : UUID()
        let isMounted: @MainActor () -> Bool = { [weak mount, weak routes] in mount?.id == owner && routes?.owner == owner && routes?.parent.map(ObjectIdentifier.init) == site.parent }
        let path = Binding(
            get: { routes.entries }, set: { updated, transaction in withTransaction(transaction) { routes.replacePath(updated, from: isMounted() ? renderedPath : nil, presenting: renderedSheet) } })
        let sheet = Binding<NavigationRoutes<Route>.Entry?>(
            get: { routes.presented },
            set: { updated, transaction in
                switch (isMounted(), updated, renderedSheet) {
                case (true, nil, let entry?): withTransaction(transaction) { routes.dismiss(entry) }
                default: break
                }
            })

        return NavigationStack(path: path) {
            root.environment(\.navigationPage, routes.root).navigationDestination(for: NavigationRoutes<Route>.Entry.self) { entry in
                destination(entry.route).environment(\.navigationPage, entry.page).navigationBarBackButtonHidden(!showsNativeBackButton || entry.page.isHeld)
            }
        }.swipeNavigation(canStep: { direction in isMounted() && routes.canStep(direction) }, step: { direction in routes.step(direction) }).sheet(item: sheet) { entry in
            destination(entry.route).environment(\.navigationPage, entry.page).interactiveDismissDisabled(entry.page.isHeld)
        }.id(site).onChange(of: site, initial: true) {
            mount.stack?.detach(from: mount.id)
            routes.attach(to: parent, by: owner)
            (mount.stack, mount.site, mount.id) = (routes, site, owner)
        }
    }
}

@MainActor private final class NavigationMount {
    struct Site: Hashable {
        let model: ObjectIdentifier
        let parent: ObjectIdentifier?
    }

    var site: Site?
    var id = UUID()
    weak var stack: (any NavigationStackModel)?

    isolated deinit { stack?.detach(from: id) }
}

private struct NavigationRestoration<Route: Hashable & Codable & Sendable>: ViewModifier {
    private struct Snapshot: Equatable {
        let model: ObjectIdentifier
        let plan: NavigationPlan<Route>
    }

    let routes: NavigationRoutes<Route>
    @Binding var saved: Data?
    let admitting: @MainActor (Route) -> Bool

    @State private var settled: Snapshot?

    private var snapshot: Snapshot { Snapshot(model: ObjectIdentifier(routes), plan: routes.plan) }

    func body(content: Content) -> some View {
        content.onChange(of: snapshot, initial: true) { _, current in
            switch settled {
            case current: break
            case _ where settled?.model != current.model && !routes.hasNavigated:
                switch saved.flatMap({ try? JSONDecoder().decode(NavigationPlan<Route>.self, from: $0) }) {
                case let restored?: routes.open(restored.keeping(admitting))
                case nil: break
                }
                settled = snapshot
            default:
                settled = current
                saved = (try? JSONEncoder().encode(current.plan)) ?? saved
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func restoringNavigation<Route: Codable>(_ routes: NavigationRoutes<Route>, from saved: Binding<Data?>, admitting: @escaping @MainActor (Route) -> Bool = { _ in true }) -> some View {
        modifier(NavigationRestoration(routes: routes, saved: saved, admitting: admitting))
    }
}
