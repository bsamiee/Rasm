public import CoreGraphics

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGFloat {
    public func pixelAligned(scale: CGFloat) -> CGFloat {
        let resolvedScale = scale.isFinite && scale > 0 ? scale : 1
        return (self * resolvedScale).rounded() / resolvedScale
    }
}

extension CGPoint {
    public var isFinite: Bool { x.isFinite && y.isFinite }

    public func clamped(to limits: CGRect) -> CGPoint { CGPoint(x: min(max(x, limits.minX), limits.maxX), y: min(max(y, limits.minY), limits.maxY)) }

    public func pixelAligned(scale: CGFloat) -> CGPoint { CGPoint(x: x.pixelAligned(scale: scale), y: y.pixelAligned(scale: scale)) }
}

extension CGVector { public var finiteOrZero: CGVector { CGVector(dx: dx.isFinite ? dx : 0, dy: dy.isFinite ? dy : 0) } }

extension CGSize {
    public var isFinite: Bool { width.isFinite && height.isFinite }

    public var isPositiveFinite: Bool { isFinite && width > 0 && height > 0 }
}

extension CGRect {
    public var isFiniteNonEmpty: Bool { !isEmpty && !isInfinite && minX.isFinite && minY.isFinite && maxX.isFinite && maxY.isFinite }

    public func flippedTopLeft(in container: CGRect) -> CGRect { CGRect(x: minX - container.minX, y: container.maxY - maxY, width: width, height: height) }

    public func pixelAligned(scale: CGFloat) -> CGRect {
        let alignedMinX = minX.pixelAligned(scale: scale)
        let alignedMinY = minY.pixelAligned(scale: scale)
        let alignedMaxX = maxX.pixelAligned(scale: scale)
        let alignedMaxY = maxY.pixelAligned(scale: scale)
        return CGRect(x: alignedMinX, y: alignedMinY, width: max(0, alignedMaxX - alignedMinX), height: max(0, alignedMaxY - alignedMinY))
    }
}

extension CGAffineTransform {
    package static func quartzToAppKit(quartz: CGRect, appKit: CGRect) -> Self { Self(a: 1, b: 0, c: 0, d: -1, tx: appKit.minX - quartz.minX, ty: quartz.minY + appKit.maxY) }

    package static var quartzToAppKit: Self {
        let main = CGDisplayBounds(CGMainDisplayID())
        return quartzToAppKit(quartz: main, appKit: CGRect(origin: .zero, size: main.size))
    }
}
