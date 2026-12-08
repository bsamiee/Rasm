public import AppKit
import Foundation
import ObjectiveC
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor private protocol HostingContentSizing {
    func sizeThatFits(in size: CGSize) -> CGSize
}

extension NSHostingController: HostingContentSizing {}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
public final class PanelHost {
    // --- [CONFIGURATION]

    public enum Interaction: Sendable {
        case keyboard
        case pointer
        case clickThrough
    }

    public struct Dismissal: OptionSet, Sendable {
        public static let outsideClick = Self(rawValue: 1 << 0)
        public static let keyLoss = Self(rawValue: 1 << 1)
        public static let escape = Self(rawValue: 1 << 2)
        public static let transient: Self = [.outsideClick, .keyLoss, .escape]

        public let rawValue: UInt8

        public init(rawValue: UInt8) {
            self.rawValue = rawValue
        }
    }

    // --- [OWNERSHIP]

    private let panel: HostedPanel
    private let container = PanelContentController(nibName: nil, bundle: nil)
    private let content: NSViewController
    private let dismissal: Dismissal
    private var presentation: Presentation?

    public var isPresented: Bool {
        guard panel.isVisible, let presentation else { return false }
        return presentation.phase == .opening || presentation.phase == .active
    }
    var screen: NSScreen? { panel.isVisible ? panel.screen : nil }

    public init(
        content: NSViewController,
        interaction: Interaction = .keyboard,
        dismissal: Dismissal = .transient,
    ) {
        self.content = content
        self.dismissal = interaction == .keyboard ? dismissal : dismissal.intersection(.outsideClick)
        panel = HostedPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.level = .popUpMenu
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.isMovable = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.transient, .fullScreenAuxiliary]
        panel.acceptsKeyboard = interaction == .keyboard
        panel.ignoresMouseEvents = interaction == .clickThrough
        panel.contentViewController = container
        panel.host = self
        container.host = self
    }

    public convenience init<Content: View>(
        rootView: Content,
        interaction: Interaction = .keyboard,
        dismissal: Dismissal = .transient,
    ) {
        let controller = NSHostingController(rootView: rootView)
        controller.sizingOptions = .preferredContentSize
        self.init(content: controller, interaction: interaction, dismissal: dismissal)
    }

    isolated deinit {
        if let presentation { release(presentation) }
    }

    // --- [PRESENTATION]

    @discardableResult
    public func present(
        at placement: @escaping @MainActor () -> PanelPlacement?,
        onDismiss: (@MainActor () -> Void)? = nil,
    ) -> Bool {
        open(placement: { _ in placement() }, control: nil, requestDismiss: nil, onDismiss: onDismiss)
    }

    @discardableResult
    public func present(
        relativeTo window: NSWindow,
        at placement: @escaping @MainActor (NSWindow) -> PanelPlacement?,
        onDismiss: (@MainActor () -> Void)? = nil,
    ) -> Bool {
        open(
            placement: { [weak window] _ in
                guard let window else { return nil }
                return placement(window)
            },
            control: nil,
            window: window,
            requestDismiss: nil,
            onDismiss: onDismiss,
        )
    }

    public func dismiss() {
        switch presentation?.phase {
            case .opening where !panel.isVisible: presentation?.phase = .cancelled
            case .opening, .active: panel.orderOut(nil)
            case .cancelled, .ending, nil: break
        }
    }

    func open(
        placement: @escaping @MainActor (NSView?) -> PanelPlacement?,
        control: (@MainActor () -> NSView?)?,
        window: NSWindow? = nil,
        requestDismiss: (@MainActor () -> Void)?,
        onDismiss: (@MainActor () -> Void)?,
    ) -> Bool {
        guard presentation == nil, content.parent == nil else { return false }
        let lifetime = window.map { RelativeWindowLifetime.attached(to: $0) }
        if let window, let lifetime, !lifetime.canPresent(relativeTo: window) { return false }
        let active = Presentation(placement: placement, control: control, requestDismiss: requestDismiss, onDismiss: onDismiss)
        presentation = active
        defer {
            if active.phase != .active {
                let wasVisible = active.wasVisible || panel.isVisible
                release(active)
                if wasVisible { active.onDismiss?() }
            }
        }
        let refresh: @MainActor (LayoutUpdate) -> Void = { [weak self, weak active] update in
            guard let self, let active, presentation === active else { return }
            scheduleLayout(update)
        }
        if let window, let lifetime {
            lifetime.callbacks[ObjectIdentifier(active)] = { [weak self, weak active, weak window] in
                guard let self, let active, presentation === active else { return }
                if let window, active.previousKeyWindow === window { active.previousKeyWindow = nil }
                dismiss()
            }
            active.relativeWindowLifetime = lifetime
            active.observers = Self.observeGeometry(of: window) { refresh(.placement) }
        }

        guard observe(active, refresh: refresh), active.phase == .opening else { return false }
        let view = content.view
        let frame = view.frame
        let mask = view.autoresizingMask
        guard content.parent == nil, content.viewIfLoaded === view, unsafe view.superview == nil, unsafe view.window == nil,
            active.phase == .opening
        else { return false }
        active.attachment = (view, frame, mask)
        container.addChild(content)
        guard ownsDetachedView(view), active.phase == .opening else { return false }

        container.view.addSubview(view)
        guard isAttached(view), active.phase == .opening else { return false }
        view.frame = container.view.bounds
        guard isAttached(view), active.phase == .opening else { return false }
        view.autoresizingMask = [.width, .height]

        active.layoutUpdate = nil
        guard active.phase == .opening, position(active, update: .size) else { return false }
        panel.title = content.title ?? ""
        guard isAttached(view), active.phase == .opening else { return false }
        if panel.canBecomeKey {
            if let previous = NSApplication.shared.keyWindow, previous !== panel {
                active.previousKeyWindow = previous
                if previous !== window {
                    active.observers.append(
                        NotificationCenter.default.addObserver(of: previous, for: .willClose) { [weak active] _ in
                            active?.previousKeyWindow = nil
                        }
                    )
                }
            }
            panel.makeKeyAndOrderFront(nil)
        } else {
            panel.orderFrontRegardless()
        }
        active.wasVisible = active.wasVisible || panel.isVisible
        guard panel.isVisible, isAttached(view), active.phase == .opening else { return false }

        active.phase = .active
        if let update = active.layoutUpdate { scheduleLayout(update) }
        return true
    }

    private func beginNativeDismissal() -> Presentation? {
        guard let active = presentation else { return nil }
        switch active.phase {
            case .opening, .cancelled:
                active.wasVisible = active.wasVisible || panel.isVisible
                active.phase = .cancelled
                restorePreviousKeyWindow(active)
                return nil
            case .active:
                active.phase = .ending
                restorePreviousKeyWindow(active)
                return active
            case .ending:
                return nil
        }
    }

    private func completeNativeDismissal(_ active: Presentation) {
        guard !active.positioning else { return }
        release(active)
        active.onDismiss?()
    }

    private func release(_ active: Presentation) {
        active.phase = .ending
        active.layout?.cancel()
        active.focusCheck?.cancel()
        for monitor in active.monitors { NSEvent.removeMonitor(monitor) }
        active.observers.removeAll()
        active.relativeWindowLifetime?.callbacks.removeValue(forKey: ObjectIdentifier(active))
        active.anchor?.detach()
        restorePreviousKeyWindow(active)
        if panel.isVisible { panel.orderOut(nil) }
        if let (view, frame, mask) = active.attachment {
            if unsafe view.superview === container.view { view.removeFromSuperview() }
            if ownsDetachedView(view) { view.frame = frame }
            if ownsDetachedView(view) { view.autoresizingMask = mask }
            if content.parent === container { content.removeFromParent() }
        }
        presentation = nil
    }

    private func ownsDetachedView(_ view: NSView) -> Bool {
        content.parent === container && content.viewIfLoaded === view && (unsafe view.superview == nil && view.window == nil)
    }

    private func requestDismiss(restoringKeyWindow: Bool = false) {
        guard let active = presentation, active.phase == .opening || active.phase == .active else { return }
        if !restoringKeyWindow { active.previousKeyWindow = nil }
        (active.requestDismiss ?? dismiss)()
    }

    private func restorePreviousKeyWindow(_ active: Presentation) {
        let previous = active.previousKeyWindow
        active.previousKeyWindow = nil
        guard let previous, previous.isVisible, !previous.isMiniaturized, previous.isOnActiveSpace,
            previous.canBecomeKey, previous.attachedSheet == nil, !contains(previous)
        else { return }
        let app = NSApplication.shared
        let key = app.keyWindow
        guard app.isActive, app.modalWindow == nil || app.modalWindow === previous,
            key.map({ key in contains(key) && key.isKeyWindow }) ?? panel.isKeyWindow
        else { return }
        previous.makeKey()
    }

    // --- [LAYOUT]

    public func invalidateLayout() { scheduleLayout(.size) }

    func reposition() {
        scheduleLayout(.placement)
    }

    private func refresh(_ active: Presentation, update: LayoutUpdate) {
        if !position(active, update: update), active.phase == .active { requestDismiss(restoringKeyWindow: true) }
    }

    private func isAttached(_ view: NSView) -> Bool {
        content.parent === container && content.viewIfLoaded === view && (unsafe view.superview === container.view && view.window === panel)
    }

    private func position(_ active: Presentation, update: LayoutUpdate) -> Bool {
        if active.positioning {
            scheduleLayout(update)
            return true
        }
        let phase = active.phase
        active.positioning = true
        defer {
            active.positioning = false
            if phase == .active, active.phase == .ending { completeNativeDismissal(active) }
        }

        let control = active.control?()
        guard active.phase == phase else { return false }
        active.anchor?.follow(control)
        guard let attachment = active.attachment, isAttached(attachment.view), active.phase == phase,
            let placement = active.placement(control), isAttached(attachment.view), active.phase == phase
        else { return false }

        let bounds = placement.bounds.standardized.size
        let size =
            if update == .size || bounds != active.fittingBounds {
                contentSize(of: attachment.view, initial: attachment.frame.size, within: bounds)
            } else {
                panel.frame.size
            }
        let measured = size.width.isFinite && size.width > 0 && size.height.isFinite && size.height > 0
        guard measured || phase == .active,
            let frame = placement.frame(fitting: measured ? size : panel.frame.size), isAttached(attachment.view), active.phase == phase
        else { return false }
        active.fittingBounds = bounds

        let current = panel.frame
        if frame.size != current.size {
            panel.setFrame(frame, display: panel.isVisible)
            if active.phase == phase { panel.invalidateShadow() }
        } else if frame.origin != current.origin {
            panel.setFrameOrigin(frame.origin)
        }
        return isAttached(attachment.view) && active.phase == phase
    }

    private func contentSize(of view: NSView, initial: CGSize, within bounds: CGSize) -> CGSize {
        container.view.layoutSubtreeIfNeeded()

        func positive(_ value: CGFloat) -> CGFloat? { value.isFinite && value > 0 ? value : nil }

        let preferred = content.preferredContentSize
        let width = positive(preferred.width)
        let height = positive(preferred.height)
        let fitted = width == nil || height == nil ? view.fittingSize : preferred
        let ideal = CGSize(width: width ?? positive(fitted.width) ?? initial.width, height: height ?? positive(fitted.height) ?? initial.height)
        guard let hosting = content as? any HostingContentSizing, bounds.width.isFinite, bounds.height.isFinite, bounds.width > 0, bounds.height > 0,
            positive(ideal.width) == nil || positive(ideal.height) == nil || ideal.width > bounds.width || ideal.height > bounds.height
        else { return ideal }
        return hosting.sizeThatFits(in: CGSize(width: min(positive(ideal.width) ?? bounds.width, bounds.width), height: bounds.height))
    }

    private func scheduleLayout(_ update: LayoutUpdate) {
        guard let active = presentation, active.phase == .opening || active.phase == .active else { return }
        if active.layoutUpdate != .size { active.layoutUpdate = update }
        guard active.phase == .active, active.layout == nil else { return }
        active.layout = Task { @MainActor [weak self, weak active] in
            guard let self, let active, presentation === active, active.phase == .active, let update = active.layoutUpdate, !Task.isCancelled else { return }
            active.layout = nil
            active.layoutUpdate = nil
            refresh(active, update: update)
        }
    }

    // --- [OBSERVATION]

    private func observe(_ active: Presentation, refresh: @escaping @MainActor (LayoutUpdate) -> Void) -> Bool {
        let center = NotificationCenter.default
        active.observers += [
            center.addObserver(of: panel, for: .didResize) { [weak active] _ in
                if active?.positioning == false { refresh(.size) }
            },
            center.addObserver(of: panel, for: .didChangeScreen) { _ in refresh(.size) },
            center.addObserver(of: panel, for: .didChangeBackingProperties) { _ in refresh(.size) },
            center.addObserver(of: NSApplication.shared, for: .didChangeScreenParameters) { _ in refresh(.placement) },
        ]
        if dismissal.contains(.keyLoss) {
            active.observers += [
                center.addObserver(of: NSWindow.self, for: .didBecomeKey) { [weak self, weak active] message in
                    guard let self, let active, presentation === active, contains(message.window) else { return }
                    active.keyWindow = message.window
                },
                center.addObserver(of: NSWindow.self, for: .didResignKey) { [weak self, weak active] message in
                    guard let self, let active, presentation === active,
                        active.phase == .opening || active.phase == .active,
                        active.keyWindow === message.window || contains(message.window)
                    else { return }
                    if active.keyWindow === message.window { active.keyWindow = nil }
                    guard active.focusCheck == nil else { return }
                    active.focusCheck = Task { @MainActor [weak self, weak active] in
                        guard let self, let active, presentation === active, !Task.isCancelled else { return }
                        active.focusCheck = nil
                        guard active.phase == .active, !panel.isKeyWindow else { return }
                        if let keyWindow = NSApplication.shared.keyWindow, contains(keyWindow) {
                            active.keyWindow = keyWindow
                            return
                        }
                        if let keyWindow = active.keyWindow, keyWindow.isKeyWindow, contains(keyWindow) { return }
                        requestDismiss()
                    }
                },
            ]
        }
        if dismissal.contains(.outsideClick), !observeOutsideClicks(active) { return false }
        if active.control != nil {
            let anchor = AnchorObserver(frame: .zero)
            active.anchor = anchor
            anchor.refresh = { refresh(.placement) }
        }
        return true
    }

    private static func observeGeometry(of window: NSWindow, refresh: @escaping @MainActor () -> Void) -> [NotificationCenter.ObservationToken] {
        let center = NotificationCenter.default
        return [
            center.addObserver(of: window, for: .didMove) { _ in refresh() },
            center.addObserver(of: window, for: .didChangeScreen) { _ in refresh() },
            center.addObserver(of: window, for: .didResize) { _ in refresh() },
            center.addObserver(of: window, for: .didChangeOcclusionState) { _ in refresh() },
        ]
    }

    private func observeOutsideClicks(_ active: Presentation) -> Bool {
        let mouseDown: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        let local = NSEvent.addLocalMonitorForEvents(matching: mouseDown) { [weak self, weak active] event in
            let window = event.window
            guard let self, let active, presentation === active, active.phase == .active, !contains(window) else { return event }
            let control = active.control?()
            guard presentation === active, active.phase == .active else { return event }
            if let window, let control, unsafe control.window === window, window.isVisible,
                !control.isHiddenOrHasHiddenAncestor,
                control.bounds.intersection(control.visibleRect).contains(control.convert(event.locationInWindow, from: nil))
            {
                active.anchor?.follow(control)
                return event
            }
            requestDismiss()
            return event
        }
        let global = NSEvent.addGlobalMonitorForEvents(matching: mouseDown) { [weak self, weak active] _ in
            guard let active else { return }
            self?.dismissOutsideClick(during: active)
        }
        active.monitors = [local, global].compactMap(\.self)
        return local != nil && global != nil
    }

    private func dismissOutsideClick(during active: Presentation) {
        guard presentation === active, active.phase == .active else { return }
        requestDismiss()
    }

    private func contains(_ window: NSWindow?) -> Bool {
        guard let window else { return false }
        return sequence(first: window, next: { window in window.sheetParent ?? window.parent }).contains { $0 === panel }
    }

    // --- [PRESENTATION_STATE]

    private enum LayoutUpdate {
        case placement
        case size
    }

    private final class Presentation {
        enum Phase {
            case opening
            case cancelled
            case active
            case ending
        }

        let placement: @MainActor (NSView?) -> PanelPlacement?
        let control: (@MainActor () -> NSView?)?
        let requestDismiss: (@MainActor () -> Void)?
        let onDismiss: (@MainActor () -> Void)?
        var phase = Phase.opening
        var wasVisible = false
        var attachment: (view: NSView, frame: CGRect, mask: NSView.AutoresizingMask)?
        weak var keyWindow: NSWindow?
        weak var previousKeyWindow: NSWindow?
        weak var relativeWindowLifetime: RelativeWindowLifetime?
        var anchor: AnchorObserver?
        var observers: [NotificationCenter.ObservationToken] = []
        var monitors: [Any] = []
        var focusCheck: Task<Void, Never>?
        var layout: Task<Void, Never>?
        var layoutUpdate: LayoutUpdate?
        var fittingBounds: CGSize?
        var positioning = false

        init(
            placement: @escaping @MainActor (NSView?) -> PanelPlacement?,
            control: (@MainActor () -> NSView?)?,
            requestDismiss: (@MainActor () -> Void)?,
            onDismiss: (@MainActor () -> Void)?,
        ) {
            self.placement = placement
            self.control = control
            self.requestDismiss = requestDismiss
            self.onDismiss = onDismiss
        }
    }

    // --- [NATIVE_HOSTING]

    @MainActor private final class RelativeWindowLifetime {
        // --- [OBSERVATION]

        private static var key: UInt8 = 0
        var callbacks: [ObjectIdentifier: @MainActor () -> Void] = [:]
        private var closeObserver: NotificationCenter.ObservationToken?

        static func attached(to window: NSWindow) -> RelativeWindowLifetime {
            if let existing = unsafe objc_getAssociatedObject(window, &key) as? RelativeWindowLifetime { return existing }
            let lifetime = RelativeWindowLifetime()
            unsafe objc_setAssociatedObject(window, &key, lifetime, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            lifetime.closeObserver = NotificationCenter.default.addObserver(of: window, for: .willClose) { [weak lifetime] _ in
                lifetime?.close()
            }
            return lifetime
        }

        isolated deinit {
            guard !callbacks.isEmpty else { return }
            let callbacks = callbacks.values
            Task { @MainActor in
                for callback in callbacks { callback() }
            }
        }

        // --- [ADMISSION]

        private enum Phase { case open, closing, closed }
        private var phase = Phase.open

        func canPresent(relativeTo window: NSWindow) -> Bool {
            switch phase {
                case .open: return true
                case .closing: return false
                case .closed:
                    guard window.isVisible, !window.isMiniaturized else { return false }
                    phase = .open
                    return true
            }
        }

        private func close() {
            guard phase != .closing else { return }
            phase = .closing
            let ended = callbacks.values
            callbacks.removeAll()
            for callback in ended { callback() }
            Task { @MainActor [weak self] in self?.phase = .closed }
        }
    }

    private final class AnchorObserver: NSView {
        var refresh: (@MainActor () -> Void)?
        private weak var observedWindow: NSWindow?
        private var observations: [NotificationCenter.ObservationToken] = []
        private var windowObservations: [NotificationCenter.ObservationToken] = []
        private var leases: [ViewGeometryLease] = []

        func follow(_ control: NSView?) {
            guard let refresh else { return }
            if control !== (unsafe superview) {
                removeFromSuperview()
                control?.addSubview(self)
            }
            let window = unsafe self.window
            if window !== observedWindow {
                observedWindow = window
                windowObservations = window.map { PanelHost.observeGeometry(of: $0, refresh: refresh) } ?? []
            }
            let chain: [NSView] =
                if window != nil, let control { Array(sequence(first: control, next: { view in unsafe view.superview })) } else { [] }
            guard !leases.elementsEqual(chain, by: { lease, view in lease.view === view }) else { return }
            observations.removeAll()
            leases = chain.map(ViewGeometryLease.acquire)
            let center = NotificationCenter.default
            for view in chain {
                observations.append(center.addObserver(of: view, for: .frameDidChange) { _ in refresh() })
                observations.append(center.addObserver(of: view, for: .boundsDidChange) { _ in refresh() })
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            refresh?()
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            refresh?()
        }

        override func viewDidHide() {
            super.viewDidHide()
            refresh?()
        }

        override func viewDidUnhide() {
            super.viewDidUnhide()
            refresh?()
        }

        func detach() {
            refresh = nil
            observations.removeAll()
            windowObservations.removeAll()
            leases.removeAll()
            removeFromSuperview()
        }
    }

    @MainActor private final class ViewGeometryLease {
        private static let leases = NSMapTable<NSView, ViewGeometryLease>(
            keyOptions: [.weakMemory, .objectPointerPersonality],
            valueOptions: .weakMemory,
            capacity: 0,
        )
        private(set) weak var view: NSView?
        private let frame: Bool
        private let bounds: Bool

        private init(_ view: NSView) {
            self.view = view
            frame = view.postsFrameChangedNotifications
            bounds = view.postsBoundsChangedNotifications
        }

        static func acquire(_ view: NSView) -> ViewGeometryLease {
            let lease = leases.object(forKey: view) ?? ViewGeometryLease(view)
            leases.setObject(lease, forKey: view)
            if !view.postsFrameChangedNotifications { view.postsFrameChangedNotifications = true }
            if !view.postsBoundsChangedNotifications { view.postsBoundsChangedNotifications = true }
            return lease
        }

        isolated deinit {
            guard let view else { return }
            if !frame, view.postsFrameChangedNotifications { view.postsFrameChangedNotifications = false }
            if !bounds, view.postsBoundsChangedNotifications { view.postsBoundsChangedNotifications = false }
        }
    }

    private final class HostedPanel: NSPanel {
        weak var host: PanelHost?
        var acceptsKeyboard = false

        override var canBecomeKey: Bool { acceptsKeyboard }

        override func orderOut(_ sender: Any?) { removeWindow { super.orderOut(sender) } }
        override func close() { removeWindow { super.close() } }

        override func cancelOperation(_: Any?) {
            if let host, host.dismissal.contains(.escape) { host.requestDismiss(restoringKeyWindow: true) }
        }

        private func removeWindow(_ operation: () -> Void) {
            let host = host
            let active = host?.beginNativeDismissal()
            operation()
            if let active { host?.completeNativeDismissal(active) }
        }
    }

    private final class PanelContentController: NSViewController {
        weak var host: PanelHost?

        override func loadView() { view = NSView() }

        override func preferredContentSizeDidChange(for viewController: NSViewController) {
            super.preferredContentSizeDidChange(for: viewController)
            if viewController === host?.content { host?.invalidateLayout() }
        }
    }
}
