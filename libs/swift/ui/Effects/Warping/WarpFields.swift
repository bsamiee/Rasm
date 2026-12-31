public import CoreGraphics
internal import Encoding
internal import Imaging
public import ImagingLayout
internal import Interface
internal import MemberwiseInit
public import Rendering
public import ShadingLayout
public import SwiftUI
internal import Vector
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

// --- [CENTERED]

extension Warp {
    @DefaultedCodable @MemberwiseInit(.public) public struct Radial: WarpStep {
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
        public var unrolling: imaging_warp_unrolling = .none
        public var feather: Angle = .degrees(12)

        public var edges: Edges { unrolling == .disc ? Edges(across: .periodic, down: .mirror, feather: feather.degrees / 360) : .mirrored }

        public func maps(in _: EffectFrame) -> [WarpMap] {
            let record = imaging_warp_polar(
                map: .init(), center: center.vector, held: held, radius: radius, turn: Float(turn.radians), falloff: falloff, arms: arms, arm_angle: Float(armAngle.radians), swell: swell,
                mirrors: mirrors, mirror_angle: Float(mirrorAngle.radians), zoom: zoom, power: power, spiral: spiral, repeat: repetition, unrolling: unrolling)
            return [WarpMap(record)]
        }
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Poles: WarpStep {
        public var poles: [imaging_warp_pole] = []
        public var share: Varying = 1

        public func maps(in _: EffectFrame) -> [WarpMap] { poles.isEmpty ? [] : [WarpMap(poles)] }
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Brush: WarpStep {
        public var strokes: [imaging_warp_stroke] = []
        public var mostTraced: Int = 20
        public var share: Varying = 1

        public func maps(in _: EffectFrame) -> [WarpMap] { strokes.isEmpty ? [] : [WarpMap(strokes)] }

        public func laid(after _: Warp, over textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> any WarpStep {
            switch strokes.count {
            case ...max(0, min(mostTraced, Int(imaging_warp_most_rows))): return self
            default:
                try RenderingError.require(count: strokes.count, within: 0...(1 << 16), at: "strokes")
                let picture = frame.pixels
                let shape = SIMD2<Float>(picture)
                let detail = min(shape.min(), exp2(log2(strokes.detail(over: picture)).rounded(.up)))
                let size = SIMD2<Int>((shape * detail / shape.min()).rounded(.up))
                let planes = try textures.session.resources(of: Self.self, for: .init(picture, size), in: graph) { allocator throws(RenderingError) in try StrokePlanes(size, from: allocator) }
                let offsets = FieldPicture.texture(try planes.laid(strokes, over: picture, into: &graph))
                return Laid(map: WarpMap(.picture(offsets), reading: .offsets, farthest: strokes.farthest(over: picture), sampling: .cubic, in: frame), share: share)
            }
        }
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Drag: WarpStep {
        public enum Mode: String, Codable, CaseIterable, Sendable {
            case push
            case pinch
            case twirl
        }

        public var center: UnitPoint = .center
        public var radius: EffectLength = 64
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
            let stroke = imaging_warp_stroke(
                center: frame.context.interaction.location(resting: center).vector, travel: mode == .push ? travel : .zero, radius: Float(max(Double(frame.pixelSpan), frame.points(radius))) / side,
                pressure: mode == .pinch ? -gain : 0, turn: mode == .twirl ? -Float(turn.radians) * gain : 0, falloff: Float(falloff), restored: 0, frozen: 0, resting: 0, reserved: 0)
            return [WarpMap(CollectionOfOne(stroke))]
        }
    }
}

// --- [WAVES]

extension Warp {
    @DefaultedCodable @MemberwiseInit(.public) public struct Waves: WarpStep {
        public var center: UnitPoint = .center
        public var share: Varying = 1
        public var profile: shading_wave_profile = .sine
        public var count: UInt32 = 3
        public var wavelength: ClosedRange<Float> = 0.12...0.25
        public var amplitude: ClosedRange<Float> = 0.5...1
        public var amount: SIMD2<Float> = SIMD2(repeating: 0.006)
        public var direction: Angle = .zero
        public var spread: Angle = .zero
        public var phase: Double = 0
        public var cyclesPerSecond: Double = 0.8
        public var decay: Float = 1.8
        public var turn: Angle = .zero
        public var radius: Float = 0.75
        public var seed: UInt32 = 0

        public var drivers: EffectDriver { share.drivers.union(cyclesPerSecond != 0 ? .clock : []) }

        public func maps(in frame: EffectFrame) -> [WarpMap] { count > 0 && wavelength.lowerBound > 0 ? [WarpMap(record(at: frame.context.time))] : [] }

        func record(at time: Double) -> imaging_warp_waves {
            imaging_warp_waves(
                map: .init(), center: center.vector, wavelength: SIMD2(wavelength.lowerBound, wavelength.upperBound), amplitude: SIMD2(amplitude.lowerBound, amplitude.upperBound), amount: amount,
                direction: Float(direction.radians), spread: Float(spread.radians), phase: Float((phase - time * cyclesPerSecond).truncatingRemainder(dividingBy: 1)), decay: decay,
                turn: Float(turn.radians), radius: radius, profile: profile, count: count, seed: shading_random_seed(seed: seed, stream: "wave-warp"))
        }
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Turbulence: WarpStep {
        public var share: Varying = 1
        public var amount: SIMD2<Float> = SIMD2(0.004, 0.0014)
        public var cell: CGSize = CGSize(width: 0.05, height: 0.022)
        public var noise: Noise = Noise(drift: CGSize(width: 0, height: 0.35), changesPerSecond: 0.35)
        public var seed: UInt32 = 0

        public var edges: Edges { .clamped }
        public var drivers: EffectDriver { share.drivers.union(noise.isMoving ? .clock : []) }

        public func maps(in frame: EffectFrame) -> [WarpMap] {
            let field = noise.layout(cell: cell, time: frame.context.time, seed: shading_random_seed(seed: seed, stream: "turbulence"))
            let record = imaging_warp_turbulence(map: .init(), noise: field, amount: amount, time: Float(frame.context.time))
            return [WarpMap(record)]
        }
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct EdgeCurl: WarpStep {
        public var band: Float = 0.18
        public var curl: EffectLength = 18
        public var pinch: Float = 0.015
        public var share: Varying = 1

        public func maps(in frame: EffectFrame) -> [WarpMap] {
            let record = imaging_warp_edges(map: .init(), band: band, curl: Float(frame.points(curl)) / frame.bounds.size.extent.min(), pinch: pinch)
            return [WarpMap(record)]
        }
    }
}

// --- [PLANES]

extension Warp {
    @DefaultedCodable @MemberwiseInit(.public) public struct Lattice: WarpStep {
        public enum Nodes: String, Codable, CaseIterable, Sendable {
            case landings
            case sources
        }

        public var points: [SIMD2<Float>] = []
        public var columns: Int = 2
        public var nodes: Nodes = .landings
        public var heights: [Float] = []
        public var border: Border = .open
        public var share: Varying = 1

        public static func resting(columns: Int, rows: Int) throws(RenderingError) -> Self {
            try RenderingError.require(none: refusal(columns: columns, rows: rows))
            let last = SIMD2(Float(columns - 1), Float(rows - 1))
            return Self(points: (0..<rows).flatMap { row in (0..<columns).map { column in SIMD2(Float(column), Float(row)) / last } }, columns: columns)
        }

        public static func sheet(through curves: [Path], drawnIn size: CGSize, columns: Int = 48) throws(RenderingError) -> Self {
            try RenderingError.require(none: refusal(columns: columns, rows: curves.count))
            try RenderingError.require(size.extent.min() > 0 && size.extent.max() < .infinity, .parameters)
            let rows = try curves.enumerated().map { row, curve throws(RenderingError) in
                let start = VectorSegment.contours(of: curve.cgPath).first?.first.flatMap { segment in segment.isFinite ? segment.endpoints.start : nil }
                let places = (0..<columns).compactMap { column -> SIMD2<Float>? in
                    let end = column == 0 ? nil : curve.trimmedPath(from: 0, to: Double(column) / Double(columns - 1)).currentPoint
                    return (end.map { place in SIMD2(Float(place.x), Float(place.y)) } ?? start).map { place in place / size.extent }
                }
                try RenderingError.require(places.count == columns, .unfit, at: "curves[\(row)]", stating: "A sheet passes through curves that go somewhere, and this one is empty")
                return places
            }
            return Self(points: Array(rows.joined()), columns: columns)
        }

        public func maps(in frame: EffectFrame) -> [WarpMap] {
            let rows = columns > 0 && points.count.isMultiple(of: columns) ? points.count / columns : 0
            return switch (nodes, Self.refusal(columns: columns, rows: rows)) {
            case _ where points.isEmpty: []
            case (_, let refusal?): [.refused(.refused(refusal), in: frame)]
            case (.landings, nil): landed(in: frame, rows: rows)
            case (.sources, nil): [WarpMap(.grid(points.map { point in SIMD4(lowHalf: point, highHalf: SIMD2(0, 1)) }, columns: columns), reading: .lattice, in: frame)]
            }
        }

        private static func refusal(columns: Int, rows: Int) -> RenderingError.Refusal? {
            let most = Int(imaging_warp_most_cells)
            return .count(columns, within: 2...(most + 1), at: "columns", of: "nodes along a row") ?? .count(rows, within: 2...(most + 1), at: "points", of: "whole rows")
                ?? .count((columns - 1) * (rows - 1), within: 1...most, at: "points", of: "cells")
        }

        private func landed(in frame: EffectFrame, rows: Int) -> [WarpMap] {
            let nodes = points.enumerated().map { index, point in SIMD4(lowHalf: point, highHalf: SIMD2(heights.indices.contains(index) ? heights[index] : 0, 1)) }
            let extent = frame.bounds.size.extent
            return nodes.withUnsafeBufferPointer { nodes in
                unsafe nodes.baseAddress.map { first in
                    var mesh = unsafe imaging_warp_mesh(nodes: first, columns: UInt32(columns), rows: UInt32(rows))
                    var plane = [SIMD4<Float>](repeating: .zero, count: columns * (2 * rows - 1))
                    let farthest = unsafe imaging_warp_mesh_plane(&mesh, &plane)
                    return [WarpMap(.grid(plane, columns: columns), reading: .landings, farthest: farthest * extent / extent.min(), in: frame)]
                } ?? []
            }
        }
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Displacement: WarpStep {
        @TaggedCodable(tag: "kind") public enum Source: Equatable, Sendable {
            case light
            case field(_ height: Following)
            case offsets(_ plane: WarpMap.Plane)
            case places(_ plane: WarpMap.Plane, isUpward: Bool = true)
        }

        public var source: Source = .field(.clouds(scale: 0.15))
        public var strength: EffectLength = 14
        public var axes: SIMD2<Float> = .one
        public var sampleRadius: CGFloat = 1
        public var border: Border = .open
        public var share: Varying = 1

        public var drivers: EffectDriver {
            switch source {
            case .light: share.drivers
            case .field(let followed): share.drivers.union(followed.field.drivers)
            case .offsets(let plane), .places(let plane, _): share.drivers.union(plane.drivers)
            }
        }
        public var authoredColors: [EffectColor] {
            switch source {
            case .light: share.authoredColors
            case .field(let followed): share.authoredColors + followed.authoredColors
            case .offsets(let plane), .places(let plane, _): share.authoredColors + plane.authoredColors
            }
        }

        public func maps(in frame: EffectFrame) -> [WarpMap] {
            let side = frame.bounds.size.extent.min()
            let texel = sampleRadius * frame.pixelSpan
            let amount = axes * Float(frame.points(strength))
            let rise = amount * Float(texel) / (side * side)
            let farthest = (simd_abs(amount) + 2 * Float(texel)) / side
            return switch source {
            case .places(let plane, let isUpward): [WarpMap(plane, reading: .places, gain: isUpward ? imaging_warp_gain_exchanged : .identity, in: frame)]
            case _ where amount == .zero: []
            case _ where !(simd_abs(amount).max() < .infinity): [.refused(.refused(.init(.unfit, at: "strength", stating: "A displacement moves a picture by a finite length")), in: frame)]
            case _ where !(texel.isNormal && texel > 0):
                [.refused(.refused(.init(.unfit, at: "sampleRadius", value: Double(sampleRadius), stating: "The radius a displacement samples is above 0")), in: frame)]
            case .light: [WarpMap(.light(texel: texel), reading: .slopes, gain: .moving(by: rise), farthest: farthest, in: frame)]
            case .field(let followed): [WarpMap(.field(followed, texel: texel), reading: .slopes, gain: .moving(by: rise), farthest: farthest, in: frame)]
            case .offsets(let plane): [WarpMap(plane, reading: .offsets, gain: .moving(by: amount / side), farthest: farthest, in: frame)]
            }
        }
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Motion: WarpStep {
        @TaggedCodable(tag: "kind") public enum Vectors: Equatable, Sendable {
            case picture(_ picture: FieldPicture)
            case grid(_ texels: [SIMD4<Float>], columns: Int)

            var plane: WarpMap.Plane {
                switch self {
                case .picture(let picture): .picture(picture)
                case .grid(let texels, let columns): .grid(texels, columns: columns)
                }
            }

            func rows(in frame: EffectFrame) throws(RenderingError) -> (texels: [SIMD4<Float>], columns: Int)? {
                switch self {
                case .picture(let picture): return try picture.holding(.data).rows(in: frame)
                case .grid(let texels, let columns):
                    try RenderingError.require(plane.isWhole, .unfit, at: "vectors", stating: "A grid of motion holds whole rows of its columns")
                    return (texels: texels, columns: columns)
                }
            }
        }

        public var vectors: Vectors
        public var field: shading_motion_field
        public var seconds: Double = 1.0 / 24
        public var farthest: EffectLength? = nil
        public var border: Border = .open
        public var share: Varying = 1

        public var drivers: EffectDriver { share.drivers.union(vectors.plane.drivers) }
        public var authoredColors: [EffectColor] { share.authoredColors + vectors.plane.authoredColors }

        public func maps(in frame: EffectFrame) -> [WarpMap] {
            let moves = seconds != 0 && field.span != 0
            let bound = farthest.map { length in SIMD2(repeating: Float(frame.points(length)) / frame.bounds.size.extent.min()) } ?? .zero
            func held(_ picture: FieldPicture) -> WarpMap { WarpMap(imaging_warp_motion(map: .init(), seconds: Float(seconds), plane: .init(handle: 0), field: field, farthest: bound), in: picture) }
            let samples = Result { () throws(RenderingError) in
                try RenderingError.require(Float(seconds).isFinite, .invalid, at: "seconds", stating: "Motion needs a finite interval")
                try RenderingError.require(field.span.isFinite, .invalid, at: "field.span", stating: "Motion vectors need a finite span")
                return try moves ? vectors.rows(in: frame) : nil
            }
            return switch (vectors, samples) {
            case (_, .success(let rows?)): [carried(rows.texels, columns: rows.columns, in: frame)]
            case (.picture(let picture), .success(nil)) where moves: [held(picture)]
            case (.picture(let picture), .failure(let error)): [held(picture).refused(by: error)]
            case (.grid(let texels, let columns), .failure(let error)): [WarpMap(.grid(texels, columns: columns), reading: .offsets, in: frame).refused(by: error)]
            case (_, .success(nil)): []
            }
        }

        private func carried(_ texels: [SIMD4<Float>], columns: Int, in frame: EffectFrame) -> WarpMap {
            let extent = frame.bounds.size.extent
            let rate = -Float(seconds) / (field.span * extent.min())
            let placed = field.laid(texels, columns: columns, over: extent) { way, trust in trust * rate * way }
            return WarpMap(.grid(placed, columns: columns), reading: .offsets, farthest: placed.reduce(.zero) { held, way in simd_max(held, simd_abs(way.lowHalf)) }, in: frame)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension shading_motion_field {
    func laid(_ texels: [SIMD4<Float>], columns: Int, over extent: SIMD2<Float>, _ taken: (_ way: SIMD2<Float>, _ trust: Float) -> SIMD2<Float>) -> [SIMD4<Float>] {
        let size = SIMD2(Float(columns), Float(texels.count / columns))
        let covered = size * shading_picture_fitted_scale(fit, extent, size)
        return texels.indices.map { index in
            let cell = SIMD2(Float(index % columns), Float(index / columns))
            let from: SIMD2<Float> = ((cell + 0.5) / size - 0.5) * covered + 0.5 * size
            let stored = from.min() >= 0 && from.x < size.x && from.y < size.y ? texels[Int(from.y) * columns + Int(from.x)] : .zero
            let moved: SIMD2<Float> = stored.x * across + stored.y * down
            let way = taken(moved * extent / covered, confident == 0 ? 1 : min(max(stored.z, 0), 1))
            return SIMD4(lowHalf: way.x.isFinite && way.y.isFinite ? way : .zero, highHalf: SIMD2(0, 1))
        }
    }
}

extension SurfaceEffect where Self == Warp.Radial {
    public static var twirl: Self { Self(turn: .degrees(60)) }
    public static var bulge: Self { Self(swell: 0.35) }
    public static var kaleidoscope: Self { Self(radius: 0, mirrors: 3, mirrorAngle: .degrees(90)) }
    public static var polar: Self { Self(radius: 0, unrolling: .disc) }
    public static var unrolled: Self { Self(radius: 0, unrolling: .strip) }
}

extension SurfaceEffect where Self == Warp.Turbulence {
    public static var underwater: Self { Self(amount: SIMD2(0.015, 0.01275), cell: CGSize(width: 0.23, height: 0.11), noise: Noise(drift: CGSize(width: 0, height: 0.045), changesPerSecond: 0.24)) }
    public static var oldGlass: Self { Self(amount: SIMD2(0.009, 0.00495), cell: CGSize(width: 0.038, height: 0.21), noise: Noise()) }
}
