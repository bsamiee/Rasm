public import AppKit
internal import Color
internal import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct PanelHeader<Title: View, Previous: View, Actions: View>: View {
    @Environment(\.theme.symbols) private var symbols
    private let title: Title
    private let previous: Previous
    @Environment(\.theme.spacing) private var spacing
    private let actions: Actions
    private let back: (() -> Void)?
    private let dismiss: (() -> Void)?
    private let draggable: Bool
    private let closeShortcut: KeyboardShortcut?

    public init(
        back: (() -> Void)? = nil, dismiss: (() -> Void)? = nil, draggable: Bool = false, closeShortcut: KeyboardShortcut? = KeyboardShortcut("w"), @ContentBuilder title: () -> Title,
        @ContentBuilder previous: () -> Previous = { EmptyView() }, @ContentBuilder actions: () -> Actions = { EmptyView() }
    ) {
        self.previous = previous()
        self.closeShortcut = closeShortcut
        (self.back, self.dismiss, self.draggable, self.title, self.actions) = (back, dismiss, draggable, title(), actions())
    }

    public var body: some View {
        HStack(spacing: spacing.md) {
            back.map { action in
                Group {
                    Button(action: action) {
                        Label {
                            previous
                        } icon: {
                            symbols.back.resolved.image
                        }
                    }.foregroundStyle(.theme(.secondary)).lineLimit(1)
                    Spacer()
                }
            }
            title.fontWeight(.semibold).lineLimit(1).accessibilityHeading(.h1)
            Spacer()
            actions
            dismiss.map { dismiss in
                Button(action: dismiss) {
                    Label {
                        Text("Close", bundle: .module)
                    } icon: {
                        symbols.clear.resolved.image
                    }
                }.labelStyle(.iconOnly).keyboardShortcut(closeShortcut)
            }
        }.buttonStyle(.plain).contentShape(.rect).gesture(WindowDragGesture(), isEnabled: draggable)
    }
}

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

    private func apply() { chrome?.apply(to: window) }
}

private struct WindowChromeModifier: ViewModifier {
    let chrome: WindowChromeConfiguration

    @State private var styling = WindowStyling()

    func body(content: Content) -> some View { content.observeWindow(onChange: styling.follow).onChange(of: chrome, initial: true) { _, next in styling.chrome = next } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WindowChromeConfiguration {
    @MainActor fileprivate func apply(to window: NSWindow?) {
        window?.assign(titlebarAppearsTransparent, to: \.titlebarAppearsTransparent)
        window?.assign(titleVisibility, to: \.titleVisibility)
        window?.assign(isMovableByWindowBackground, to: \.isMovableByWindowBackground)
        window?.assign(allowsToolTipsWhenApplicationIsInactive, to: \.allowsToolTipsWhenApplicationIsInactive)
        window?.assign(toolbarStyle, to: \.toolbarStyle)
        window?.assign(hasShadow, to: \.hasShadow)
        window?.assign(isOpaque, to: \.isOpaque)
        window?.assign(ignoresMouseEvents, to: \.ignoresMouseEvents)
        managedButtons.union(hiddenButtons).union(disabledButtons).forEach { kind in
            let button = window?.standardWindowButton(kind)
            button?.assign(hiddenButtons.contains(kind), to: \.isHidden)
            button?.assign(!disabledButtons.contains(kind), to: \.isEnabled)
        }
    }
}

extension View { public func windowChrome(_ configuration: WindowChromeConfiguration) -> some View { modifier(WindowChromeModifier(chrome: configuration)) } }
