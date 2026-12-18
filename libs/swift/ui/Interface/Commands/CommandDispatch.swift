internal import Algorithms
internal import AppKit
internal import ConcurrencyExtras
internal import Foundation
internal import Observation
internal import OrderedCollections
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

private struct CommandContribution: Equatable {
    struct Descriptor: Equatable {
        let id: CommandID
        let presentation: Command.Presentation
        let target: ConcurrencyExtras.AnyHashableSendable?
    }

    weak var center: CommandCenter?
    let source: Namespace.ID
    let overlayID: UUID?
    let scopeDepth: Int?
    let title: LocalizedStringResource
    let descriptors: [Descriptor]
    let commands: [Command]

    init(center: CommandCenter?, source: Namespace.ID, overlayID: UUID?, scopeDepth: Int?, title: LocalizedStringResource, commands: [Command]) {
        self.center = center
        self.source = source
        self.overlayID = overlayID
        self.scopeDepth = scopeDepth
        self.title = title
        self.descriptors = commands.map { command in Descriptor(id: command.id, presentation: command.presentation, target: command.target) }
        self.commands = commands
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.center === rhs.center && lhs.source == rhs.source && lhs.overlayID == rhs.overlayID && lhs.scopeDepth == rhs.scopeDepth && lhs.title == rhs.title && lhs.descriptors == rhs.descriptors
    }
}

@MainActor private final class CommandSectionActionBox {
    private var actions: [CommandID: @MainActor @Sendable () async throws(any Error) -> Void] = [:]

    func update(_ commands: [Command]) {
        var next: [CommandID: @MainActor @Sendable () async throws(any Error) -> Void] = [:]
        next.reserveCapacity(commands.count)
        commands.forEach { command in next[command.id] = command.action }
        actions = next
    }

    func perform(_ id: CommandID) async throws(any Error) {
        switch actions[id] {
        case let action?: try await action()
        case nil: break
        }
    }
}

extension EnvironmentValues {
    @Entry var commandCenter: CommandCenter?
    @Entry var commandScopeDepth: Int? = 0
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor @Observable final class CommandCenter {
    // --- [INVENTORY]

    fileprivate struct Section: Equatable {
        let title: LocalizedStringResource
        let ids: [CommandID]
    }

    fileprivate struct Route: Equatable {
        let source: Namespace.ID
        let overlayID: UUID?
        let target: ConcurrencyExtras.AnyHashableSendable?
        let scopeDepth: Int
    }

    private struct ExecutionKey: Hashable {
        let source: Namespace.ID
        let id: CommandID
    }

    private struct ShortcutPriority {
        weak var view: NSView?
        let overlayID: UUID?
        let handle: @MainActor (NSEvent, NSResponder?) -> Bool
    }

    fileprivate private(set) var sections: [Section] = []
    private(set) var inventory = CommandInventory([])
    private(set) var recent: [CommandID] = []
    fileprivate private(set) var shortcutSuspensions: Set<ObjectIdentifier> = []
    fileprivate weak var windowCommands: WindowCommands?
    fileprivate var windowAdmission = WindowCommandAdmission.inactive
    @ObservationIgnored fileprivate weak var windowProbe: NSView?
    @ObservationIgnored fileprivate weak var parent: CommandCenter?
    @ObservationIgnored private weak var parentContext: OverlayPresentationContext?
    private var runners: [ExecutionKey: AsyncActionRunner<any Error>] = [:]
    fileprivate private(set) var routes: [CommandID: Route] = [:]
    @ObservationIgnored private var registrations: OrderedDictionary<Namespace.ID, CommandContribution> = [:]
    @ObservationIgnored private var shortcutPriorities: OrderedDictionary<ObjectIdentifier, ShortcutPriority> = [:]
    @ObservationIgnored private weak var overlays: OverlayController?
    @ObservationIgnored private var recentLimit = 0
    @ObservationIgnored private var storage: String?
    @ObservationIgnored private var onFailure: (@MainActor (any Error) -> Void)?

    init() {}

    isolated deinit { runners.values.forEach { $0.cancel() } }

    fileprivate func register(_ contribution: CommandContribution) {
        registrations[contribution.source] = contribution
        rebuild()
    }

    fileprivate func unregister(_ source: Namespace.ID) {
        switch registrations.removeValue(forKey: source) {
        case .some: rebuild()
        case nil: break
        }
    }

    func rebuild() {
        let ranked = registrations.values.compactMap { contribution in
            contribution.scopeDepth.map { depth in
                let layer = contribution.overlayID == nil ? 0 : allowsWindowRoute(overlay: contribution.overlayID) ? 2 : 1
                return (contribution: contribution, rank: (layer, depth))
            }
        }.sorted { first, second in first.rank > second.rank }
        let candidates: [(CommandID, (route: Route, rank: (Int, Int)))] = ranked.flatMap { contribution, rank in
            contribution.commands.map { command in
                let route = Route(source: contribution.source, overlayID: contribution.overlayID, target: command.target, scopeDepth: rank.1)
                return (command.id, (route, rank))
            }
        }
        let next = Dictionary(candidates, uniquingKeysWith: { first, latest in first.rank == latest.rank ? latest : first }).mapValues(\.route)
        let (retired, retained) = runners.partitioned { key, _ in registrations[key.source]?.commands.contains { $0.id == key.id } == true }
        runners = Dictionary(uniqueKeysWithValues: retained)
        routes = next
        inventory = CommandInventory(ranked.flatMap { contribution, _ in contribution.commands.filter { next[$0.id]?.source == contribution.source } })
        retired.forEach { $0.value.cancel() }

        let contributions = registrations.values.filter { $0.scopeDepth != nil }
        let titles = contributions.map(\.title)
        let grouped = OrderedDictionary(grouping: contributions.enumerated()) { entry in titles.firstIndex(of: entry.element.title) ?? entry.offset }
        sections = grouped.compactMap { offset, entries in
            let ids = OrderedSet(entries.flatMap { _, section in section.commands.filter { next[$0.id]?.source == section.source }.map(\.id) })
            return ids.isEmpty ? nil : Section(title: titles[offset], ids: Array(ids))
        }
        windowCommands?.reconcile()
    }

    func configure(overlays: OverlayController?, recentLimit: Int, storage: String?, onFailure: @escaping @MainActor (any Error) -> Void) {
        self.overlays = overlays
        self.recentLimit = max(0, recentLimit)
        let recents = self.storage == storage ? recent : storage.flatMap { UserDefaults.standard.stringArray(forKey: $0) }?.map(CommandID.init(rawValue:)) ?? []
        recent = Array(recents.prefix(self.recentLimit))
        self.storage = storage
        self.onFailure = onFailure
    }

    fileprivate func connect(_ commands: WindowCommands?) {
        windowCommands = commands
        switch commands {
        case .some: break
        case nil:
            shortcutSuspensions.removeAll()
            exchange(&runners, with: [:]).values.forEach { $0.cancel() }
        }
    }

    var ownsWindowInput: Bool { windowCommands?.selected === self }
    var mayRestoreWindowFocus: Bool { windowCommands?.allowsFocusRestoration(from: self) == true }
    var windowFocusStack: FocusRestoreStack? { windowCommands?.focusStack }
    var windowActionTriggers: ActionTriggerCenter? { windowCommands?.actionTriggers }
    fileprivate var hasModal: Bool { overlays?.modalEntryID != nil }

    fileprivate func configureScope(_ probe: NSView, admission: WindowCommandAdmission, parent: CommandCenter?, context: OverlayPresentationContext?) {
        windowProbe = probe
        self.parent = parent
        parentContext = context
        windowAdmission = admission
        windowCommands?.reconcile()
    }

    fileprivate func removeScope(_ probe: NSView) {
        switch windowProbe {
        case let current? where current === probe:
            windowProbe = nil
            parent = nil
            parentContext = nil
            windowAdmission = .inactive
            windowCommands?.reconcile()
        default: break
        }
    }

    fileprivate func admitsChild(_ child: CommandCenter) -> Bool { allowsWindowRoute(overlay: child.parentContext?.parentID(for: overlays)) }

    // --- [SHORTCUT_OWNERSHIP]

    func setShortcutSuspended(_ suspended: Bool, by owner: AnyObject) {
        let id = ObjectIdentifier(owner)
        switch (suspended, windowCommands) {
        case (true, let commands?):
            _ = shortcutSuspensions.insert(id)
            commands.reset()
        case (true, nil): break
        case (false, _): _ = shortcutSuspensions.remove(id)
        }
    }

    fileprivate func configureShortcutPriority(_ view: NSView, overlayID: UUID?, handle: (@MainActor (NSEvent, NSResponder?) -> Bool)?) {
        shortcutPriorities[ObjectIdentifier(view)] = handle.map { ShortcutPriority(view: view, overlayID: overlayID, handle: $0) }
    }

    fileprivate func removeShortcutPriority(_ view: NSView) { shortcutPriorities.removeValue(forKey: ObjectIdentifier(view)) }

    fileprivate func handleShortcutPriority(_ event: NSEvent, in window: NSWindow, firstResponder: NSResponder?) -> Bool {
        shortcutPriorities.values.reversed().contains { priority in
            switch priority.view {
            case let view? where allowsWindowRoute(overlay: priority.overlayID) && (unsafe view.window) === window && !view.isHiddenOrHasHiddenAncestor: priority.handle(event, firstResponder)
            default: false
            }
        }
    }

    // --- [EXECUTION]

    func canSubmit(_ id: CommandID) -> Bool {
        let enabled = windowCommands != nil && inventory[id]?.presentation.isEnabled == true
        return runner(for: id)?.canStart(isEnabled: enabled) ?? enabled
    }

    fileprivate func execution(for id: CommandID) -> ExecutionState<any Error> { runner(for: id)?.presentation.execution ?? .idle }

    fileprivate func allowsWindowRoute(_ id: CommandID) -> Bool { allowsWindowRoute(overlay: routes[id]?.overlayID) }

    fileprivate func allowsWindowRoute(overlay id: UUID?) -> Bool {
        switch (overlays, overlays?.modalEntryID) {
        case (let overlays?, let modalID?): id.map { !overlays.isBlocked($0, by: modalID) } ?? false
        default: true
        }
    }

    fileprivate func submitFromWindow(_ id: CommandID) -> Bool { allowsWindowRoute(id) && submit(id) }

    @discardableResult func submit(_ id: CommandID, after ready: (@MainActor () async throws(any Error) -> Void)? = nil) -> Bool {
        switch (canSubmit(id), routes[id]) {
        case (true, let route?):
            let key = ExecutionKey(source: route.source, id: id)
            let runner = runners[key] ?? AsyncActionRunner()
            runners[key] = runner
            let accepted = runner.start(
                isEnabled: true,
                action: { [weak self] _ in
                    try await ready?()
                    try Task.checkCancellation()
                    switch self?.activeCommand(id, route: route) {
                    case let command?: try await command.action()
                    case nil: throw CancellationError()
                    }
                }, onCompletion: { [weak self] outcome in self?.complete(key, outcome: outcome) })
            return accepted
        default: return false
        }
    }

    private func activeCommand(_ id: CommandID, route: Route) -> Command? {
        windowCommands != nil && routes[id] == route && allowsWindowRoute(overlay: route.overlayID) ? inventory[id].flatMap { $0.presentation.isEnabled ? $0 : nil } : nil
    }

    private func runner(for id: CommandID) -> AsyncActionRunner<any Error>? { routes[id].flatMap { runners[ExecutionKey(source: $0.source, id: id)] } }

    private func complete(_ key: ExecutionKey, outcome: Result<Void, any Error>?) {
        runners[key] = nil
        switch outcome {
        case .some(.success) where registrations[key.source]?.commands.last(where: { $0.id == key.id })?.presentation.recordsRecent == true:
            recent = inventory.recording(key.id, in: recent, limit: recentLimit)
            switch storage {
            case let storageKey?: UserDefaults.standard.set(recent.map(\.rawValue), forKey: storageKey)
            case nil: break
            }
        case .some(.success), nil: break
        case .some(.failure(let error)): onFailure?(error)
        }
    }
}

@MainActor @Observable private final class KeyWindowCommands {
    static let shared = KeyWindowCommands()
    private weak var routing: WindowCommands?

    var centers: [CommandCenter] { routing?.keyboardCenters ?? [] }

    func update(_ routing: WindowCommands, isKey: Bool) {
        switch self.routing {
        case _ where isKey: self.routing = routing
        case let previous? where previous === routing: self.routing = nil
        default: break
        }
    }

    func owner(of id: CommandID) -> CommandCenter? { centers.first { $0.routes[id] != nil } }

    func shortcut(for command: Command, in center: CommandCenter) -> KeyboardShortcut? {
        let shortcut = center.inventory.shortcut(for: command)
        let blocked = centers.prefix { $0 !== center }.contains { prior in shortcut.flatMap { prior.inventory.command(matching: $0.key, modifiers: $0.modifiers) } != nil }
        return blocked || routing?.suspendsShortcuts == true ? nil : shortcut
    }
}

enum WindowCommandAdmission: Equatable {
    case inactive
    case pointer
    case keyboard
}

@MainActor @Observable private final class WindowCommands {
    // --- [REGISTRATION]

    private struct Registration { weak var center: CommandCenter? }

    private enum PointerSelection {
        case scope(ObjectIdentifier)
        case outsideScopes
    }

    private static let registry = NSMapTable<NSWindow, WindowCommands>.weakToWeakObjects()

    private(set) weak var selected: CommandCenter?
    let focusStack = FocusRestoreStack()
    let actionTriggers = ActionTriggerCenter()

    @ObservationIgnored private weak var window: NSWindow?
    @ObservationIgnored private weak var observedResponder: NSView?
    @ObservationIgnored private var pointerSelection: PointerSelection?
    @ObservationIgnored private var registrations: OrderedDictionary<ObjectIdentifier, Registration> = [:]
    @ObservationIgnored private var monitor: EventMonitor?
    @ObservationIgnored private var observation: WindowObservation?
    @ObservationIgnored private var responderObservation: NSKeyValueObservation?
    @ObservationIgnored private var keys = PhysicalKeys()
    @ObservationIgnored private var consumedKeys: Set<UInt16> = []

    private init(window: NSWindow) {
        self.window = window
        self.observedResponder = FocusRestoreStack.unwrapResponder(window.firstResponder)
        monitor = EventMonitor.local(matching: [.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in self?.handle(event) == true ? nil : event }
        observation = WindowObservation(for: window) { [weak self] event, _ in self?.handleWindowEvent(event) }
        responderObservation = window.observe(\.firstResponder, options: [.new]) { [weak self] _, _ in MainActor.assumeIsolated { self?.followResponder() } }
    }

    static func mounted(in window: NSWindow) -> WindowCommands {
        registry.object(forKey: window)
            ?? {
                let routing = WindowCommands(window: window)
                registry.setObject(routing, forKey: window)
                return routing
            }()
    }

    func register(_ center: CommandCenter, for id: ObjectIdentifier) {
        registrations[id] = Registration(center: center)
        center.connect(self)
        reconcile()
        KeyWindowCommands.shared.update(self, isKey: window?.isKeyWindow == true)
    }

    func unregister(_ id: ObjectIdentifier) {
        let center = registrations.removeValue(forKey: id)?.center
        switch (pointerSelection, center) {
        case (.scope(let owner), let center?) where owner == ObjectIdentifier(center): pointerSelection = .outsideScopes
        default: break
        }
        (center?.windowCommands === self ? center : nil)?.connect(nil)
        (registrations.isEmpty ? close : reconcile)()
    }

    private func close() {
        switch window {
        case let window? where Self.registry.object(forKey: window) === self: Self.registry.removeObject(forKey: window)
        default: break
        }
        window = nil
        observation = nil
        responderObservation = nil
        pointerSelection = nil
        monitor.take()?.cancel()
        reset()
        let retired = exchange(&registrations, with: [:])
        retired.values.compactMap(\.center).forEach { center in (center.windowCommands === self ? center : nil)?.connect(nil) }
        selected = nil
        KeyWindowCommands.shared.update(self, isKey: false)
    }

    private func handleWindowEvent(_ event: WindowEvent) {
        switch event {
        case .becameKey, .applicationActivated, .deminiaturized:
            followResponder()
            KeyWindowCommands.shared.update(self, isKey: window?.isKeyWindow == true)
        case .resignedKey, .applicationDeactivated, .miniaturized:
            reset()
            KeyWindowCommands.shared.update(self, isKey: false)
        case .willClose: close()
        default: break
        }
    }

    // --- [SCOPE]

    private var eligibleCenters: [CommandCenter] {
        let attachedWindow = window
        return registrations.values.compactMap(\.center).filter { center in
            attachedWindow != nil && center.windowAdmission != .inactive && center.windowProbe.map { probe in (unsafe probe.window) === attachedWindow && !probe.isHiddenOrHasHiddenAncestor } == true
                && !lineage(from: center).adjacentPairs().contains { child, parent in !parent.admitsChild(child) }
        }
    }

    private func lineage(from center: CommandCenter) -> some Sequence<CommandCenter> {
        sequence(state: (next: Optional(center), visited: Set<ObjectIdentifier>())) { state in
            switch state.next {
            case let scope? where scope.windowCommands === self && state.visited.insert(ObjectIdentifier(scope)).inserted:
                state.next = scope.parent
                return scope
            default: return nil
            }
        }
    }

    var keyboardCenters: [CommandCenter] {
        switch (window?.isKeyWindow, selected) {
        case (true?, let selected?) where selected.windowAdmission == .keyboard:
            let centers = Array(lineage(from: selected))
            let reachable = centers.firstIndex(where: \.hasModal).map { centers.prefix(through: $0) } ?? centers[...]
            return reachable.filter { $0.windowAdmission == .keyboard }
        default: return []
        }
    }

    var suspendsShortcuts: Bool { eligibleCenters.contains { !$0.shortcutSuspensions.isEmpty } }

    func allowsFocusRestoration(from center: CommandCenter) -> Bool {
        switch (selected, pointerSelection) {
        case (let current?, _): current === center
        case (nil, .scope(let target)): target == ObjectIdentifier(center)
        case (nil, .outsideScopes): false
        case (nil, nil): true
        }
    }

    func reconcile() {
        let eligible = eligibleCenters
        let retained = selected.flatMap { current in eligible.first { $0 === current } }
        let next: CommandCenter? =
            switch pointerSelection {
            case .scope(let target): eligible.first { ObjectIdentifier($0) == target }
            case .outsideScopes: nil
            case nil: owner(at: responderBounds, among: eligible) ?? retained ?? eligible.first
            }
        switch next {
        case let updated where updated !== selected:
            reset()
            selected = updated
        default: break
        }
    }

    private var responderBounds: CGRect? {
        observedResponder.flatMap { view in
            let visible = view.visibleRect
            return visible.isEmpty || (unsafe view.window) !== window ? nil : view.convert(visible, to: nil)
        }
    }

    private func followResponder() {
        let responder = FocusRestoreStack.unwrapResponder(window?.firstResponder)
        switch responder {
        case let updated where updated !== observedResponder:
            observedResponder = updated
            switch owner(at: responderBounds, among: eligibleCenters) {
            case .some: pointerSelection = nil
            case nil: break
            }
            reconcile()
        default: break
        }
    }

    private func owner(at region: CGRect?, among eligible: [CommandCenter]) -> CommandCenter? {
        region.flatMap { region in
            eligible.compactMap { center -> (center: CommandCenter, rank: (CGFloat, Int))? in
                let frame = center.windowProbe.flatMap { probe in (unsafe probe.window) === window && !probe.isHiddenOrHasHiddenAncestor ? probe.convert(probe.visibleRect, to: nil) : nil }
                return frame.flatMap { frame in
                    let matches = !frame.isEmpty && (region.isEmpty ? frame.contains(region.origin) : frame.contains(region))
                    return matches ? (center, (-frame.width * frame.height, lineage(from: center).reduce(0) { depth, _ in depth + 1 })) : nil
                }
            }.max { first, second in first.rank < second.rank }?.center
        }
    }

    // --- [KEYBOARD]

    fileprivate func reset() {
        keys = PhysicalKeys()
        consumedKeys.removeAll()
    }

    private func handle(_ event: NSEvent) -> Bool {
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            switch window {
            case let window? where event.window === window:
                let location = CGRect(origin: event.locationInWindow, size: .zero)
                pointerSelection = owner(at: location, among: eligibleCenters).map { .scope(ObjectIdentifier($0)) } ?? .outsideScopes
                reconcile()
            default: break
            }
            return false
        case .keyDown, .keyUp, .flagsChanged:
            switch window {
            case let window? where (event.window ?? NSApp.keyWindow) === window && window.isKeyWindow: return handleKeyboard(event, in: window)
            default: return false
            }
        default: return false
        }
    }

    private func handleKeyboard(_ event: NSEvent, in window: NSWindow) -> Bool {
        followResponder()
        reconcile()
        let centers = keyboardCenters
        let editing = (window.firstResponder as? any NSTextInputClient)?.hasMarkedText() == true
        switch (centers.isEmpty, editing || suspendsShortcuts) {
        case (false, false): return routeKeyboard(event, in: window, centers: centers)
        default:
            reset()
            return false
        }
    }

    private func routeKeyboard(_ event: NSEvent, in window: NSWindow, centers: [CommandCenter]) -> Bool {
        switch event.type {
        case .keyDown:
            FocusModalityTracker.for(window).recordKeyboardInput(event)
            return handleKeyDown(event, in: window, centers: centers)
        case .keyUp:
            _ = keys.updateModifiers(event)
            switch keys.hardwareKey(for: event.keyCode) {
            case let key?:
                keys.release(key)
                consumedKeys.remove(key)
            case nil: break
            }
            return false
        case .flagsChanged:
            let gained = keys.updateModifiers(event)
            let side = gained.isDisjoint(with: PhysicalShortcut.aggregateModifiers) ? gained : nil
            return !gained.isEmpty && submit(in: centers) { physicalCommand(in: $0, gained: side) }
        default: return false
        }
    }

    private func handleKeyDown(_ event: NSEvent, in window: NSWindow, centers: [CommandCenter]) -> Bool {
        _ = keys.updateModifiers(event)
        switch (event.isARepeat, event.keyCode) {
        case (true, let code): return keys.hardwareKey(for: code).map(consumedKeys.contains) ?? false
        case (false, let code):
            let inserted = keys.press(code)
            let responder = window.firstResponder
            let accepted =
                inserted
                && (handleTextSelection(event, responder: responder) || centers.first?.handleShortcutPriority(event, in: window, firstResponder: responder) == true
                    || submit(in: centers) { inventory in physicalCommand(in: inventory) ?? logicalCommand(matching: event, in: inventory, firstResponder: responder) })
            switch accepted ? code : nil {
            case let key?: _ = consumedKeys.insert(key)
            case nil: break
            }
            return accepted
        }
    }

    private func handleTextSelection(_ event: NSEvent, responder: NSResponder?) -> Bool {
        let modifiers = EventModifiers(appKitFlags: event.modifierFlags).subtracting(.capsLock)
        let key = event.charactersIgnoringModifiers?.lowercased().first
        switch (modifiers, key, responder) {
        case (.command, let key?, let text as NSTextView) where key == "a" && text.isSelectable:
            text.selectAll(nil)
            return true
        default: return false
        }
    }

    private func submit(in centers: [CommandCenter], matching: (CommandInventory) -> CommandID?) -> Bool {
        let match = centers.firstNonNil { center -> (CommandCenter, CommandID)? in matching(center.inventory).flatMap { id in centers.first { $0.routes[id] != nil } === center ? (center, id) : nil } }
        return switch match {
        case let matched?: matched.0.submitFromWindow(matched.1)
        case nil: false
        }
    }

    private func physicalCommand(in inventory: CommandInventory, gained side: NSEvent.ModifierFlags? = nil) -> CommandID? {
        PhysicalShortcut(keyCodes: keys.keyCodes, modifiers: keys.modifiers).flatMap { inventory.command(matching: $0, requiringSideGain: side) }?.id
    }

    private func logicalCommand(matching event: NSEvent, in inventory: CommandInventory, firstResponder: NSResponder?) -> CommandID? {
        let modifiers = EventModifiers(appKitFlags: event.modifierFlags).subtracting(.capsLock)
        let isEditing = (firstResponder as? NSTextView)?.isEditable == true
        let acceptsTextInput = isEditing && modifiers.isDisjoint(with: [.command, .control])
        let characters = acceptsTextInput ? nil : event.charactersIgnoringModifiers
        let keys = [characters?.first, characters?.lowercased().first].compacted().map { KeyEquivalent($0) }
        let modifierChoices = modifiers.contains(.numericPad) ? [modifiers, modifiers.subtracting(.numericPad)] : [modifiers]
        return keys.lazy.flatMap { key in modifierChoices.lazy.compactMap { inventory.command(matching: key, modifiers: $0) } }.first?.id
    }
}

@MainActor final class CommandDispatch {
    private weak var window: NSWindow?
    private var isMounted = false
    private var routing: WindowCommands?

    isolated deinit { routing?.unregister(ObjectIdentifier(self)) }

    func attach(to window: NSWindow?, center: CommandCenter) {
        self.window = window
        reconcile(center)
    }

    func setMounted(_ mounted: Bool, center: CommandCenter) {
        isMounted = mounted
        reconcile(center)
    }

    func handleWindowEvent(_ event: WindowEvent, center: CommandCenter) {
        switch event {
        case .willClose: attach(to: nil, center: center)
        default: break
        }
    }

    private func reconcile(_ center: CommandCenter) {
        let next: WindowCommands? =
            switch isMounted ? window : nil {
            case let attached?: WindowCommands.mounted(in: attached)
            case nil: nil
            }
        switch next {
        case let updated where updated !== routing:
            let id = ObjectIdentifier(self)
            routing?.unregister(id)
            routing = updated
            updated?.register(center, for: id)
        default: break
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func commands(_ title: LocalizedStringResource, @CommandBuilder _ commands: () -> [Command]) -> some View { modifier(CommandSection(title: title, commands: commands())) }

    public func supplementalCommandTarget(_ resolve: @escaping @MainActor (Selector, Any?) -> AnyObject?) -> some View {
        background { SupplementalTargetProbe(resolveTarget: resolve).allowsHitTesting(false).accessibilityHidden(true) }
    }

    func windowCommandScope(_ center: CommandCenter, admission: WindowCommandAdmission, parent: CommandCenter?, context: OverlayPresentationContext?) -> some View {
        background { WindowCommandScopeProbe(center: center, admission: admission, parent: parent, parentContext: context).allowsHitTesting(false).accessibilityHidden(true) }
    }

    func windowShortcutPriority(_ handle: @escaping @MainActor (NSEvent, NSResponder?) -> Bool) -> some View {
        background { WindowShortcutPriorityProbe(handle: handle).allowsHitTesting(false).accessibilityHidden(true) }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct WindowShortcutPriorityProbe: NSViewRepresentable {
    let handle: @MainActor (NSEvent, NSResponder?) -> Bool
    @Environment(\.commandCenter) private var center
    @Environment(\.commandScopeDepth) private var depth
    @Environment(OverlayController.self) private var overlays: OverlayController?
    @Environment(\.overlayContext) private var overlayContext

    func makeNSView(context _: Context) -> Probe { Probe(frame: .zero) }

    func updateNSView(_ view: Probe, context _: Context) {
        switch view.center {
        case let previous? where previous !== center: previous.removeShortcutPriority(view)
        default: break
        }
        view.center = center
        center?.configureShortcutPriority(view, overlayID: overlayContext?.parentID(for: overlays), handle: depth == nil ? nil : handle)
    }

    static func dismantleNSView(_ view: Probe, coordinator _: Void) { view.center?.removeShortcutPriority(view) }

    final class Probe: NSView {
        weak var center: CommandCenter?

        override func hitTest(_: NSPoint) -> NSView? { nil }
    }
}

private struct WindowCommandScopeProbe: NSViewRepresentable {
    let center: CommandCenter
    let admission: WindowCommandAdmission
    let parent: CommandCenter?
    let parentContext: OverlayPresentationContext?

    func makeNSView(context _: Context) -> Probe { Probe(frame: .zero) }

    func updateNSView(_ view: Probe, context _: Context) {
        switch view.center {
        case let previous? where previous !== center: previous.removeScope(view)
        default: break
        }
        view.center = center
        center.configureScope(view, admission: admission, parent: parent, context: parentContext)
    }

    static func dismantleNSView(_ view: Probe, coordinator _: Void) { view.center?.removeScope(view) }

    final class Probe: NSView {
        weak var center: CommandCenter?

        override func hitTest(_: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            center?.windowCommands?.reconcile()
        }

        override func viewDidHide() {
            super.viewDidHide()
            center?.windowCommands?.reconcile()
        }

        override func viewDidUnhide() {
            super.viewDidUnhide()
            center?.windowCommands?.reconcile()
        }

        override func layout() {
            super.layout()
            center?.windowCommands?.reconcile()
        }
    }
}

private struct CommandSection: ViewModifier {
    let title: LocalizedStringResource
    let commands: [Command]
    @Namespace private var source
    @Environment(\.commandCenter) private var center
    @Environment(OverlayController.self) private var overlays: OverlayController?
    @Environment(\.overlayContext) private var overlayContext
    @Environment(\.commandScopeDepth) private var scopeDepth
    @State private var registered: CommandContribution?
    @State private var actionBox = CommandSectionActionBox()

    func body(content: Content) -> some View {
        actionBox.update(commands)
        let forwarded = commands.map { command in
            let id = command.id
            return command.replacingAction { [weak actionBox] () async throws(any Error) in try await actionBox?.perform(id) }
        }
        let contribution = CommandContribution(center: center, source: source, overlayID: overlayContext?.parentID(for: overlays), scopeDepth: scopeDepth, title: title, commands: forwarded)
        return content.onAppear { install(contribution) }.onChange(of: contribution) { _, current in
            switch registered {
            case .some: install(current)
            case nil: break
            }
        }.onDisappear { install(nil) }
    }

    private func install(_ next: CommandContribution?) {
        let previous = registered
        switch next {
        case let updated where updated != previous:
            registered = updated
            switch previous {
            case let old? where old.center !== updated?.center || old.source != updated?.source: old.center?.unregister(old.source)
            default: break
            }
            switch updated {
            case let contribution?: contribution.center?.register(contribution)
            case nil: break
            }
        default: break
        }
    }
}

public struct CommandMenus: Commands {
    public init() {}

    public var body: some Commands {
        let routing = KeyWindowCommands.shared
        let sections = routing.centers.flatMap { center in center.sections.map { (center, $0) } }
        let titles = sections.map { _, section in section.title }
        let grouped = OrderedDictionary(grouping: sections.enumerated()) { entry in titles.firstIndex(of: entry.element.1.title) ?? entry.offset }
        let menus: [MenuSections.Section] = grouped.compactMap { offset, entries in
            let routes: [MenuSections.Route] = entries.flatMap { _, entry in entry.1.ids.compactMap { id in routing.owner(of: id) === entry.0 ? MenuSections.Route(id: id, center: entry.0) : nil } }
            return routes.isEmpty ? nil : MenuSections.Section(title: titles[offset], routes: routes)
        }
        MenuSections(sections: menus[...])
    }

    private struct MenuSections: Commands {
        struct Route: Identifiable {
            let id: CommandID
            let center: CommandCenter
        }

        struct Section {
            let title: LocalizedStringResource
            let routes: [Route]
        }

        let sections: ArraySlice<Section>

        var body: some Commands {
            switch sections.first {
            case let first?:
                CommandMenu(first.title) {
                    ForEach(first.routes) { route in
                        route.center.inventory[route.id].map { command in
                            CommandControl(command: command, center: route.center, isMenu: true).keyboardShortcut(KeyWindowCommands.shared.shortcut(for: command, in: route.center))
                        }
                    }
                }
                Self(sections: sections.dropFirst())
            default: EmptyCommands()
            }
        }
    }
}

public struct CommandButton: View {
    @Environment(\.commandCenter) private var center
    @Environment(\.commandScopeDepth) private var scopeDepth
    private let id: CommandID

    public init(_ id: CommandID) { self.id = id }

    public var body: some View {
        center.flatMap { center in center.inventory[id].map { command in CommandControl(command: command, center: center).disabled(scopeDepth == nil && (center.routes[id]?.scopeDepth ?? 0) > 0) } }
    }
}

private struct CommandControl: View {
    let command: Command
    let center: CommandCenter
    var isMenu = false

    var body: some View {
        let presentation = command.presentation
        let id = command.id
        let route = center.routes[id]
        let canSubmit = center.canSubmit(id) && center.allowsWindowRoute(id)
        let execution = center.execution(for: id)
        let value: Text? =
            switch execution {
            case .running: Text("In progress", bundle: .module)
            case .idle, .succeeded, .failed: nil
            }
        let shortcut = presentation.shortcutLabel
        return Button(role: presentation.role) {
            let current = center.routes[id] == route && (!isMenu || KeyWindowCommands.shared.owner(of: id) === center) ? center : nil
            _ = current?.submitFromWindow(id)
        } label: {
            switch presentation.systemImage {
            case let symbol?:
                Label {
                    Text(presentation.title)
                } icon: {
                    SystemSymbol(symbol).resolved.image
                }
            case nil: Text(presentation.title)
            }
        }.disabled(!canSubmit).environment(\.actionExecution, execution).accessibilityValue(value ?? Text(verbatim: ""), isEnabled: value != nil).accessibilityHint(
            shortcut.map { Text(verbatim: $0) } ?? Text(verbatim: ""), isEnabled: shortcut != nil)
    }
}

struct ScopedHostedContent<Content: View>: View {
    let content: Content
    let environment: EnvironmentValues

    var body: some View { content.environment(\.self, environment) }
}

@MainActor private final class SupplementalTargetResponder: NSResponder {
    weak var host: SupplementalTargetHost?

    override func supplementalTarget(forAction action: Selector, sender: Any?) -> Any? {
        host?.resolve(action: action, sender: sender) ?? super.supplementalTarget(forAction: action, sender: sender)
    }
}

@MainActor private final class SupplementalTargetHost {
    private struct Entry {
        weak var view: NSView?
        weak var center: CommandCenter?
        let overlayID: UUID?
        let scopeDepth: Int
        let resolveTarget: @MainActor (Selector, Any?) -> AnyObject?
    }

    private static let registry = NSMapTable<NSWindow, SupplementalTargetHost>.weakToWeakObjects()

    private weak var window: NSWindow?
    private let responder = SupplementalTargetResponder()
    private var entries: OrderedDictionary<ObjectIdentifier, Entry> = [:]
    private var observation: WindowObservation?
    private var isResolving = false

    private init(window: NSWindow) {
        self.window = window
        responder.host = self
        installResponder(on: window)
        observation = WindowObservation(for: window) { [weak self] event, _ in
            switch event {
            case .willClose: self?.close()
            default: break
            }
        }
    }

    isolated deinit { close() }

    static func mounted(in window: NSWindow) -> SupplementalTargetHost {
        registry.object(forKey: window)
            ?? {
                let host = SupplementalTargetHost(window: window)
                registry.setObject(host, forKey: window)
                return host
            }()
    }

    func register(_ view: NSView, center: CommandCenter?, overlayID: UUID?, scopeDepth: Int, resolveTarget: @escaping @MainActor (Selector, Any?) -> AnyObject?) {
        entries[ObjectIdentifier(view)] = Entry(view: view, center: center, overlayID: overlayID, scopeDepth: scopeDepth, resolveTarget: resolveTarget)
        window.map(installResponder(on:))
    }

    func unregister(_ view: NSView) {
        entries.removeValue(forKey: ObjectIdentifier(view))
        switch entries.isEmpty ? Optional(self) : nil {
        case .some: close()
        case nil: break
        }
    }

    func resolve(action: Selector, sender: Any?) -> Any? {
        switch isResolving ? nil : window {
        case nil: return nil
        case let window?:
            isResolving = true
            defer { isResolving = false }
            let responderBounds = FocusRestoreStack.unwrapResponder(window.firstResponder).flatMap { view -> CGRect? in
                let visible = view.visibleRect
                return visible.isEmpty || (unsafe view.window) !== window ? nil : view.convert(visible, to: nil)
            }
            let ranked = entries.values.enumerated().compactMap { offset, entry -> (entry: Entry, rank: (Int, CGFloat, Int, Int))? in
                switch entry.view {
                case let view? where (unsafe view.window) === window && !view.isHiddenOrHasHiddenAncestor && entry.center?.allowsWindowRoute(overlay: entry.overlayID) != false:
                    let frame = view.convert(view.visibleRect, to: nil)
                    let containsResponder = responderBounds.map { region in !frame.isEmpty && (region.isEmpty ? frame.contains(region.origin) : frame.contains(region)) } ?? false
                    let area = frame.isEmpty ? CGFloat.greatestFiniteMagnitude : frame.width * frame.height
                    return (entry, (containsResponder ? 1 : 0, -area, entry.scopeDepth, offset))
                default: return nil
                }
            }.sorted { lhs, rhs in lhs.rank > rhs.rank }
            return ranked.firstNonNil { candidate -> (any NSObjectProtocol)? in
                switch candidate.entry.resolveTarget(action, sender) as? any NSObjectProtocol {
                case let target? where target.responds(to: action): target
                default: nil
                }
            }
        }
    }

    private func installResponder(on window: NSWindow) {
        let chain = sequence(first: window.nextResponder) { current in current.nextResponder }
        let alreadyLinked = chain.contains { current in current === responder }
        switch alreadyLinked ? nil as NSWindow? : window {
        case let target?:
            responder.nextResponder = target.nextResponder
            target.nextResponder = responder
        case nil: break
        }
    }

    private func close() {
        switch window {
        case let window?:
            let predecessor = sequence(first: window as NSResponder) { current in current.nextResponder }.first { current in current.nextResponder === responder }
            predecessor?.nextResponder = responder.nextResponder
            responder.nextResponder = nil
            switch Self.registry.object(forKey: window) {
            case let current? where current === self: Self.registry.removeObject(forKey: window)
            default: break
            }
        case nil: responder.nextResponder = nil
        }
        window = nil
        observation = nil
        entries.removeAll()
    }
}

private struct SupplementalTargetProbe: NSViewRepresentable {
    let resolveTarget: @MainActor (Selector, Any?) -> AnyObject?
    @Environment(\.commandCenter) private var center
    @Environment(\.commandScopeDepth) private var scopeDepth
    @Environment(OverlayController.self) private var overlays: OverlayController?
    @Environment(\.overlayContext) private var overlayContext

    func makeNSView(context _: Context) -> Probe { Probe(frame: .zero) }

    func updateNSView(_ view: Probe, context _: Context) {
        view.configure(center: center, overlayID: overlayContext?.parentID(for: overlays), scopeDepth: scopeDepth, resolveTarget: resolveTarget)
    }

    static func dismantleNSView(_ view: Probe, coordinator _: Void) { view.detach() }

    final class Probe: NSView {
        private weak var attachedHost: SupplementalTargetHost?
        private weak var center: CommandCenter?
        private var overlayID: UUID?
        private var scopeDepth: Int?
        private var resolveTarget: (@MainActor (Selector, Any?) -> AnyObject?)?

        override func hitTest(_: NSPoint) -> NSView? { nil }

        func configure(center: CommandCenter?, overlayID: UUID?, scopeDepth: Int?, resolveTarget: @escaping @MainActor (Selector, Any?) -> AnyObject?) {
            self.center = center
            self.overlayID = overlayID
            self.scopeDepth = scopeDepth
            self.resolveTarget = resolveTarget
            syncHost()
        }

        func detach() {
            attachedHost?.unregister(self)
            attachedHost = nil
            resolveTarget = nil
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            syncHost()
        }

        private func syncHost() {
            let nextWindow = unsafe window
            let nextHost = nextWindow.flatMap { target in scopeDepth != nil && resolveTarget != nil ? SupplementalTargetHost.mounted(in: target) : nil }
            switch (attachedHost, nextHost) {
            case (let previous?, let next) where previous !== next: previous.unregister(self)
            default: break
            }
            attachedHost = nextHost
            switch (nextHost, scopeDepth, resolveTarget) {
            case (let host?, let depth?, let resolver?): host.register(self, center: center, overlayID: overlayID, scopeDepth: depth, resolveTarget: resolver)
            default: break
            }
        }
    }
}
