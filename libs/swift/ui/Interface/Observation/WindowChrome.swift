public import AppKit
internal import Foundation
internal import MemberwiseInit
public import SwiftUI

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
}

@MainActor private final class WindowStyling {
    var chrome = WindowChromeConfiguration() { didSet { window?.apply(chrome) } }
    private weak var window: NSWindow?
    private var buttonReplacements: NSKeyValueObservation?

    func follow(_ next: NSWindow?) {
        window = next
        buttonReplacements = next?.observe(\.styleMask, options: .initial) { [weak self] window, _ in
            MainActor.assumeIsolated { window.apply(self?.chrome ?? WindowChromeConfiguration(managedButtons: [])) }
        }
    }
}

private struct WindowChromeModifier: ViewModifier {
    let chrome: WindowChromeConfiguration

    @State private var styling = WindowStyling()

    func body(content: Content) -> some View { content.observeWindow(onChange: styling.follow).onChange(of: chrome, initial: true) { _, next in styling.chrome = next } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSWindow {
    fileprivate func apply(_ chrome: WindowChromeConfiguration) {
        titlebarAppearsTransparent = chrome.titlebarAppearsTransparent ?? titlebarAppearsTransparent
        titleVisibility = chrome.titleVisibility ?? titleVisibility
        isMovableByWindowBackground = chrome.isMovableByWindowBackground ?? isMovableByWindowBackground
        allowsToolTipsWhenApplicationIsInactive = chrome.allowsToolTipsWhenApplicationIsInactive ?? allowsToolTipsWhenApplicationIsInactive
        toolbarStyle = chrome.toolbarStyle ?? toolbarStyle
        hasShadow = chrome.hasShadow ?? hasShadow
        isOpaque = chrome.isOpaque ?? isOpaque
        ignoresMouseEvents = chrome.ignoresMouseEvents ?? ignoresMouseEvents
        chrome.managedButtons.union(chrome.hiddenButtons).union(chrome.disabledButtons).forEach { kind in
            let button = standardWindowButton(kind)
            button?.isHidden = chrome.hiddenButtons.contains(kind)
            button?.isEnabled = !chrome.disabledButtons.contains(kind)
        }
    }
}

extension View { public func windowChrome(_ configuration: WindowChromeConfiguration) -> some View { modifier(WindowChromeModifier(chrome: configuration)) } }
