public import AppKit
internal import AsyncAlgorithms
internal import Concurrency
internal import CoreGraphics
internal import MemberwiseInit
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum StatusItemPlacement: Hashable, Sendable {
    case removed
    case unplaced
    case placed

    init(isVisible: Bool?, frame: CGRect?, menuBars: [CGRect]) {
        self =
            switch (isVisible, frame) {
            case (nil, _), (false?, _): .removed
            case (true?, let frame?) where !frame.isEmpty && menuBars.contains { $0.intersects(frame) }: .placed
            case (true?, _): .unplaced
            }
    }
}

@MemberwiseInit(.public) public struct StatusItemDescription: Equatable, Sendable {
    public var name: LocalizedStringResource? = nil
    public var value: LocalizedStringResource? = nil
    public var help: LocalizedStringResource? = nil
}

@MainActor protocol StatusItemPanel: AnyObject {
    var isPresented: Bool { get }
    var isPinned: Bool { get }
    var theme: Theme { get }
    var overlays: OverlayController { get }
    var panelWindow: SurfacePanelWindow? { get }
    var onPresentationChanged: (@MainActor (Bool) -> Void)? { get set }
    var didChangePin: (@MainActor (Bool) -> Void)? { get set }
    var ignoresOutsideClick: (@MainActor (NSEvent) -> Bool)? { get set }

    func prepare(below control: @escaping @MainActor () -> NSControl?)
    func show(pressedAt point: CGPoint?, input: FocusInputEvent?)
    @discardableResult func refit(pressedAt point: CGPoint?) -> CGRect?
    func dismiss(reason: DismissReason, animated: Bool)
}

extension SurfacePanel: StatusItemPanel {}

@objc private protocol ExpandedInterfaceSessionBeginning { @objc(_beginExpandedInterfaceSession:) optional func beginExpandedInterfaceSession(eventTimestamp: TimeInterval) }

enum SessionAnswer: Equatable {
    case open
    case close
    case contextMenu
    case keep

    init(isPresented: Bool, sinceChange elapsed: Duration?, pressLength: Duration, opensContextMenu: Bool = false) {
        self =
            switch (opensContextMenu, isPresented, elapsed) {
            case (true, _, _): .contextMenu
            case (false, _, let elapsed?) where elapsed < pressLength: .keep
            case (false, true, _): .close
            case (false, false, _): .open
            }
    }
}

@MainActor private final class StatusItemResponder: NSObject, @MainActor NSStatusItemExpandedInterfaceDelegate {
    weak var session: StatusItemSession?

    @objc func press() { session?.press() }

    func statusItem(_ item: NSStatusItem, didBegin interface: NSStatusItemExpandedInterfaceSession) { session?.begin(interface, of: item) }

    func statusItemDidEndExpandedInterfaceSession(_ item: NSStatusItem, animated: Bool) { session?.end(of: item, animated: animated) }
}

@MainActor @Observable public final class StatusItemSession {
    @MainActor public struct Primary {
        fileprivate enum Kind {
            case panel(any StatusItemPanel)
            case menu(NSMenu)
            case action(@MainActor () -> Void)
        }

        fileprivate let kind: Kind

        public static func panel(_ panel: SurfacePanel<some View>) -> Self { Self(kind: .panel(panel)) }

        public static func menu(_ menu: NSMenu) -> Self { Self(kind: .menu(menu)) }

        public static func action(_ perform: @escaping @MainActor () -> Void) -> Self { Self(kind: .action(perform)) }
    }

    public var isEnabled = true { didSet { applyEnabledState(previous: oldValue) } }

    public var isVisible: Bool {
        get { itemIsVisible ?? true }
        set {
            itemIsVisible = newValue
            statusItem?.isVisible = newValue
        }
    }

    public var behavior: NSStatusItem.Behavior = [] { didSet { statusItem?.behavior = behavior } }

    public var renderingMode: Image.TemplateRenderingMode = .template { didSet { drawLabel() } }

    public var contextMenu: NSMenu? { didSet { updateAccessibilityActions() } }

    private var statusItem: NSStatusItem?
    private var itemIsVisible: Bool?
    @ObservationIgnored private var visibilityObservation: NSKeyValueObservation?
    private let autosaveName: String
    private let targetLength: CGFloat
    private let defaults: UserDefaults
    private let primary: Primary.Kind
    private let description: @MainActor () -> StatusItemDescription
    private let label: (image: @MainActor (_ height: CGFloat?, Image.TemplateRenderingMode) -> NSImage?, changes: @MainActor () -> AsyncStream<Void>)
    private let responder = StatusItemResponder()
    @ObservationIgnored private var statusWindowObservation: WindowObservation?
    @ObservationIgnored private var clickMonitor: EventMonitor?
    @ObservationIgnored private var closingClickMonitor: EventMonitor?
    @ObservationIgnored private var observers: [NotificationCenter.ObservationToken] = []
    @ObservationIgnored private var activeContextMenu: NSMenu?
    @ObservationIgnored private var changedAt: ContinuousClock.Instant?
    @ObservationIgnored private var requestedInput: FocusInputEvent?
    private var trackingMenus: Set<NSMenu> = []
    @ObservationIgnored private var updates: [Task<Void, Never>] = []

    public init(
        autosaveName: String, opening primary: Primary, contextMenu: NSMenu? = nil, length: CGFloat = NSStatusItem.variableLength, renderingMode: Image.TemplateRenderingMode = .template,
        defaults: UserDefaults = .standard, describing description: @escaping @MainActor () -> StatusItemDescription = { StatusItemDescription() }, @ContentBuilder label: @escaping () -> some View
    ) {
        self.autosaveName = autosaveName
        self.primary = primary.kind
        self.contextMenu = contextMenu
        self.targetLength = length
        self.renderingMode = renderingMode
        self.defaults = defaults
        self.description = description
        let renderer = StatusItemLabelRenderer(label)
        self.label = ({ height, mode in renderer.image(height: height, renderingMode: mode) }, { renderer.changes() })
        responder.session = self
        panel?.onPresentationChanged = { [weak self] showing in self?.panelPresentationChanged(showing) }
        panel?.didChangePin = { [weak self] pinned in self?.panelPinChanged(pinned) }
        panel?.ignoresOutsideClick = { [weak self] event in self?.itemContains(event) == true }
    }

    isolated deinit { tearDownSession() }

    public var isPresented: Bool {
        get {
            switch primary {
            case .panel(let panel): panel.isPresented
            case .menu(let menu): trackingMenus.contains(menu)
            case .action: false
            }
        }
        set {
            switch (primary, newValue) {
            case (_, isPresented): break
            case (.panel, true): openSession(NSWorkspace.shared.isVoiceOverEnabled ? .accessibilityFocus : .reset)
            case (.panel(let panel), false): panel.dismiss(reason: .programmatic, animated: true)
            case (.menu, true): statusItem?.button?.performClick(nil)
            case (.menu(let menu), false): menu.cancelTracking()
            case (.action, _): break
            }
        }
    }

    public var isMenuTracking: Bool { !trackingMenus.isEmpty }

    private var panel: (any StatusItemPanel)? {
        switch primary {
        case .panel(let panel): panel
        case .menu, .action: nil
        }
    }

    private var contextMenuVerticalOffset: CGFloat { panel?.theme.panels.contextMenuVerticalOffset ?? PanelMetrics().contextMenuVerticalOffset }

    private var itemFrame: CGRect? { statusItem?.button.flatMap { button in (unsafe button.window).map { window in window.convertToScreen(button.convert(button.bounds, to: nil)) } } }

    // --- [LIFECYCLE]

    public func install() {
        switch statusItem {
        case .some: return
        case nil: break
        }
        let item = NSStatusBar.system.statusItem(withLength: targetLength)
        item.autosaveName = autosaveName
        item.behavior = behavior
        item.isVisible = itemIsVisible ?? item.isVisible

        statusItem = item
        itemIsVisible = item.isVisible
        visibilityObservation = item.observe(\.isVisible, options: [.new]) { [weak self] _, _ in MainActor.assumeIsolated { self?.followVisibility() } }
        applyEnabledState()
        followLabel()
        drawLabel()
        describe(description())
        installMonitors()
        switch primary {
        case .panel, .action: item.button?.addTarget(responder, action: #selector(StatusItemResponder.press), for: .primaryActionTriggered)
        case .menu: break
        }
        observeStatusWindow()
        panel?.prepare { [weak self] in self?.statusItem.flatMap { item in item.isVisible ? item.button : nil } }
    }

    private func installMonitors() {
        clickMonitor = .local(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            switch self {
            case let session? where session.itemContains(event) && !Self.isPrimaryClick(event): return session.showContextMenu(for: session.statusItem) ? nil : event
            case let session?:
                session.closePanel(for: event)
                return event
            case nil: return event
            }
        }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(of: NSApplication.shared, for: NSApplication.WillTerminateMessage.self) { [weak self] _ in self?.tearDownSession() },
            center.addObserver(for: NSMenu.DidBeginTrackingMessage.self) { [weak self] message in
                switch self {
                case let owner? where owner.isEnabled && (message.menu === owner.statusItem?.menu || message.menu === owner.activeContextMenu): owner.trackingMenus.insert(message.menu)
                default: break
                }
            }, center.addObserver(for: NSMenu.DidEndTrackingMessage.self) { [weak self] message in self?.trackingMenus.remove(message.menu) }
        ]
    }

    public func tearDownSession() {
        let item = statusItem.take()
        exchange(&updates, with: []).forEach { $0.cancel() }
        visibilityObservation = nil
        statusWindowObservation = nil
        clickMonitor.take()?.cancel()
        closingClickMonitor.take()?.cancel()
        exchange(&observers, with: []).forEach(NotificationCenter.default.removeObserver)
        exchange(&trackingMenus, with: []).forEach { $0.cancelTracking() }
        panel?.dismiss(reason: .closed, animated: false)
        switch item {
        case let item?:
            item.expandedInterfaceSession?.cancel()
            item.expandedInterfaceDelegate = nil
            item.menu = nil
            item.button?.removeTarget(responder, action: #selector(StatusItemResponder.press), for: .primaryActionTriggered)
            let preferences = StatusItemPreferenceKeys.preservedValues(for: autosaveName, in: defaults)
            NSStatusBar.system.removeStatusItem(item)
            StatusItemPreferenceKeys.restore(preferences, into: defaults)
        case nil: break
        }
    }

    // --- [APPEARANCE]

    public var placement: StatusItemPlacement { StatusItemPlacement(isVisible: statusItem?.isVisible, frame: itemFrame, menuBars: NSScreen.screens.map(PanelPlacementResolver.statusBand)) }

    private func followVisibility() { itemIsVisible = statusItem?.isVisible ?? itemIsVisible }

    private func drawLabel() { statusItem?.button?.image = label.image(statusItem?.statusBar?.thickness, renderingMode) }

    private func describe(_ description: StatusItemDescription) {
        let button = statusItem?.button
        let value = description.value.map { String(localized: $0) }
        let previousValue = button?.accessibilityValue() as? String
        button?.toolTip = description.help.map { String(localized: $0) }
        button?.setAccessibilityLabel(description.name.map { String(localized: $0) })
        button?.setAccessibilityValue(value)
        switch button {
        case let button? where value != previousValue: NSAccessibility.post(element: button, notification: .valueChanged)
        default: break
        }
    }

    public func setHighlight(_ highlighted: Bool) { statusItem?.button?.highlight(highlighted) }

    private func followLabel() {
        let (drawn, described) = (label.changes(), Observations(description))
        updates = [
            Task { @MainActor [weak self] in await drawn.forEach { _ in self?.drawLabel() } },
            Task { @MainActor [weak self] in await described.removeDuplicates().forEach { description in self?.describe(description) } }
        ]
    }

    // --- [PANEL]

    private func openSession(_ input: FocusInputEvent) {
        let item = panel != nil && isEnabled && !isPresented ? statusItem : nil
        requestedInput = input
        (item as AnyObject?)?.beginExpandedInterfaceSession?(eventTimestamp: .greatestFiniteMagnitude)
        switch requestedInput.take() {
        case let pending?: present(pending)
        case nil: break
        }
    }

    private func present(_ input: FocusInputEvent, pressedAt point: CGPoint? = nil) {
        switch panel {
        case let panel? where statusItem != nil && isEnabled && !isPresented:
            observeStatusWindow()
            panel.show(pressedAt: point, input: input)
        default: break
        }
    }

    fileprivate func press() {
        switch primary {
        case .panel(let panel) where isPresented: panel.dismiss(reason: .programmatic, animated: true)
        case .panel: openSession(.accessibilityFocus)
        case .action(let handler) where isEnabled: handler()
        case .action, .menu: break
        }
    }

    fileprivate func begin(_ interface: NSStatusItemExpandedInterfaceSession, of item: NSStatusItem) {
        let elapsed = requestedInput == nil ? changedAt.map { $0.duration(to: .now) } : nil
        let answer = SessionAnswer(
            isPresented: isPresented, sinceChange: elapsed, pressLength: .seconds(NSEvent.doubleClickInterval),
            opensContextMenu: requestedInput == nil && contextMenu != nil && NSEvent.modifierFlags.contains(.control))
        let point = NSEvent.mouseLocation
        switch (answer, requestedInput) {
        case _ where statusItem !== item:
            interface.cancel()
            return
        case (.open, let input?):
            requestedInput = nil
            present(input)
        case (.open, nil) where PanelPlacementResolver.statusScreen(at: point) != nil: present(.pointerDown, pressedAt: point)
        case (.open, nil): present(NSWorkspace.shared.isVoiceOverEnabled ? .accessibilityFocus : .keyDown)
        case (.close, _):
            panel?.dismiss(reason: .programmatic, animated: true)
            return
        case (.contextMenu, _):
            interface.cancel()
            Task { [weak self, weak item] in _ = self?.showContextMenu(for: item) }
            return
        case (.keep, _): break
        }
        switch item.expandedInterfaceSession {
        case let active? where active === interface && !isPresented: active.cancel()
        default: break
        }
    }

    fileprivate func end(of item: NSStatusItem, animated: Bool) {
        let isOurs = statusItem === item && item.expandedInterfaceSession == nil && isPresented && panel?.isPinned == false
        (isOurs ? panel : nil)?.dismiss(reason: .programmatic, animated: animated)
    }

    private func panelPresentationChanged(_ showing: Bool) {
        changedAt = .now
        setHighlight(showing)
        closingClickMonitor.take()?.cancel()
        closingClickMonitor = showing ? .global(matching: .leftMouseDown) { [weak self] event in self?.closePanel(for: event) } : nil
        switch showing ? nil : panel?.overlays {
        case let controller?:
            statusItem?.expandedInterfaceSession?.cancel()
            (controller.hostWindow == nil || controller.hostWindow === panel?.panelWindow ? controller : nil)?.dismiss(animated: false)
        case nil: break
        }
    }

    private func panelPinChanged(_ pinned: Bool) {
        setHighlight(isPresented && !pinned)
        (pinned ? statusItem?.expandedInterfaceSession : nil)?.cancel()
    }

    private func closePanel(for event: NSEvent) {
        switch statusItem?.expandedInterfaceSession {
        case .some where Self.isPrimaryClick(event) && itemContains(event): panel?.dismiss(reason: .programmatic, animated: true)
        default: break
        }
    }

    private func observeStatusWindow() {
        let window = unsafe statusItem?.button?.window
        statusWindowObservation =
            switch (window, statusWindowObservation) {
            case (nil, _): nil
            case (let window?, let existing?) where existing.observer.window === window: existing
            case (let window?, _):
                WindowObservation(for: window) { [weak self] event, _ in
                    switch event {
                    case .moved, .resized, .changedScreen, .changedBackingProperties, .screenParametersChanged: self?.refitPanel()
                    default: break
                    }
                }
            }
    }

    private func refitPanel() {
        observeStatusWindow()
        panel?.refit(pressedAt: nil)
    }

    // --- [BUTTON]

    private func applyEnabledState(previous: Bool? = nil) {
        switch (statusItem, isEnabled) {
        case (nil, _): break
        case (.some, let current) where current == previous: break
        case (let item?, true):
            switch primary {
            case .panel: item.expandedInterfaceDelegate = responder
            case .menu(let menu): item.menu = menu
            case .action: break
            }
            item.button?.isEnabled = true
            updateAccessibilityActions()
        case (let item?, false):
            item.expandedInterfaceDelegate = nil
            item.menu = nil
            item.button?.isEnabled = false
            updateAccessibilityActions()
            panel?.dismiss(reason: .programmatic, animated: false)
            trackingMenus.forEach { $0.cancelTracking() }
        }
    }

    private func updateAccessibilityActions() {
        let title = String(localized: LocalizedStringResource.showMenu)
        let actions: [NSAccessibilityCustomAction] =
            isEnabled && contextMenu != nil ? [NSAccessibilityCustomAction(name: title) { [weak self] in MainActor.assumeIsolated { self?.showContextMenu(for: self?.statusItem) == true } }] : []
        statusItem?.button?.setAccessibilityCustomActions(actions)
    }

    private func showContextMenu(for item: NSStatusItem?) -> Bool {
        switch (item?.button, contextMenu) {
        case (let button?, let menu?) where item === statusItem && isEnabled && (unsafe button.window) != nil:
            let previous = activeContextMenu
            activeContextMenu = menu
            defer { activeContextMenu = previous }
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + contextMenuVerticalOffset), in: button)
            return true
        default: return false
        }
    }

    private static func isPrimaryClick(_ event: NSEvent) -> Bool { event.type == .leftMouseDown && (!event.modifierFlags.contains(.control) || event.modifierFlags.contains(.command)) }

    private func itemContains(_ event: NSEvent) -> Bool {
        (event.window == nil || event.window === (unsafe statusItem?.button?.window))
            && itemFrame?.contains(event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow) == true
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

package enum StatusItemPreferenceKeys: Sendable {
    public static func visibleKey(autosaveName: String) -> String { "NSStatusItem Visible \(autosaveName)" }

    public static func visibleCCKey(autosaveName: String) -> String { "NSStatusItem VisibleCC \(autosaveName)" }

    public static func preferredPositionKey(autosaveName: String) -> String { "NSStatusItem Preferred Position \(autosaveName)" }

    public static func preservedValues(for autosaveName: String, in defaults: UserDefaults = .standard) -> [String: Any] {
        Dictionary(
            uniqueKeysWithValues: [visibleKey(autosaveName: autosaveName), visibleCCKey(autosaveName: autosaveName), preferredPositionKey(autosaveName: autosaveName)].compactMap { key in
                defaults.object(forKey: key).map { value in (key, value) }
            })
    }

    static func restore(_ values: [String: Any], into defaults: UserDefaults = .standard) { values.forEach { key, value in defaults.set(value, forKey: key) } }
}
