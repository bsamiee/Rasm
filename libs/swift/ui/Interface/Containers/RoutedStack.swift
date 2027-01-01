internal import Algorithms
internal import Encoding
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

    func retaining(above base: Value? = nil, fallback: Value? = nil, admitting: (Value) -> Bool) -> Self {
        func kept(_ routes: [Value], after previous: Value?) -> [Value] {
            let admitted = routes.filter(admitting).drop { route in route == previous }
            return admitted.chunked(by: ==).compactMap(\.first)
        }
        let retained = kept(path, after: base)
        let path = retained.isEmpty ? fallback.map { [$0] } ?? [] : retained
        return Self(path: path, forward: kept(forward, after: path.last ?? base))
    }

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
        var history = NavigationHistory<Route>()
        var pages: [NavigationPage] = []
        var presentation: Entry?

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.history == rhs.history && lhs.presentation == rhs.presentation && lhs.pages.elementsEqual(rhs.pages, by: ===) }
    }

    fileprivate enum Restoration { case pending, settled, live }

    private var state = State()
    private(set) weak var parent: NavigationPage?
    @ObservationIgnored private(set) lazy var root = NavigationPage(in: self)
    @ObservationIgnored fileprivate private(set) var owner: UUID?
    @ObservationIgnored fileprivate var restoration = Restoration.pending

    private let presents: @MainActor (Route) -> Bool

    public init(_ plan: NavigationPlan<Route> = NavigationPlan(), presents: @escaping @MainActor (Route) -> Bool = { _ in false }) {
        self.presents = presents
        state = State(history: NavigationHistory(path: plan.path), pages: plan.path.map { _ in NavigationPage(in: self) }, presentation: plan.presentation.map(entry))
        root.receive(Route.self, by: UUID()) { [weak self] route async throws(any Error) in try (self?.show(route) ?? .failure(.inactive)).get() }
    }

    public var plan: NavigationPlan<Route> { NavigationPlan(path: state.history.path, presentation: state.presentation?.route) }
    var entries: [Entry] { zip(state.pages, state.history.path).map(Entry.init) }
    var presented: Entry? { state.presentation }
    var top: NavigationPage { state.pages.last ?? root }

    private func entry(for route: Route) -> Entry { Entry(page: NavigationPage(in: self), route: route) }

    // --- [TRANSITIONS]

    @discardableResult public func open(_ plan: NavigationPlan<Route>) -> Result<Void, NavigationError> {
        let samePath = plan.path == state.history.path
        let sheet = samePath && presented?.route == plan.presentation ? presented : plan.presentation.map(entry)
        return commit(samePath ? state.history : NavigationHistory(path: plan.path), presenting: sheet)
    }

    @discardableResult public func show(_ route: Route) -> Result<Void, NavigationError> { presents(route) ? present(route) : push(route) }

    @discardableResult public func push(_ route: Route) -> Result<Void, NavigationError> { commit(state.history.replacingPath(state.history.path + [route])) }

    @discardableResult public func present(_ route: Route) -> Result<Void, NavigationError> { commit(state.history, presenting: entry(for: route)) }

    public func canStep(_ direction: NavigationDirection, by count: Int = 1) -> Bool { successor(direction, by: count).flatMap { retainedDepth(for: $0).success } != nil }

    @discardableResult public func step(_ direction: NavigationDirection, by count: Int = 1) -> Result<Void, NavigationError> {
        successor(direction, by: count).map { commit($0) } ?? .failure(.historyEnded)
    }

    private func successor(_ direction: NavigationDirection, by count: Int) -> NavigationHistory<Route>? {
        switch direction {
        case .back where count > 0: state.history.stepping(.back, by: presented == nil ? count : count - 1)
        case .forward where count > 0 && presented == nil: state.history.stepping(.forward, by: count)
        case .back, .forward: nil
        }
    }

    func replacePath(_ updated: [Entry], from rendered: [Entry], presenting sheet: Entry?) {
        switch updated {
        case _ where rendered == entries && presented == sheet && rendered.starts(with: updated) && updated.count < rendered.count: commit(state.history.replacingPath(updated.map(\.route)))
        default: ()
        }
    }

    func replaceSheet(_ updated: Entry?, from rendered: Entry?) {
        switch (updated, rendered) {
        case (nil, let shown?) where shown == presented: commit(state.history)
        default: ()
        }
    }

    func retainRoutes(above base: Route?, admitting: (Route) -> Bool) {
        let history = state.history.retaining(above: base, admitting: admitting)
        let sheet = presented.flatMap { shown in admitting(shown.route) && history.path == state.history.path ? shown : nil }
        commit(history, presenting: sheet, ignoringLocks: true)
    }

    @discardableResult private func commit(_ history: NavigationHistory<Route>, presenting sheet: Entry? = nil, ignoringLocks: Bool = false) -> Result<Void, NavigationError> {
        retainedDepth(for: history, presenting: sheet, ignoringLocks: ignoringLocks).map { depth in
            let pages = state.pages.prefix(depth) + history.path.dropFirst(depth).map { _ in NavigationPage(in: self) }
            let updated = State(history: history, pages: Array(pages), presentation: sheet)
            restoration = updated == state ? restoration : .live
            state = updated
        }
    }

    private func retainedDepth(for history: NavigationHistory<Route>, presenting sheet: Entry? = nil, ignoringLocks: Bool = false) -> Result<Int, NavigationError> {
        let shown = state.history.path
        let common = 0..<min(shown.count, history.path.count)
        let depth = common.first { shown[$0] != history.path[$0] } ?? common.upperBound
        let held = !ignoringLocks && (presented != sheet && presented?.page.isHeld == true || state.pages.dropFirst(depth).contains(where: \.isHeld))
        return parent?.isActive == false ? .failure(.inactive) : held ? .failure(.locked) : .success(depth)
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
    var pages: [NavigationPage] { [root] + state.pages + [sheet].compactMap(\.self) }
    var sheet: NavigationPage? { presented?.page }

    func unwind(to page: NavigationPage) {
        let depth = pages.prefix { $0 !== page }.count
        commit(state.history.replacingPath(Array(state.history.path.prefix(depth))), presenting: page === sheet ? presented : nil, ignoringLocks: true)
    }

    func detach(from owner: UUID) {
        switch self.owner {
        case owner:
            parent?.remove(self)
            parent = nil
            self.owner = nil
        default: ()
        }
    }
}

extension NavigationRoutes where Route: Codable {
    fileprivate func synchronize(with saved: Binding<Data?>, admitting: @MainActor (Route) -> Bool) throws(any Error) {
        switch restoration {
        case .pending:
            let restored = Result { try saved.wrappedValue.map { data in try JSONDecoder().decode(NavigationPlan<Route>.self, from: data).keeping(admitting) } }
            switch (restoration, restored) {
            case (.pending, .success(let plan)):
                let opened = plan.map { open($0) }
                restoration = .settled
                try opened?.get()
            case (.pending, .failure(let failure)):
                restoration = .settled
                throw failure
            case (.settled, _), (.live, _): ()
            }
        case .live:
            restoration = .settled
            saved.wrappedValue = try JSONEncoder().encode(plan)
        case .settled: ()
        }
    }
}

public struct RoutedStack<Route: Hashable & Sendable, Root: View, Destination: View>: View {
    private let routes: NavigationRoutes<Route>
    private let root: Root
    private let destination: (Route) -> Destination
    private let showsNativeBackButton: Bool
    private let allowsSwipeNavigation: Bool

    @Environment(\.navigationPage) private var parent

    @State private var mount = NavigationMount()

    public init(
        _ routes: NavigationRoutes<Route>, showsNativeBackButton: Bool = true, allowsSwipeNavigation: Bool = true, @ContentBuilder root: () -> Root,
        @ContentBuilder destination: @escaping (Route) -> Destination
    ) {
        (self.routes, self.root, self.destination) = (routes, root(), destination)
        (self.showsNativeBackButton, self.allowsSwipeNavigation) = (showsNativeBackButton, allowsSwipeNavigation)
    }

    public var body: some View {
        let (path, sheet) = (routes.entries, routes.presented)
        let site = NavigationMount.Site(model: ObjectIdentifier(routes), parent: parent.map(ObjectIdentifier.init))
        let owner = mount.site == site ? mount.id : UUID()
        let mounted: @MainActor () -> NavigationRoutes<Route>? = { [weak mount, weak routes] in mount?.id == owner && routes?.owner == owner ? routes : nil }
        let swipe = NavigationSwipeTarget(mount: owner, pages: (path + [sheet].compactMap(\.self)).map(\.id))

        return NavigationStack(path: Binding(get: { routes.entries }, set: { updated, transaction in withTransaction(transaction) { mounted()?.replacePath(updated, from: path, presenting: sheet) } }))
        {
            root.environment(\.navigationPage, routes.root).navigationDestination(for: NavigationRoutes<Route>.Entry.self) { entry in
                destination(entry.route).environment(\.navigationPage, entry.page).navigationBarBackButtonHidden(!showsNativeBackButton || entry.page.isHeld)
            }
        }.modifier(
            NavigationSwipeModifier(target: allowsSwipeNavigation ? swipe : nil, canStep: { direction in mounted()?.canStep(direction) == true }, step: { direction in mounted()?.step(direction) })
        ).sheet(item: Binding(get: { routes.presented }, set: { updated, transaction in withTransaction(transaction) { mounted()?.replaceSheet(updated, from: sheet) } })) { entry in
            destination(entry.route).environment(\.navigationPage, entry.page).interactiveDismissDisabled(entry.page.isHeld)
        }.id(site.model).onChange(of: site, initial: true) {
            let previous = (stack: mount.stack, id: mount.id)
            (mount.stack, mount.site, mount.id) = (routes, site, owner)
            previous.stack?.detach(from: previous.id)
            routes.attach(to: parent, by: owner)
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
        let routes: NavigationRoutes<Route>
        let plan: NavigationPlan<Route>

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.routes === rhs.routes && lhs.plan == rhs.plan }
    }

    let routes: NavigationRoutes<Route>
    let saved: Binding<Data?>
    let admitting: @MainActor (Route) -> Bool

    @Environment(\.actionFailureHandler) private var failureHandler

    func body(content: Content) -> some View {
        content.onChange(of: Snapshot(routes: routes, plan: routes.plan), initial: true) { do { try routes.synchronize(with: saved, admitting: admitting) } catch { failureHandler?.value(error) } }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func restoringNavigation<Route: Codable>(_ routes: NavigationRoutes<Route>, from saved: Binding<Data?>, admitting: @escaping @MainActor (Route) -> Bool = { _ in true }) -> some View {
        modifier(NavigationRestoration(routes: routes, saved: saved, admitting: admitting))
    }
}
