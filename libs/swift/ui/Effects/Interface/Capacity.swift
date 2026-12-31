internal import Algorithms
internal import Containers
internal import CoreGraphics
internal import EffectsLayout
internal import Encoding
internal import Foundation
internal import Rendering
internal import SwiftUI
internal import Synchronization
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

struct Capacity: Sendable {
    struct Key: Hashable, Sendable {
        let rows: Data
        let source: UInt32
        let size: CGSize
        let pixelSize: CGSize
        let samples: Int
        let isRound: Bool

        init(_ edge: LayerEdge, in frame: EffectFrame, isRound: Bool = false) {
            (rows, source, size) = (edge.rows().bytes, edge.source.rawValue, frame.bounds.size)
            (pixelSize, samples, self.isRound) = (frame.pixelSize, frame.budget.silhouetteSamples, isRound)
        }
    }

    struct Passage: Sendable {
        let arrivals: [Double]
        let volumes: [Double]

        func reached(holding share: Double) -> Double {
            let wanted = share * (volumes.last ?? 0)
            let first = volumes.partitioningIndex { volume in volume >= wanted }
            return arrivals.indices.contains(first) ? arrivals[first] : 1
        }
    }

    private struct Cell: Sendable {
        let place: SIMD2<Double>
        let amount: Double
    }

    private static let made = Mutex(BoundedCache<Key, Capacity>(costLimit: 1 << 25) { key, held in (cost: key.rows.count + held.cells.count * MemoryLayout<Cell>.stride, pinned: false) })

    private static let passed = Mutex(
        BoundedCache<ComputeEffectSession.Identity, Passage>(costLimit: 1 << 24) { _, held in (cost: 2 * held.arrivals.count * MemoryLayout<Double>.stride, pinned: false) })

    private let cells: [Cell]
    private let size: SIMD2<Double>

    private init(of edge: LayerEdge, by key: Key) throws(RenderingError) {
        let silhouette = edge.silhouette(over: key.size)
        let extent = silhouette.boundingRect
        func filled() throws(RenderingError) -> (cells: [Cell], size: SIMD2<Double>) {
            let widthInPixels = Double(extent.width / key.pixelSize.width)
            let heightInPixels = Double(extent.height / key.pixelSize.height)
            let scale = min(1, (Double(key.samples) / (widthInPixels * heightInPixels)).squareRoot())
            let width = min(key.samples, max(1, Int(exactly: (widthInPixels * scale).rounded()) ?? 1))
            let height = min(key.samples / width, max(1, Int(exactly: (heightInPixels * scale).rounded()) ?? 1))
            let cell = SIMD2(Double(extent.width) / Double(width), Double(extent.height) / Double(height))
            let origin = SIMD2(Double(extent.minX), Double(extent.minY)) + 0.5 * cell
            let rows = try Self.filled(silhouette, over: extent, width: width, height: height).chunks(ofCount: width)
            let samples = rows.enumerated().flatMap { down, row in
                let amounts = key.isRound ? Self.turned(row)[...] : row
                return amounts.enumerated().lazy.filter { amount in amount.element > 0 }.map { across, amount in Cell(place: origin + SIMD2(Double(across), Double(down)) * cell, amount: amount) }
            }
            return (samples, cell)
        }
        (cells, size) = try extent.isEmpty || extent.isInfinite ? ([], .zero) : filled()
    }

    static func measured(of edge: LayerEdge, in frame: EffectFrame, isRound: Bool = false) throws(RenderingError) -> Self {
        let key = Key(edge, in: frame, isRound: isRound)
        return try made.value(forKey: key) { () throws(RenderingError) in try Self(of: edge, by: key) }
    }

    static func passage(over edge: LayerEdge, in frame: EffectFrame, along course: some Hashable & Sendable, by order: (SIMD2<Double>) -> Double) throws(RenderingError) -> Passage {
        try passed.value(forKey: .init(Key(edge, in: frame), course)) { () throws(RenderingError) in
            let cells = try measured(of: edge, in: frame).cells.map { cell in (at: order(cell.place), amount: cell.amount) }.sorted { left, right in left.at < right.at }
            return Passage(arrivals: cells.map(\.at), volumes: Array(cells.reductions(0) { held, cell in held + cell.amount }.dropFirst()))
        }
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

    private static func filled(_ silhouette: Path, over extent: CGRect, width: Int, height: Int) throws(RenderingError) -> [Double] {
        let scale = CGSize(width: CGFloat(width) / extent.width, height: CGFloat(height) / extent.height)
        let made = unsafe CGContext(
            data: nil, width: width, height: height, bitsPerComponent: UInt8.bitWidth, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(alpha: .none))
        let context = try RenderingError.require(made, or: .refused(.init(.missing, at: "outline", stating: "Core Graphics gives no page of \(width) by \(height) to fill the outline on")))
        let bytes = try unsafe RenderingError.require(context.data, or: .unmet(.requiredInput))
        context.concatenate(CGAffineTransform(a: scale.width, b: 0, c: 0, d: -scale.height, tx: -extent.minX * scale.width, ty: CGFloat(height) + extent.minY * scale.height))
        context.setFillColor(gray: 1, alpha: 1)
        context.addPath(silhouette.cgPath)
        context.fillPath(using: .evenOdd)
        return withExtendedLifetime(context) { unsafe UnsafeRawBufferPointer(start: bytes, count: width * height).map { share in Double(share) / Double(UInt8.max) } }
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
