internal import AppKit
private import QuartzCore
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

final class PanelShell: NSView {
    private(set) var chrome: PanelChromeConfiguration
    private(set) var glass: NSGlassEffectView?
    var onCornersChange: (@MainActor (SurfaceCornerRadii?) -> Void)?
    private let content: NSView
    private let outlineMask = CAShapeLayer()

    init(chrome: PanelChromeConfiguration, isNative: Bool, hosting content: NSView) {
        (self.chrome, self.content) = (chrome, content)
        super.init(frame: content.frame)
        apply(chrome, isNative: isNative)
    }

    required init?(coder _: NSCoder) { nil }

    // --- [HOSTING]

    private var panel: SurfacePanelWindow? { unsafe window as? SurfacePanelWindow }

    func apply(_ chrome: PanelChromeConfiguration, isNative: Bool) {
        self.chrome = chrome
        host(in: isNative ? glass ?? NSGlassEffectView() : nil)
        glass?.style = chrome.glassStyle ?? .regular
        glass?.effectIsInteractive = chrome.isInteractive == true
        glass?.tintColor = chrome.tint.map { NSColor($0) }
        invalidateCornerConfiguration()
        needsLayout = true
    }

    func detachContent() {
        let filling: NSView = glass ?? content
        glass?.contentView = nil
        filling.removeFromSuperview()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point).flatMap { hit in hit.isDescendant(of: content) ? hit : nil } }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        panel?.glassChanged(to: glass)
        publishCorners()
    }

    private func host(in next: NSGlassEffectView?) {
        switch (next, unsafe content.superview) {
        case (glass, .some): ()
        case (_, _):
            let responder = FocusRestoreStack.unwrapResponder((unsafe window)?.firstResponder)
            detachContent()
            next?.contentView = content
            glass = next
            let filling: NSView = next ?? content
            filling.frame = bounds
            filling.autoresizingMask = [.width, .height]
            addSubview(filling, positioned: .below, relativeTo: nil)
            panel?.glassChanged(to: next)
            restore(responder)
        }
    }

    private func restore(_ responder: NSView?) {
        switch (unsafe window, responder) {
        case (let window?, let view?) where FocusRestoreStack.unwrapResponder(window.firstResponder) !== view && FocusRestoreStack.canRestore(view, in: window, requireKeyWindow: false):
            window.makeFirstResponder(view)
        case (_, _): ()
        }
    }

    // --- [CORNERS]

    override var cornerConfiguration: NSViewCornerConfiguration? { chrome.cornerConfiguration(in: bounds.size) }

    private var corners: SurfaceCornerRadii? {
        effectiveCornerRadii.map { radii in
            SurfaceCornerRadii(topLeft: max(0, radii.topLeft), topRight: max(0, radii.topRight), bottomLeft: max(0, radii.bottomLeft), bottomRight: max(0, radii.bottomRight))
        }
    }

    override func setFrameSize(_ size: NSSize) {
        let previous = bounds.size
        super.setFrameSize(size)
        switch bounds.size {
        case previous: ()
        case _ where !chrome.cornersDependOnSize: ()
        default: invalidateCornerConfiguration()
        }
    }

    override func viewDidChangeEffectiveCornerRadii() {
        super.viewDidChangeEffectiveCornerRadii()
        publishCorners()
    }

    override func layout() {
        super.layout()
        updateOutline()
    }

    private func publishCorners() {
        updateOutline()
        onCornersChange?(corners)
        panel?.refreshShadow()
    }

    private func updateOutline() {
        let resolved = corners?.resolved(in: .leftToRight)
        let radii = resolved.map { [$0.topLeading, $0.topTrailing, $0.bottomLeading, $0.bottomTrailing] } ?? []
        let isUneven = Set(radii).count > 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glass?.cornerRadius = radii.min() ?? glass?.cornerRadius ?? 0
        outlineMask.frame = CGRect(origin: .zero, size: bounds.size)
        outlineMask.path = resolved.map { corners in
            let drawn = glass?.isFlipped == true ? corners : corners.upsideDown
            return UnevenRoundedRectangle(cornerRadii: drawn, style: drawn.style(in: bounds.size)).path(in: outlineMask.frame).cgPath
        }
        glass?.layer?.mask = isUneven ? outlineMask : nil
        CATransaction.commit()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSView { func topLeftPoint(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x - bounds.minX, y: isFlipped ? point.y - bounds.minY : bounds.maxY - point.y) } }

extension RectangleCornerRadii {
    fileprivate var upsideDown: Self { Self(topLeading: bottomLeading, bottomLeading: topLeading, bottomTrailing: topTrailing, topTrailing: bottomTrailing) }

    fileprivate func style(in size: CGSize, continuousShare: CGFloat = 0.85) -> RoundedCornerStyle {
        max(topLeading, topTrailing, bottomLeading, bottomTrailing) < continuousShare * min(size.width, size.height) * 0.5 ? .continuous : .circular
    }
}
