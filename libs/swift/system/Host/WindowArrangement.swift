package import CoreGraphics

// --- [MODELS] --------------------------------------------------------------------------

package struct WindowArrangement: Equatable, Sendable {
    // --- [PLACEMENT]

    package enum Placement: Sendable {
        case region(CGRect)
        case snapRegion(CGRect)
        case sized(Size, at: Location, alignment: CGPoint)
        case move(by: CGVector)
        case resize(by: CGFloat, edges: Set<CGRectEdge>)
        case proportional(from: CGRect, padding: Padding)
        case fill(avoiding: [CGRect])
    }

    package enum Size: Sendable {
        case points(CGSize)
        case normalized(CGSize)
        case current
    }

    package enum Location: Sendable {
        case global(CGPoint)
        case offset(CGVector)
        case normalized(CGPoint)
        case current(CGPoint)
    }

    package enum Constraint: Sendable {
        case minimum(CGSize)
        case fixed
    }

    package struct Padding: Sendable {
        let minimumEdges: CGVector
        let maximumEdges: CGVector
        let gap: CGFloat

        package init(minimumEdges: CGVector = .zero, maximumEdges: CGVector = .zero, gap: CGFloat = 0) {
            self.minimumEdges = minimumEdges
            self.maximumEdges = maximumEdges
            self.gap = gap
        }
    }

    // --- [SNAPPING]

    package struct Snap: Sendable {
        // --- [SELECTION]

        package let arrangement: WindowArrangement
        private let displayID: Display.ID
        private let displayBounds: CGRect
        private let activationInterior: CGRect
        private let region: CGRect

        // --- [RESOLUTION]

        package static func resolve(
            at coreGraphicsPoint: CGPoint,
            on workArea: Display.WorkArea,
            outside activationInterior: CGRect,
            continuing previous: Self?,
            currentFrame: CGRect? = nil,
            constraint: Constraint = .minimum(.zero),
            padding: Padding = .init(),
        ) -> Self? {
            let bounds = workArea.bounds
            guard WindowArrangement.isFrame(activationInterior), bounds.contains(activationInterior),
                (bounds.minX...bounds.maxX).contains(coreGraphicsPoint.x),
                (bounds.minY...bounds.maxY).contains(coreGraphicsPoint.y)
            else { return nil }

            let edge: CGRectEdge
            switch coreGraphicsPoint {
                case let point where point.x < activationInterior.minX: edge = .minXEdge
                case let point where point.x > activationInterior.maxX: edge = .maxXEdge
                case let point where point.y < activationInterior.minY: edge = .minYEdge
                case let point where point.y > activationInterior.maxY: edge = .maxYEdge
                default: return nil
            }
            let prior = previous.flatMap { selection -> CGRect? in
                guard selection.displayID == workArea.id, selection.displayBounds == bounds, selection.activationInterior == activationInterior,
                    selection.arrangement.usableBounds == workArea.usableBounds
                else { return nil }
                return selection.region
            }
            let region = Self.region(at: coreGraphicsPoint, along: edge, in: bounds, continuing: prior)
            guard let arrangement = WindowArrangement.resolve(.snapRegion(region), in: workArea.usableBounds, currentFrame: currentFrame, constraint: constraint, padding: padding) else {
                return nil
            }
            return Self(arrangement: arrangement, displayID: workArea.id, displayBounds: bounds, activationInterior: activationInterior, region: region)
        }

        private static func region(at point: CGPoint, along edge: CGRectEdge, in bounds: CGRect, continuing previous: CGRect?) -> CGRect {
            let vertical = edge == .minXEdge || edge == .maxXEdge
            let (near, far, distance, length, depth): (CGRectEdge, CGRectEdge, CGFloat, CGFloat, CGFloat) =
                vertical
                ? (.minYEdge, .maxYEdge, point.y - bounds.minY, bounds.height, bounds.width)
                : (.minXEdge, .maxXEdge, point.x - bounds.minX, bounds.width, bounds.height)
            let fraction = distance / length
            let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
            let edgeHalf = unit.divided(atDistance: 0.5, from: edge).slice
            let nearCorner = edgeHalf.divided(atDistance: 0.5, from: near).slice
            let farCorner = edgeHalf.divided(atDistance: 0.5, from: far).slice
            let cornerWidth: CGFloat = 1 / 95
            if fraction < cornerWidth { return nearCorner }
            if fraction > 1 - cornerWidth { return farCorner }
            if edge == .minYEdge { return fraction < 0.2 || fraction > 0.8 ? edgeHalf : unit }
            if length < depth * 0.75 { return edgeHalf }

            let halfWidth: CGFloat = 6 / 95
            let nearHalf = unit.divided(atDistance: 0.5, from: near).slice
            let farHalf = unit.divided(atDistance: 0.5, from: far).slice
            if fraction < halfWidth { return nearHalf }
            if fraction > 1 - halfWidth { return farHalf }
            let third: CGFloat = 1 / 3
            let nearThird = unit.divided(atDistance: third, from: near)
            let farThird = unit.divided(atDistance: third, from: far)
            if fraction < third { return nearThird.slice }
            if fraction > 2 * third { return farThird.slice }
            guard let previous, previous != edgeHalf else { return edgeHalf }

            let centerThird = nearThird.remainder.intersection(farThird.remainder)
            let nearTwoThirds = farThird.remainder
            let farTwoThirds = nearThird.remainder
            return switch previous {
                case nearCorner: nearTwoThirds
                case farCorner: farTwoThirds
                case nearTwoThirds: fraction > 0.5 ? centerThird : nearTwoThirds
                case farTwoThirds: fraction < 0.5 ? centerThird : farTwoThirds
                case centerThird, nearHalf, farHalf, nearThird.slice, farThird.slice:
                    if fraction < 0.45 { nearTwoThirds } else if fraction > 0.55 { farTwoThirds } else { centerThird }
                default: edgeHalf
            }
        }
    }

    // --- [FRAMES]

    private enum Fit: Equatable, Sendable {
        case visible(in: CGRect)
        case snap(in: CGRect)
        case contained(in: CGRect)
    }

    private struct Target {
        let size: CGSize
        let anchor: CGPoint
        let alignment: CGPoint
        let resizes: (width: Bool, height: Bool)
        var cell: CGRect?
    }

    package let frame: CGRect
    package let usableBounds: CGRect
    private let fit: Fit
    private let anchor: CGPoint
    private let alignment: CGPoint

    package var normalizedFrame: CGRect? {
        DesktopGeometry.normalized(frame, in: usableBounds)
    }
}

extension WindowArrangement {
    // --- [RESOLUTION]

    package static func resolve(
        _ placement: Placement,
        in usableBounds: CGRect,
        currentFrame: CGRect? = nil,
        constraint: Constraint = .minimum(.zero),
        padding: Padding = .init(),
    ) -> Self? {
        guard isFrame(usableBounds), padding.gap.isFinite, padding.gap >= 0 else { return nil }
        let bounds = inset(usableBounds, minimum: padding.minimumEdges, maximum: padding.maximumEdges)
        guard isFrame(bounds) else { return nil }
        if case .minimum(let size) = constraint, !isNonnegative(size) { return nil }

        let current = currentFrame.flatMap { frame in isFrame(frame) ? frame : nil }
        guard let target = target(for: placement, in: bounds, current: current, constraint: constraint, gap: padding.gap) else { return nil }
        let size: CGSize
        switch constraint {
            case .fixed:
                guard let current else { return nil }
                size = current.size
            case .minimum(let minimum):
                size = CGSize(
                    width: target.resizes.width ? max(minimum.width, min(target.size.width, bounds.width)) : target.size.width,
                    height: target.resizes.height ? max(minimum.height, min(target.size.height, bounds.height)) : target.size.height,
                )
        }
        let fit: Fit =
            switch (placement, constraint, target.cell) {
                case (_, _, let cell?): .contained(in: cell)
                case (.snapRegion, .minimum, nil): .snap(in: bounds)
                case (_, _, nil): .visible(in: bounds)
            }
        guard let frame = Self.fit(size, at: target.anchor, alignment: target.alignment, within: fit) else { return nil }
        return Self(frame: frame, usableBounds: usableBounds, fit: fit, anchor: target.anchor, alignment: target.alignment)
    }

    package func frame(accepting size: CGSize) -> CGRect? {
        if size == frame.size { return frame }
        guard case .snap = fit else { return Self.fit(size, at: anchor, alignment: alignment, within: fit) }
        let growsHorizontally = size.width > frame.width
        let growsVertically = size.height > frame.height
        let snapAnchor = CGPoint(x: growsHorizontally ? anchor.x : frame.minX, y: growsVertically ? anchor.y : frame.minY)
        let snapAlignment = CGPoint(x: growsHorizontally ? alignment.x : 0, y: growsVertically ? alignment.y : 0)
        return Self.fit(size, at: snapAnchor, alignment: snapAlignment, within: fit)
    }

    private static func target(for placement: Placement, in bounds: CGRect, current: CGRect?, constraint: Constraint, gap: CGFloat) -> Target? {
        switch placement {
            case .region(let region), .snapRegion(let region):
                return regionTarget(region, in: bounds, constraint: constraint, gap: gap)
            case .sized(let size, let location, let alignment):
                let requested: CGSize? =
                    switch size {
                        case .points(let points): points
                        case .normalized(let fraction): CGSize(width: bounds.width * fraction.width, height: bounds.height * fraction.height)
                        case .current: current?.size
                    }
                let anchor: CGPoint? =
                    switch location {
                        case .global(let point): point
                        case .offset(let vector): CGPoint(x: bounds.minX + vector.dx, y: bounds.minY + vector.dy)
                        case .normalized(let fraction): point(at: fraction, in: bounds)
                        case .current(let fraction): current.map { frame in point(at: fraction, in: frame) }
                    }
                guard let requested, isNonnegative(requested), requested.width > 0, requested.height > 0, let anchor else { return nil }
                let resizes = if case .current = size { false } else { true }
                return Target(size: requested, anchor: anchor, alignment: alignment, resizes: (resizes, resizes))
            case .move(let delta):
                guard let current else { return nil }
                let anchor = CGPoint(x: current.minX + delta.dx, y: current.minY + delta.dy)
                return Target(size: current.size, anchor: anchor, alignment: .zero, resizes: (false, false))
            case .resize(let delta, let edges):
                guard let current, delta.isFinite, !edges.isEmpty else { return nil }
                let minimumX = edges.contains(.minXEdge)
                let maximumX = edges.contains(.maxXEdge)
                let minimumY = edges.contains(.minYEdge)
                let maximumY = edges.contains(.maxYEdge)
                let resizes = (width: minimumX || maximumX, height: minimumY || maximumY)
                let alignment = CGPoint(
                    x: Self.alignment(minimum: !minimumX, maximum: !maximumX),
                    y: Self.alignment(minimum: !minimumY, maximum: !maximumY),
                )
                let anchor = point(at: alignment, in: current)
                let width = current.width + (minimumX ? delta : 0) + (maximumX ? delta : 0)
                let height = current.height + (minimumY ? delta : 0) + (maximumY ? delta : 0)
                guard width.isFinite, height.isFinite else { return nil }
                let size = CGSize(
                    width: resizes.width ? min(width, span(at: anchor.x, alignment: alignment.x, within: bounds.minX...bounds.maxX)) : width,
                    height: resizes.height ? min(height, span(at: anchor.y, alignment: alignment.y, within: bounds.minY...bounds.maxY)) : height,
                )
                return Target(size: size, anchor: anchor, alignment: alignment, resizes: resizes)
            case .proportional(let workArea, let padding):
                guard let current, isFrame(workArea) else { return nil }
                let source = inset(workArea, minimum: padding.minimumEdges, maximum: padding.maximumEdges)
                guard isFrame(source), let fraction = DesktopGeometry.normalized(current, in: source) else { return nil }
                let size = CGSize(width: fraction.width * bounds.width, height: fraction.height * bounds.height)
                guard isNonnegative(size), size.width > 0, size.height > 0 else { return nil }
                let alignment = CGPoint(
                    x: Self.alignment(minimum: fraction.minX <= 0, maximum: fraction.maxX >= CGFloat(1).nextDown),
                    y: Self.alignment(minimum: fraction.minY <= 0, maximum: fraction.maxY >= CGFloat(1).nextDown),
                )
                let anchor = point(at: point(at: alignment, in: fraction), in: bounds)
                return Target(size: size, anchor: anchor, alignment: alignment, resizes: (true, true))
            case .fill(let obstacles):
                guard let current else { return nil }
                return fillTarget(around: current, in: bounds, avoiding: obstacles, constraint: constraint, gap: gap)
        }
    }

    private static func regionTarget(_ region: CGRect, in bounds: CGRect, constraint: Constraint, gap: CGFloat) -> Target? {
        guard isFrame(region) else { return nil }
        let clipped = region.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard isFrame(clipped) else { return nil }
        let touchesMinX = clipped.minX == 0
        let touchesMaxX = clipped.maxX >= CGFloat(1).nextDown
        let touchesMinY = clipped.minY == 0
        let touchesMaxY = clipped.maxY >= CGFloat(1).nextDown
        let minimum = point(at: CGPoint(x: clipped.minX, y: clipped.minY), in: bounds)
        let maximum = point(at: CGPoint(x: clipped.maxX, y: clipped.maxY), in: bounds)
        let projected = CGRect(origin: minimum, size: CGSize(width: maximum.x - minimum.x, height: maximum.y - minimum.y))
        guard isFrame(projected) else { return nil }
        if case .fixed = constraint {
            let center = CGPoint(x: 0.5, y: 0.5)
            return Target(size: projected.size, anchor: point(at: center, in: projected), alignment: center, resizes: (false, false))
        }
        let cell = inset(
            projected,
            minimum: CGVector(dx: touchesMinX ? 0 : gap / 2, dy: touchesMinY ? 0 : gap / 2),
            maximum: CGVector(dx: touchesMaxX ? 0 : gap / 2, dy: touchesMaxY ? 0 : gap / 2),
        )
        guard isFrame(cell) else { return nil }
        let alignment = CGPoint(
            x: Self.alignment(minimum: touchesMinX, maximum: touchesMaxX),
            y: Self.alignment(minimum: touchesMinY, maximum: touchesMaxY),
        )
        return Target(size: cell.size, anchor: point(at: alignment, in: cell), alignment: alignment, resizes: (true, true))
    }

    // --- [FILL]

    private static func fillTarget(around current: CGRect, in bounds: CGRect, avoiding obstacles: [CGRect], constraint: Constraint, gap: CGFloat) -> Target? {
        let seed = current.intersection(bounds)
        guard isFrame(seed) else { return nil }
        let (minimum, clearance) =
            switch constraint {
                case .fixed: (current.size, CGFloat.zero)
                case .minimum(let size): (size, gap / 2)
            }
        let blockers = obstacles.compactMap { obstacle -> CGRect? in
            guard isFrame(obstacle), !isFrame(obstacle.intersection(current)) else { return nil }
            let clipped = obstacle.intersection(bounds)
            guard isFrame(clipped) else { return nil }
            let left = max(bounds.minX, clipped.minX - clearance)
            let top = max(bounds.minY, clipped.minY - clearance)
            let right = min(bounds.maxX, clipped.maxX + clearance)
            let bottom = min(bounds.maxY, clipped.maxY + clearance)
            return CGRect(x: left, y: top, width: right - left, height: bottom - top)
        }.sorted { first, second in first.minX < second.minX }
        guard !blockers.contains(where: { blocker in isFrame(blocker.intersection(seed)) }) else { return nil }
        var leftEdges: Set<CGFloat> = [bounds.minX]
        for blocker in blockers {
            let edge = blocker.maxX
            if edge <= seed.minX { leftEdges.insert(edge) }
        }
        let candidates = leftEdges.lazy.compactMap { left in
            fillCell(from: left, around: seed, in: bounds, avoiding: blockers, minimum: minimum)
        }
        guard let cell = candidates.max(by: { first, second in fillRank(first, around: seed, in: bounds) < fillRank(second, around: seed, in: bounds) }) else { return nil }

        let alignment: CGPoint =
            switch constraint {
                case .fixed: CGPoint(x: 0.5, y: 0.5)
                case .minimum:
                    CGPoint(
                        x: Self.alignment(minimum: cell.minX == bounds.minX, maximum: cell.maxX == bounds.maxX),
                        y: Self.alignment(minimum: cell.minY == bounds.minY, maximum: cell.maxY == bounds.maxY),
                    )
            }
        return Target(size: cell.size, anchor: point(at: alignment, in: cell), alignment: alignment, resizes: (true, true), cell: cell)
    }

    private static func fillCell(from left: CGFloat, around seed: CGRect, in bounds: CGRect, avoiding blockers: [CGRect], minimum: CGSize) -> CGRect? {
        var nearY = bounds.minY
        var farY = bounds.maxY
        var best: CGRect?

        func consider(endingAt right: CGFloat) {
            let cell = CGRect(x: left, y: nearY, width: right - left, height: farY - nearY)
            guard isFrame(cell), cell.contains(seed), cell.width >= minimum.width, cell.height >= minimum.height else { return }
            if let best, !(fillRank(best, around: seed, in: bounds) < fillRank(cell, around: seed, in: bounds)) { return }
            best = cell
        }

        for blocker in blockers where blocker.maxX > left {
            if blocker.minX >= seed.maxX { consider(endingAt: blocker.minX) }
            switch blocker {
                case let frame where frame.maxY <= seed.minY: nearY = max(nearY, frame.maxY)
                case let frame where frame.minY >= seed.maxY: farY = min(farY, frame.minY)
                default: return best
            }
        }
        consider(endingAt: bounds.maxX)
        return best
    }

    private static func fillRank(_ cell: CGRect, around seed: CGRect, in bounds: CGRect) -> (CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat) {
        let boundsArea = bounds.width * bounds.height
        let area = boundsArea.isNormal ? cell.width * cell.height : (cell.width / bounds.width) * (cell.height / bounds.height)
        let displacement = hypot(cell.midX - seed.midX, cell.midY - seed.midY)
        return (area, -displacement, cell.width, -cell.minY, -cell.minX, cell.height)
    }

    // --- [GEOMETRY]

    private static func fit(_ size: CGSize, at anchor: CGPoint, alignment: CGPoint, within fit: Fit) -> CGRect? {
        let bounds: CGRect
        switch fit {
            case .visible(let area), .snap(let area): bounds = area
            case .contained(let area) where size == area.size: return area
            case .contained(let area) where size.width <= area.width && size.height <= area.height: bounds = area
            case .contained: return nil
        }
        let requestedX = anchor.x - size.width * alignment.x
        let requestedY = anchor.y - size.height * alignment.y
        let farX = bounds.maxX - size.width
        let farY = bounds.maxY - size.height
        guard requestedX.isFinite, requestedY.isFinite, farX.isFinite, farY.isFinite else { return nil }
        let frame = CGRect(
            x: min(max(requestedX, min(bounds.minX, farX)), max(bounds.minX, farX)),
            y: min(max(requestedY, min(bounds.minY, farY)), max(bounds.minY, farY)),
            width: size.width,
            height: size.height,
        )
        guard isFrame(frame) else { return nil }
        if case .contained = fit, !bounds.contains(frame) { return nil }
        return frame
    }

    private static func inset(_ frame: CGRect, minimum: CGVector, maximum: CGVector) -> CGRect {
        guard isNonnegative(CGSize(width: minimum.dx, height: minimum.dy)), isNonnegative(CGSize(width: maximum.dx, height: maximum.dy)) else { return .null }
        return CGRect(
            x: frame.minX + minimum.dx,
            y: frame.minY + minimum.dy,
            width: frame.width - minimum.dx - maximum.dx,
            height: frame.height - minimum.dy - maximum.dy,
        )
    }

    private static func point(at fraction: CGPoint, in frame: CGRect) -> CGPoint {
        CGPoint(x: frame.minX + frame.width * fraction.x, y: frame.minY + frame.height * fraction.y)
    }

    private static func alignment(minimum: Bool, maximum: Bool) -> CGFloat {
        switch (minimum, maximum) {
            case (true, false): 0
            case (false, true): 1
            case (true, true), (false, false): 0.5
        }
    }

    private static func span(at anchor: CGFloat, alignment: CGFloat, within bounds: ClosedRange<CGFloat>) -> CGFloat {
        let extent = bounds.upperBound - bounds.lowerBound
        guard bounds.contains(anchor) else { return extent }
        let towardMinimum = alignment > 0 ? (anchor - bounds.lowerBound) / alignment : extent
        let towardMaximum = alignment < 1 ? (bounds.upperBound - anchor) / (1 - alignment) : extent
        return min(towardMinimum, towardMaximum)
    }

    private static func isFrame(_ frame: CGRect) -> Bool {
        frame.size.width > 0 && frame.size.height > 0 && DesktopGeometry.isUsable(frame)
    }

    private static func isNonnegative(_ size: CGSize) -> Bool {
        size.width.isFinite && size.height.isFinite && size.width >= 0 && size.height >= 0
    }
}
