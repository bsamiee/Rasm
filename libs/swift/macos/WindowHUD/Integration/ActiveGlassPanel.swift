public import AppKit
internal import WindowServer
public import Windowing

// --- [SERVICES] ------------------------------------------------------------------------

public final class ActiveGlassPanel: SurfacePanelWindow, ~Sendable {
    public static var isActiveAppearanceOverrideSupported: Bool {
        NSPanel.instancesRespond(to: #selector(getter: Self.activeAppearanceIgnoringKeyFocus))
    }

    public static var isGlassVariantSupported: Bool {
        OverlaySurface.capabilities.hasGlassVariant
    }

    public static var isCASDFLayerSupported: Bool {
        OverlaySurface.capabilities.hasCASDFLayer
    }

    public var forcesActiveGlassAppearance: Bool
    public var glassVariant: Int? {
        didSet {
            guard let glassVariant else { return }
            _ = applyGlassVariant(glassVariant)
        }
    }

    public override var contentView: NSView? {
        didSet {
            guard let glassVariant else { return }
            _ = applyGlassVariant(glassVariant)
        }
    }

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
        glassVariant: Int? = nil,
    ) {
        self.forcesActiveGlassAppearance = forcesActiveGlassAppearance
        self.glassVariant = glassVariant
        super.init(contentRect: contentRect, styleMask: styleMask, backing: backing, defer: flag)
    }

    @discardableResult
    public func applyGlassVariant(_ variant: Int) -> Bool {
        guard let glassView = contentView.flatMap(Self.firstGlassEffectView(in:)) else { return false }
        return OverlaySurface.applyGlassVariant(variant, to: glassView)
    }

    @discardableResult
    public static func applyGlassVariant(_ variant: Int, to view: NSGlassEffectView) -> Bool {
        OverlaySurface.applyGlassVariant(variant, to: view)
    }

    public static func makePanel(
        forcesActiveGlassAppearance: Bool = true,
        glassVariant: Int? = nil,
    ) -> SurfacePanelWindow {
        isActiveAppearanceOverrideSupported && forcesActiveGlassAppearance
            ? ActiveGlassPanel(forcesActiveGlassAppearance: true, glassVariant: glassVariant)
            : SurfacePanelWindow()
    }

    private static func firstGlassEffectView(in root: NSView) -> NSGlassEffectView? {
        if let match = root as? NSGlassEffectView {
            return match
        }
        return root.subviews.lazy.compactMap(firstGlassEffectView(in:)).first
    }
}
