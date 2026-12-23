public import AppKit

// --- [TYPES] ---------------------------------------------------------------------------

public struct WindowChromeConfiguration: Equatable, Sendable {
    public static let clean = Self(titlebarAppearsTransparent: true, titleVisibility: .hidden, isMovableByWindowBackground: true)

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

    @MainActor func apply(to window: NSWindow) {
        func assign<Value>(_ value: Value?, to keyPath: ReferenceWritableKeyPath<NSWindow, Value>) { value.map { window[keyPath: keyPath] = $0 } }
        assign(titlebarAppearsTransparent, to: \.titlebarAppearsTransparent)
        assign(titleVisibility, to: \.titleVisibility)
        assign(isMovableByWindowBackground, to: \.isMovableByWindowBackground)
        assign(allowsToolTipsWhenApplicationIsInactive, to: \.allowsToolTipsWhenApplicationIsInactive)
        assign(toolbarStyle, to: \.toolbarStyle)
        assign(hasShadow, to: \.hasShadow)
        assign(isOpaque, to: \.isOpaque)
        assign(ignoresMouseEvents, to: \.ignoresMouseEvents)

        let managed: Set<NSWindow.ButtonType> = [.closeButton, .miniaturizeButton, .zoomButton, .toolbarButton, .documentIconButton, .documentVersionsButton]
        managed.union(hiddenButtons).union(disabledButtons).forEach { kind in
            let button = window.standardWindowButton(kind)
            button?.isHidden = hiddenButtons.contains(kind)
            button?.isEnabled = !disabledButtons.contains(kind)
        }
    }
}
