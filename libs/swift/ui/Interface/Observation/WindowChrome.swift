public import AppKit
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct WindowChromeConfiguration: Equatable, Sendable {
    public static let clean = Self(titlebarAppearsTransparent: true, titleVisibility: .hidden, isMovableByWindowBackground: true)

    public var titlebarAppearsTransparent: Bool? = nil
    public var titleVisibility: NSWindow.TitleVisibility? = nil
    public var isMovableByWindowBackground: Bool? = nil
    public var allowsToolTipsWhenApplicationIsInactive: Bool? = nil
    public var managedButtons: Set<NSWindow.ButtonType> = [.closeButton, .miniaturizeButton, .zoomButton, .toolbarButton, .documentIconButton, .documentVersionsButton]
    public var hiddenButtons: Set<NSWindow.ButtonType> = []
    public var disabledButtons: Set<NSWindow.ButtonType> = []
    public var toolbarStyle: NSWindow.ToolbarStyle? = nil
    public var hasShadow: Bool? = nil
    public var isOpaque: Bool? = nil
    public var ignoresMouseEvents: Bool? = nil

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

        managedButtons.union(hiddenButtons).union(disabledButtons).forEach { kind in
            let button = window.standardWindowButton(kind)
            button?.isHidden = hiddenButtons.contains(kind)
            button?.isEnabled = !disabledButtons.contains(kind)
        }
    }
}
