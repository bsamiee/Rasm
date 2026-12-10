public import AppKit

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
public final class SurfaceGlassView: NSGlassEffectView {
    public var cornerPolicy: SurfaceCornerPolicy {
        didSet {
            guard cornerPolicy != oldValue else { return }
            refreshCornerGeometry()
        }
    }

    public var perCornerRadii: SurfaceCornerRadii? {
        didSet {
            guard perCornerRadii != oldValue else { return }
            refreshCornerGeometry()
        }
    }

    public var hitRegion: (@MainActor (CGPoint, CGRect) -> Bool)?

    private var shadowInvalidationTask: Task<Void, Never>?

    public override var style: NSGlassEffectView.Style {
        didSet {
            guard style != oldValue else { return }
            invalidateShadowOnNextTurn()
        }
    }

    public override var cornerConfiguration: NSViewCornerConfiguration? {
        resolvedCornerConfiguration()
    }

    public init(frame: NSRect = .zero, chrome: PanelChromeConfiguration = PanelChromeConfiguration()) {
        self.cornerPolicy = chrome.cornerPolicy
        super.init(frame: frame)
        apply(chrome)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    isolated deinit {
        shadowInvalidationTask?.cancel()
    }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hitRegion else { return super.hitTest(point) }
        let localPoint = unsafe convert(point, from: superview)
        guard hitRegion(localPoint, bounds) else { return nil }
        return super.hitTest(point)
    }

    public func apply(_ chrome: PanelChromeConfiguration, tintColor: NSColor? = nil) {
        cornerPolicy = chrome.cornerPolicy
        style =
            switch chrome.glassStyle {
                case .regular, nil: .regular
                case .clear: .clear
            }
        effectIsInteractive = chrome.isInteractiveGlass
        self.tintColor = tintColor ?? (chrome.tintOpacity > 0 ? NSColor.controlAccentColor.withAlphaComponent(chrome.tintOpacity) : nil)
        cornerRadius =
            switch (chrome.cornerPolicy, perCornerRadii) {
                case (.fixed(let radius), nil): radius
                default: 0
            }
        refreshCornerGeometry()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshCornerGeometry()
    }

    public override func viewDidChangeEffectiveCornerRadii() {
        super.viewDidChangeEffectiveCornerRadii()
        invalidateShadowOnNextTurn()
    }

    public func resolvedCornerConfiguration() -> NSViewCornerConfiguration {
        if let perCornerRadii {
            return .corners(
                topLeftRadius: perCornerRadii.topLeft.map { value in .fixed(value) },
                topRightRadius: perCornerRadii.topRight.map { value in .fixed(value) },
                bottomLeftRadius: perCornerRadii.bottomLeft.map { value in .fixed(value) },
                bottomRightRadius: perCornerRadii.bottomRight.map { value in .fixed(value) },
            )
        }
        return switch cornerPolicy {
            case .concentric:
                .uniformCorners(radius: .containerConcentric)
            case .concentricMinimum(let minimum):
                .uniformCorners(radius: .containerConcentric(minimum))
            case .fixed(let radius):
                .uniformCorners(radius: .fixed(radius))
            case .capsule(let maximumRadius):
                maximumRadius.map { cap in NSViewCornerConfiguration.capsule(maximumRadius: cap) } ?? .capsule
        }
    }

    private func refreshCornerGeometry() {
        invalidateCornerConfiguration()
        invalidateShadowOnNextTurn()
    }

    private func invalidateShadowOnNextTurn() {
        shadowInvalidationTask?.cancel()
        shadowInvalidationTask = Task { @MainActor [weak self] in
            let targetWindow = unsafe self?.window
            targetWindow?.invalidateShadow()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@MainActor
public enum SurfaceChrome {
    public static func makeGlassHost(
        chrome: PanelChromeConfiguration,
        contentView: NSView,
        tintColor: NSColor? = nil,
    ) -> NSView {
        guard chrome.glassStyle != nil else { return contentView }
        let glassView = SurfaceGlassView(frame: contentView.bounds, chrome: chrome)
        glassView.apply(chrome, tintColor: tintColor)
        glassView.contentView = contentView
        glassView.autoresizingMask = [.width, .height]
        return glassView
    }

    public static func makeGlassContainer(
        contentView: NSView,
        spacing: CGFloat = 0,
    ) -> NSGlassEffectContainerView {
        let container = NSGlassEffectContainerView(frame: contentView.bounds)
        container.spacing = spacing
        container.contentView = contentView
        container.autoresizingMask = [.width, .height]
        return container
    }
}
