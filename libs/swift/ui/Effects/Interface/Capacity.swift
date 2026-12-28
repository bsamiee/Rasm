internal import Algorithms
internal import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal struct Capacity {
    struct Cell {
        let place: SIMD2<Double>
        let amount: Double
    }

    let cells: [Cell]
    let size: SIMD2<Double>
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Capacity {
    private static let side = 64

    internal init(of silhouette: Path, isRound: Bool = false) {
        let extent = silhouette.boundingRect
        let isDrawable = !extent.isEmpty && !extent.isInfinite
        let size = SIMD2(Double(extent.width), Double(extent.height)) / Double(Self.side)
        let rows = isDrawable ? Self.filled(silhouette, over: extent).chunks(ofCount: Self.side).map { row in isRound ? Self.turned(row) : Array(row) } : []
        let cells = rows.enumerated().flatMap { down, row in
            row.enumerated().lazy.filter { cell in cell.element > 0 }.map { across, amount in
                Cell(place: SIMD2(Double(extent.minX), Double(extent.minY)) + (SIMD2(Double(across), Double(down)) + 0.5) * size, amount: amount)
            }
        }
        self.init(cells: cells, size: size)
    }

    internal func reached(holding share: Double, by order: (SIMD2<Double>) -> Double) -> Double {
        let passed = cells.map { cell in (at: order(cell.place), amount: cell.amount) }.sorted { left, right in left.at < right.at }
        let volumes = passed.reductions(0) { held, cell in held + cell.amount }.dropFirst()
        let first = volumes.partitioningIndex { volume in volume >= share * (volumes.last ?? 0) } - 1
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

    private static func filled(_ silhouette: Path, over extent: CGRect) -> [Double] {
        let scale = CGSize(width: CGFloat(side) / extent.width, height: CGFloat(side) / extent.height)
        let context = unsafe CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(alpha: .none))
        context?.concatenate(CGAffineTransform(a: scale.width, b: 0, c: 0, d: -scale.height, tx: -extent.minX * scale.width, ty: CGFloat(side) + extent.minY * scale.height))
        context?.setFillColor(gray: 1, alpha: 1)
        context?.addPath(silhouette.cgPath)
        context?.fillPath(using: .evenOdd)
        return withExtendedLifetime(context) {
            let bytes = unsafe context?.data
            return unsafe UnsafeRawBufferPointer(start: bytes, count: bytes == nil ? 0 : side * side).map { share in Double(share) / 255 }
        }
    }
}

// --- [SILHOUETTES]

extension LayerEdge {
    internal func silhouette(over size: CGSize) -> Path {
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
