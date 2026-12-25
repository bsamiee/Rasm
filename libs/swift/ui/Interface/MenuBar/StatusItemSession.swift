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

    public var isEnabled = true {
        didSet {
            switch isEnabled == oldValue {
            case false: applyEnabledState()
            case true: ()
            }
        }
    }

    public var isVisible: Bool {
        get { itemIsVisible ?? true }
        set {
            itemIsVisible = newValue
            statusItem?.isVisible = newValue
        }
    }

    public var behavior: NSStatusItem.Behavior = [] { didSet { statusItem?.behavior = behavior } }

    public var renderingMode: Image.TemplateRenderingMode = .template { didSet { drawLabel() } }

    public var contextMenu: NSMenu? { didSet { statusItem?.button.map(updateAccessibilityActions) } }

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
    @ObservationIgnored private weak var observedStatusWindow: NSWindow?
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
        panel.map { panel in
            panel.onPresentationChanged = { [weak self] showing in self?.panelPresentationChanged(showing) }
            panel.didChangePin = { [weak self] pinned in self?.panelPinChanged(pinned) }
            panel.ignoresOutsideClick = { [weak self] event in self?.itemContains(event) == true }
        }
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
        case .some: break
        case nil:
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
    }

    private func installMonitors() {
        clickMonitor = .local(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            switch self {
            case let session? where session.itemContains(event) && !Self.isPrimaryClick(event): return session.showContextMenu() ? nil : event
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
            },
            center.addObserver(for: NSMenu.DidEndTrackingMessage.self) { [weak self] message in
                switch self {
                case let owner? where owner.trackingMenus.contains(message.menu): owner.trackingMenus.remove(message.menu)
                default: break
                }
            }
        ]
    }

    public func tearDownSession() {
        let item = statusItem.take()
        updates.forEach { $0.cancel() }
        updates = []
        visibilityObservation = nil
        statusWindowObservation = nil
        observedStatusWindow = nil
        clickMonitor.take()?.cancel()
        closingClickMonitor.take()?.cancel()
        trackingMenus.forEach { $0.cancelTracking() }
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        trackingMenus.removeAll()
        panel?.dismiss(reason: .closed, animated: false)
        item.map { item in
            item.expandedInterfaceSession?.cancel()
            item.expandedInterfaceDelegate = nil
            item.menu = nil
            item.button?.removeTarget(responder, action: #selector(StatusItemResponder.press), for: .primaryActionTriggered)
            let preferences = StatusItemPreferenceKeys.preservedValues(for: autosaveName, in: defaults)
            NSStatusBar.system.removeStatusItem(item)
            StatusItemPreferenceKeys.restore(preferences, into: defaults)
        }
    }

    // --- [APPEARANCE]

    public var placement: StatusItemPlacement { StatusItemPlacement(isVisible: statusItem?.isVisible, frame: itemFrame, menuBars: NSScreen.screens.map(PanelPlacementResolver.statusBand)) }

    private func followVisibility() { itemIsVisible = statusItem?.isVisible ?? itemIsVisible }

    private func drawLabel() { statusItem?.button?.image = label.image(statusItem?.statusBar?.thickness, renderingMode) }

    private func describe(_ description: StatusItemDescription) {
        statusItem?.button.map { button in
            let value = description.value.map { String(localized: $0) }
            let previousValue = button.accessibilityValue() as? String
            button.toolTip = description.help.map { String(localized: $0) }
            button.setAccessibilityLabel(description.name.map { String(localized: $0) })
            button.setAccessibilityValue(value)
            switch value {
            case previousValue: break
            default: NSAccessibility.post(element: button, notification: .valueChanged)
            }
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
        defer { requestedInput = nil }
        (item as AnyObject?)?.beginExpandedInterfaceSession?(eventTimestamp: .greatestFiniteMagnitude)
        present(input)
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
        switch statusItem === item ? answer : .keep {
        case .open:
            let point = requestedInput == nil && PanelPlacementResolver.statusScreen(at: NSEvent.mouseLocation) != nil ? NSEvent.mouseLocation : nil
            present(requestedInput ?? (point != nil ? .pointerDown : NSWorkspace.shared.isVoiceOverEnabled ? .accessibilityFocus : .keyDown), pressedAt: point)
        case .close: panel?.dismiss(reason: .programmatic, animated: true)
        case .contextMenu:
            interface.cancel()
            Task { [weak self] in _ = self?.showContextMenu() }
        case .keep: break
        }
        (isPresented ? nil : interface)?.cancel()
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
        switch observedStatusWindow {
        case let current? where current === window: break
        default:
            observedStatusWindow = window
            statusWindowObservation = window.map { window in
                WindowObservation(for: window) { [weak self] event, _ in
                    switch event {
                    case .moved, .resized, .changedScreen, .changedBackingProperties, .screenParametersChanged: self?.refitPanel()
                    default: break
                    }
                }
            }
        }
    }

    private func refitPanel() {
        observeStatusWindow()
        panel?.refit(pressedAt: nil)
    }

    // --- [BUTTON]

    private func applyEnabledState() {
        statusItem.map { item in
            let menu: NSMenu? =
                switch primary {
                case .menu(let menu) where isEnabled: menu
                case .menu, .panel, .action: nil
                }
            item.expandedInterfaceDelegate = isEnabled && panel != nil ? responder : nil
            item.menu = menu
            (isEnabled ? nil : panel)?.dismiss(reason: .programmatic, animated: false)
            (isEnabled ? [] : trackingMenus).forEach { $0.cancelTracking() }
            item.button.map { button in
                button.isEnabled = isEnabled
                updateAccessibilityActions(on: button)
            }
        }
    }

    private func updateAccessibilityActions(on button: NSStatusBarButton) {
        let title = String(localized: LocalizedStringResource.showMenu)
        let actions: [NSAccessibilityCustomAction] =
            isEnabled && contextMenu != nil ? [NSAccessibilityCustomAction(name: title) { [weak self] in MainActor.assumeIsolated { self?.showContextMenu() == true } }] : []
        button.setAccessibilityCustomActions(actions)
    }

    private func showContextMenu() -> Bool {
        switch (statusItem?.button, contextMenu) {
        case (let button?, let menu?) where isEnabled && (unsafe button.window) != nil:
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
