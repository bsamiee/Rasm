internal import Algorithms
public import CoreGraphics
internal import EffectsLayout
internal import Foundation
public import Interface
internal import MemberwiseInit
internal import Rendering
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct LiquidLevel: DrawnEffect {
    public enum Vessel: Equatable, Sendable {
        case outline(LayerOutline)
        case path(Path, drawnIn: CGSize? = nil)
    }

    public enum Depth: Equatable, Sendable {
        case flat
        case round
    }

    public var level: CGFloat
    public var vessel: Vessel = .outline(.rounded())
    public var depth: Depth = .flat
    public var tilt: Angle = .zero
    public var sway: Angle = .zero
    public var colors: [Color] = [.cyan, .blue]
    public var rim: Color = .white.opacity(0.55)
    public var rimWidth: EffectLength = 1
    public var amplitude: EffectLength = EffectLength(points: 1, share: 0.02)
    public var wavelength: EffectLength = .share(0.6)
    public var ripple: EffectLength = .share(0.36)
    public var gravity: Double = 900
    public var waveRate: SIMD2<Double>? = nil
    public var backWaveRate: SIMD2<Double>? = nil
    public var backWave: SIMD2<Float> = SIMD2(0.85, 0.42)
    public var phase: Double? = nil
    public var meniscus: EffectLength = 2
    public var noise: CGFloat = 0.16
    public var crest: CGFloat = 0.4
    public var seed: UInt32 = 0

    private var stirs: Bool { phase == nil && level > 0 && level < 1 && amplitude != .zero && (waveRate != .zero || (backWaveRate ?? .zero) != .zero) }

    public var drivers: EffectDriver {
        switch vessel {
        case .outline(let outline): outline.drivers.union(stirs ? .clock : [])
        case .path: stirs ? .clock : []
        }
    }
    public var authoredColors: Set<Color> { Set(colors).union([rim]) }

    public func draw(in frame: EffectFrame) -> EffectDraw { level > 0 && !colors.isEmpty ? filled(in: frame) : .unchanged }

    private func filled(in frame: EffectFrame) -> EffectDraw {
        let context = frame.context
        let (isStill, isIncreased) = (frame.budget.prefersTransitionCrossfade, context.contrast == .increased)
        let vessel = vessel.shape(in: frame)
        let (pixel, lean) = (Double(context.pixelLength), tilt.radians + (isStill ? 0 : sway.radians))
        let lengths = SIMD2(max(frame.points(wavelength), pixel), max(frame.points(ripple), pixel))
        let falling = (max(gravity, 0) / (2 * Double.pi * lengths)).squareRoot()
        let rates = waveRate ?? SIMD2(falling.x, -falling.y)
        let turned = { (rate: SIMD2<Double>) in
            let turns = rate * (phase ?? context.time)
            return SIMD2<Float>(turns - turns.rounded(.down))
        }
        let line = context.resolveLinearSRGB(rim)
        let palette = colors.map { color in
            let light = context.resolveRGBA(color)
            return SIMD4(light.x, light.y, light.z, context.reduceTransparency && light.w > 0 ? 1 : light.w)
        }
        var record = effect_level()
        record.surface = vessel.capacity(depth).surface(holding: Double(level.unitShare), falling: SIMD2(sin(lean), cos(lean)))
        record.rim = isIncreased && line.w > 0 ? SIMD4(line.x, line.y, line.z, 1) : line
        record.width = Float(max(frame.points(rimWidth), (isIncreased ? 2 : 1) * pixel))
        (record.lengths, record.phase) = (SIMD2<Float>(lengths), turned(rates))
        (record.back_phase, record.back) = (turned(backWaveRate ?? -0.72 * rates), backWave)
        (record.amplitude, record.meniscus) = (isStill ? 0 : Float(max(0, frame.points(amplitude))), Float(max(0, frame.points(meniscus))))
        (record.noise, record.crest, record.seed, record.colors) = (noise.nonnegative, crest.unitShare, seed, UInt32(palette.count))
        (record.sides, record.source, record.flow, record.regions) = (UInt32(vessel.sides.count), vessel.edge.source, Float(vessel.edge.flow), UInt32(vessel.edge.regions.count))
        return EffectDraw(InterfaceMark.level, record, payload: Data(elements: vessel.edge.regions) + Data(elements: vessel.sides), colors: palette, images: [vessel.edge.image])
    }
}

private struct VesselShape {
    let edge: LayerEdge
    let silhouette: Path
    var sides: [SIMD4<Float>] = []
}

private struct Capacity {
    struct Cell {
        let place: SIMD2<Double>
        let amount: Double
    }

    let cells: [Cell]
    let size: SIMD2<Double>
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MOTION]

extension LiquidLevel {
    public func lean(under acceleration: CGVector) -> Angle { .radians(atan2(-acceleration.dx, gravity - acceleration.dy)) }

    public func sloshing(in size: CGSize, damping: Double = 0.06) -> SecondOrderDynamics? {
        let wave = Double.pi / Double(size.width)
        return SecondOrderDynamics(frequency: (gravity * wave * tanh(wave * Double(level * size.height))).squareRoot() / (2 * .pi), damping: damping)
    }
}

// --- [VESSELS]

extension LiquidLevel.Vessel {
    fileprivate func shape(in frame: EffectFrame) -> VesselShape {
        switch self {
        case .outline(let outline):
            {
                let edge = outline.edge(in: frame)
                let drawn = edge.source == .regions ? edge.regions.map(\.silhouette) : [Path(CGRect(origin: .zero, size: frame.bounds.size))]
                return VesselShape(edge: edge, silhouette: drawn.dropFirst().reduce(drawn.first ?? Path()) { held, path in held.union(path) })
            }()
        case .path(let path, let drawnSize):
            {
                let size = frame.bounds.size
                let fitted = drawnSize.map { drawn in path.applying(CGAffineTransform(scaleX: size.width / drawn.width, y: size.height / drawn.height)) } ?? path
                return VesselShape(edge: LayerEdge(source: .regions), silhouette: fitted, sides: fitted.sides(within: frame.context.pixelLength / 4))
            }()
        }
    }
}

extension VesselShape {
    private static let side = 64

    fileprivate func capacity(_ depth: LiquidLevel.Depth) -> Capacity {
        let extent = silhouette.boundingRect
        let isDrawable = !extent.isEmpty && !extent.isInfinite
        let size = SIMD2(Double(extent.width), Double(extent.height)) / Double(Self.side)
        let rows = isDrawable ? filled(over: extent).chunks(ofCount: Self.side).map { row in depth == .round ? Self.turned(row) : Array(row) } : []
        let cells = rows.enumerated().flatMap { down, row in
            row.enumerated().lazy.filter { cell in cell.element > 0 }.map { across, amount in
                Capacity.Cell(place: SIMD2(Double(extent.minX), Double(extent.minY)) + (SIMD2(Double(across), Double(down)) + 0.5) * size, amount: amount)
            }
        }
        return Capacity(cells: cells, size: size)
    }

    private static func turned(_ row: some Collection<Double>) -> [Double] {
        row.chunked { left, right in (left > 0) == (right > 0) }.flatMap { run in
            let radius = run.reduce(0, +) / 2
            let middle = 1 - (run.first ?? 0) + radius
            let passed = { (edge: Int) in
                let place = min(max(Double(edge) - middle, -radius), radius)
                return place * (radius * radius - place * place).squareRoot() + radius * radius * asin(place / radius)
            }
            return radius > 0 ? (0..<run.count).map { cell in passed(cell + 1) - passed(cell) } : Array(run)
        }
    }

    private func filled(over extent: CGRect) -> [Double] {
        let side = Self.side
        let scale = CGSize(width: CGFloat(side) / extent.width, height: CGFloat(side) / extent.height)
        let context = unsafe CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(alpha: .none))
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

extension Capacity {
    private static let steps = 1 << 14

    fileprivate func surface(holding share: Double, falling down: SIMD2<Double>) -> effect_level_surface {
        let across = SIMD2(down.y, -down.x)
        let (reach, breadth) = (simd_dot(abs(down), size) / 2, simd_dot(abs(across), size) / 2)
        let fallen = cells.map { cell in simd_dot(cell.place, down) }
        return fallen.minAndMax().map { ends in
            let (top, foot) = (ends.min - reach, ends.max + reach)
            let volume = { (height: Double) in
                zip(cells, fallen).reduce(0) { held, cell in held + cell.0.amount * min(max((cell.1 + reach - height) / (2 * reach), 0), 1) }
            }
            let place = { (step: Int) in top + (foot - top) * Double(step) / Double(Self.steps) }
            let wanted = share * volume(top)
            let height = place((0..<Self.steps).partitioningIndex { step in volume(place(step)) <= wanted })
            let met = zip(cells, fallen).lazy.filter { cell in abs(cell.1 - height) <= reach }.map { cell in simd_dot(cell.0.place, across) }.minAndMax()
            let walls = met.map { walls in SIMD2(walls.min - breadth, walls.max + breadth) } ?? .zero
            return effect_level_surface(down: SIMD2<Float>(down), height: Float(height), top: Float(top), foot: Float(foot), ends: SIMD2<Float>(walls))
        } ?? effect_level_surface()
    }
}

extension Path {
    fileprivate func sides(within tolerance: CGFloat) -> [SIMD4<Float>] {
        let drawings = sequence(first: tolerance) { held in 2 * held }.prefix(16).lazy.map { held in
            VectorSegment.contours(of: cgPath.flattened(threshold: held), closingOpenSubpaths: true).flatMap { contour in contour.compactMap(\.side) }
        }
        return drawings.first { sides in sides.count <= Int(effect_level_most_sides) } ?? []
    }
}

extension VectorSegment {
    fileprivate var side: SIMD4<Float>? {
        switch self {
        case .line(let start, let end): SIMD4(lowHalf: start, highHalf: end)
        case .quadratic, .cubic: nil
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
                cornerRadii: RectangleCornerRadii(topLeading: corners.x, bottomLeading: corners.z, bottomTrailing: corners.w, topTrailing: corners.y), style: smoothness > 0.5 ? .continuous : .circular)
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
