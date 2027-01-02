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

    func replacingPath(_ updated: [Value]) -> Self { path.starts(with: updated) ? atDepth(updated.count) : Self(path: updated) }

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
        case .back where (0...path.count).contains(count): atDepth(path.count - count)
        case .forward where (0...forward.count).contains(count): atDepth(path.count + count)
        case .back, .forward: nil
        }
    }

    fileprivate func atDepth(_ depth: Int) -> Self {
        switch depth {
        case path.count: self
        case ..<path.count: Self(path: Array(path.prefix(depth)), forward: Array(path.dropFirst(depth)) + forward)
        default: Self(path: path + forward.prefix(depth - path.count), forward: Array(forward.dropFirst(depth - path.count)))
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
        let id = UUID()
        let history: NavigationHistory<Route>
        let pages: [NavigationPage]
        let presentation: Entry?

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    }

    private enum Restoration { case pending, settled, live }

    private var state = State(history: NavigationHistory(), pages: [], presentation: nil)
    private(set) var parent: NavigationPage?
    @ObservationIgnored private(set) lazy var root = makeRoot()
    @ObservationIgnored fileprivate private(set) var owner: UUID?
    @ObservationIgnored private var restoration = Restoration.pending

    private let presents: @MainActor (Route) -> Bool

    public init(_ plan: NavigationPlan<Route> = NavigationPlan(), presents: @escaping @MainActor (Route) -> Bool = { _ in false }) {
        self.presents = presents
        state = State(history: NavigationHistory(path: plan.path), pages: plan.path.map { _ in NavigationPage(in: self) }, presentation: plan.presentation.map(entry))
    }

    public var plan: NavigationPlan<Route> { NavigationPlan(path: state.history.path, presentation: state.presentation?.route) }
    public var depth: Int { state.history.path.count + (presented == nil ? 0 : 1) }
    fileprivate var revision: UUID { state.id }
    var entries: [Entry] { zip(path, state.history.path).map(Entry.init) }
    var presented: Entry? { state.presentation }

    private func entry(for route: Route) -> Entry { Entry(page: NavigationPage(in: self), route: route) }

    private func makeRoot() -> NavigationPage {
        let page = NavigationPage(in: self)
        page.receive(Route.self, by: UUID()) { [weak self] route async throws(any Error) in try (self?.show(route) ?? .failure(.inactive)).get() }
        return page
    }

    // --- [TRANSITIONS]

    @discardableResult public func open(_ plan: NavigationPlan<Route>) -> Result<Void, NavigationError> {
        let samePath = plan.path == state.history.path
        let sheet = samePath && presented?.route == plan.presentation ? presented : plan.presentation.map(entry)
        return commit(samePath ? state.history : NavigationHistory(path: plan.path), presenting: sheet)
    }

    @discardableResult public func show(_ route: Route) -> Result<Void, NavigationError> {
        let request = revision
        let action = presents(route) ? present : push
        return request == revision ? action(route) : .failure(.inactive)
    }

    @discardableResult public func push(_ route: Route) -> Result<Void, NavigationError> {
        admission(keeping: path.count).map { apply(NavigationHistory(path: state.history.path + [route]), keeping: $0) }
    }

    @discardableResult public func present(_ route: Route) -> Result<Void, NavigationError> { admission(keeping: path.count).map { apply(state.history, keeping: $0, presenting: entry(for: route)) } }

    public func canStep(_ direction: NavigationDirection, by count: Int = 1) -> Bool { destination(direction, by: count).success != nil }

    @discardableResult public func step(_ direction: NavigationDirection, by count: Int = 1) -> Result<Void, NavigationError> {
        destination(direction, by: count).map { apply(state.history.atDepth($0), keeping: min($0, path.count)) }
    }

    private func destination(_ direction: NavigationDirection, by count: Int) -> Result<Int, NavigationError> {
        switch direction {
        case .back where count > 0 && count <= depth: admission(keeping: depth - count)
        case .forward where count > 0 && presented == nil && count <= state.history.forward.count: admission(keeping: path.count + count)
        case .back, .forward: .failure(.historyEnded)
        }
    }

    func replacePath(_ updated: [Entry], from rendered: [Entry], presenting sheet: Entry?) {
        let pops = sheet == nil && presented == nil && rendered.starts(with: updated) && rendered.lazy.map(\.page).elementsEqual(path, by: ===)
        step(.back, by: pops ? rendered.count - updated.count : 0)
    }

    func replaceSheet(_ updated: Entry?, from rendered: Entry?) { step(.back, by: updated == nil && rendered != nil && rendered == presented ? 1 : 0) }

    @discardableResult func retainRoutes(above base: Route?, admitting: (Route) -> Bool) -> Result<Void, NavigationError> {
        let request = revision
        let history = state.history.retaining(above: base, admitting: admitting)
        let sheet = presented.flatMap { shown in admitting(shown.route) && history.path == state.history.path ? shown : nil }
        return request == revision ? commit(history, presenting: sheet, ignoringLocks: true) : .failure(.inactive)
    }

    @discardableResult private func commit(_ history: NavigationHistory<Route>, presenting sheet: Entry? = nil, ignoringLocks: Bool = false) -> Result<Void, NavigationError> {
        let shown = state.history.path
        let common = 0..<min(shown.count, history.path.count)
        let depth = common.first { shown[$0] != history.path[$0] } ?? common.upperBound
        return admission(keeping: depth, presenting: sheet, ignoringLocks: ignoringLocks).map { apply(history, keeping: $0, presenting: sheet) }
    }

    private func admission(keeping depth: Int, presenting sheet: Entry? = nil, ignoringLocks: Bool = false) -> Result<Int, NavigationError> {
        let isHeld = !ignoringLocks && (presented != sheet && presented?.page.isHeld == true || path.dropFirst(depth).contains(where: \.isHeld))
        return parent?.isActive == false ? .failure(.inactive) : isHeld ? .failure(.locked) : .success(depth)
    }

    private func apply(_ history: NavigationHistory<Route>, keeping depth: Int, presenting sheet: Entry? = nil) {
        let isKept = history == state.history && sheet == presented
        let pages = path.prefix(depth) + history.path.dropFirst(depth).map { _ in NavigationPage(in: self) }
        (restoration, state) = isKept ? (restoration, state) : (.live, State(history: history, pages: Array(pages), presentation: sheet))
    }

    // --- [TREE]

    func attach(to page: NavigationPage?, by owner: UUID) {
        let accepted = page.flatMap { page in page.trail.contains { $0.stack === self } ? nil : page }
        switch self.owner {
        case owner where parent === accepted: return
        case let previous?: detach(from: previous)
        case nil: ()
        }
        parent = accepted
        self.owner = owner
        accepted?.add(self)
    }
}

extension NavigationRoutes: NavigationStackModel {
    var path: [NavigationPage] { state.pages }
    var sheet: NavigationPage? { presented?.page }

    func unwind(to page: NavigationPage) {
        let depth = page === root ? 0 : path.firstIndex { $0 === page }.map { $0 + 1 }
        apply(state.history.atDepth(depth ?? path.count), keeping: depth ?? path.count, presenting: depth == nil ? presented : nil)
    }

    @discardableResult func detach(from owner: UUID) -> Bool {
        switch self.owner {
        case owner:
            parent?.remove(self)
            parent = nil
            self.owner = nil
            root = makeRoot()
            state = State(history: state.history, pages: state.pages.map { _ in NavigationPage(in: self) }, presentation: presented.map { entry(for: $0.route) })
            return true
        case .some, nil: return false
        }
    }
}

extension NavigationRoutes where Route: Codable {
    fileprivate func synchronize(with saved: Binding<Data?>, admitting: @MainActor (Route) -> Bool) throws(any Error) {
        switch restoration {
        case .pending:
            let request = revision
            restoration = .settled
            let restored = try saved.wrappedValue.map { data in try JSONDecoder().decode(NavigationPlan<Route>.self, from: data).keeping(admitting) }
            let opened = restored.flatMap { request == revision ? $0 : nil }.map(open)
            restoration = opened == nil ? restoration : .settled
            try opened?.get()
        case .live:
            let data = try JSONEncoder().encode(plan)
            restoration = .settled
            saved.wrappedValue = data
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
        let owner = mount.id
        let revision = routes.revision
        let mounted: @MainActor () -> NavigationRoutes<Route>? = { [weak routes] in routes?.owner == owner && routes?.revision == revision ? routes : nil }

        return NavigationStack(path: Binding(get: { routes.entries }, set: { updated, transaction in withTransaction(transaction) { mounted()?.replacePath(updated, from: path, presenting: sheet) } }))
        {
            root.environment(\.navigationPage, routes.root).navigationDestination(for: NavigationRoutes<Route>.Entry.self) { entry in
                destination(entry.route).environment(\.navigationPage, entry.page).navigationBarBackButtonHidden(!showsNativeBackButton || entry.page.isHeld)
            }
        }.modifier(
            NavigationSwipeModifier(
                revision: revision, allowsNavigation: allowsSwipeNavigation, canStep: { direction in mounted()?.canStep(direction) == true }, step: { direction in mounted()?.step(direction) })
        ).sheet(item: Binding(get: { routes.presented }, set: { updated, transaction in withTransaction(transaction) { mounted()?.replaceSheet(updated, from: sheet) } })) { entry in
            destination(entry.route).environment(\.navigationPage, entry.page).interactiveDismissDisabled(entry.page.isHeld)
        }.onAppear { mount.attach(routes, to: parent) }.onDisappear { mount.disappear(routes, from: parent) }.id(site)
    }
}

@MainActor private final class NavigationMount {
    struct Site: Hashable {
        let model: ObjectIdentifier
        let parent: ObjectIdentifier?
    }

    let id = UUID()
    private var stack: (any NavigationStackModel)?

    isolated deinit { stack?.detach(from: id) }

    func attach(_ next: any NavigationStackModel, to page: NavigationPage?) {
        exchange(&stack, with: next)?.yield(to: next, by: id)
        next.attach(to: page, by: id)
    }

    func disappear(_ departing: any NavigationStackModel, from parent: NavigationPage?) {
        let isLeaving = stack === departing && departing.parent === parent && parent?.isCovered != true && departing.detach(from: id)
        stack = isLeaving ? nil : stack
    }
}

private struct NavigationRestoration<Route: Hashable & Codable & Sendable>: ViewModifier {
    let routes: NavigationRoutes<Route>
    let saved: Binding<Data?>
    let admitting: @MainActor (Route) -> Bool

    @Environment(\.actionFailureHandler) private var failureHandler

    func body(content: Content) -> some View {
        content.onChange(of: routes.revision, initial: true) { do { try routes.synchronize(with: saved, admitting: admitting) } catch { failureHandler?.value(error) } }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NavigationDirection {
    var step: Int { self == .back ? -1 : 1 }

    @MainActor func button(_ title: LocalizedStringResource, along axis: Axis = .horizontal, symbols: ControlSymbols, action: @escaping @MainActor () -> Void) -> some View {
        let (back, forward) = axis == .horizontal ? (symbols.back, symbols.forward) : (symbols.up, symbols.down)
        return Button(title, systemImage: (self == .back ? back : forward).name, action: action).help(Text(title))
    }
}

extension NavigationStackModel { @discardableResult fileprivate func yield(to next: any NavigationStackModel, by owner: UUID) -> Bool { self !== next && detach(from: owner) } }

extension View {
    public func restoringNavigation<Route: Codable>(_ routes: NavigationRoutes<Route>, from saved: Binding<Data?>, admitting: @escaping @MainActor (Route) -> Bool = { _ in true }) -> some View {
        modifier(NavigationRestoration(routes: routes, saved: saved, admitting: admitting))
    }
}
