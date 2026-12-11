public import AppKit
public import CoreGraphics
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor
public enum StatusItemMode {
    case panel(archetype: PanelArchetype)
    case menu(NSMenu)
    case action(@MainActor () -> Void)
}

public enum StatusItemVisibility: Hashable, Sendable {
    case visible
    case displacedByManager
    case blockedBySystem
    case hiddenNoProxy
}

public enum StatusItemPreferenceKeys: Sendable {
    public static func visibleKey(autosaveName: String) -> String {
        "NSStatusItem Visible \(autosaveName)"
    }

    public static func visibleCCKey(autosaveName: String) -> String {
        "NSStatusItem VisibleCC \(autosaveName)"
    }

    public static func preferredPositionKey(autosaveName: String) -> String {
        "NSStatusItem Preferred Position \(autosaveName)"
    }

    public static func preservedValues(
        for autosaveName: String,
        in defaults: UserDefaults = .standard,
    ) -> [String: Any] {
        Dictionary(
            uniqueKeysWithValues: [
                visibleKey(autosaveName: autosaveName),
                visibleCCKey(autosaveName: autosaveName),
                preferredPositionKey(autosaveName: autosaveName),
            ].compactMap { key in
                defaults.object(forKey: key).map { value in (key, value) }
            }
        )
    }

    public static func restore(
        _ values: [String: Any],
        into defaults: UserDefaults = .standard,
    ) {
        for (key, value) in values {
            defaults.set(value, forKey: key)
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct StatusLayerWindowSnapshot: Equatable, Sendable {
    public let ownerPID: pid_t
    public let bounds: CGRect
    public let alpha: Double
    public let zOrder: Int

    public init(ownerPID: pid_t, bounds: CGRect, alpha: Double, zOrder: Int) {
        self.ownerPID = ownerPID
        self.bounds = bounds
        self.alpha = alpha
        self.zOrder = zOrder
    }
}

public struct DisplayMenuBarStrip: Equatable, Sendable {
    public let displayID: CGDirectDisplayID
    public let quartzRect: CGRect

    public init(displayID: CGDirectDisplayID, quartzRect: CGRect) {
        self.displayID = displayID
        self.quartzRect = quartzRect
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
@Observable
public final class StatusItemSession<Content: View>: NSObject, @MainActor NSStatusItemExpandedInterfaceDelegate {
    // --- [SESSION]

    private static var contextMenuVerticalOffset: CGFloat { 4 }

    public private(set) var statusItem: NSStatusItem?
    public private(set) var isPresented = false
    public private(set) var panel: SurfacePanel<Content>?

    public var isEnabled = true {
        didSet {
            guard isEnabled != oldValue else { return }
            applyEnabledState()
        }
    }

    public var contextMenu: NSMenu?

    private let autosaveName: String
    private let targetLength: CGFloat
    private let defaults: UserDefaults
    private var mode: StatusItemMode
    private var statusAnchor: PanelPlacement.StatusAnchor?
    private var clickMonitor: Any?
    private var terminationObserver: NotificationCenter.ObservationToken?
    private var expandedSession: NSStatusItemExpandedInterfaceSession?

    public init(
        autosaveName: String,
        length: CGFloat = NSStatusItem.variableLength,
        archetype: PanelArchetype = .popover,
        defaults: UserDefaults = .standard,
        makePanel: @escaping @MainActor () -> SurfacePanelWindow = { SurfacePanelWindow() },
        spaceBinder: @escaping @MainActor @Sendable (NSWindow) -> Void = { _ in },
        @ContentBuilder content: () -> Content,
    ) {
        self.autosaveName = autosaveName
        self.targetLength = length
        self.defaults = defaults
        let panelHost = SurfacePanel(
            archetype: archetype,
            makePanel: makePanel,
            spaceBinder: spaceBinder,
            content: content,
        )
        self.panel = panelHost
        self.mode = .panel(archetype: archetype)
        super.init()
        panelHost.onDismiss = { [weak self] _ in
            self?.handlePanelDismissed()
        }
    }

    public init(
        autosaveName: String,
        menu: NSMenu,
        length: CGFloat = NSStatusItem.variableLength,
        defaults: UserDefaults = .standard,
    ) where Content == EmptyView {
        self.autosaveName = autosaveName
        self.targetLength = length
        self.defaults = defaults
        self.panel = nil
        self.mode = .menu(menu)
        super.init()
    }

    public init(
        autosaveName: String,
        length: CGFloat = NSStatusItem.variableLength,
        defaults: UserDefaults = .standard,
        action: @escaping @MainActor () -> Void,
    ) where Content == EmptyView {
        self.autosaveName = autosaveName
        self.targetLength = length
        self.defaults = defaults
        self.panel = nil
        self.mode = .action(action)
        super.init()
    }

    isolated deinit {
        tearDownSession()
    }

    public func install(
        glyph: NSImage? = nil,
        accessibilityTitle: String? = nil,
    ) {
        guard statusItem == nil else { return }
        let preserved = StatusItemPreferenceKeys.preservedValues(for: autosaveName, in: defaults)
        let item = NSStatusBar.system.statusItem(withLength: 0)
        item.autosaveName = autosaveName
        StatusItemPreferenceKeys.restore(preserved, into: defaults)
        item.length = targetLength

        if let button = item.button {
            button.image = glyph
            button.setAccessibilityTitle(accessibilityTitle)
            installAccessibilityAction(on: button)
        }

        statusItem = item
        configureMode(on: item)
        applyEnabledState()
        installClickMonitor()
        installTerminationObserver()
    }

    public func setVisible(_ visible: Bool) {
        guard let statusItem else { return }
        guard statusItem.isVisible != visible else { return }
        statusItem.isVisible = visible
    }

    public func updateGlyph(_ image: NSImage?, title: String? = nil) {
        statusItem?.button?.image = image
        if let title {
            statusItem?.button?.title = title
        }
    }

    public func updateContent(_ content: Content) {
        panel?.updateContent(content)
    }

    public func setHighlight(_ highlighted: Bool) {
        statusItem?.button?.highlight(highlighted)
    }

    public func visibilityState() -> StatusItemVisibility {
        guard let statusItem else { return .hiddenNoProxy }
        return StatusItemVisibilityProbe.probe(isItemVisible: statusItem.isVisible)
    }

    public func dismissPanel(animated: Bool = true) {
        finishPanelDismissal(animated: animated, cancelSession: true)
    }

    public func tearDownSession() {
        clickMonitor.take().map(NSEvent.removeMonitor)
        terminationObserver.take().map(NotificationCenter.default.removeObserver)
        cancelExpandedSession()
        panel?.dismiss(reason: .closed, animated: false)
        if let statusItem {
            statusItem.expandedInterfaceDelegate = nil
            statusItem.menu = nil
            NSStatusBar.system.removeStatusItem(statusItem)
            self.statusItem = nil
        }
        isPresented = false
    }

    // --- [DELEGATE]

    public func statusItem(
        _ statusItem: NSStatusItem,
        didBegin session: NSStatusItemExpandedInterfaceSession,
    ) {
        guard isEnabled else {
            session.cancel()
            return
        }
        expandedSession = session
        presentAttachedPanel(relativeTo: statusItem.button)
    }

    public func statusItemDidEndExpandedInterfaceSession(
        _: NSStatusItem,
        animated: Bool,
    ) {
        expandedSession = nil
        finishPanelDismissal(animated: animated, cancelSession: false)
    }

    private func finishPanelDismissal(animated: Bool, cancelSession: Bool) {
        panel?.dismiss(reason: .programmatic, animated: animated)
        if cancelSession {
            cancelExpandedSession()
        }
        isPresented = false
        setHighlight(false)
    }

    @objc
    private func handlePrimaryAction() {
        guard isEnabled else { return }
        if case .action(let handler) = mode {
            handler()
        }
    }

    private func presentAttachedPanel(relativeTo button: NSStatusBarButton?) {
        guard let panel else { return }
        isPresented = true
        setHighlight(true)
        panel.show(relativeToStatusAnchor: button, statusAnchor: &statusAnchor)
    }

    private func handlePanelDismissed() {
        isPresented = false
        setHighlight(false)
        cancelExpandedSession()
    }

    private func cancelExpandedSession() {
        guard let session = expandedSession else { return }
        expandedSession = nil
        session.cancel()
    }

    private func configureMode(on item: NSStatusItem) {
        switch mode {
            case .panel:
                item.menu = nil
                item.expandedInterfaceDelegate = self
            case .menu(let menu):
                item.expandedInterfaceDelegate = nil
                item.menu = menu
            case .action:
                item.expandedInterfaceDelegate = nil
                item.menu = nil
                item.button?.addTarget(self, action: #selector(handlePrimaryAction), for: .primaryActionTriggered)
        }
    }

    private func applyEnabledState() {
        guard let statusItem else { return }
        statusItem.button?.appearsDisabled = !isEnabled
        guard isEnabled else {
            dismissPanel(animated: false)
            statusItem.expandedInterfaceDelegate = nil
            statusItem.menu = nil
            statusItem.button?.removeTarget(self, action: #selector(handlePrimaryAction), for: .primaryActionTriggered)
            return
        }
        configureMode(on: statusItem)
    }

    private func installAccessibilityAction(on button: NSStatusBarButton) {
        let actionTitle = String(localized: "Show Menu", bundle: .module)
        let customAction = NSAccessibilityCustomAction(name: actionTitle) { [weak self] in
            MainActor.assumeIsolated {
                self?.triggerContextMenuOrPrimaryAction() ?? false
            }
        }
        button.setAccessibilityCustomActions([customAction])
    }

    @discardableResult
    private func triggerContextMenuOrPrimaryAction() -> Bool {
        guard isEnabled, let button = statusItem?.button else { return false }
        if let contextMenu {
            contextMenu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height), in: button)
            return true
        }
        switch mode {
            case .action(let handler):
                handler()
                return true
            case .panel:
                presentAttachedPanel(relativeTo: button)
                return true
            case .menu:
                return false
        }
    }

    private func installClickMonitor() {
        guard clickMonitor == nil else { return }
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            guard let self, isEnabled, let button = statusItem?.button, let buttonWindow = unsafe button.window else { return event }
            guard event.window === buttonWindow else { return event }
            let isRightOrControlClick =
                event.type == .rightMouseDown
                || event.type == .otherMouseDown
                || (event.type == .leftMouseDown && event.modifierFlags.contains(.control))
            guard isRightOrControlClick, let contextMenu else { return event }
            contextMenu.popUp(
                positioning: nil,
                at: NSPoint(x: 0, y: button.bounds.height + Self.contextMenuVerticalOffset),
                in: button,
            )
            return nil
        }
    }

    private func installTerminationObserver() {
        guard terminationObserver == nil else { return }
        terminationObserver = NotificationCenter.default.addObserver(
            of: NSApplication.shared,
            for: NSApplication.WillTerminateMessage.self,
        ) { [weak self] _ in
            self?.tearDownSession()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum StatusItemVisibilityProbe: Sendable {
    public static let defaultMenuBarHeight: CGFloat = 24
    private static let minimumStripHeight: CGFloat = 1
    private static let controlCenterExtensionURLString = "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension"
    private static let systemStatusOwnerBlacklist: Set<pid_t> = [0]

    public static func activeMenuBarStrips(barHeight: CGFloat = defaultMenuBarHeight) -> [DisplayMenuBarStrip] {
        var displayCount: UInt32 = 0
        guard unsafe CGGetActiveDisplayList(0, nil, &displayCount) == .success, displayCount > 0 else { return [] }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        guard unsafe CGGetActiveDisplayList(displayCount, &displays, &displayCount) == .success else { return [] }
        return displays.prefix(Int(displayCount)).map { displayID in
            let bounds = CGDisplayBounds(displayID)
            let strip = CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: max(Self.minimumStripHeight, barHeight))
            return DisplayMenuBarStrip(displayID: displayID, quartzRect: strip)
        }
    }

    public static func liveStatusWindows() -> [StatusLayerWindowSnapshot] {
        let targetLayer = Int(CGWindowLevelForKey(.statusWindow))
        guard let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        let layerKey = kCGWindowLayer as String
        let pidKey = kCGWindowOwnerPID as String
        let boundsKey = kCGWindowBounds as String
        let alphaKey = kCGWindowAlpha as String
        return windowList.enumerated().compactMap { index, entry in
            guard let layer = entry[layerKey] as? Int, layer == targetLayer,
                let ownerPID = entry[pidKey] as? pid_t,
                let boundsMap = entry[boundsKey] as? [String: Any],
                let bounds = CGRect(dictionaryRepresentation: boundsMap as CFDictionary)
            else {
                return nil
            }
            let alpha = (entry[alphaKey] as? Double) ?? 1
            return StatusLayerWindowSnapshot(ownerPID: ownerPID, bounds: bounds, alpha: alpha, zOrder: index)
        }
    }

    @MainActor
    public static func probe(
        isItemVisible: Bool,
        barHeight: CGFloat = NSStatusBar.system.thickness,
    ) -> StatusItemVisibility {
        classify(
            isItemVisible: isItemVisible,
            ownerPID: ProcessInfo.processInfo.processIdentifier,
            statusWindows: liveStatusWindows(),
            menuBarStrips: activeMenuBarStrips(barHeight: barHeight),
        )
    }

    public static func classify(
        isItemVisible: Bool,
        ownerPID: pid_t,
        statusWindows: [StatusLayerWindowSnapshot],
        menuBarStrips: [DisplayMenuBarStrip],
    ) -> StatusItemVisibility {
        guard isItemVisible else { return .hiddenNoProxy }

        let ownWindows = statusWindows.filter { window in
            window.ownerPID == ownerPID && window.alpha > 0 && !window.bounds.isEmpty
        }
        guard !ownWindows.isEmpty else { return .blockedBySystem }

        let foreignWindows = statusWindows.filter { window in
            window.ownerPID != ownerPID && !systemStatusOwnerBlacklist.contains(window.ownerPID) && window.alpha > 0
        }

        let hasVisibleUnoccluded = ownWindows.contains { own in
            let onMenuBar = menuBarStrips.contains { strip in strip.quartzRect.intersects(own.bounds) }
            guard onMenuBar else { return false }
            let center = CGPoint(x: own.bounds.midX, y: own.bounds.midY)
            let occluded = foreignWindows.contains { foreign in
                foreign.zOrder < own.zOrder && foreign.bounds.contains(center)
            }
            return !occluded
        }
        return hasVisibleUnoccluded ? .visible : .displacedByManager
    }

    @MainActor
    @discardableResult
    public static func openMenuBarSystemSettings() -> Bool {
        guard let url = URL(string: controlCenterExtensionURLString) else { return false }
        return NSWorkspace.shared.open(url)
    }
}
