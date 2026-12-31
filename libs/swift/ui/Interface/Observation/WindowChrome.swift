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
    var chrome: WindowChromeConfiguration? { didSet { apply() } }
    private weak var window: NSWindow?
    private var buttonReplacements: NSKeyValueObservation?

    func follow(_ next: NSWindow?) {
        window = next
        buttonReplacements = next?.observe(\.styleMask, options: .initial) { [weak self] _, _ in MainActor.assumeIsolated { self?.apply() } }
    }

    private func apply() {
        switch chrome {
        case let chrome?: window?.apply(chrome)
        case nil: ()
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
        func assign<Value: Equatable>(_ key: ReferenceWritableKeyPath<NSWindow, Value>, _ value: Value?) {
            switch value {
            case let value? where self[keyPath: key] != value: self[keyPath: key] = value
            case .some, nil: ()
            }
        }
        assign(\.titlebarAppearsTransparent, chrome.titlebarAppearsTransparent)
        assign(\.titleVisibility, chrome.titleVisibility)
        assign(\.isMovableByWindowBackground, chrome.isMovableByWindowBackground)
        assign(\.allowsToolTipsWhenApplicationIsInactive, chrome.allowsToolTipsWhenApplicationIsInactive)
        assign(\.toolbarStyle, chrome.toolbarStyle)
        assign(\.hasShadow, chrome.hasShadow)
        assign(\.isOpaque, chrome.isOpaque)
        assign(\.ignoresMouseEvents, chrome.ignoresMouseEvents)
        chrome.managedButtons.union(chrome.hiddenButtons).union(chrome.disabledButtons).forEach { kind in
            let button = standardWindowButton(kind)
            button?.isHidden = chrome.hiddenButtons.contains(kind)
            button?.isEnabled = !chrome.disabledButtons.contains(kind)
        }
    }
}

extension View { public func windowChrome(_ configuration: WindowChromeConfiguration) -> some View { modifier(WindowChromeModifier(chrome: configuration)) } }
