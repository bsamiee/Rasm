public import AppKit
public import Windowing

// --- [SERVICES] ------------------------------------------------------------------------

public final class ActiveGlassPanel: SurfacePanelWindow, ~Sendable {
    public static var isActiveAppearanceOverrideSupported: Bool {
        NSPanel.instancesRespond(to: #selector(getter: Self.activeAppearanceIgnoringKeyFocus))
    }

    public var forcesActiveGlassAppearance: Bool

    @objc(_hasActiveAppearanceIgnoringKeyFocus)
    private var activeAppearanceIgnoringKeyFocus: Bool {
        forcesActiveGlassAppearance
    }

    public init(
        contentRect: NSRect = .zero,
        styleMask: NSWindow.StyleMask = [.borderless, .nonactivatingPanel],
        backing: NSWindow.BackingStoreType = .buffered,
        defer flag: Bool = false,
        forcesActiveGlassAppearance: Bool = true,
    ) {
        self.forcesActiveGlassAppearance = forcesActiveGlassAppearance
        super.init(contentRect: contentRect, styleMask: styleMask, backing: backing, defer: flag)
    }

    public static func makePanel(forcesActiveGlassAppearance: Bool = true) -> SurfacePanelWindow {
        isActiveAppearanceOverrideSupported && forcesActiveGlassAppearance
            ? ActiveGlassPanel(forcesActiveGlassAppearance: true)
            : SurfacePanelWindow()
    }
}
