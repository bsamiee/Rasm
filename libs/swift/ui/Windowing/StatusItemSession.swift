public import AppKit
import Foundation
public import Observation

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
public final class StatusItemSession: NSObject, Observable, @MainActor NSStatusItemExpandedInterfaceDelegate {
    // --- [OWNERSHIP]

    private enum State {
        case idle
        case presenting(NSStatusItemExpandedInterfaceSession?)
        case cancelling(NSStatusItemExpandedInterfaceSession)
        case disconnected

        var session: NSStatusItemExpandedInterfaceSession? {
            switch self {
                case .presenting(let session): session
                case .cancelling(let session): session
                case .idle, .disconnected: nil
            }
        }
    }

    private let statusItem: NSStatusItem
    private let panel: PanelHost
    private let secondaryMenu: NSMenu?
    private var state = State.idle
    private var alternateClickMonitor: Any?
    private var visibilityObservation: NSKeyValueObservation?

    private var ownsStatusItem: Bool {
        statusItem.expandedInterfaceDelegate === self && statusItem.menu == nil && statusItem.button?.menu == nil
    }

    public init?(statusItem: NSStatusItem, content: NSViewController, secondaryMenu: NSMenu? = nil) {
        guard statusItem.menu == nil, statusItem.expandedInterfaceDelegate == nil, statusItem.expandedInterfaceSession == nil,
            let button = statusItem.button, button.menu == nil
        else { return nil }

        self.statusItem = statusItem
        panel = PanelHost(content: content)
        self.secondaryMenu = secondaryMenu
        super.init()

        statusItem.expandedInterfaceDelegate = self
        visibilityObservation = statusItem.observe(\.isVisible) { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self, self.checkOwnership() else { return }
                _ = self.currentButton()
                self.panel.reposition()
            }
        }
        if secondaryMenu != nil {
            alternateClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) {
                [weak self] event in
                guard let self, requestSecondaryMenu(matching: event) else { return event }
                return nil
            }
            installSecondaryMenuAction(on: button)
        }
    }

    isolated deinit {
        disconnect()
    }

    @discardableResult
    private func checkOwnership() -> Bool {
        if case .disconnected = state { return false }
        guard ownsStatusItem else {
            disconnect()
            return false
        }
        return true
    }

    public func disconnect() {
        if case .disconnected = state { return }
        let cancellation: NSStatusItemExpandedInterfaceSession? =
            if case .presenting(let session) = state { session } else { nil }
        state = .disconnected
        visibilityObservation?.invalidate()
        visibilityObservation = nil
        if let alternateClickMonitor {
            NSEvent.removeMonitor(alternateClickMonitor)
            self.alternateClickMonitor = nil
        }
        removeSecondaryMenuAction()
        if statusItem.expandedInterfaceDelegate === self {
            statusItem.expandedInterfaceDelegate = nil
        }
        if let cancellation, statusItem.expandedInterfaceSession === cancellation, statusItem.expandedInterfaceDelegate == nil {
            cancellation.cancel()
        }
        cancelSecondaryMenu()
        reconcilePanel()
    }

    // --- [PRESENTATION]

    private enum PanelState {
        case closed
        case mounted(NSStatusItemExpandedInterfaceSession?)
        case closing
    }

    private var panelState = PanelState.closed
    private var reconcilingPanel = false
    private let observation = ObservationRegistrar()
    private var presented = false

    public var isPresented: Bool {
        let ownsPresentation = checkOwnership()
        observation.access(self, keyPath: \.isPresented)
        return ownsPresentation && presented
    }

    private var canPresent: Bool {
        guard !reconcilingPanel, case .idle = state, case .closed = panelState else { return false }
        return statusItem.expandedInterfaceSession == nil
    }

    @discardableResult
    public func present() -> Bool {
        guard checkOwnership(), canPresent, case .idle = secondary else { return false }
        state = .presenting(nil)
        reconcilePanel()
        return presented
    }

    public func dismiss() {
        dismiss(ownedBy: state.session)
    }

    private func dismiss(ownedBy session: NSStatusItemExpandedInterfaceSession?) {
        guard checkOwnership(), case .presenting(let current) = state, session === current else { return }
        if let session, statusItem.expandedInterfaceSession === session {
            state = .cancelling(session)
            session.cancel()
        } else {
            state = .idle
        }
        reconcilePanel()
    }

    private func reconcilePanel() {
        let canOpen = !reconcilingPanel
        if canOpen { reconcilingPanel = true }
        defer {
            if canOpen {
                reconcilingPanel = false
                scheduleSecondaryMenu()
            }
        }
        while true {
            checkOwnership()
            switch (state, panelState) {
                case (.presenting(let session), .closed) where canOpen:
                    panelState = .mounted(session)
                    guard !openPanel() else { continue }
                    let failed = panelState
                    panelState = .closed
                    if case .mounted = failed { dismiss(ownedBy: session) }
                case (.presenting(let session), .mounted(let mounted)) where canOpen && session !== mounted:
                    guard panel.isPresented else { return }
                    panelState = .mounted(session)
                    panel.reposition()
                case (.idle, .mounted), (.disconnected, .mounted), (.cancelling, .mounted(nil)):
                    panelState = .closing
                    panel.dismiss()
                default:
                    guard canOpen, presented != panel.isPresented else { return }
                    observation.withMutation(of: self, keyPath: \.isPresented) {
                        presented = panel.isPresented
                    }
            }
        }
    }

    private func openPanel() -> Bool {
        var anchor: PanelPlacement.StatusAnchor?
        return panel.open(
            placement: { [weak self] control in
                guard let self, checkOwnership() else { return nil }
                return PanelPlacement.below(control as? NSStatusBarButton, fallback: panel.screen, retaining: &anchor)
            },
            control: { [weak self] in self?.currentButton() },
            requestDismiss: { [weak self] in
                guard let self, case .mounted(let session) = panelState else { return }
                dismiss(ownedBy: session)
            },
            onDismiss: { [weak self] in self?.panelDidDismiss() },
        )
    }

    private func panelDidDismiss() {
        let ended = panelState
        panelState = .closed
        if case .mounted(let session) = ended { dismiss(ownedBy: session) }
        reconcilePanel()
    }

    // --- [NATIVE_TRACKING]

    public func statusItem(_ item: NSStatusItem, didBegin session: NSStatusItemExpandedInterfaceSession) {
        guard item === statusItem, checkOwnership(), item.expandedInterfaceSession === session, session !== state.session
        else { return }

        if case .presenting(nil) = state {
            state = .cancelling(session)
            session.cancel()
        } else {
            state = .presenting(session)
        }
        cancelSecondaryMenu()
        reconcilePanel()
    }

    public func statusItemDidEndExpandedInterfaceSession(_ item: NSStatusItem, animated _: Bool) {
        guard item === statusItem, checkOwnership(), item.expandedInterfaceSession == nil, state.session != nil else { return }
        state = .idle
        reconcilePanel()
    }

    // --- [SECONDARY_MENU]

    private enum SecondaryState {
        case idle
        case waiting
        case scheduled(Task<Void, Never>)
        case tracking
    }

    private typealias SecondaryMenuAnchor = (menu: NSMenu, button: NSStatusBarButton, window: NSWindow, bounds: CGRect)

    private var secondary = SecondaryState.idle
    private var secondaryMenuAccessibility:
        (
            button: NSStatusBarButton, previous: [NSAccessibilityCustomAction]?, action: NSAccessibilityCustomAction
        )?

    private var secondaryMenuAnchor: SecondaryMenuAnchor? {
        guard let secondaryMenu, secondaryMenu.presentationStyle == .regular,
            let (button, window, bounds) = PanelPlacement.visibleStatusButton(currentButton()), button.isEnabled
        else { return nil }
        return (secondaryMenu, button, window, bounds)
    }

    private func currentButton() -> NSStatusBarButton? {
        guard checkOwnership() else { return nil }
        let button = statusItem.button
        if secondaryMenu != nil, secondaryMenuAccessibility?.button !== button {
            removeSecondaryMenuAction()
            if let button { installSecondaryMenuAction(on: button) }
        }
        return statusItem.isVisible ? button : nil
    }

    private func installSecondaryMenuAction(on button: NSStatusBarButton) {
        let previous = button.accessibilityCustomActions()
        let action = NSAccessibilityCustomAction(
            name: NSAccessibility.Action.showMenu.description ?? String(localized: "Show Menu")
        ) { [weak self, weak button] in
            guard let self, let button else { return false }
            return performSecondaryMenu(on: button)
        }
        secondaryMenuAccessibility = (button, previous, action)
        button.setAccessibilityCustomActions((previous ?? []) + [action])
    }

    private func removeSecondaryMenuAction() {
        guard let (button, previous, action) = secondaryMenuAccessibility else { return }
        secondaryMenuAccessibility = nil
        guard let current = button.accessibilityCustomActions(), current.contains(where: { $0 === action }) else { return }
        let remaining = current.filter { $0 !== action }
        let matchesPrevious = remaining.elementsEqual(previous ?? []) { action, previousAction in action === previousAction }
        button.setAccessibilityCustomActions(matchesPrevious ? previous : remaining)
    }

    @discardableResult
    public func presentSecondaryMenu() -> Bool {
        requestSecondaryMenu()
    }

    private func requestSecondaryMenu(matching event: NSEvent? = nil) -> Bool {
        if let event, event.type != .rightMouseDown, !(event.type == .leftMouseDown && event.modifierFlags.contains(.control)) { return false }
        guard checkOwnership(), case .idle = secondary, let anchor = secondaryMenuAnchor else { return false }
        if let event {
            guard event.window === anchor.window, anchor.bounds.contains(anchor.button.convert(event.locationInWindow, from: nil))
            else { return false }
        }
        secondary = .waiting
        dismiss()
        scheduleSecondaryMenu()
        return switch secondary {
            case .waiting, .scheduled: true
            case .idle, .tracking: false
        }
    }

    private func scheduleSecondaryMenu() {
        guard case .waiting = secondary, checkOwnership(), canPresent else { return }
        secondary = .scheduled(
            Task { @MainActor [weak self] in
                guard !Task.isCancelled, let anchor = self?.beginSecondaryMenu() else { return }
                defer { self?.finishSecondaryMenu() }
                _ = Self.popUpSecondaryMenu(anchor)
            }
        )
    }

    private func performSecondaryMenu(on button: NSStatusBarButton) -> Bool {
        guard checkOwnership(), case .idle = secondary, let anchor = secondaryMenuAnchor, anchor.button === button else { return false }
        if !canPresent { dismiss() }
        guard checkOwnership(), canPresent, case .idle = secondary,
            let anchor = secondaryMenuAnchor, anchor.button === button
        else { return false }

        secondary = .tracking
        defer { finishSecondaryMenu() }
        let center = NotificationCenter.default
        var beganTracking = false
        let observer = center.addObserver(of: anchor.menu, for: .didBeginTracking) { _ in beganTracking = true }
        defer { center.removeObserver(observer) }
        return Self.popUpSecondaryMenu(anchor) || beganTracking
    }

    private func beginSecondaryMenu() -> SecondaryMenuAnchor? {
        guard case .scheduled = secondary, checkOwnership() else { return nil }
        secondary = .waiting
        guard let anchor = secondaryMenuAnchor else {
            secondary = .idle
            return nil
        }
        guard canPresent else { return nil }
        secondary = .tracking
        return anchor
    }

    private func finishSecondaryMenu() {
        if case .tracking = secondary { secondary = .idle }
        checkOwnership()
    }

    private func cancelSecondaryMenu() {
        let menuState = secondary
        secondary = .idle
        switch menuState {
            case .scheduled(let task): task.cancel()
            case .tracking: secondaryMenu?.cancelTracking()
            case .idle, .waiting: break
        }
    }

    private static func popUpSecondaryMenu(_ anchor: SecondaryMenuAnchor) -> Bool {
        let (menu, button, _, bounds) = anchor
        let edge = button.isFlipped ? bounds.maxY : bounds.minY
        let x = button.userInterfaceLayoutDirection == .rightToLeft ? bounds.maxX : bounds.minX
        return menu.popUp(positioning: nil, at: CGPoint(x: x, y: edge), in: button)
    }
}
