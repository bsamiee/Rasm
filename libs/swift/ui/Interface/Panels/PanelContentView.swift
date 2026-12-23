public import AppKit
private import QuartzCore
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor final class SurfaceGlassView: NSGlassEffectView {
    private(set) var chrome: PanelChromeConfiguration

    var hitRegion: (@MainActor (CGPoint, CGRect) -> Bool)?
    var onEffectiveCornerRadiiChange: (@MainActor (RectangleCornerRadii?) -> Void)?
    var acceptsFirstMouseClick = true

    private let outlineMask = CAShapeLayer()
    private var resolvedCapsuleSize: CGSize?
    private var shadowInvalidationTask: Task<Void, Never>?

    init(chrome: PanelChromeConfiguration, hosting content: NSView) {
        self.chrome = chrome
        super.init(frame: content.bounds)
        apply(chrome)
        content.translatesAutoresizingMaskIntoConstraints = true
        contentView = content
        autoresizingMask = [.width, .height]
    }

    required init?(coder _: NSCoder) { nil }

    isolated deinit { shadowInvalidationTask?.cancel() }

    override var cornerConfiguration: NSViewCornerConfiguration? { resolvedCornerConfiguration() }

    private func resolvedCornerConfiguration() -> NSViewCornerConfiguration {
        let uniform: NSViewCornerRadius =
            switch chrome.cornerPolicy {
            case .themed, .concentric: .containerConcentric
            case .concentricMinimum(let minimum): .containerConcentric(max(0, minimum))
            case .fixed(let radius): .fixed(max(0, radius))
            case .capsule(let maximum): .fixed(min(max(0, maximum ?? .infinity), min(bounds.width, bounds.height) * 0.5))
            }
        func corner(_ radius: CGFloat?) -> NSViewCornerRadius { radius.map { .fixed(max(0, $0)) } ?? uniform }
        return switch (chrome.cornerPolicy, chrome.cornerRadii) {
        case (.capsule(let maximum), nil): maximum.map { NSViewCornerConfiguration.capsule(maximumRadius: max(0, $0)) } ?? .capsule
        case (_, nil): .uniformCorners(radius: uniform)
        case (_, let radii?):
            .corners(topLeftRadius: corner(radii.topLeft), topRightRadius: corner(radii.topRight), bottomLeftRadius: corner(radii.bottomLeft), bottomRightRadius: corner(radii.bottomRight))
        }
    }

    func apply(_ chrome: PanelChromeConfiguration) {
        self.chrome = chrome
        style = chrome.glassStyle ?? .regular
        cornerRadius =
            switch chrome.cornerPolicy {
            case .fixed(let radius), .concentricMinimum(let radius): max(0, radius)
            case .themed, .concentric, .capsule: 0
            }
        effectIsInteractive = chrome.interaction == .interactive
        tintColor = chrome.tint.map { NSColor($0) }
        refreshCornerGeometry()
    }

    func logicalCornerRadii() -> RectangleCornerRadii? {
        effectiveCornerRadii.map { radii in
            let rightToLeft = userInterfaceLayoutDirection == .rightToLeft
            return RectangleCornerRadii(
                topLeading: max(0, rightToLeft ? radii.topRight : radii.topLeft), bottomLeading: max(0, rightToLeft ? radii.bottomRight : radii.bottomLeft),
                bottomTrailing: max(0, rightToLeft ? radii.bottomLeft : radii.bottomRight), topTrailing: max(0, rightToLeft ? radii.topLeft : radii.topRight))
        }
    }

    override func acceptsFirstMouse(for _: NSEvent?) -> Bool { acceptsFirstMouseClick }

    override func hitTest(_ point: NSPoint) -> NSView? { allowsPanelHit(point, region: hitRegion) ? super.hitTest(point) : nil }

    override func layout() {
        super.layout()
        switch (chrome.cornerPolicy, chrome.cornerRadii) {
        case (.capsule, .some) where bounds.size != resolvedCapsuleSize:
            resolvedCapsuleSize = bounds.size
            invalidateCornerConfiguration()
        default: break
        }
        updateOutlineMask()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshCornerGeometry()
    }

    override func viewDidChangeEffectiveCornerRadii() {
        super.viewDidChangeEffectiveCornerRadii()
        updateOutlineMask()
        onEffectiveCornerRadiiChange?(logicalCornerRadii())
        invalidateShadowOnNextTurn()
    }

    private func updateOutlineMask() {
        switch effectiveCornerRadii {
        case let radii?:
            let radius = max(0, min(radii.topLeft, radii.topRight, radii.bottomLeft, radii.bottomRight))
            switch cornerRadius == radius ? nil : radius {
            case let next?: cornerRadius = next
            case nil: break
            }
            let corners = RectangleCornerRadii(
                topLeading: isFlipped ? radii.topLeft : radii.bottomLeft, bottomLeading: isFlipped ? radii.bottomLeft : radii.topLeft, bottomTrailing: isFlipped ? radii.bottomRight : radii.topRight,
                topTrailing: isFlipped ? radii.topRight : radii.bottomRight)
            let bounds = CGRect(origin: .zero, size: bounds.size)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            outlineMask.frame = bounds
            outlineMask.path = UnevenRoundedRectangle(cornerRadii: corners).path(in: bounds).cgPath
            layer?.mask = outlineMask
            CATransaction.commit()
        case nil where layer?.mask === outlineMask: layer?.mask = nil
        case nil: break
        }
    }

    private func refreshCornerGeometry() {
        invalidateCornerConfiguration()
        needsLayout = true
        invalidateShadowOnNextTurn()
    }

    private func invalidateShadowOnNextTurn() {
        shadowInvalidationTask =
            shadowInvalidationTask
            ?? Task { @MainActor [weak self] in
                self?.shadowInvalidationTask = nil
                (unsafe self?.window)?.invalidateShadow()
            }
    }

    func detachContent() {
        onEffectiveCornerRadiiChange = nil
        contentView = nil
    }
}

@MainActor final class RegionHostingView<Content: View>: NSHostingView<Content> {
    var acceptsFirstMouseClick = true
    var hitRegion: (@MainActor (CGPoint, CGRect) -> Bool)?

    override func acceptsFirstMouse(for _: NSEvent?) -> Bool { acceptsFirstMouseClick }

    override func hitTest(_ point: NSPoint) -> NSView? { allowsPanelHit(point, region: hitRegion) ? super.hitTest(point) : nil }
}

@MainActor final class SurfaceContentView: NSView {
    init(hosting content: NSView) {
        super.init(frame: content.frame)
        addSubview(content)
        content.translatesAutoresizingMaskIntoConstraints = false
        [NSLayoutConstraint.Orientation.horizontal, .vertical].forEach { axis in
            content.setContentHuggingPriority(.fittingSizeCompression, for: axis)
            content.setContentCompressionResistancePriority(.fittingSizeCompression, for: axis)
        }
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor), content.trailingAnchor.constraint(equalTo: trailingAnchor), content.topAnchor.constraint(equalTo: topAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    required init?(coder _: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point).flatMap { hit in hit === self ? nil : hit } }
}

@MainActor public final class DragInterceptingView: NSView {
    public var acceptsDrop: (@MainActor (any NSDraggingInfo) -> NSDragOperation)?
    public var updatesDrop: (@MainActor (any NSDraggingInfo) -> NSDragOperation)?
    public var performsDrop: (@MainActor (any NSDraggingInfo) -> Bool)?
    public var onDragEnded: (@MainActor (Int, Bool) -> Void)?
    var holdOpen: (@MainActor () -> NotchSurfacePin?)?
    var refreshPointer: (@MainActor () -> Void)?
    private var drag: (sequence: Int, pin: NotchSurfacePin?)?

    public override func hitTest(_: NSPoint) -> NSView? { nil }

    public override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let sequence = sender.draggingSequenceNumber
        switch drag {
        case let previous? where previous.sequence != sequence: finishDrag(sequence: previous.sequence)
        default: break
        }
        return admit(sender, operation: acceptsDrop?(sender) ?? [])
    }

    public override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        switch drag?.sequence {
        case sender.draggingSequenceNumber: admit(sender, operation: (updatesDrop ?? acceptsDrop)?(sender) ?? [])
        default: []
        }
    }

    public override func draggingExited(_ sender: (any NSDraggingInfo)?) { finishDrag(sequence: sender?.draggingSequenceNumber ?? drag?.sequence) }

    public override func draggingEnded(_ sender: any NSDraggingInfo) { finishDrag(sequence: sender.draggingSequenceNumber) }

    public override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        switch drag?.sequence {
        case sender.draggingSequenceNumber:
            let accepted = performsDrop?(sender) ?? false
            finishDrag(sequence: sender.draggingSequenceNumber, accepted: accepted)
            return accepted
        default: return false
        }
    }

    private func admit(_ sender: any NSDraggingInfo, operation: NSDragOperation) -> NSDragOperation {
        let previous = drag?.pin
        let pin = operation.isEmpty ? nil : previous ?? holdOpen?()
        drag = (sender.draggingSequenceNumber, pin)
        switch pin {
        case nil: previous?.invalidate()
        case .some: break
        }
        return operation
    }

    func finishDrag(sequence: Int? = nil, accepted: Bool = false) {
        switch drag {
        case let current? where sequence == nil || current.sequence == sequence:
            drag = nil
            refreshPointer?()
            current.pin?.invalidate()
            onDragEnded?(current.sequence, accepted)
        default: break
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSView {
    func topLeftPoint(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x - bounds.minX, y: isFlipped ? point.y - bounds.minY : bounds.maxY - point.y) }

    fileprivate func allowsPanelHit(_ point: CGPoint, region: (@MainActor (CGPoint, CGRect) -> Bool)?) -> Bool {
        region?(topLeftPoint(unsafe convert(point, from: superview)), CGRect(origin: .zero, size: bounds.size)) ?? true
    }
}
