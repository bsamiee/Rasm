internal import Algorithms
internal import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

struct Capacity {
    private let cells: [(place: SIMD2<Double>, amount: Double)]
    private let size: SIMD2<Double>

    init(of edge: LayerEdge, in frame: EffectFrame, isRound: Bool = false) {
        let silhouette = edge.silhouette(over: frame.bounds.size)
        let bounds = silhouette.boundingRect
        let drawable = bounds.isEmpty || bounds.isInfinite ? nil : bounds
        (cells, size) =
            drawable.map { extent in
                let budget = frame.budget.silhouetteSamples
                let scale = min(1 / Double(frame.context.pixelLength), (Double(budget) / Double(extent.width * extent.height)).squareRoot())
                let width = min(budget, max(1, Int(exactly: (Double(extent.width) * scale).rounded()) ?? 1))
                let height = min(budget / width, max(1, Int(exactly: (Double(extent.height) * scale).rounded()) ?? 1))
                let cellSize = SIMD2(Double(extent.width) / Double(width), Double(extent.height) / Double(height))
                let origin = SIMD2(Double(extent.minX), Double(extent.minY)) + 0.5 * cellSize
                let rows = Self.filled(silhouette, over: extent, width: width, height: height).chunks(ofCount: width)
                let samples = rows.enumerated().flatMap { down, row in
                    let amounts = isRound ? Self.turned(row)[...] : row
                    return amounts.enumerated().lazy.filter { cell in cell.element > 0 }.map { across, amount in (place: origin + SIMD2(Double(across), Double(down)) * cellSize, amount: amount) }
                }
                return (samples, cellSize)
            } ?? ([], .zero)
    }

    func surface(holding share: Double, falling down: SIMD2<Double>) -> effect_level_surface {
        let across = SIMD2(down.y, -down.x)
        let (reach, breadth) = (simd_dot(abs(down), size) / 2, simd_dot(abs(across), size) / 2)
        let fallen = cells.map { cell in simd_dot(cell.place, down) }
        return fallen.minAndMax().map { ends in
            let (top, foot) = (ends.min - reach, ends.max + reach)
            func filled(_ cell: Double, above height: Double) -> Double { min(max((cell + reach - height) / (2 * reach), 0), 1) }
            let volume = { (height: Double) -> Double in zip(cells, fallen).reduce(0) { held, cell in held + cell.0.amount * filled(cell.1, above: height) } }
            let steps = max(1, Int(exactly: ((foot - top) * Double(UInt8.max) / (2 * reach)).rounded(.up)) ?? 1)
            let place = { (step: Int) in top + (foot - top) * Double(step) / Double(steps) }
            let wanted = share * volume(top)
            let height = place((0..<steps).partitioningIndex { step in volume(place(step)) <= wanted })
            let met = zip(cells, fallen).lazy.filter { cell in abs(cell.1 - height) <= reach }.map { cell in simd_dot(cell.0.place, across) }.minAndMax()
            let walls = met.map { walls in SIMD2(walls.min - breadth, walls.max + breadth) } ?? .zero
            return effect_level_surface(down: SIMD2<Float>(down), height: Float(height), top: Float(top), foot: Float(foot), ends: SIMD2<Float>(walls))
        } ?? effect_level_surface()
    }

    func reached(holding share: Double, by order: (SIMD2<Double>) -> Double) -> Double {
        let passed = cells.map { cell in (at: order(cell.place), amount: cell.amount) }.sorted { left, right in left.at < right.at }
        let volumes = passed.reductions(0) { held, cell in held + cell.amount }.dropFirst()
        let wanted = share * (volumes.last ?? 0)
        let first = volumes.partitioningIndex { volume in volume >= wanted } - 1
        return passed.indices.contains(first) ? passed[first].at : 1
    }

    private static func turned(_ row: some Collection<Double>) -> [Double] {
        row.chunked { left, right in (left > 0) == (right > 0) }.flatMap { run in
            let whole: Double = run.reduce(0) { held, share in held + share }
            let radius = whole / 2
            let middle = 1 - (run.first ?? 0) + radius
            let passed = { (edge: Int) in
                let place = min(max(Double(edge) - middle, -radius), radius)
                return place * (radius * radius - place * place).squareRoot() + radius * radius * asin(place / radius)
            }
            return radius > 0 ? (0..<run.count).map { cell in passed(cell + 1) - passed(cell) } : Array(run)
        }
    }

    private static func filled(_ silhouette: Path, over extent: CGRect, width: Int, height: Int) -> [Double] {
        let scale = CGSize(width: CGFloat(width) / extent.width, height: CGFloat(height) / extent.height)
        let context = unsafe CGContext(
            data: nil, width: width, height: height, bitsPerComponent: UInt8.bitWidth, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(alpha: .none))
        context?.concatenate(CGAffineTransform(a: scale.width, b: 0, c: 0, d: -scale.height, tx: -extent.minX * scale.width, ty: CGFloat(height) + extent.minY * scale.height))
        context?.setFillColor(gray: 1, alpha: 1)
        context?.addPath(silhouette.cgPath)
        context?.fillPath(using: .evenOdd)
        return withExtendedLifetime(context) {
            let bytes = unsafe context?.data
            return unsafe UnsafeRawBufferPointer(start: bytes, count: bytes == nil ? 0 : width * height).map { share in Double(share) / Double(UInt8.max) }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LayerEdge {
    fileprivate func silhouette(over size: CGSize) -> Path {
        let drawn = source == .regions ? regions.map { region in region.sides > 0 ? walled(by: region) : region.silhouette } : [Path(CGRect(origin: .zero, size: size))]
        return drawn.dropFirst().reduce(drawn.first ?? Path()) { held, path in held.union(path) }
    }

    private func walled(by region: effect_layer_region) -> Path {
        let rows = sides.dropFirst(Int(region.first_side)).prefix(Int(region.sides))
        return Path { path in
            zip(rows.prefix(1) + rows, rows).forEach { from, to in
                let (start, end) = (SIMD2<Double>(from.corner), SIMD2<Double>(to.corner))
                let chord = end - start
                let bend = (start + end) / 2 + SIMD2(chord.y, -chord.x) * Double(from.bulge)
                let place = CGPoint(x: end.x, y: end.y)
                to.opens > 0 ? path.move(to: place) : path.addQuadCurve(to: place, control: CGPoint(x: bend.x, y: bend.y))
            }
        }
    }
}

extension effect_layer_region {
    fileprivate var silhouette: Path {
        let frame = CGRect(x: CGFloat(rectangle.x), y: CGFloat(rectangle.y), width: CGFloat(rectangle.z), height: CGFloat(rectangle.w))
        let rounded = { (share: CGFloat) in
            let corners = SIMD4<Double>(radii) * Double(share)
            return Path(
                roundedRect: frame.insetBy(dx: (1 - share) / 2 * frame.width, dy: (1 - share) / 2 * frame.height),
                cornerRadii: RectangleCornerRadii(topLeading: corners.x, bottomLeading: corners.z, bottomTrailing: corners.w, topTrailing: corners.y), style: smoothness > 0.5 ? .continuous : .circular
            )
        }
        let whole = hole > 0 ? rounded(1).subtracting(rounded(CGFloat(hole))) : rounded(1)
        return arc.y > 0 && arc.y < 1 ? whole.intersection(sector(of: frame)) : whole
    }

    private func sector(of frame: CGRect) -> Path {
        let (middle, half) = (Double(arc.x) * 360 - 90, Double(arc.y) * 180)
        return Path { path in
            path.move(to: CGPoint(x: frame.midX, y: frame.midY))
            path.addArc(center: CGPoint(x: frame.midX, y: frame.midY), radius: frame.width + frame.height, startAngle: .degrees(middle - half), endAngle: .degrees(middle + half), clockwise: false)
            path.closeSubpath()
        }
    }
}
