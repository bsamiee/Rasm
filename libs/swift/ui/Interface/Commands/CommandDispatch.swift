internal import Algorithms
internal import AppKit
internal import CasePathsCore
internal import Concurrency
internal import ConcurrencyExtras
internal import Foundation
internal import IdentifiedCollections
internal import Keyboard
internal import Logging
public import Observation
internal import OrderedCollections
public import SwiftUI
public import Tagged

// --- [VALUES] --------------------------------------------------------------------------

let commandLogger = Logger(label: "Interface.Commands")

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor @Observable public final class CommandCenter {
    struct Route: Hashable, Sendable {
        let lifetime: UUID
        let source: Namespace.ID
        let overlayID: Overlay.Presentation.ID?
        let scopeDepth: Int
    }

    private(set) var groups: [CommandInventory.Section] = []
    private(set) var inventory = CommandInventory([])
    private(set) var routes: [Command.ID: Route] = [:]
    private(set) var recents = RecentCommands(key: nil, in: .standard)
    private(set) var recentLimit = 0
    private var runners: [UUID: ActionRun] = [:]
    fileprivate var shortcutSuspensions: Set<ObjectIdentifier> = []
    fileprivate weak var windowCommands: WindowCommands?
    fileprivate var windowAdmission = WindowCommandAdmission.inactive

    @ObservationIgnored fileprivate weak var windowProbe: NSView?
    @ObservationIgnored fileprivate weak var parent: CommandCenter?
    @ObservationIgnored private weak var parentContext: Overlay.Presentation?
    @ObservationIgnored private var registrations: OrderedDictionary<Namespace.ID, CommandContribution> = [:]
    private var anchors: [Namespace.ID: CommandPlacement] = [:]
    @ObservationIgnored fileprivate weak var overlays: OverlayController?
    @ObservationIgnored private var reportedCollisions: Set<ShortcutCollision> = []
    @ObservationIgnored fileprivate private(set) var hints = ShortcutHintPolicy()
    @ObservationIgnored fileprivate private(set) var selectAll: KeyboardShortcut?
    @ObservationIgnored fileprivate private(set) var clock: any Clock<Duration> = ContinuousClock()
    @ObservationIgnored private var shortcuts: [Command.ID: [CommandShortcut]] = [:]
    @ObservationIgnored var onFailure: (@MainActor (any Error) -> Void)?

    init() {}

    isolated deinit { runners.values.forEach { $0.cancel() } }

    // --- [LISTING]

    public var sections: [CommandSection] {
        groups.map { group in
            CommandSection(group.title, placement: placement(of: group), scope: group.scope) {
                group.ids.compactMap { id in
                    inventory[id].map { command in
                        var listed = command
                        listed.isEnabled = canSubmit(id) && allowsWindowRoute(id)
                        listed.shortcuts = Array(inventory.shortcuts(running: command))
                        return listed
                    }
                }
            }
        }
    }

    public var collisions: [ShortcutCollision] { inventory.collisions }

    static var front: [Command] {
        WindowCommands.front.map { window in
            let centers = chain(window.keyboardCenters, window.admitted).uniqued(on: ObjectIdentifier.init)
            return centers.flatMap(\.sections).flatMap(\.commands).uniqued(on: \.id)
        } ?? []
    }

    func placement(of group: CommandInventory.Section) -> CommandPlacement { group.source.flatMap { anchors[$0] } ?? .menu }

    func hint(for id: Command.ID) -> CommandShortcut? {
        let held = windowCommands.flatMap { $0.hints.modifiers.isEmpty || !canSubmit(id) || !allowsWindowRoute(id) ? nil : $0.hints.modifiers }
        let shortcut = held.flatMap { held in inventory[id].flatMap { KeyWindowCommands.shared.shortcut(for: $0, from: inventory, in: self, holding: held) } }
        return shortcut.map(CommandShortcut.keyboard)
    }

    // --- [WINDOW]

    var ownsWindowInput: Bool { windowCommands?.selected === self }
    var mayRestoreWindowFocus: Bool { windowCommands?.allowsFocusRestoration(from: self) == true }
    var windowFocusStack: FocusRestoreStack? { windowCommands?.focusStack }
    func lineage(dismissing presentation: Overlay.Presentation? = nil) -> [CommandCenter] {
        let centers = windowCommands.map { Array($0.lineage(from: self)) } ?? [self]
        let blocked = centers.firstIndex { center in center.overlays?.isBlocked(nil, uncovering: center.overlays?.parent(presentation)) == true }
        return blocked.map { Array(centers.prefix(through: $0)) } ?? centers
    }

    // --- [REGISTRATION]

    fileprivate func register(_ contribution: CommandContribution) {
        let previous = registrations[contribution.source]
        let placement = contribution.section.value.placement
        switch placement {
        case .menu where previous?.section.value.placement.is(\.menu) != false: ()
        case .menu: anchors[contribution.source] = nil
        case .before, .after, .replacing: anchors[contribution.source] = placement
        }
        switch previous {
        case let previous? where previous.isDeclared(as: contribution):
            var updated = contribution
            updated.lifetimes = previous.lifetimes
            registrations[contribution.source] = updated
        case .some, nil:
            registrations[contribution.source] = contribution.continuing(previous)
            rebuild()
        }
    }

    @discardableResult fileprivate func unregister(_ source: Namespace.ID, unlessKeptBy next: CommandCenter?) -> Bool {
        switch next {
        case let next? where next === self: return false
        case .some, nil:
            registrations.removeValue(forKey: source)
            anchors[source] = nil
            rebuild()
            return true
        }
    }

    func rebuild() {
        let ranked = registrations.values.compactMap { contribution in
            contribution.scopeDepth.map { depth in
                let layer = contribution.overlayID == nil ? 0 : allowsWindowRoute(overlay: contribution.overlayID) ? 2 : 1
                return (contribution: contribution, rank: (layer, depth))
            }
        }.sorted { first, second in first.rank > second.rank }
        let candidates: [(Command.ID, (route: Route, rank: (Int, Int)))] = ranked.flatMap { contribution, rank in
            contribution.lifetimes.map { id, lifetime in (id, (Route(lifetime: lifetime, source: contribution.source, overlayID: contribution.overlayID, scopeDepth: rank.1), rank)) }
        }
        let next = Dictionary(candidates, uniquingKeysWith: { first, latest in first.rank == latest.rank ? latest : first }).mapValues(\.route)
        let routed = OrderedDictionary(
            uniqueKeysWithValues: ranked.map { contribution, _ in
                (contribution.source, contribution.section.value.commands.compactMap { command in next[command.id].flatMap { $0.source == contribution.source ? forwarded(command, along: $0) : nil } })
            })
        let declared = Set(registrations.values.lazy.flatMap(\.lifetimes.values))
        let retired = runners.filter { !declared.contains($0.key) }
        routes = next
        inventory = CommandInventory(routed.values.flatMap(\.self), shortcuts: shortcuts, reusing: inventory)
        runners = runners.filter { declared.contains($0.key) }
        reportCollisions()

        let grouped = registrations.values.filter { $0.scopeDepth != nil }.groupedByFirst { first, other in
            let (menu, joined) = (first.section.value, other.section.value)
            return menu.placement.is(\.menu) && joined.placement.is(\.menu) && menu.title == joined.title && first.scope == other.scope
        }
        groups = grouped.compactMap { contributions in
            let ids = contributions.flatMap { contribution in routed[contribution.source]?.map(\.id) ?? [] }
            let first = contributions[0]
            return ids.isEmpty ? nil : CommandInventory.Section(title: first.section.value.title, ids: ids, source: first.source, scope: first.scope)
        }
        windowCommands?.reconcile()
        retired.values.forEach { $0.cancel() }
    }

    func configure(overlays: OverlayController, shortcuts: [Command.ID: [CommandShortcut]]) {
        (self.overlays, self.shortcuts) = (overlays, shortcuts)
        rebuild()
    }

    func configure(recentLimit: Int, key: String?, hints: ShortcutHintPolicy, selectAll: KeyboardShortcut? = nil, defaults: UserDefaults = .standard, clock: any Clock<Duration> = ContinuousClock()) {
        (self.clock, self.hints, self.selectAll) = (clock, hints, selectAll)
        self.recentLimit = max(0, recentLimit)
        recents = recents.isKept(under: key, in: defaults) ? recents : RecentCommands(key: key, in: defaults)
        windowCommands?.reset()
    }

    fileprivate func connect(to commands: WindowCommands) { windowCommands = commands }

    fileprivate func disconnect(from commands: WindowCommands) {
        let (kept, ended): ([UUID: ActionRun], [UUID: ActionRun]) = windowCommands === commands ? ([:], runners) : (runners, [:])
        windowCommands = windowCommands === commands ? nil : windowCommands
        runners = kept
        ended.values.forEach { $0.cancel() }
    }

    private func forwarded(_ command: Command, along route: Route) -> Command {
        command.action == nil ? command : command.answering { [weak self, id = command.id] () async throws(any Error) in try await self?.perform(id, along: route) ?? false }
    }

    private func reportCollisions() {
        let current = Set(inventory.collisions)
        current.subtracting(exchange(&reportedCollisions, with: current)).forEach { collision in
            let (blocked, owner) = (title(of: collision.blocked), title(of: collision.command))
            commandLogger.warning("\(blocked) does not run by \(ShortcutDisplayFormatter.display(collision.shortcut).printed), as \(owner) has that shortcut")
        }
    }

    private func title(of id: Command.ID) -> String { inventory[id].map { String(localized: $0.title) } ?? id.rawValue }

    // --- [SCOPE]

    fileprivate func configureScope(_ probe: NSView, admission: WindowCommandAdmission, parent: CommandCenter?, context: Overlay.Presentation?) {
        windowProbe = probe
        self.parent = parent
        parentContext = context
        windowAdmission = admission
        windowCommands?.reconcile()
    }

    fileprivate func removeScope(_ probe: NSView) {
        (windowProbe, parent, parentContext, windowAdmission) = windowProbe === probe ? (nil, nil, nil, .inactive) : (windowProbe, parent, parentContext, windowAdmission)
        windowCommands?.reconcile()
    }

    fileprivate func admitsChild(_ child: CommandCenter) -> Bool { allowsWindowRoute(overlay: overlays?.parent(child.parentContext)) }

    func allowsWindowRoute(_ id: Command.ID) -> Bool { allowsWindowRoute(overlay: routes[id]?.overlayID) }

    func allowsWindowRoute(overlay id: Overlay.Presentation.ID?) -> Bool { overlays?.isBlocked(id) != true }

    func uncovers(_ id: Command.ID, dismissing presentation: Overlay.Presentation?) -> Bool { overlays?.isBlocked(routes[id]?.overlayID, uncovering: overlays?.parent(presentation)) != true }

    // --- [EXECUTION]

    @discardableResult public func run(_ id: Command.ID) -> Bool { run(id, along: routes[id]) }

    @discardableResult func run(_ id: Command.ID, along route: Route?, onEnd: (@MainActor (Result<Bool, any Error>) -> Void)? = nil) -> Bool {
        switch route {
        case let route? where canSubmit(id) && declaration(of: id, along: route) != nil:
            let (runner, history) = (runners[route.lifetime] ?? ActionRun(), recents)
            let report = registrations[route.source]?.failureHandler?.value ?? onFailure
            let refuse: (@MainActor (any Error) -> Void)? = onEnd.map { end in { @MainActor (failure: any Error) in end(.failure(failure)) } } ?? report
            let finish = { @MainActor [weak self] (isDone: Bool) in self?.finish(id, along: route, by: runner, isDone: isDone, in: history) }
            runners[route.lifetime] = runner
            return runner.start { [weak self] _ async throws(any Error) in
                try Task.checkCancellation()
                let command = self?.declaration(of: id, along: route)
                return try await command?.perform() ?? false
            } onSuccess: { isDone in
                finish(isDone)
                onEnd?(.success(isDone))
            } onFailure: { failure in
                finish(false)
                refuse?(failure)
            } onCancel: {
                finish(false)
                onEnd?(.failure(CancellationError()))
            }
        case .some, nil: return false
        }
    }

    func canSubmit(_ id: Command.ID) -> Bool { windowCommands != nil && inventory[id]?.canPerform == true && runner(for: id)?.isRunning != true }
    func execution(for id: Command.ID) -> ExecutionState<any Error> { runner(for: id)?.execution ?? .idle }

    private func runner(for id: Command.ID) -> ActionRun? { routes[id].flatMap { runners[$0.lifetime] } }

    private func perform(_ id: Command.ID, along route: Route) async throws(any Error) -> Bool {
        let ended = Deferred<Bool, any Error>()
        let isAdmitted = run(id, along: route) { outcome in ended.resolve(with: outcome) }
        return try await isAdmitted ? (ended.outcome() ?? .failure(CancellationError())).get() : false
    }

    private func declaration(of id: Command.ID, along route: Route) -> Command? {
        windowCommands != nil && routes[id] == route && allowsWindowRoute(overlay: route.overlayID) ? registrations[route.source]?.section.value.commands[id: id] : nil
    }

    private func finish(_ id: Command.ID, along route: Route, by runner: ActionRun, isDone: Bool, in history: RecentCommands) {
        let isCurrent = runners[route.lifetime] === runner
        let isRecorded = isDone && isCurrent && history === recents && routes[id]?.lifetime == route.lifetime && inventory[id]?.recordsRecent == true
        runners[route.lifetime] = isCurrent ? nil : runners[route.lifetime]
        history.replace(with: isRecorded ? inventory.recording(id, in: history.ids, limit: recentLimit) : history.ids)
    }
}

enum WindowCommandAdmission: Equatable {
    case inactive
    case pointer
    case keyboard
}

private struct CommandContribution: Equatable {
    weak var center: CommandCenter?
    let source: Namespace.ID
    let overlayID: Overlay.Presentation.ID?
    let scopeDepth: Int?
    let scope: CommandScope
    let section: Reference<CommandSection>
    let failureHandler: Reference<@MainActor (any Error) -> Void>?
    var lifetimes: [Command.ID: UUID] = [:]

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.center === rhs.center && lhs.section == rhs.section && lhs.failureHandler == rhs.failureHandler && lhs.isPlaced(as: rhs) }

    @MainActor func register() { center?.register(self) }

    func isDeclared(as other: Self) -> Bool {
        isPlaced(as: other) && section.value.placement.is(\.menu) == other.section.value.placement.is(\.menu) && section.value.title == other.section.value.title
            && section.value.commands.elementsEqual(other.section.value.commands) { command, other in command.isDeclared(as: other) }
    }

    func continuing(_ previous: Self?) -> Self {
        var next = self
        next.lifetimes = Dictionary(
            uniqueKeysWithValues: section.value.commands.map { command in
                let continues = previous?.section.value.commands[id: command.id]?.target == command.target
                return (command.id, (continues ? previous?.lifetimes[command.id] : nil) ?? UUID())
            })
        return next
    }

    private func isPlaced(as other: Self) -> Bool { source == other.source && overlayID == other.overlayID && scopeDepth == other.scopeDepth && scope == other.scope }
}

@MainActor final class ShortcutSuspension {
    private weak var center: CommandCenter?

    init(of center: CommandCenter) {
        self.center = center
        center.shortcutSuspensions.insert(ObjectIdentifier(self))
        center.windowCommands?.reset()
    }

    isolated deinit { center?.shortcutSuspensions.remove(ObjectIdentifier(self)) }
}

@MainActor @Observable final class KeyWindowCommands {
    static let shared = KeyWindowCommands()
    private weak var routing: WindowCommands?

    var centers: [CommandCenter] { routing?.keyboardCenters ?? [] }

    func owner(of id: Command.ID) -> CommandCenter? { centers.first { $0.routes[id] != nil } }

    func shortcut(for command: Command, from inventory: CommandInventory, in center: CommandCenter? = nil, holding modifiers: EventModifiers = []) -> KeyboardShortcut? {
        let lineage = centers
        let ahead = lineage.prefix { $0 !== center }
        let blocked = routing?.suspendsShortcuts == true || center != nil && ahead.count == lineage.count || ahead.contains { $0.routes[command.id] != nil }
        return blocked
            ? nil
            : inventory.shortcuts(running: command).firstNonNil { shortcut in
                switch shortcut {
                case .keyboard(let key) where key.modifiers.isSuperset(of: modifiers): ahead.contains { $0.inventory.command(runBy: shortcut) != nil } ? nil : key
                case .keyboard, .physical: nil
                }
            }
    }

    fileprivate func update(_ routing: WindowCommands, isKey: Bool) { self.routing = isKey ? routing : self.routing === routing ? nil : self.routing }
}

@MainActor @Observable private final class WindowCommands {
    private struct Registration { weak var center: CommandCenter? }

    private enum PointerSelection: Equatable {
        case scope(ObjectIdentifier)
        case outsideScopes
    }

    private static let registry = WindowRegistry<WindowCommands>()

    private(set) weak var selected: CommandCenter?
    let focusStack = FocusRestoreStack()
    let hints = ShortcutHintReveal()
    private let focusInput: FocusModalityTracker

    @ObservationIgnored private weak var window: NSWindow?
    @ObservationIgnored private weak var observedResponder: NSView?
    @ObservationIgnored private var pointerSelection: PointerSelection?
    @ObservationIgnored private var registrations: OrderedDictionary<ObjectIdentifier, Registration> = [:]
    @ObservationIgnored private var observers: (monitor: EventMonitor, touches: TouchObservation, window: WindowObservation, responder: NSKeyValueObservation)?
    @ObservationIgnored private var keys = PhysicalKeys(modifiers: PhysicalKeys.heldModifiers)
    @ObservationIgnored private var consumedKeys: Set<UInt16> = []

    private init(window: NSWindow) {
        self.window = window
        focusInput = .for(window)
        observedResponder = FocusRestoreStack.unwrapResponder(window.firstResponder)
        observers = (
            monitor: EventMonitor.local(matching: [.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in self?.handle(event) == true ? nil : event
            }, touches: TouchObservation(in: window) { [weak self] location in self?.selectScope(at: location) },
            window: WindowObservation(for: window) { [weak self] event, _ in self?.handleWindowEvent(event) },
            responder: window.observe(\.firstResponder, options: [.new]) { [weak self] _, _ in MainActor.assumeIsolated { _ = self?.reconcile(followingResponder: true) } }
        )
    }

    // --- [REGISTRATION]

    static func mounted(in window: NSWindow) -> WindowCommands { registry.value(for: window, creating: Self.init(window:)) }

    func register(_ center: CommandCenter, for id: ObjectIdentifier) {
        registrations[id] = Registration(center: center)
        center.connect(to: self)
        reconcile()
        KeyWindowCommands.shared.update(self, isKey: window?.isKeyWindow == true)
    }

    func unregister(_ id: ObjectIdentifier) {
        let center = registrations.removeValue(forKey: id)?.center
        center?.disconnect(from: self)
        pointerSelection = pointerSelection == center.map { .scope(ObjectIdentifier($0)) } ? pointerSelection.map { _ in .outsideScopes } : pointerSelection
        reconcile()
        KeyWindowCommands.shared.update(self, isKey: !registrations.isEmpty && window?.isKeyWindow == true)
    }

    private func handleWindowEvent(_ event: WindowEvent) {
        switch event {
        case .becameKey, .applicationActivated, .deminiaturized:
            reconcile(followingResponder: true)
            KeyWindowCommands.shared.update(self, isKey: window?.isKeyWindow == true)
        case .resignedKey, .applicationDeactivated, .miniaturized, .willClose:
            disarmEscape()
            reset()
            KeyWindowCommands.shared.update(self, isKey: false)
        case .stateChanged, .becameMain, .resignedMain, .willMove, .moved, .resized, .liveResizeBegan, .liveResizeEnded, .changedScreen, .changedBackingProperties, .changedOcclusion, .willMiniaturize,
            .willEnterFullScreen, .enteredFullScreen, .exitedFullScreen, .willBeginSheet, .didEndSheet, .willResignActive, .screenParametersChanged, .activeSpaceChanged:
            ()
        }
    }

    // --- [SCOPE]

    static var front: WindowCommands? { NSApplication.shared.orderedWindows.firstNonNil { window in registry[window] } }

    var admitted: [CommandCenter] { registrations.values.compactMap(\.center).filter { center in !lineage(from: center).adjacentPairs().contains { child, parent in !parent.admitsChild(child) } } }

    var keyboardCenters: [CommandCenter] {
        let owner = selected.flatMap { window?.isKeyWindow == true && $0.windowAdmission == .keyboard ? $0 : nil }
        return owner?.lineage().filter { $0.windowAdmission == .keyboard } ?? []
    }

    var suspendsShortcuts: Bool { eligibleCenters.contains { !$0.shortcutSuspensions.isEmpty } }

    private var eligibleCenters: [CommandCenter] {
        let attachedWindow = window
        return admitted.filter { center in
            attachedWindow != nil && center.windowAdmission != .inactive && center.windowProbe.map { probe in (unsafe probe.window) === attachedWindow && !probe.isHiddenOrHasHiddenAncestor } == true
        }
    }

    private var responderBounds: CGRect? { observedResponder?.commandFrame(in: window).flatMap { $0.isEmpty ? nil : $0 } }

    func lineage(from center: CommandCenter) -> some Sequence<CommandCenter> {
        sequence(state: (next: Optional(center), visited: Set<ObjectIdentifier>())) { state in
            let scope = state.next.flatMap { $0.windowCommands === self && state.visited.insert(ObjectIdentifier($0)).inserted ? $0 : nil }
            state.next = scope?.parent
            return scope
        }
    }

    func allowsFocusRestoration(from center: CommandCenter) -> Bool {
        switch (selected, pointerSelection) {
        case (let current?, _): current === center
        case (nil, .scope(let target)): target == ObjectIdentifier(center)
        case (nil, .outsideScopes): false
        case (nil, nil): true
        }
    }

    @discardableResult func reconcile(followingResponder: Bool = false) -> Bool {
        let eligible = eligibleCenters
        let responder = followingResponder ? FocusRestoreStack.unwrapResponder(window?.firstResponder) : observedResponder
        let changed = observedResponder !== responder
        observedResponder = responder
        let focused = changed || pointerSelection == nil ? owner(at: responderBounds, among: eligible) : nil
        pointerSelection = changed && focused != nil ? nil : pointerSelection
        let next: CommandCenter? =
            switch pointerSelection {
            case .scope(let target): eligible.first { ObjectIdentifier($0) == target }
            case .outsideScopes: nil
            case nil: focused ?? eligible.first { $0 === selected } ?? eligible.first
            }
        switch next {
        case let updated where updated !== selected:
            reset()
            selected = updated
            return true
        case .some, nil: return false
        }
    }

    private func owner(at region: CGRect?, among eligible: [CommandCenter]) -> CommandCenter? {
        region.flatMap { region in
            eligible.compactMap { center -> (center: CommandCenter, rank: (CGFloat, Int))? in
                let frame = center.windowProbe?.commandFrame(in: window)
                return frame.flatMap { frame in
                    let matches = !frame.isEmpty && (region.isEmpty ? frame.contains(region.origin) : frame.contains(region))
                    return matches ? (center, (-frame.width * frame.height, lineage(from: center).reduce(0) { depth, _ in depth + 1 })) : nil
                }
            }.max { first, second in first.rank < second.rank }?.center
        }
    }

    // --- [INPUT]

    private func disarmEscape() { registrations.values.forEach { $0.center?.overlays?.disarmEscape() } }

    private func selectScope(at location: CGPoint) {
        disarmEscape()
        pointerSelection = owner(at: CGRect(origin: location, size: .zero), among: eligibleCenters).map { .scope(ObjectIdentifier($0)) } ?? .outsideScopes
        reconcile()
    }

    private func handle(_ event: NSEvent) -> Bool {
        switch (event.type, window) {
        case (.keyDown, let window?), (.keyUp, let window?), (.flagsChanged, let window?):
            return window.isKeyWindow && (event.window ?? NSApp.keyWindow) === window && handleKeyboard(event, in: window)
        case (_, let window?) where event.window === window && [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type):
            followHints(holding: event.modifierFlags, isUsed: true)
            selectScope(at: event.locationInWindow)
            return false
        default: return false
        }
    }

    private func handleKeyboard(_ event: NSEvent, in window: NSWindow) -> Bool {
        switch event.type {
        case .keyDown where EventMonitor.isEscape(event, in: window, since: .zero): ()
        case .keyDown, .flagsChanged: disarmEscape()
        default: ()
        }
        reconcile(followingResponder: true)
        switch keyboardCenters {
        case let centers where centers.isEmpty || window.hasMarkedText || suspendsShortcuts:
            reset()
            return false
        case let centers: return routeKeyboard(event, in: window, centers: centers)
        }
    }

    private func routeKeyboard(_ event: NSEvent, in window: NSWindow, centers: [CommandCenter]) -> Bool {
        let gained = keys.updateModifiers(keyCode: event.keyCode, flags: event.modifierFlags, isFlagsChanged: event.type == .flagsChanged)
        followHints(holding: event.modifierFlags, isUsed: event.type != .flagsChanged)
        switch event.type {
        case .keyDown:
            focusInput.recordKeyboardInput(event)
            let code = event.keyCode
            let captured = !event.isARepeat && keys.press(code) && (selectsAll(event, in: window) || run(in: centers, by: event, in: window))
            consumedKeys.formUnion(captured ? [code] : [])
            return captured || event.isARepeat && keys.hardwareKey(for: code).map(consumedKeys.contains) == true
        case .keyUp:
            let released = keys.release(event.keyCode)
            consumedKeys = consumedKeys.filter { $0 != released }
            return false
        default:
            let side = gained.isDisjoint(with: PhysicalShortcut.aggregateModifiers) ? gained : nil
            return !gained.isEmpty && keys.shortcut.map { shortcut in run(in: centers) { $0.command(matching: shortcut, requiringSideGain: side)?.id } } == true
        }
    }

    private func selectsAll(_ event: NSEvent, in window: NSWindow) -> Bool {
        switch window.firstResponder as? NSTextView {
        case let text? where text.isSelectable && selected?.selectAll.map(event.keyboardShortcuts.contains) == true:
            text.selectAll(nil)
            return true
        case .some, nil: return false
        }
    }

    private func run(in centers: [CommandCenter], by event: NSEvent, in window: NSWindow) -> Bool {
        let modifiers = EventModifiers(appKitFlags: event.modifierFlags).subtracting(.capsLock)
        let acceptsText = (window.firstResponder as? NSTextView)?.isEditable == true && modifiers.isDisjoint(with: [.command, .control])
        let logical = acceptsText ? [] : event.keyboardShortcuts
        let physical = keys.shortcut
        return run(in: centers) { (inventory: CommandInventory) -> Command.ID? in
            let pressed = physical.flatMap { shortcut in inventory.command(matching: shortcut, requiringSideGain: nil) }
            let command = pressed ?? logical.firstNonNil { shortcut in inventory.command(runBy: .keyboard(shortcut)) }
            return command?.id
        }
    }

    private func run(in centers: [CommandCenter], matching: (CommandInventory) -> Command.ID?) -> Bool {
        centers.firstNonNil { center in matching(center.inventory).flatMap { id in centers.first { $0.routes[id] != nil } === center ? (center, id) : nil } }.map { center, id in center.run(id) }
            ?? false
    }

    private func followHints(holding flags: NSEvent.ModifierFlags, isUsed: Bool) {
        hints.follow(
            EventModifiers(appKitFlags: flags).intersection([.command, .option, .control, .shift]), isUsed: isUsed, under: selected?.hints ?? ShortcutHintPolicy(),
            clock: selected?.clock ?? ContinuousClock())
    }

    fileprivate func reset() {
        keys = PhysicalKeys(modifiers: PhysicalKeys.heldModifiers)
        consumedKeys.removeAll()
        followHints(holding: [], isUsed: false)
    }
}

extension NSEvent {
    var keyboardShortcuts: [KeyboardShortcut] {
        let modifiers = EventModifiers(appKitFlags: modifierFlags).subtracting(.capsLock)
        let choices = modifiers.contains(.numericPad) ? [modifiers, modifiers.subtracting(.numericPad)] : [modifiers]
        let typed = charactersIgnoringModifiers
        return [typed?.first, typed?.lowercased().first].compacted().uniqued().flatMap { character in choices.map { modifiers in KeyboardShortcut(KeyEquivalent(character), modifiers: modifiers) } }
    }
}

@MainActor final class CommandDispatch {
    private var routing: WindowCommands?
    private weak var center: CommandCenter?
    private var attachment: UUID?

    isolated deinit { routing?.unregister(ObjectIdentifier(self)) }

    @discardableResult func follow(_ next: CommandCenter, in window: NSWindow?, attachment id: UUID? = nil) -> Bool {
        let mounted = window.map(WindowCommands.mounted(in:))
        switch routing {
        case _ where routing === mounted && center === next && attachment == id: return false
        case .some, nil:
            routing?.unregister(ObjectIdentifier(self))
            (routing, center, attachment) = (mounted, next, id)
            mounted?.register(next, for: ObjectIdentifier(self))
            return true
        }
    }
}

private struct CommandRegistration: ViewModifier {
    let section: Reference<CommandSection>

    @Namespace private var source

    @Environment(\.commandCenter) private var center
    @Environment(OverlayController.self) private var overlays: OverlayController?
    @Environment(\.overlayPresentation) private var overlayPresentation
    @Environment(\.commandScopeDepth) private var scopeDepth
    @Environment(\.commandScope) private var scope
    @Environment(\.actionFailureHandler) private var failureHandler

    @State private var registered: CommandContribution?

    func body(content: Content) -> some View {
        let contribution = CommandContribution(
            center: center, source: source, overlayID: overlays?.parent(overlayPresentation), scopeDepth: scopeDepth, scope: scope ?? section.value.scope, section: section,
            failureHandler: failureHandler)
        content.onAppear { install(contribution) }.onChange(of: contribution) { _, next in install(registered.map { _ in next }) }.onDisappear { install(nil) }
    }

    private func install(_ next: CommandContribution?) {
        exchange(&registered, with: next)?.center?.unregister(source, unlessKeptBy: next?.center)
        next?.register()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var commandCenter: CommandCenter?
    @Entry public var selectAllShortcut: KeyboardShortcut? = KeyboardShortcut("a")
    @Entry var commandScopeDepth: Int? = 0
    @Entry var commandScope: CommandScope?
}

extension View {
    public func commands(_ title: LocalizedStringResource, placement: CommandPlacement = .menu, @CommandBuilder _ commands: () -> [Command]) -> some View {
        self.commands(CommandSection(title, placement: placement, commands: commands))
    }

    public func commands(_ section: CommandSection) -> some View { modifier(CommandRegistration(section: Reference(section))) }

    public func commandScope(_ scope: CommandScope) -> some View { environment(\.commandScope, scope) }

    func windowCommandScope(_ center: CommandCenter, admission: WindowCommandAdmission, parent: CommandCenter?, context: Overlay.Presentation?) -> some View {
        windowAnchor { view, window in
            switch window {
            case .some: center.configureScope(view, admission: admission, parent: parent, context: context)
            case nil: center.removeScope(view)
            }
        }
    }
}
