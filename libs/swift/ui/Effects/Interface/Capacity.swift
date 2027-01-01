internal import Algorithms
internal import Containers
internal import CoreGraphics
internal import EffectsLayout
internal import Encoding
internal import Foundation
internal import Imaging
internal import Rendering
internal import SwiftUI
internal import Synchronization
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

struct Capacity: Sendable {
    private struct Key: Editable, Hashable, Sendable {
        let rows: Data
        let source: UInt32
        let size: CGSize
        let pixelSize: CGSize
        let samples: Int
        let depth: LiquidLevel.Depth
        var course: SIMD4<Double>?

        var cost: Int { MemoryLayout<Self>.stride + rows.count }
    }

    private struct Cell: Sendable {
        let place: SIMD2<Double>
        let amount: Double
    }

    private static let made = Mutex(
        BoundedCache<Key, (cells: [Cell], size: SIMD2<Double>)>(costLimit: 1 << 25) { key, held in (cost: key.cost + held.cells.count * MemoryLayout<Cell>.stride, pinned: false) })

    private static let passed = Mutex(
        BoundedCache<Key, [(at: Double, volume: Double)]>(costLimit: 1 << 24) { key, held in (cost: key.cost + held.count * MemoryLayout<(Double, Double)>.stride, pinned: false) })

    let edge: LayerEdge
    let rows: RecordRows
    private let key: Key

    init(_ outline: LayerOutline, in frame: EffectFrame, depth: LiquidLevel.Depth = .flat) {
        edge = outline.edge(in: frame)
        rows = edge.rows()
        key = Key(rows: rows.bytes, source: edge.source.rawValue, size: frame.bounds.size, pixelSize: frame.pixelSize, samples: frame.budget.silhouetteSamples, depth: depth)
    }

    private func measured() throws(RenderingError) -> (cells: [Cell], size: SIMD2<Double>) {
        try Self.made.value(forKey: key) { () throws(RenderingError) in
            let silhouette = edge.silhouette(over: key.size)
            let extent = silhouette.boundingRect
            return try extent.isEmpty || extent.isInfinite ? ([], .zero) : sampled(silhouette, over: extent)
        }
    }

    private func sampled(_ silhouette: Path, over extent: CGRect) throws(RenderingError) -> (cells: [Cell], size: SIMD2<Double>) {
        let widthInPixels = Double(extent.width / key.pixelSize.width)
        let heightInPixels = Double(extent.height / key.pixelSize.height)
        let scale = min(1, (Double(key.samples) / (widthInPixels * heightInPixels)).squareRoot())
        let width = min(key.samples, max(1, Int(exactly: (widthInPixels * scale).rounded()) ?? 1))
        let height = min(key.samples / width, max(1, Int(exactly: (heightInPixels * scale).rounded()) ?? 1))
        let cell = SIMD2(Double(extent.width) / Double(width), Double(extent.height) / Double(height))
        let origin = SIMD2(Double(extent.minX), Double(extent.minY)) + 0.5 * cell
        let space = try RenderingError.require(CGColorSpace(name: CGColorSpace.linearGray), or: .unavailable(.colorSpace(CGColorSpace.linearGray as String)))
        let context = try BitmapLayout(.byte, isGray: true, isOpaque: true).context(width: width, height: height, in: space)
        context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1 / cell.x, y: -1 / cell.y)
        context.translateBy(x: -extent.minX, y: -extent.minY)
        context.setFillColor(gray: 1, alpha: 1)
        context.addPath(silhouette.cgPath)
        context.fillPath(using: .evenOdd)
        let samples = try context.withBitmapBytes { bytes, stride in
            (0..<height).flatMap { down -> [Cell] in
                let start = down * stride
                func coverage(_ column: Int) -> Double { Double(bytes.load(fromByteOffset: start + column, as: UInt8.self)) / Double(UInt8.max) }
                let volumes = key.depth == .round ? Self.turned((0..<width).map(coverage)) : nil
                return (0..<width).compactMap { across in
                    let amount = volumes?[across] ?? coverage(across)
                    return amount > 0 ? Cell(place: origin + SIMD2(Double(across), Double(down)) * cell, amount: amount) : nil
                }
            }
        }
        return (samples, cell)
    }

    func reached(_ share: Double, along course: SIMD4<Double>, by order: (SIMD2<Double>) -> Double) throws(RenderingError) -> Double {
        let passage = try Self.passed.value(forKey: key.with { $0.course = course }) { () throws(RenderingError) in
            let cells = try measured().cells.map { cell in (at: order(cell.place), volume: cell.amount) }.sorted { left, right in left.at < right.at }
            return cells.reductions { held, cell in (cell.at, held.volume + cell.volume) }
        }
        let wanted = share * (passage.last?.volume ?? 0)
        let first = passage.partitioningIndex { cell in cell.volume >= wanted }
        return first < passage.endIndex ? passage[first].at : 1
    }

    func surface(holding share: Double, falling down: SIMD2<Double>) throws(RenderingError) -> effect_level_surface {
        let (cells, size) = try measured()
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
