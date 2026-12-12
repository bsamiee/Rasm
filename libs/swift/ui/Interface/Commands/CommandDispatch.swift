internal import Algorithms
internal import AppKit
internal import Foundation
internal import Observation
internal import OrderedCollections
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

private struct CommandContribution: Equatable {
    weak var center: CommandCenter?
    let source: Namespace.ID
    let revision: UUID
    let overlayID: UUID?
    let title: LocalizedStringResource
    let commands: [Command]

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.center === rhs.center && lhs.source == rhs.source && lhs.revision == rhs.revision && lhs.overlayID == rhs.overlayID }
}

extension EnvironmentValues { @Entry var commandCenter: CommandCenter? }

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor @Observable final class CommandCenter {
    // --- [INVENTORY]

    fileprivate struct Section: Equatable {
        let title: LocalizedStringResource
        let ids: [CommandID]
    }

    fileprivate private(set) var sections: [Section] = []
    private(set) var inventory = CommandInventory([])
    private(set) var recent: [CommandID] = []
    var suspendsShortcuts = false
    private var isConnected = false
    private var runners: [CommandID: AsyncActionRunner<any Error>] = [:]
    fileprivate private(set) var owners: [CommandID: (source: Namespace.ID, overlayID: UUID?)] = [:]
    @ObservationIgnored private var registrations: OrderedDictionary<Namespace.ID, CommandContribution> = [:]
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

    fileprivate func unregister(_ source: Namespace.ID) { registrations.removeValue(forKey: source).map { _ in rebuild() } }

    func rebuild() {
        let (base, overlays) = registrations.values.partitioned { $0.overlayID != nil }
        let (background, foreground) = overlays.partitioned { allowsWindowRoute(overlay: $0.overlayID) }
        let contributions = base + background + foreground
        let next = Dictionary(contributions.flatMap { section in section.commands.map { ($0.id, (source: section.source, overlayID: section.overlayID)) } }, uniquingKeysWith: { _, latest in latest })
        let (retired, retained) = runners.partitioned { owners[$0.key]?.source == next[$0.key]?.source }
        runners = Dictionary(uniqueKeysWithValues: retained)
        owners = next
        inventory = CommandInventory(contributions.flatMap(\.commands))
        retired.forEach { $0.value.cancel() }

        let titles = contributions.map(\.title)
        let grouped = OrderedDictionary(grouping: contributions.enumerated()) { entry in titles.firstIndex(of: entry.element.title) ?? entry.offset }
        sections = grouped.compactMap { offset, entries in
            let ids = OrderedSet(entries.flatMap { _, section in section.commands.filter { next[$0.id]?.source == section.source }.map(\.id) })
            return ids.isEmpty ? nil : Section(title: titles[offset], ids: Array(ids))
        }
    }

    func configure(overlays: OverlayController?, recentLimit: Int, storage: String?, onFailure: @escaping @MainActor (any Error) -> Void) {
        self.overlays = overlays
        self.recentLimit = max(0, recentLimit)
        let recents = self.storage == storage ? recent : storage.flatMap { UserDefaults.standard.stringArray(forKey: $0) }?.map(CommandID.init(rawValue:)) ?? []
        recent = Array(recents.prefix(self.recentLimit))
        self.storage = storage
        self.onFailure = onFailure
    }

    fileprivate func setConnected(_ connected: Bool) {
        isConnected = connected
        (connected ? nil : exchange(&runners, with: [:]).values)?.forEach { $0.cancel() }
    }

    // --- [EXECUTION]

    func canSubmit(_ id: CommandID) -> Bool {
        let enabled = isConnected && inventory[id]?.presentation.isEnabled == true
        return runners[id]?.canStart(isEnabled: enabled) ?? enabled
    }

    fileprivate func execution(for id: CommandID) -> ExecutionState<any Error> { runners[id]?.presentation.execution ?? .idle }

    fileprivate func allowsWindowRoute(_ id: CommandID) -> Bool { allowsWindowRoute(overlay: owners[id]?.overlayID) }

    private func allowsWindowRoute(overlay id: UUID?) -> Bool {
        switch (overlays, overlays?.modalEntryID) {
        case (let overlays?, let modalID?): id.map { !overlays.isBlocked($0, by: modalID) } ?? false
        default: true
        }
    }

    fileprivate func submitFromWindow(_ id: CommandID) -> Bool { allowsWindowRoute(id) && submit(id) }

    @discardableResult func submit(_ id: CommandID, after ready: (@MainActor () async throws -> Void)? = nil) -> Bool {
        switch (canSubmit(id), owners[id]?.source) {
        case (true, let source?):
            let runner = runners[id] ?? AsyncActionRunner()
            runners[id] = runner
            let accepted = runner.start(
                isEnabled: true,
                action: { [weak self] _ in
                    try await ready?()
                    try Task.checkCancellation()
                    switch self?.activeCommand(id, source: source) {
                    case let command?: try await command.action()
                    case nil: throw CancellationError()
                    }
                }
            ) { [weak self] outcome in self?.complete(id, outcome: outcome) }
            return accepted
        default: return false
        }
    }

    private func activeCommand(_ id: CommandID, source: Namespace.ID) -> Command? { isConnected && owners[id]?.source == source ? inventory[id].flatMap { $0.presentation.isEnabled ? $0 : nil } : nil }

    private func complete(_ id: CommandID, outcome: Result<Void, any Error>?) {
        runners[id] = nil
        switch outcome {
        case .some(.success) where inventory[id]?.presentation.recordsRecent == true:
            recent = inventory.recording(id, in: recent, limit: recentLimit)
            storage.map { UserDefaults.standard.set(recent.map(\.rawValue), forKey: $0) }
        case .some(.success), nil: break
        case .some(.failure(let error)): onFailure?(error)
        }
    }
}

@MainActor @Observable private final class KeyWindowCommands {
    static let shared = KeyWindowCommands()
    private(set) weak var center: CommandCenter?

    func register(_ center: CommandCenter, in window: NSWindow?) {
        switch (window?.isKeyWindow, self.center === center) {
        case (true?, _): self.center = center
        case (_, true): self.center = nil
        case (_, false): break
        }
    }
}

@MainActor final class CommandDispatch {
    // --- [WINDOW]

    private weak var window: NSWindow?
    private var isMounted = false
    private var monitor: EventMonitor?
    private var keys = PhysicalKeys()
    private var consumedKeys: Set<UInt16> = []

    func attach(to window: NSWindow?, center: CommandCenter) {
        center.setConnected(false)
        self.window = window
        installMonitor(center: center)
    }

    func setMounted(_ mounted: Bool, center: CommandCenter) {
        isMounted = mounted
        installMonitor(center: center)
    }

    func handleWindowEvent(_ event: WindowEvent, center: CommandCenter) {
        switch event {
        case .becameKey, .applicationActivated, .deminiaturized: KeyWindowCommands.shared.register(center, in: isMounted ? window : nil)
        case .resignedKey, .applicationDeactivated, .miniaturized:
            reset()
            KeyWindowCommands.shared.register(center, in: nil)
        case .willClose: attach(to: nil, center: center)
        default: break
        }
    }

    private func installMonitor(center: CommandCenter) {
        let activeWindow = isMounted ? window : nil
        monitor?.cancel()
        reset()
        center.setConnected(activeWindow != nil)
        KeyWindowCommands.shared.register(center, in: activeWindow)
        monitor = activeWindow.map { _ in
            EventMonitor.local(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self, weak center] event in center.flatMap { self?.handle(event, in: $0) } == true ? nil : event }
        }
    }

    // --- [KEYBOARD]

    private func reset() {
        keys = PhysicalKeys()
        consumedKeys.removeAll()
    }

    private func handle(_ event: NSEvent, in center: CommandCenter) -> Bool {
        let editing = (window?.firstResponder as? any NSTextInputClient)?.hasMarkedText() == true
        switch (window?.isKeyWindow, event.window === window, center.suspendsShortcuts || editing, event.type) {
        case (true?, true, true, _):
            reset()
            return false
        case (true?, true, false, .keyDown):
            event.window.map { FocusModalityTracker.for($0).recordKeyboardInput(event) }
            return handleKeyDown(event, in: center)
        case (true?, true, false, .keyUp):
            _ = keys.updateModifiers(event)
            keys.hardwareKey(for: event.keyCode).map { key in
                keys.release(key)
                consumedKeys.remove(key)
            }
            return false
        case (true?, true, false, .flagsChanged):
            let gained = keys.updateModifiers(event)
            let side = gained.isDisjoint(with: PhysicalShortcut.aggregateModifiers) ? gained : nil
            return !gained.isEmpty && physicalCommand(in: center.inventory, gained: side).map(center.submitFromWindow) == true
        default: return false
        }
    }

    private func handleKeyDown(_ event: NSEvent, in center: CommandCenter) -> Bool {
        _ = keys.updateModifiers(event)
        switch (event.isARepeat, event.keyCode) {
        case (true, let code): return keys.hardwareKey(for: code).map(consumedKeys.contains) ?? false
        case (false, let code):
            let inserted = keys.press(code)
            let command = physicalCommand(in: center.inventory) ?? logicalCommand(matching: event, in: center.inventory)
            let accepted = inserted && command.map(center.submitFromWindow) == true
            _ = (accepted ? code : nil).map { consumedKeys.insert($0) }
            return accepted
        }
    }

    private func physicalCommand(in inventory: CommandInventory, gained side: NSEvent.ModifierFlags? = nil) -> CommandID? {
        PhysicalShortcut(keyCodes: keys.keyCodes, modifiers: keys.modifiers).flatMap { inventory.command(matching: $0, requiringSideGain: side) }?.id
    }

    private func logicalCommand(matching event: NSEvent, in inventory: CommandInventory) -> CommandID? {
        let modifierPairs: [(NSEvent.ModifierFlags, EventModifiers)] = [(.command, .command), (.control, .control), (.option, .option), (.shift, .shift), (.numericPad, .numericPad)]
        let modifiers = EventModifiers(modifierPairs.compactMap { appKit, swiftUI in event.modifierFlags.contains(appKit) ? swiftUI : nil })
        let isEditing = (window?.firstResponder as? NSTextView)?.isEditable == true
        let acceptsTextInput = isEditing && modifiers.isDisjoint(with: [.command, .control])
        let characters = acceptsTextInput ? nil : event.charactersIgnoringModifiers
        let keys = [characters?.first, characters?.lowercased().first].compacted().map { KeyEquivalent($0) }
        let modifierChoices = modifiers.contains(.numericPad) ? [modifiers, modifiers.subtracting(.numericPad)] : [modifiers]
        return keys.lazy.flatMap { key in modifierChoices.lazy.compactMap { inventory.command(matching: key, modifiers: $0) } }.first?.id
    }
}

@MainActor private final class SupplementalTargetView: NSView {
    var resolveTarget: (@MainActor (Selector, Any?) -> AnyObject?)?

    override func hitTest(_: NSPoint) -> NSView? { nil }

    override func supplementalTarget(forAction action: Selector, sender: Any?) -> Any? { resolveTarget?(action, sender) ?? super.supplementalTarget(forAction: action, sender: sender) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func commands(_ title: LocalizedStringResource, @CommandBuilder _ commands: () -> [Command]) -> some View { modifier(CommandSection(title: title, commands: commands())) }

    public func supplementalCommandTarget(_ resolve: @escaping @MainActor (Selector, Any?) -> AnyObject?) -> some View {
        background { SupplementalTargetRepresentable(resolveTarget: resolve).allowsHitTesting(false).accessibilityHidden(true) }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct CommandSection: ViewModifier {
    let title: LocalizedStringResource
    let commands: [Command]
    @Namespace private var source
    @Environment(\.commandCenter) private var center
    @Environment(OverlayController.self) private var overlays: OverlayController?
    @Environment(\.overlayContext) private var overlayContext
    private let revision = UUID()

    func body(content: Content) -> some View {
        let contribution = CommandContribution(center: center, source: source, revision: revision, overlayID: overlayContext?.parentID(for: overlays), title: title, commands: commands)
        return content.onAppear { center?.register(contribution) }.onChange(of: contribution) { previous, current in
            let old = previous.center !== current.center || previous.source != current.source ? previous.center : nil
            old?.unregister(previous.source)
            current.center?.register(current)
        }.onDisappear { center?.unregister(contribution.source) }
    }
}

public struct CommandMenus: Commands {
    public init() {}

    public var body: some Commands {
        let center = KeyWindowCommands.shared.center
        MenuSections(center: center, sections: center?.sections[...])
    }

    private struct MenuSections: Commands {
        let center: CommandCenter?
        let sections: ArraySlice<CommandCenter.Section>?

        var body: some Commands {
            switch (center, sections, sections?.first) {
            case (let center?, let sections?, let first?):
                CommandMenu(first.title) {
                    ForEach(first.ids, id: \.self) { id in
                        center.inventory[id].map { command in
                            CommandControl(command: command, center: center, isMenu: true).keyboardShortcut(center.suspendsShortcuts ? nil : center.inventory.shortcut(for: command))
                        }
                    }
                }
                Self(center: center, sections: sections.dropFirst())
            default: EmptyCommands()
            }
        }
    }
}

public struct CommandButton: View {
    @Environment(\.commandCenter) private var center
    private let id: CommandID

    public init(_ id: CommandID) { self.id = id }

    public var body: some View { center.flatMap { center in center.inventory[id].map { CommandControl(command: $0, center: center) } } }
}

private struct CommandControl: View {
    let command: Command
    let center: CommandCenter
    var isMenu = false

    var body: some View {
        let presentation = command.presentation
        let id = command.id
        let source = center.owners[id]?.source
        let canSubmit = center.canSubmit(id) && (!isMenu || center.allowsWindowRoute(id))
        let execution = center.execution(for: id)
        let value: Text? =
            switch execution {
            case .running: Text("In progress", bundle: .module)
            case .idle, .succeeded, .failed: nil
            }
        let shortcut = presentation.shortcutLabel
        return Button(role: presentation.role) {
            let current = center.owners[id]?.source == source ? center : nil
            _ = isMenu ? KeyWindowCommands.shared.center === current && current?.submitFromWindow(id) == true : current?.submit(id) == true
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

private struct SupplementalTargetRepresentable: NSViewRepresentable {
    let resolveTarget: @MainActor (Selector, Any?) -> AnyObject?

    func makeNSView(context _: Context) -> SupplementalTargetView {
        let view = SupplementalTargetView()
        view.resolveTarget = resolveTarget
        return view
    }

    func updateNSView(_ view: SupplementalTargetView, context _: Context) { view.resolveTarget = resolveTarget }

    static func dismantleNSView(_ view: SupplementalTargetView, coordinator _: Void) { view.resolveTarget = nil }
}
