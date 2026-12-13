public import AppKit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@objc private protocol StandardEditingActions {
    func undo(_ sender: Any?)
    func redo(_ sender: Any?)
}

// --- [MODELS] --------------------------------------------------------------------------

public struct WindowChromeConfiguration: Equatable, Sendable {
    public var titlebarAppearsTransparent: Bool?
    public var titleVisibility: NSWindow.TitleVisibility?
    public var isMovableByWindowBackground: Bool?
    public var allowsToolTipsWhenApplicationIsInactive: Bool?
    public var hiddenButtons: Set<NSWindow.ButtonType>
    public var disabledButtons: Set<NSWindow.ButtonType>
    public var toolbarStyle: NSWindow.ToolbarStyle?
    public var hasShadow: Bool?
    public var isOpaque: Bool?
    public var ignoresMouseEvents: Bool?

    public static let clean = Self(titlebarAppearsTransparent: true, titleVisibility: .hidden, isMovableByWindowBackground: true)

    public init(
        titlebarAppearsTransparent: Bool? = nil, titleVisibility: NSWindow.TitleVisibility? = nil, isMovableByWindowBackground: Bool? = nil, allowsToolTipsWhenApplicationIsInactive: Bool? = nil,
        hiddenButtons: Set<NSWindow.ButtonType> = [], disabledButtons: Set<NSWindow.ButtonType> = [], toolbarStyle: NSWindow.ToolbarStyle? = nil, hasShadow: Bool? = nil, isOpaque: Bool? = nil,
        ignoresMouseEvents: Bool? = nil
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

@MainActor package enum EditMenu {
    private enum Entry {
        case item(title: String, action: Selector, keyEquivalent: String)
        case separator

        var menuItem: NSMenuItem {
            switch self {
            case .item(let title, let action, let keyEquivalent): NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
            case .separator: NSMenuItem.separator()
            }
        }
    }

    @discardableResult public static func install(into application: NSApplication = .shared) -> Bool {
        let mainMenu = resolvedMainMenu(for: application)
        switch mainMenu.items.first(where: { item in item.submenu?.items.contains { menuItem in menuItem.action == #selector(NSText.copy(_:)) } == true }) {
        case .some: return false
        case nil:
            let editTitle = String(localized: "Edit", bundle: .module)
            let containerItem = NSMenuItem(title: editTitle, action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: editTitle)
            let entries: [Entry] = [
                .item(title: String(localized: "Undo", bundle: .module), action: #selector((any StandardEditingActions).undo(_:)), keyEquivalent: "z"),
                .item(title: String(localized: "Redo", bundle: .module), action: #selector((any StandardEditingActions).redo(_:)), keyEquivalent: "Z"), .separator,
                .item(title: String(localized: "Cut", bundle: .module), action: #selector(NSText.cut(_:)), keyEquivalent: "x"),
                .item(title: String(localized: "Copy", bundle: .module), action: #selector(NSText.copy(_:)), keyEquivalent: "c"),
                .item(title: String(localized: "Paste", bundle: .module), action: #selector(NSText.paste(_:)), keyEquivalent: "v"),
                .item(title: String(localized: "Delete", bundle: .module), action: #selector(NSText.delete(_:)), keyEquivalent: ""),
                .item(title: String(localized: "Select All", bundle: .module), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
            ]
            submenu.items = entries.map(\.menuItem)
            containerItem.submenu = submenu
            mainMenu.addItem(containerItem)
            return true
        }
    }

    private static func resolvedMainMenu(for application: NSApplication) -> NSMenu {
        application.mainMenu
            ?? {
                let menu = NSMenu()
                application.mainMenu = menu
                return menu
            }()
    }
}

@MainActor package enum WindowChrome {
    public static func apply(_ configuration: WindowChromeConfiguration, to window: NSWindow) {
        func assign<Value>(_ value: Value?, to keyPath: ReferenceWritableKeyPath<NSWindow, Value>) {
            switch value {
            case let value?: window[keyPath: keyPath] = value
            case nil: break
            }
        }
        assign(configuration.titlebarAppearsTransparent, to: \.titlebarAppearsTransparent)
        assign(configuration.titleVisibility, to: \.titleVisibility)
        assign(configuration.isMovableByWindowBackground, to: \.isMovableByWindowBackground)
        assign(configuration.allowsToolTipsWhenApplicationIsInactive, to: \.allowsToolTipsWhenApplicationIsInactive)
        assign(configuration.toolbarStyle, to: \.toolbarStyle)
        assign(configuration.hasShadow, to: \.hasShadow)
        assign(configuration.isOpaque, to: \.isOpaque)
        assign(configuration.ignoresMouseEvents, to: \.ignoresMouseEvents)

        let managed: Set<NSWindow.ButtonType> = [.closeButton, .miniaturizeButton, .zoomButton, .toolbarButton, .documentIconButton, .documentVersionsButton]
        managed.union(configuration.hiddenButtons).union(configuration.disabledButtons).forEach { kind in
            let button = window.standardWindowButton(kind)
            button?.isHidden = configuration.hiddenButtons.contains(kind)
            button?.isEnabled = !configuration.disabledButtons.contains(kind)
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extension View {
    public func windowChrome(_ configuration: WindowChromeConfiguration) -> some View {
        observeWindow { window in
            switch window {
            case let window?: WindowChrome.apply(configuration, to: window)
            case nil: break
            }
        }
    }

    public func allowsInactiveWindowTooltips(_ enabled: Bool = true) -> some View { observeWindow { $0?.allowsToolTipsWhenApplicationIsInactive = enabled } }
}
