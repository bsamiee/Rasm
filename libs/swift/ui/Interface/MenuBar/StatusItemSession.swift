public import AppKit
internal import AsyncAlgorithms
internal import Concurrency
internal import CoreGraphics
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum StatusItemVisibility: Hashable, Sendable {
    case visible
    case displacedByManager
    case blockedBySystem
    case hiddenNoProxy
}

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

// --- [MODELS] --------------------------------------------------------------------------

public struct StatusItemPresentation: Equatable, Sendable {
    public enum Artwork: Equatable, Sendable {
        case image(NSImage)
        case glyph(StatusItemGlyphSpec)
    }

    public var artwork: Artwork?
    public var title: LocalizedStringResource?
    public var accessibilityValue: LocalizedStringResource?

    public init(artwork: Artwork? = nil, title: LocalizedStringResource? = nil, accessibilityValue: LocalizedStringResource? = nil) {
        self.artwork = artwork
        self.title = title
        self.accessibilityValue = accessibilityValue
    }
}

package struct StatusLayerWindowSnapshot: Equatable, Sendable {
    public let ownerPID: pid_t
    let number: Int?
    public let bounds: CGRect
    public let alpha: Double
    public let zOrder: Int

    public init(ownerPID: pid_t, bounds: CGRect, alpha: Double, zOrder: Int, number: Int? = nil) {
        self.ownerPID = ownerPID
        self.number = number
        self.bounds = bounds
        self.alpha = alpha
        self.zOrder = zOrder
    }
}

package struct DisplayMenuBarStrip: Equatable, Sendable {
    public let displayID: CGDirectDisplayID
    public let quartzRect: CGRect

    public init(displayID: CGDirectDisplayID, quartzRect: CGRect) {
        self.displayID = displayID
        self.quartzRect = quartzRect
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor @Observable public final class StatusItemSession<Content: View>: NSObject, @MainActor NSStatusItemExpandedInterfaceDelegate {
    // --- [SESSION]

    private enum PrimaryAction {
        case expandedInterface
        case togglePanel
        case menu(NSMenu)
        case action(@MainActor () -> Void)
    }

    private enum PanelState {
        case hidden
        case presented
    }

    private var panelState: PanelState { isPresented ? .presented : .hidden }
    private var contextMenuVerticalOffset: CGFloat { panel?.theme.panels.contextMenuVerticalOffset ?? PanelMetrics.standard.contextMenuVerticalOffset }

    public var isPresented: Bool { panel?.isPresented == true }
    public var isMenuTracking: Bool { !trackingMenus.isEmpty }
    public var isEnabled = true {
        didSet {
            switch isEnabled == oldValue ? nil : isEnabled {
            case .some: applyEnabledState()
            case nil: break
            }
        }
    }

    public var contextMenu: NSMenu? {
        didSet {
            switch statusItem?.button {
            case let button?: updateAccessibilityActions(on: button)
            case nil: break
            }
        }
    }

    private var statusItem: NSStatusItem?
    private let panel: SurfacePanel<Content>?
    private let autosaveName: String
    private let targetLength: CGFloat
    private let defaults: UserDefaults
    private let primaryAction: PrimaryAction
    private let presentation: (@MainActor () -> StatusItemPresentation)?
    private let renderer = StatusItemGlyphRenderer()
    private var statusAnchor: PanelPlacement.StatusAnchor?
    @ObservationIgnored private weak var observedStatusWindow: NSWindow?
    @ObservationIgnored private var statusWindowObservation: WindowObservation?
    private var clickMonitor: EventMonitor?
    @ObservationIgnored private var observers: [NotificationCenter.ObservationToken] = []
    @ObservationIgnored private var activeContextMenu: NSMenu?
    private var trackingMenus: Set<NSMenu> = []
    @ObservationIgnored private var presentationTask: Task<Void, Never>?

    private nonisolated func withMutation<Member>(keyPath: KeyPath<StatusItemSession, Member>, _ mutation: () -> Void) {
        _$observationRegistrar.withMutation(of: self, keyPath: keyPath, mutation)
    }

    /// A toggling button opens and closes the panel on successive activations. Otherwise AppKit tracks it as an expanded menu-bar interface.
    public init<MenuContent: View>(
        autosaveName: String, length: CGFloat = NSStatusItem.variableLength, profile: PanelProfile = .popover, togglesOnClick: Bool = false, theme: Theme = .system, overlays: OverlayController? = nil,
        defaults: UserDefaults = .standard, presentation: (@MainActor () -> StatusItemPresentation)? = nil, makePanel: @escaping @MainActor () -> SurfacePanelWindow = { SurfacePanelWindow() },
        spaceBinder: @escaping @MainActor @Sendable (NSWindow) -> Void = { _ in }, @ContentBuilder menu: () -> MenuContent = { EmptyView() }, @ContentBuilder content: () -> Content
    ) {
        self.autosaveName = autosaveName
        self.targetLength = length
        self.defaults = defaults
        let panelHost = SurfacePanel(profile: profile, theme: theme, overlays: overlays, makePanel: makePanel, spaceBinder: spaceBinder, content: content)
        self.panel = panelHost
        self.primaryAction = togglesOnClick ? .togglePanel : .expandedInterface
        self.presentation = presentation
        self.contextMenu = MenuContent.self == EmptyView.self ? nil : NSHostingMenu(rootView: menu())
        super.init()
        switch panelHost.overlays.hostWindow {
        case nil: panelHost.overlays.setRenderActivity(.paused)
        case .some: break
        }
        panelHost.onPresentationChanged = { [weak self] showing in self?.panelPresentationChanged(showing) }
        panelHost.onFittingSizeChange = { [weak self] in self?.refitPanel() }
        panelHost.ignoresOutsideClick = { [weak self] event in self?.statusItem?.button.map { Self.contains(event, in: $0) } == true }
    }

    public init(autosaveName: String, menu: NSMenu, length: CGFloat = NSStatusItem.variableLength, defaults: UserDefaults = .standard, presentation: (@MainActor () -> StatusItemPresentation)? = nil)
    where Content == EmptyView {
        self.autosaveName = autosaveName
        self.targetLength = length
        self.defaults = defaults
        self.panel = nil
        self.primaryAction = .menu(menu)
        self.presentation = presentation
        super.init()
    }

    public init(
        autosaveName: String, length: CGFloat = NSStatusItem.variableLength, defaults: UserDefaults = .standard, presentation: (@MainActor () -> StatusItemPresentation)? = nil,
        action: @escaping @MainActor () -> Void
    ) where Content == EmptyView {
        self.autosaveName = autosaveName
        self.targetLength = length
        self.defaults = defaults
        self.panel = nil
        self.primaryAction = .action(action)
        self.presentation = presentation
        super.init()
    }

    isolated deinit { tearDownSession() }

    public func install(_ initialPresentation: StatusItemPresentation = .init(), accessibilityLabel: LocalizedStringResource? = nil, installsEditMenu: Bool = true) {
        switch statusItem {
        case .some: break
        case nil:
            let preserved = StatusItemPreferenceKeys.preservedValues(for: autosaveName, in: defaults)
            let item = NSStatusBar.system.statusItem(withLength: 0)
            item.autosaveName = autosaveName
            StatusItemPreferenceKeys.restore(preserved, into: defaults)
            item.length = targetLength

            statusItem = item
            switch (panel, installsEditMenu) {
            case (.some, _) where installsEditMenu: EditMenu.install()
            default: break
            }
            applyEnabledState()
            item.button?.setAccessibilityLabel(accessibilityLabel.map { String(localized: $0) })
            updatePresentation(presentation?() ?? initialPresentation)
            installMonitors()
            observePresentation()
        }
    }

    public func setVisible(_ visible: Bool) { statusItem?.isVisible = visible }

    public func updatePresentation(_ presentation: StatusItemPresentation) {
        statusItem?.button.map { button in
            let image: NSImage? =
                switch presentation.artwork {
                case .image(let image): image
                case .glyph(let glyph): renderer.image(for: glyph)
                case nil: nil
                }
            let title = presentation.title.map { String(localized: $0) } ?? ""
            let value = presentation.accessibilityValue.map { String(localized: $0) }
            let previousValue = button.accessibilityValue() as? String
            button.image = image
            button.title = title
            button.imagePosition = title.isEmpty ? .imageOnly : (image == nil ? .noImage : .imageLeading)
            button.setAccessibilityValue(value)
            switch value {
            case previousValue: break
            default: unsafe NSAccessibility.post(element: button, notification: .valueChanged)
            }
        }
    }

    public func updateContent(_ content: Content) { panel?.updateContent(content) }

    public func updateTheme(_ theme: Theme) { panel?.theme = theme }

    public func setHighlight(_ highlighted: Bool) { statusItem?.button?.highlight(highlighted) }

    public func visibilityState() -> StatusItemVisibility {
        statusItem.map { item in
            let number = unsafe item.button?.window?.windowNumber
            return StatusItemVisibilityProbe.probe(isItemVisible: item.isVisible, windowNumber: number.flatMap { $0 > 0 ? $0 : nil })
        } ?? .hiddenNoProxy
    }

    public func showPanel() {
        switch (panel, statusItem) {
        case (let panel?, let item?) where isEnabled && !isPresented:
            let (input, pointer): (FocusInputEvent, NSEvent?) =
                switch NSApp.currentEvent {
                case let event? where event.type == .keyDown || event.type == .keyUp: (.keyDown, nil)
                case let event? where (event.type == .leftMouseDown || event.type == .leftMouseUp) && !event.modifierFlags.contains(.control): (.pointerDown, event)
                case _ where NSWorkspace.shared.isVoiceOverEnabled: (.accessibilityFocus, nil)
                default: (.reset, nil)
                }
            let button = item.isVisible ? item.button : nil
            panel.show(relativeToStatusAnchor: button, statusAnchor: &statusAnchor, openingEvent: pointer, input: input)
            observeStatusWindow(isPresented ? (unsafe button?.window) : nil)
        default: break
        }
    }

    public func togglePanel() {
        switch panelState {
        case .presented: dismissPanel()
        case .hidden: showPanel()
        }
    }

    public func dismissPanel(animated: Bool = true) { panel?.dismiss(reason: .programmatic, animated: animated) }

    public func tearDownSession() {
        let item = statusItem.take()
        presentationTask.take()?.cancel()
        observeStatusWindow(nil)
        clickMonitor.take()?.cancel()
        trackingMenus.forEach { $0.cancelTracking() }
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        trackingMenus.removeAll()
        panel?.dismiss(reason: .closed, animated: false)
        item.map { item in
            item.expandedInterfaceSession?.cancel()
            item.expandedInterfaceDelegate = nil
            item.menu = nil
            item.button?.removeTarget(self, action: #selector(handlePrimaryAction), for: .primaryActionTriggered)
            NSStatusBar.system.removeStatusItem(item)
        }
    }

    // --- [EXPANDED_INTERFACE]

    public func statusItem(_ statusItem: NSStatusItem, didBegin session: NSStatusItemExpandedInterfaceSession) {
        switch self.statusItem {
        case let installed? where installed === statusItem && isEnabled && !isPresented: showPanel()
        default: session.cancel()
        }
    }

    public func statusItemDidEndExpandedInterfaceSession(_ statusItem: NSStatusItem, animated: Bool) {
        switch self.statusItem {
        case let installed? where installed === statusItem && statusItem.expandedInterfaceSession == nil: dismissPanel(animated: animated)
        default: break
        }
    }

    @objc private func handlePrimaryAction() {
        switch primaryAction {
        case .togglePanel where isEnabled: togglePanel()
        case .action(let handler) where isEnabled: handler()
        default: break
        }
    }

    private func refitPanel() {
        switch panel {
        case let panel? where panel.isPresented:
            let button = statusItem?.button
            observeStatusWindow(unsafe button?.window)
            panel.show(relativeToStatusAnchor: statusItem?.isVisible == true ? button : nil, statusAnchor: &statusAnchor)
        default: break
        }
    }

    private func observeStatusWindow(_ window: NSWindow?) {
        switch observedStatusWindow {
        case let current? where current === window: break
        default:
            observedStatusWindow = window
            statusWindowObservation = window.map { window in
                WindowObservation(for: window) { [weak self] event, _ in
                    switch event {
                    case .moved, .resized, .changedScreen, .changedBackingProperties: self?.refitPanel()
                    default: break
                    }
                }
            }
        }
    }

    private func panelPresentationChanged(_ showing: Bool) {
        setHighlight(showing)
        switch (showing, panel?.overlays) {
        case (false, let controller?):
            observeStatusWindow(nil)
            statusItem?.expandedInterfaceSession?.cancel()
            switch controller.hostWindow {
            case let host where host == nil || host === panel?.panelWindow:
                controller.setRenderActivity(.paused)
                controller.dismissAll(in: nil, animated: false)
            default: break
            }
        default: break
        }
    }

    // --- [BUTTON]

    private func applyEnabledState() {
        statusItem.map { item in
            item.button?.removeTarget(self, action: #selector(handlePrimaryAction), for: .primaryActionTriggered)

            switch primaryAction {
            case _ where !isEnabled:
                dismissPanel(animated: false)
                trackingMenus.forEach { $0.cancelTracking() }
                item.expandedInterfaceDelegate = nil
                item.menu = nil
            case .expandedInterface:
                item.menu = nil
                item.expandedInterfaceDelegate = self
            case .menu(let menu):
                item.expandedInterfaceDelegate = nil
                item.menu = menu
            case .togglePanel, .action:
                item.expandedInterfaceDelegate = nil
                item.menu = nil
                item.button?.addTarget(self, action: #selector(handlePrimaryAction), for: .primaryActionTriggered)
            }
            item.button.map { button in
                button.isEnabled = isEnabled
                updateAccessibilityActions(on: button)
            }
        }
    }

    private func updateAccessibilityActions(on button: NSStatusBarButton) {
        let title = String(localized: "Show Menu", bundle: .module)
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

    private static func contains(_ event: NSEvent, in button: NSStatusBarButton) -> Bool {
        switch unsafe button.window {
        case let window? where event.window == nil || event.window === window:
            window.convertToScreen(button.convert(button.bounds, to: nil)).contains(PanelPlacementResolver.pointerLocation(of: event))
        default: false
        }
    }

    private func installMonitors() {
        clickMonitor = EventMonitor.local(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            switch (self, self?.statusItem?.button) {
            case (let session?, let button?) where Self.contains(event, in: button):
                switch event.type {
                case .leftMouseDown where !event.modifierFlags.contains(.control) || event.modifierFlags.contains(.command): return event
                default: return session.showContextMenu() ? nil : event
                }
            default: return event
            }
        }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(of: NSApplication.shared, for: NSApplication.WillTerminateMessage.self) { [weak self] _ in self?.tearDownSession() },
            center.addObserver(of: NSApplication.shared, for: NSApplication.DidChangeScreenParametersMessage.self) { [weak self] _ in self?.refitPanel() },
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

    private func observePresentation() {
        presentationTask = presentation.map { presentation in
            let observed = Observations(presentation)
            return Task { @MainActor [weak self] in
                await observed.removeDuplicates().forEach { presentation in
                    switch self {
                    case let owner? where !Task.isCancelled: owner.updatePresentation(presentation)
                    default: break
                    }
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

package enum StatusItemVisibilityProbe: Sendable {
    public static let defaultMenuBarHeight: CGFloat = 24
    private static let minimumStripHeight: CGFloat = 1
    private static let controlCenterExtensionURLString = "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension"
    private static let systemStatusOwnerBlacklist: Set<pid_t> = [0]

    public static func activeMenuBarStrips(barHeight: CGFloat = defaultMenuBarHeight) -> [DisplayMenuBarStrip] {
        var displayCount: UInt32 = 0
        let countResult = unsafe CGGetActiveDisplayList(0, nil, &displayCount)
        return switch (countResult, displayCount) {
        case (.success, 1...):
            {
                var displays = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
                return switch unsafe CGGetActiveDisplayList(displayCount, &displays, &displayCount) {
                case .success:
                    displays.prefix(Int(displayCount)).map { displayID in
                        let bounds = CGDisplayBounds(displayID)
                        let strip = CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: max(Self.minimumStripHeight, barHeight))
                        return DisplayMenuBarStrip(displayID: displayID, quartzRect: strip)
                    }
                default: []
                }
            }()
        default: []
        }
    }

    public static func liveStatusWindows() -> [StatusLayerWindowSnapshot] {
        let targetLayer = Int(CGWindowLevelForKey(.statusWindow))
        let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        let layerKey = kCGWindowLayer as String
        let pidKey = kCGWindowOwnerPID as String
        let boundsKey = kCGWindowBounds as String
        let alphaKey = kCGWindowAlpha as String
        let numberKey = kCGWindowNumber as String
        return windowList.enumerated().compactMap { index, entry in
            switch (entry[layerKey] as? Int, entry[pidKey] as? pid_t, entry[boundsKey] as? [String: Any]) {
            case (let layer?, let ownerPID?, let boundsMap?) where layer == targetLayer:
                CGRect(dictionaryRepresentation: boundsMap as CFDictionary).map { bounds in
                    StatusLayerWindowSnapshot(ownerPID: ownerPID, bounds: bounds, alpha: entry[alphaKey] as? Double ?? 1, zOrder: index, number: entry[numberKey] as? Int)
                }
            default: nil
            }
        }
    }

    @MainActor public static func probe(isItemVisible: Bool, windowNumber: Int? = nil, barHeight: CGFloat = NSStatusBar.system.thickness) -> StatusItemVisibility {
        isItemVisible
            ? classify(
                isItemVisible: true, ownerPID: ProcessInfo.processInfo.processIdentifier, statusWindows: liveStatusWindows(), menuBarStrips: activeMenuBarStrips(barHeight: barHeight),
                windowNumber: windowNumber) : .hiddenNoProxy
    }

    public static func classify(
        isItemVisible: Bool, ownerPID: pid_t, statusWindows: [StatusLayerWindowSnapshot], menuBarStrips: [DisplayMenuBarStrip], windowNumber: Int? = nil
    ) -> StatusItemVisibility {
        let ownWindows = statusWindows.filter { window in window.ownerPID == ownerPID && (windowNumber == nil || window.number == windowNumber) && window.alpha > 0 && !window.bounds.isEmpty }
        return switch ownWindows {
        case _ where !isItemVisible: .hiddenNoProxy
        case []: .blockedBySystem
        default:
            ownWindows.contains { own in
                let center = CGPoint(x: own.bounds.midX, y: own.bounds.midY)
                return menuBarStrips.contains { strip in strip.quartzRect.intersects(own.bounds) }
                    && !statusWindows.contains { foreign in
                        foreign.ownerPID != ownerPID && !systemStatusOwnerBlacklist.contains(foreign.ownerPID) && foreign.alpha > 0 && foreign.zOrder < own.zOrder && foreign.bounds.contains(center)
                    }
            } ? .visible : .displacedByManager
        }
    }

    @MainActor @discardableResult public static func openMenuBarSystemSettings() -> Bool { URL(string: controlCenterExtensionURLString).map { NSWorkspace.shared.open($0) } ?? false }
}
