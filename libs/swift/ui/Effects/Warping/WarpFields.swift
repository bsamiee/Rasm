public import CoreGraphics
internal import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import Rendering
public import ShadingLayout
public import SwiftUI
internal import Vector
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

// --- [CENTERED]

extension Warp {
    @MemberwiseInit(.public) public struct Radial: WarpStep {
        public static let twirl = Self(turn: .degrees(60))
        public static let bulge = Self(swell: 0.35)
        public static let kaleidoscope = Self(radius: 0, mirrors: 3, mirrorAngle: .degrees(90))
        public static let wound = Self(radius: 0, unrolling: .disc)
        public static let unrolled = Self(radius: 0, unrolling: .strip)

        public var center: UnitPoint = .center
        public var share: Varying = 1
        public var radius: Float = 0.5
        public var turn: Angle = .zero
        public var falloff: Float = 1
        public var arms: Int32 = 0
        public var armAngle: Angle = .zero
        public var swell: Float = 0
        public var held: SIMD2<Float> = .zero
        public var mirrors: UInt32 = 0
        public var mirrorAngle: Angle = .zero
        public var zoom: Float = 0
        public var power: Float = 0
        public var spiral: Float = 0
        public var repetition: Float = 0
        public var unrolling: warp_unrolling = .none
        public var feather: Angle = .degrees(12)

        public var edges: Edges { unrolling == .disc ? Edges(across: .periodic, down: .mirror, feather: feather.degrees / 360) : .mirrored }

        public func maps(in frame: EffectFrame) -> [WarpMap] {
            let record = Warp_polar(
                map: .init(), center: center.vector, held: held, radius: max(0, radius), turn: Float(turn.radians), falloff: max(0, falloff), arms: max(0, arms), arm_angle: Float(armAngle.radians),
                swell: min(max(-1, swell), 1), mirrors: mirrors, mirror_angle: Float(mirrorAngle.radians), zoom: zoom, power: power, spiral: spiral, repeat: max(0, repetition), unrolling: unrolling)
            return [WarpMap(record)]
        }
    }

    @MemberwiseInit(.public) public struct Poles: WarpStep {
        public var poles: [Warp_pole] = []
        public var share: Varying = 1

        public func maps(in frame: EffectFrame) -> [WarpMap] { poles.isEmpty ? [] : [WarpMap(poles)] }

        public static func == (lhs: Self, rhs: Self) -> Bool { lhs.share == rhs.share && lhs.poles.elementsEqual(rhs.poles, by: identical) }
    }

    @MemberwiseInit(.public) public struct Brush: WarpStep {
        private struct Laid: WarpStep {
            let offsets: any MTLTexture
            let share: Varying

            func maps(in frame: EffectFrame) -> [WarpMap] { [WarpMap(.texture(offsets), reading: .offsets, sampling: .cubic, in: frame)] }

            static func == (lhs: Self, rhs: Self) -> Bool { lhs.offsets === rhs.offsets && lhs.share == rhs.share }
        }

        private static let mostTraced = 20

        public var strokes: [Warp_stroke] = []
        public var share: Varying = 1

        public func maps(in frame: EffectFrame) -> [WarpMap] { strokes.isEmpty ? [] : [WarpMap(strokes)] }

        public func laid(over source: any MTLTexture, session: ComputeEffectSession, into graph: inout PassGraph) throws(RenderingError) -> any WarpStep {
            switch strokes.count {
            case ...Self.mostTraced: return self
            default:
                let picture = SIMD2(source.width, source.height)
                let shape = SIMD2<Float>(picture)
                let detail = min(shape.min(), exp2(log2(strokes.detail(over: picture)).rounded(.up)))
                let size = SIMD2<Int>((shape * detail / shape.min()).rounded(.up))
                let planes = try session.resources(of: Self.self, for: (size.x, size.y), in: graph) { allocator throws(RenderingError) in try StrokePlanes(size, from: allocator) }
                return Laid(offsets: try planes.laid(strokes, over: picture, into: &graph), share: share)
            }
        }

        public static func == (lhs: Self, rhs: Self) -> Bool { lhs.share == rhs.share && lhs.strokes.elementsEqual(rhs.strokes, by: identical) }
    }

    @MemberwiseInit(.public) public struct Drag: WarpStep {
        public enum Mode: CaseIterable, Sendable {
            case push
            case pinch
            case twirl
        }

        public var center: UnitPoint = .center
        public var radius: CGFloat = 64
        public var strength: CGFloat = 0.85
        public var mode: Mode = .push
        public var falloff: CGFloat = 2
        public var pressure: CGFloat = 0.03
        public var turn: Angle = .degrees(27)

        public var drivers: EffectDriver { .drag }

        public func maps(in frame: EffectFrame) -> [WarpMap] {
            let side = frame.bounds.size.extent.min()
            let velocity = frame.context.interaction.velocity
            let gain = Float(strength)
            let travel = SIMD2(Float(velocity.dx), Float(velocity.dy)) * (Float(pressure) * gain / side)
            let stroke = Warp_stroke(
                center: frame.context.interaction.location(resting: center).vector, travel: mode == .push ? travel : .zero, radius: Float(max(frame.context.pixelLength, radius)) / side,
                pressure: mode == .pinch ? -gain : 0, turn: mode == .twirl ? -Float(turn.radians) * gain : 0, falloff: Float(max(1, falloff)), restored: 0, frozen: 0, resting: 0, reserved: 0)
            return [WarpMap(CollectionOfOne(stroke))]
        }
    }
}

// --- [WAVES]

extension Warp {
    @MemberwiseInit(.public) public struct Waves: WarpStep {
        public static let counts: ClosedRange<UInt32> = 1...UInt32(warp_most_rows)

        public var center: UnitPoint = .center
        public var share: Varying = 1
        public var profile: metal_wave_profile_code = .sine
        public var count: UInt32 = 3
        public var wavelength: ClosedRange<Float> = 0.12...0.25
        public var amplitude: ClosedRange<Float> = 0.5...1
        public var amount: SIMD2<Float> = SIMD2(repeating: 0.006)
        public var direction: Angle = .zero
        public var spread: Angle = .zero
        public var phase: Double = 0
        public var rate: Double = 0.8
        public var decay: Float = 1.8
        public var turn: Angle = .zero
        public var radius: Float = 0.75
        public var seed: Int32 = 0

        public var drivers: EffectDriver { rate != 0 ? .clock : [] }

        internal func record(at time: Double) -> Warp_waves {
            Warp_waves(
                map: .init(), center: center.vector, wavelength: SIMD2(wavelength.lowerBound, wavelength.upperBound), amplitude: SIMD2(amplitude.lowerBound, amplitude.upperBound), amount: amount,
                direction: Float(direction.radians), spread: Float(spread.radians), phase: Float(phase - time * rate), decay: max(0, decay), turn: Float(turn.radians), radius: max(0, radius),
                profile: profile, count: min(count, Self.counts.upperBound), seed: metal_seed_parameters(seed: seed, stream: "wave-warp"))
        }

        public func maps(in frame: EffectFrame) -> [WarpMap] {
            Self.counts.lowerBound <= count && wavelength.lowerBound > 0 ? [WarpMap(record(at: frame.context.time))] : []
        }
    }

    @MemberwiseInit(.public) public struct Turbulence: WarpStep {
        public static let heat = Self()
        public static let underwater = Self(amount: SIMD2(0.015, 0.01275), cell: CGSize(width: 0.23, height: 0.11), rise: 0.045, evolution: 0.24)
        public static let oldGlass = Self(amount: SIMD2(0.009, 0.00495), cell: CGSize(width: 0.038, height: 0.21), rise: 0, evolution: 0)

        public var share: Varying = 1
        public var amount: SIMD2<Float> = SIMD2(0.004, 0.0014)
        public var cell: CGSize = CGSize(width: 0.05, height: 0.022)
        public var rise: CGFloat = 0.35
        public var evolution: CGFloat = 0.35
        public var noise: Noise = Noise()
        public var seed: Int32 = 0

        public var edges: Edges { .clamped }
        public var drivers: EffectDriver { rise != 0 || evolution != 0 || noise.drift != .zero || noise.evolution != 0 ? .clock : [] }

        public func maps(in frame: EffectFrame) -> [WarpMap] {
            let record = Warp_turbulence(
                map: .init(), noise: noise.layout(cell: cell, rise: rise, evolution: evolution, time: frame.context.time, seed: metal_seed_parameters(seed: seed, stream: "turbulence")), amount: amount)
            return [WarpMap(record)]
        }
    }

    @MemberwiseInit(.public) public struct EdgeCurl: WarpStep {
        public var band: Float = 0.18
        public var curl: CGFloat = 18
        public var pinch: Float = 0.015
        public var share: Varying = 1

        public func maps(in frame: EffectFrame) -> [WarpMap] {
            let record = Warp_edges(map: .init(), band: min(max(band, .leastNormalMagnitude), 0.5), curl: Float(curl) / frame.bounds.size.extent.min(), pinch: pinch)
            return [WarpMap(record)]
        }
    }
}

// --- [PLANES]

extension Warp {
    @MemberwiseInit(.public) public struct Lattice: WarpStep {
        public enum Nodes: CaseIterable, Sendable {
            case landings
            case sources
        }

        public var points: [SIMD2<Float>] = []
        public var columns: Int = 2
        public var nodes: Nodes = .landings
        public var heights: [Float] = []
        public var border: Border = .open
        public var share: Varying = 1

        public static func resting(columns: Int, rows: Int) -> Self {
            let last = SIMD2(Float(max(2, columns) - 1), Float(max(2, rows) - 1))
            return Self(points: (0..<max(2, rows)).flatMap { row in (0..<max(2, columns)).map { column in SIMD2(Float(column), Float(row)) / last } }, columns: max(2, columns))
        }

        public static func sheet(through curves: [Path], drawnIn size: CGSize, columns: Int = 48) -> Self {
            let last = max(2, columns) - 1
            let points = curves.flatMap { curve in
                let start = VectorSegment.contours(of: curve.cgPath).first?.first?.quadratics(within: 1).first?.p0
                return (0...last).compactMap { column -> SIMD2<Float>? in
                    let end = column == 0 ? nil : curve.trimmedPath(from: 0, to: Double(column) / Double(last)).currentPoint
                    return (end.map { place in SIMD2(Float(place.x), Float(place.y)) } ?? start).map { place in place / size.extent }
                }
            }
            return Self(points: points, columns: last + 1)
        }

        private func landed(in frame: EffectFrame) -> WarpMap {
            let rows = points.count / columns
            let nodes = points.enumerated().map { index, point in SIMD4(point, SIMD2(heights.indices.contains(index) ? heights[index] : 0, 1)) }
            let (texels, farthest) = nodes.withUnsafeBufferPointer { nodes -> ([SIMD4<Float>], SIMD2<Float>) in
                var mesh = unsafe Warp_mesh(nodes: nodes.baseAddress!, columns: UInt32(columns), rows: UInt32(rows))
                let count = columns * (2 * rows - 1)
                let plane = unsafe [SIMD4<Float>](unsafeUninitializedCapacity: count) { texels, written in
                    unsafe imaging_warp_mesh_plane(&mesh, texels.baseAddress!)
                    written = count
                }
                return unsafe (plane, imaging_warp_mesh_farthest(&mesh))
            }
            let extent = frame.bounds.size.extent
            return WarpMap(.grid(texels, columns: columns), reading: .landings, farthest: farthest * extent / extent.min(), in: frame)
        }

        public func maps(in frame: EffectFrame) -> [WarpMap] {
            switch nodes {
            case _ where columns < 2 || points.count < 2 * columns || points.count % columns != 0 || points.count > Int(warp_most_cells): []
            case .landings: [landed(in: frame)]
            case .sources: [WarpMap(.grid(points.map { point in SIMD4(point, SIMD2(0, 1)) }, columns: columns), reading: .lattice, in: frame)]
            }
        }
    }

    @MemberwiseInit(.public) public struct Displacement: WarpStep {
        public enum Source: Equatable, Sendable {
            case light
            case field(Following)
            case offsets(WarpMap.Plane)
            case places(WarpMap.Plane, isUpward: Bool = true)
        }

        public var source: Source = .field(.clouds(scale: 0.15))
        public var strength: CGFloat = 14
        public var axes: SIMD2<Float> = .one
        public var sampleRadius: CGFloat = 1
        public var border: Border = .open
        public var share: Varying = 1

        public var drivers: EffectDriver {
            switch source {
            case .field(let followed), .offsets(.field(let followed, _)): Varying(1, follows: followed).drivers
            case .light, .offsets, .places: []
            }
        }

        public func maps(in frame: EffectFrame) -> [WarpMap] {
            let side = frame.bounds.size.extent.min()
            let texel = sampleRadius * frame.context.pixelLength
            let amount = axes * Float(strength)
            let rise = amount * Float(texel) / (side * side)
            let farthest = (simd_abs(amount) + 2 * Float(texel)) / side
            func gain(_ ways: SIMD2<Float>) -> metal_packed_float4x4 { .init(rows: (SIMD4(ways.x, 0, 0, 0), SIMD4(0, ways.y, 0, 0), .zero, SIMD4(0, 0, 0, 1))) }
            return switch source {
            case .places(let plane, let isUpward): plane.isWhole ? [WarpMap(plane, reading: .places, gain: isUpward ? warp_gain_exchanged : .identity, in: frame)] : []
            case _ where !texel.isNormal || texel <= 0 || amount == .zero || !amount.x.isFinite || !amount.y.isFinite: []
            case .light: [WarpMap(.light(texel: texel), reading: .slopes, gain: gain(rise), farthest: farthest, in: frame)]
            case .field(let followed): [WarpMap(.field(followed, texel: texel), reading: .slopes, gain: gain(rise), farthest: farthest, in: frame)]
            case .offsets(let plane): plane.isWhole ? [WarpMap(plane, reading: .offsets, gain: gain(amount / side), farthest: farthest, in: frame)] : []
            }
        }
    }

    @MemberwiseInit(.public) public struct Motion: WarpStep {
        public enum Vectors: Equatable, Sendable {
            case texture(any MTLTexture)
            case grid([SIMD4<Float>], columns: Int)

            internal var isWhole: Bool {
                switch self {
                case .texture: true
                case .grid(let texels, let columns): columns > 0 && !texels.isEmpty && texels.count % columns == 0
                }
            }

            public static func == (lhs: Self, rhs: Self) -> Bool {
                switch (lhs, rhs) {
                case (.texture(let left), .texture(let right)): left === right
                case (.grid(let left, let across), .grid(let right, let columns)): across == columns && left == right
                case (.texture, _), (.grid, _): false
                }
            }
        }

        public var vectors: Vectors
        public var field: motion_field
        public var seconds: Double = 1.0 / 24
        public var farthest: EffectLength? = nil
        public var border: Border = .open
        public var share: Varying = 1

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.vectors == rhs.vectors && identical(lhs.field, rhs.field) && (lhs.seconds, lhs.farthest) == (rhs.seconds, rhs.farthest) && (lhs.border, lhs.share) == (rhs.border, rhs.share)
        }

        private func carried(_ texels: [SIMD4<Float>], columns: Int, in frame: EffectFrame) -> WarpMap {
            let extent = frame.bounds.size.extent
            let rate = -Float(seconds) / (field.span * extent.min())
            let placed = field.laid(texels, columns: columns, over: extent) { way, trust in trust * rate * way }
            return WarpMap(.grid(placed, columns: columns), reading: .offsets, farthest: placed.reduce(.zero) { held, way in simd_max(held, simd_abs(way.lowHalf)) }, in: frame)
        }

        public func maps(in frame: EffectFrame) -> [WarpMap] {
            let bound = farthest.map { length in SIMD2(repeating: Float(frame.points(length)) / frame.bounds.size.extent.min()) } ?? .zero
            return switch vectors {
            case _ where seconds == 0 || !seconds.isFinite || field.span == 0: []
            case .texture(let texture): [WarpMap(Warp_motion(map: .init(), seconds: Float(seconds), plane: .init(handle: 0), field: field, farthest: bound), in: texture)]
            case .grid(let texels, let columns): vectors.isWhole ? [carried(texels, columns: columns, in: frame)] : []
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension motion_field {
    internal func laid(_ texels: [SIMD4<Float>], columns: Int, over extent: SIMD2<Float>, _ taken: (_ way: SIMD2<Float>, _ trust: Float) -> SIMD2<Float>) -> [SIMD4<Float>] {
        let size = SIMD2(Float(columns), Float(texels.count / columns))
        let widths = extent / size
        let scale: SIMD2<Float> =
            switch fit {
            case .stretched: .one
            case .contained: widths / widths.min()
            case .covering: widths / widths.max()
            }
        let covered: SIMD2<Float> = size * scale
        return texels.indices.map { index in
            let cell = SIMD2(Float(index % columns), Float(index / columns))
            let from: SIMD2<Float> = ((cell + 0.5) / size - 0.5) * covered + 0.5 * size
            let stored = from.min() >= 0 && from.x < size.x && from.y < size.y ? texels[Int(from.y) * columns + Int(from.x)] : .zero
            let moved: SIMD2<Float> = stored.x * across + stored.y * down
            let way = taken(moved * extent / covered, confident == 0 ? 1 : min(max(stored.z, 0), 1))
            return SIMD4(way.x.isFinite && way.y.isFinite ? way : .zero, SIMD2(0, 1))
        }
    }
}

extension SurfaceEffect where Self == Warp.Radial {
    public static var twirl: Self { .twirl }
    public static var bulge: Self { .bulge }
    public static var kaleidoscope: Self { .kaleidoscope }
    public static var polar: Self { .wound }
}
extension SurfaceEffect where Self == Warp.Drag { public static var drag: Self { Self() } }
extension SurfaceEffect where Self == Warp.Waves { public static var waves: Self { Self() } }
extension SurfaceEffect where Self == Warp.Turbulence {
    public static var heatVibration: Self { .heat }
    public static var underwater: Self { .underwater }
    public static var oldGlass: Self { .oldGlass }
}
extension SurfaceEffect where Self == Warp.EdgeCurl { public static var edgeCurl: Self { Self() } }
extension SurfaceEffect where Self == Warp.Displacement { public static var displacement: Self { Self() } }
