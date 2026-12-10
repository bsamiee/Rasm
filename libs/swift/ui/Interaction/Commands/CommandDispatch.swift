public import AppKit
public import SwiftUI
internal import Windowing

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
public final class WindowCommandDispatch<ID: Hashable & Sendable> {
    // --- [STATE]

    public var inventory: CommandInventory<ID> {
        didSet {
            if oldValue.hasPhysicalShortcuts, !inventory.hasPhysicalShortcuts { reset() }
        }
    }

    private weak var window: NSWindow?
    private var observerToken: WindowObservationToken?
    private var keys = PhysicalKeys()
    private var consumedKeys: Set<UInt16> = []

    public init(_ inventory: CommandInventory<ID>, in window: NSWindow) {
        self.inventory = inventory
        self.window = window
        let observer = WindowObserver.for(window)
        observerToken = observer.addHandler { [weak self] event, _ in
            switch event {
                case .resignedKey, .willClose, .applicationDeactivated, .miniaturized:
                    self?.reset()
                default:
                    break
            }
        }
    }

    isolated deinit {
        if let window, let observerToken, let observer = WindowObserver.existing(for: window) {
            observer.removeHandler(observerToken)
        }
        observerToken = nil
    }

    public func reset() {
        keys = PhysicalKeys()
        consumedKeys.removeAll()
    }

    // --- [DISPATCH]

    public func handle(_ event: NSEvent) -> Bool {
        guard inventory.hasPhysicalShortcuts,
            let window,
            window.isKeyWindow,
            event.window === window
        else { return false }
        let gainedModifiers = keys.updateModifiers(event)
        let requiringSideGain: NSEvent.ModifierFlags?
        switch event.type {
            case .keyUp:
                if let rawKey = keys.rawKey(for: event.keyCode) {
                    keys.release(rawKey)
                    consumedKeys.remove(rawKey)
                }
                return false
            case .keyDown:
                if event.isARepeat {
                    return keys.rawKey(for: event.keyCode).map { key in consumedKeys.contains(key) } ?? false
                }
                guard keys.press(event.keyCode) else { return false }
                requiringSideGain = nil
            case .flagsChanged:
                guard !gainedModifiers.isEmpty else { return false }
                requiringSideGain = gainedModifiers.isDisjoint(with: PhysicalShortcut.aggregateModifiers) ? gainedModifiers : nil
            default:
                return false
        }
        guard let shortcut = PhysicalShortcut(keyCodes: keys.keyCodes, modifiers: keys.modifiers),
            let command = inventory.command(matching: shortcut, requiringSideGain: requiringSideGain),
            command.isEnabled
        else { return false }
        if event.type == .keyDown { consumedKeys.insert(event.keyCode) }
        return command.perform()
    }
}

@MainActor
public final class SupplementalTargetView: NSView {
    public var resolveTarget: (@MainActor (Selector, Any?) -> AnyObject?)?

    public override func hitTest(_: NSPoint) -> NSView? {
        nil
    }

    public override func supplementalTarget(forAction action: Selector, sender: Any?) -> Any? {
        resolveTarget?(action, sender) ?? super.supplementalTarget(forAction: action, sender: sender)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func windowCommandDispatch<ID: Hashable & Sendable>(_ inventory: CommandInventory<ID>) -> some View {
        modifier(WindowCommandDispatchModifier(inventory: inventory))
    }

    public func supplementalCommandTarget(_ resolve: @escaping @MainActor (Selector, Any?) -> AnyObject?) -> some View {
        background {
            SupplementalTargetRepresentable(resolveTarget: resolve)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct CommandInventoryMenu<ID: Hashable & Sendable>: Commands {
    private let title: LocalizedStringKey
    private let inventory: CommandInventory<ID>

    public init(_ title: LocalizedStringKey, inventory: CommandInventory<ID>) {
        self.title = title
        self.inventory = inventory
    }

    public var body: some Commands {
        CommandMenu(title) {
            ForEach(inventory.commands) { command in
                commandButton(command)
            }
        }
    }

    private func commandButton(_ command: Command<ID>) -> some View {
        Button(command.title, role: command.role) {
            _ = command.perform()
        }
        .disabled(!command.isEnabled)
        .keyboardShortcut(command.shortcut)
    }
}

private struct WindowCommandDispatchModifier<ID: Hashable & Sendable>: ViewModifier {
    let inventory: CommandInventory<ID>

    @Environment(\.isEnabled) private var isEnabled
    @State private var dispatcher: WindowCommandDispatch<ID>?
    @State private var monitor: Any?

    func body(content: Content) -> some View {
        dispatcher?.inventory = inventory
        return
            content
            .observeWindow { window in
                tearDownMonitor()
                guard let window else {
                    dispatcher = nil
                    return
                }
                let nextDispatcher = WindowCommandDispatch(inventory, in: window)
                dispatcher = nextDispatcher
                monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { event in
                    isEnabled && nextDispatcher.handle(event) ? nil : event
                }
            }
            .onChange(of: isEnabled) { _, enabled in
                if !enabled { dispatcher?.reset() }
            }
            .onDisappear {
                tearDownMonitor()
                dispatcher = nil
            }
    }

    private func tearDownMonitor() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
        monitor = nil
    }
}

private struct SupplementalTargetRepresentable: NSViewRepresentable {
    let resolveTarget: @MainActor (Selector, Any?) -> AnyObject?

    func makeNSView(context _: Context) -> SupplementalTargetView {
        let view = SupplementalTargetView()
        view.resolveTarget = resolveTarget
        return view
    }

    func updateNSView(_ view: SupplementalTargetView, context _: Context) {
        view.resolveTarget = resolveTarget
    }

    static func dismantleNSView(_ view: SupplementalTargetView, coordinator _: Void) {
        view.resolveTarget = nil
    }
}
