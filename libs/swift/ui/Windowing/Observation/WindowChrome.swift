public import AppKit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum WindowStandardButton: Hashable, CaseIterable, Sendable {
    case close
    case miniaturize
    case zoom
    case documentIcon
    case documentVersions

    public var appKitButtonType: NSWindow.ButtonType {
        switch self {
            case .close: .closeButton
            case .miniaturize: .miniaturizeButton
            case .zoom: .zoomButton
            case .documentIcon: .documentIconButton
            case .documentVersions: .documentVersionsButton
        }
    }
}

public enum WindowToolbarStyle: Equatable, Sendable {
    case automatic
    case expanded
    case preference
    case unified
    case unifiedCompact

    public var appKitToolbarStyle: NSWindow.ToolbarStyle {
        switch self {
            case .automatic: .automatic
            case .expanded: .expanded
            case .preference: .preference
            case .unified: .unified
            case .unifiedCompact: .unifiedCompact
        }
    }
}

@objc private protocol StandardEditingActions {
    func undo(_ sender: Any?)
    func redo(_ sender: Any?)
}

// --- [MODELS] --------------------------------------------------------------------------

public struct WindowChromeConfiguration: Equatable, Sendable {
    public var titlebarAppearsTransparent: Bool?
    public var titleVisibility: Bool?
    public var isMovableByWindowBackground: Bool?
    public var allowsToolTipsWhenApplicationIsInactive: Bool?
    public var hiddenButtons: Set<WindowStandardButton>
    public var disabledButtons: Set<WindowStandardButton>
    public var toolbarStyle: WindowToolbarStyle?
    public var hasShadow: Bool?
    public var isOpaque: Bool?
    public var ignoresMouseEvents: Bool?

    public static let clean = Self(
        titlebarAppearsTransparent: true,
        titleVisibility: false,
        isMovableByWindowBackground: true,
    )

    public init(
        titlebarAppearsTransparent: Bool? = nil,
        titleVisibility: Bool? = nil,
        isMovableByWindowBackground: Bool? = nil,
        allowsToolTipsWhenApplicationIsInactive: Bool? = nil,
        hiddenButtons: Set<WindowStandardButton> = [],
        disabledButtons: Set<WindowStandardButton> = [],
        toolbarStyle: WindowToolbarStyle? = nil,
        hasShadow: Bool? = nil,
        isOpaque: Bool? = nil,
        ignoresMouseEvents: Bool? = nil,
    ) {
        self.titlebarAppearsTransparent = titlebarAppearsTransparent
        self.titleVisibility = titleVisibility
        self.isMovableByWindowBackground = isMovableByWindowBackground
        self.allowsToolTipsWhenApplicationIsInactive = allowsToolTipsWhenApplicationIsInactive
        self.hiddenButtons = hiddenButtons
        self.disabledButtons = disabledButtons
        self.toolbarStyle = toolbarStyle
        self.hasShadow = hasShadow
        self.isOpaque = isOpaque
        self.ignoresMouseEvents = ignoresMouseEvents
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
public enum EditMenu {
    private enum Entry {
        case item(title: String, action: Selector, keyEquivalent: String)
        case separator

        var menuItem: NSMenuItem {
            switch self {
                case .item(let title, let action, let keyEquivalent):
                    NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
                case .separator:
                    NSMenuItem.separator()
            }
        }
    }

    @discardableResult
    public static func install(into application: NSApplication = .shared) -> Bool {
        let mainMenu = resolvedMainMenu(for: application)
        let hasEditMenu = mainMenu.items.contains { item in
            item.submenu?.items.contains { subitem in subitem.keyEquivalent == "c" } == true
        }
        guard !hasEditMenu else { return false }

        let editTitle = String(localized: "Edit", bundle: .module)
        let containerItem = NSMenuItem(title: editTitle, action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: editTitle)
        let entries: [Entry] = [
            .item(title: String(localized: "Undo", bundle: .module), action: #selector((any StandardEditingActions).undo(_:)), keyEquivalent: "z"),
            .item(title: String(localized: "Redo", bundle: .module), action: #selector((any StandardEditingActions).redo(_:)), keyEquivalent: "Z"),
            .separator,
            .item(title: String(localized: "Cut", bundle: .module), action: #selector(NSText.cut(_:)), keyEquivalent: "x"),
            .item(title: String(localized: "Copy", bundle: .module), action: #selector(NSText.copy(_:)), keyEquivalent: "c"),
            .item(title: String(localized: "Paste", bundle: .module), action: #selector(NSText.paste(_:)), keyEquivalent: "v"),
            .item(title: String(localized: "Delete", bundle: .module), action: #selector(NSText.delete(_:)), keyEquivalent: ""),
            .item(title: String(localized: "Select All", bundle: .module), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"),
        ]
        submenu.items = entries.map(\.menuItem)
        containerItem.submenu = submenu
        mainMenu.addItem(containerItem)
        return true
    }

    private static func resolvedMainMenu(for application: NSApplication) -> NSMenu {
        if let existing = application.mainMenu {
            return existing
        }
        let created = NSMenu()
        application.mainMenu = created
        return created
    }
}

@MainActor
public enum WindowChrome {
    public static func apply(_ configuration: WindowChromeConfiguration, to window: NSWindow) {
        if let transparent = configuration.titlebarAppearsTransparent {
            window.titlebarAppearsTransparent = transparent
        }
        if let visible = configuration.titleVisibility {
            window.titleVisibility = visible ? .visible : .hidden
        }
        if let movable = configuration.isMovableByWindowBackground {
            window.isMovableByWindowBackground = movable
        }
        if let inactiveToolTips = configuration.allowsToolTipsWhenApplicationIsInactive {
            window.allowsToolTipsWhenApplicationIsInactive = inactiveToolTips
        }
        if let toolbarStyle = configuration.toolbarStyle {
            window.toolbarStyle = toolbarStyle.appKitToolbarStyle
        }
        if let hasShadow = configuration.hasShadow {
            window.hasShadow = hasShadow
        }
        if let isOpaque = configuration.isOpaque {
            window.isOpaque = isOpaque
        }
        if let ignoresMouseEvents = configuration.ignoresMouseEvents {
            window.ignoresMouseEvents = ignoresMouseEvents
        }
        for buttonKind in WindowStandardButton.allCases {
            guard let button = window.standardWindowButton(buttonKind.appKitButtonType) else { continue }
            button.isHidden = configuration.hiddenButtons.contains(buttonKind)
            button.isEnabled = !configuration.disabledButtons.contains(buttonKind)
        }
    }

    public static func configureInactiveTooltips(on window: NSWindow, enabled: Bool = true) {
        window.allowsToolTipsWhenApplicationIsInactive = enabled
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extension View {
    public func windowChrome(_ configuration: WindowChromeConfiguration) -> some View {
        observeWindow { window in
            guard let window else { return }
            WindowChrome.apply(configuration, to: window)
        }
    }

    public func allowsInactiveWindowTooltips(_ enabled: Bool = true) -> some View {
        observeWindow { window in
            guard let window else { return }
            WindowChrome.configureInactiveTooltips(on: window, enabled: enabled)
        }
    }
}
