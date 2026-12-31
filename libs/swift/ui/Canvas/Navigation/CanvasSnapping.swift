internal import Algorithms
public import CoreGraphics
internal import Desktop
public import Interface
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum CanvasSnapping: Equatable, Sendable {
    case free
    case grid
    case spacing(CGFloat)

    func worldStep(in viewport: CanvasViewport, grid: CanvasGridPolicy) -> CGFloat? {
        switch self {
        case .free: nil
        case .grid: grid.worldStep(in: viewport)
        case .spacing(let spacing): spacing.isFinite && spacing > 0 ? spacing : nil
        }
    }
}

@MemberwiseInit(.public) public struct CanvasAlignmentGuide: Equatable, Hashable, Sendable {
    public let axis: Axis
    public let coordinate: CGFloat
    public let span: ClosedRange<CGFloat>

    func line(width: CGFloat) -> CGRect {
        let length: CGFloat = max(width, span.upperBound - span.lowerBound)
        let across: CGFloat = coordinate - width / 2
        return switch axis {
        case .vertical: CGRect(x: across, y: span.lowerBound, width: width, height: length)
        case .horizontal: CGRect(x: span.lowerBound, y: across, width: length, height: width)
        }
    }
}

@MemberwiseInit(.public) public struct CanvasAlignmentSnapResult: Equatable, Sendable {
    public let origin: CGPoint
    public var guides: [CanvasAlignmentGuide] = []
}

public struct CanvasAlignmentSnapping<ID: Hashable & Sendable>: Equatable, Sendable {
    public let index: SpatialIndex<ID>
    public let viewportTolerance: CGFloat

    public init(index: SpatialIndex<ID>, viewportTolerance: CGFloat = CanvasStyle.defaultAlignmentTolerance) {
        self.index = index
        self.viewportTolerance = viewportTolerance.isFinite && viewportTolerance >= 0 ? viewportTolerance : CanvasStyle.defaultAlignmentTolerance
    }

    public func snap(moving bounds: CGRect, excluding excluded: Set<ID>, in viewport: CanvasViewport, searchMargin: CGFloat = CanvasStyle.defaultAlignmentSearchMargin) -> CanvasAlignmentSnapResult {
        let worldTolerance = viewportTolerance / viewport.scale
        let margin = max(searchMargin.isFinite ? searchMargin : 0, worldTolerance)
        let search = bounds.isFiniteNonEmpty && worldTolerance.isFinite && worldTolerance > 0 ? bounds.insetBy(dx: -margin, dy: -margin) : nil
        return search.map { searchRect in
            let neighbors = index.entries(intersecting: searchRect).filter { !excluded.contains($0.id) }
            func closest(_ positions: @escaping (CGRect) -> [CGFloat]) -> (delta: CGFloat, reference: CGFloat, rect: CGRect)? {
                let moving = positions(bounds)
                let matches = neighbors.lazy.flatMap { entry in
                    let pairs = product(moving, positions(entry.bounds))
                    return pairs.lazy.map { source, target -> (delta: CGFloat, reference: CGFloat, rect: CGRect) in (target - source, target, entry.bounds) }
                }
                let eligible = matches.filter { abs($0.delta) <= worldTolerance }
                return eligible.min { lhs, rhs in abs(lhs.delta) < abs(rhs.delta) }
            }
            let bestX = closest { [$0.minX, $0.midX, $0.maxX] }
            let bestY = closest { [$0.minY, $0.midY, $0.maxY] }
            let dx = bestX?.delta ?? 0
            let dy = bestY?.delta ?? 0
            let snappedBounds = bounds.offsetBy(dx: dx, dy: dy)
            let verticalGuide = bestX.map { match in
                CanvasAlignmentGuide(axis: .vertical, coordinate: match.reference, span: min(snappedBounds.minY, match.rect.minY)...max(snappedBounds.maxY, match.rect.maxY))
            }
            let horizontalGuide = bestY.map { match in
                CanvasAlignmentGuide(axis: .horizontal, coordinate: match.reference, span: min(snappedBounds.minX, match.rect.minX)...max(snappedBounds.maxX, match.rect.maxX))
            }
            return CanvasAlignmentSnapResult(origin: snappedBounds.origin, guides: [verticalGuide, horizontalGuide].compactMap(\.self))
        } ?? CanvasAlignmentSnapResult(origin: bounds.origin)
    }
}

public struct CanvasPointSnapping<ID: Comparable & Hashable & Sendable>: Equatable, Sendable {
    private let targets: SpatialIndex<ID>
    private let movingID: ID
    private let viewportRadii: ClosedRange<CGFloat>
    private let switchingDistance: CGFloat

    public init?(
        targets: [ID: CGPoint], excluding movingID: ID, viewportRadii: ClosedRange<CGFloat> = CanvasStyle.defaultSnappingViewportRadii,
        switchingDistance: CGFloat = CanvasStyle.defaultSnappingSwitchingDistance
    ) {
        let points = targets.sorted { lhs, rhs in lhs.key < rhs.key }.lazy.map { (id: $0.key, point: $0.value) }
        self.init(targets: SpatialIndex(points: points), excluding: movingID, viewportRadii: viewportRadii, switchingDistance: switchingDistance)
    }

    public init?(
        targets: SpatialIndex<ID>, excluding movingID: ID, viewportRadii: ClosedRange<CGFloat> = CanvasStyle.defaultSnappingViewportRadii,
        switchingDistance: CGFloat = CanvasStyle.defaultSnappingSwitchingDistance
    ) {
        switch viewportRadii {
        case let radii where radii.lowerBound >= 0 && radii.upperBound.isFinite && switchingDistance.isFinite && switchingDistance >= 0:
            self.targets = targets
            self.movingID = movingID
            self.viewportRadii = radii
            self.switchingDistance = switchingDistance
        default: return nil
        }
    }

    func target(near point: CGPoint, in transform: CGAffineTransform, retaining lockedID: ID?, where admits: @escaping (ID) -> Bool = { _ in true }) -> [ID: CGPoint].Element? {
        let radius = viewportRadii.lowerBound
        let search = CGRect(origin: point, size: .zero).insetBy(dx: -radius, dy: -radius).applying(transform.inverted())
        let determinant = transform.a * transform.d - transform.b * transform.c
        let finiteSearch = determinant.isFinite && determinant != 0 && search.origin.isFinite && search.size.isFinite && search.maxX.isFinite && search.maxY.isFinite
        func candidate(_ id: ID, _ target: CGPoint) -> (id: ID, target: CGPoint, distance: CGFloat)? {
            let projected = target.applying(transform)
            let distance = hypot(projected.x - point.x, projected.y - point.y)
            return id != movingID && distance.isFinite ? (id, target, distance) : nil
        }
        let retained = lockedID.flatMap { id in targets.bounds(for: id).flatMap { candidate(id, $0.origin) } }.flatMap { entry in
            entry.distance <= viewportRadii.upperBound && admits(entry.id) ? entry : nil
        }
        let entries = finiteSearch ? targets.entries(intersecting: search) : targets.entries
        let captured = entries.lazy.compactMap { candidate($0.id, $0.bounds.origin) }.filter { entry in
            entry.distance <= radius && entry.id != lockedID && retained.map { entry.distance + switchingDistance < $0.distance } != false && admits(entry.id)
        }.min { lhs, rhs in (lhs.distance, lhs.id) < (rhs.distance, rhs.id) }
        return (captured ?? retained).map { entry in (entry.id, entry.target) }
    }
}
