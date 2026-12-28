public import CoreGraphics
internal import Foundation
internal import Imaging
internal import ImagingLayout
internal import MemberwiseInit
internal import Rendering
internal import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

// --- [HOMOGRAPHIES]

extension Warp {
    @MemberwiseInit(.public) public struct Affine: WarpStep {
        public var transform: CGAffineTransform = CGAffineTransform(a: 1.02, b: 0, c: 0, d: 1.02, tx: -0.01, ty: -0.01)
        public var share: Varying = 1

        public func maps(in frame: EffectFrame) -> [WarpMap] {
            let area = transform.a * transform.d - transform.b * transform.c
            let source = transform.inverted()
            let across = SIMD3(Float(source.a), Float(source.b), 0)
            let down = SIMD3(Float(source.c), Float(source.d), 0)
            return area.isNormal ? [WarpMap(unit: simd_float3x3(across, down, SIMD3(Float(source.tx), Float(source.ty), 1)), in: frame)] : []
        }
    }

    @MemberwiseInit(.public) public struct CornerPin: WarpStep {
        public var topLeft: UnitPoint = UnitPoint(x: 0.03, y: 0.02)
        public var topRight: UnitPoint = UnitPoint(x: 0.97, y: 0.02)
        public var bottomRight: UnitPoint = .bottomTrailing
        public var bottomLeft: UnitPoint = .bottomLeading
        public var inverse: Bool = false
        public var border: Border = .open
        public var share: Varying = 1

        public func maps(in frame: EffectFrame) -> [WarpMap] {
            let extent = frame.bounds.size.extent
            func corners(_ first: UnitPoint, _ second: UnitPoint, _ third: UnitPoint, _ fourth: UnitPoint) -> Warp_corners {
                Warp_corners(places: (first.vector * extent, second.vector * extent, third.vector * extent, fourth.vector * extent))
            }
            let pinned = corners(topLeft, topRight, bottomRight, bottomLeft)
            let whole = corners(.topLeading, .topTrailing, .bottomTrailing, .bottomLeading)
            let view = inverse ? warp_pinned(whole, pinned) : warp_pinned(pinned, whole)
            return view.fits != 0 ? [WarpMap(Warp_homography(map: .init(), matrix: view.matrix))] : []
        }
    }

    @MemberwiseInit(.public) public struct Tilt: WarpStep {
        public var across: CGFloat = 0
        public var down: CGFloat = 0.15
        public var zoom: CGFloat = 1
        public var share: Varying = 1

        public func maps(in frame: EffectFrame) -> [WarpMap] {
            let tilt = SIMD2(Float(across), Float(down))
            let near = Float(max(0.25, zoom))
            let gradient = tilt / max(1, (abs(tilt.x) + abs(tilt.y)) / 1.6) * near
            let origin = near - 0.5 * (gradient.x + gradient.y)
            let x = SIMD3<Float>(1 + 0.5 * gradient.x, 0.5 * gradient.x, gradient.x)
            let y = SIMD3<Float>(0.5 * gradient.y, 1 + 0.5 * gradient.y, gradient.y)
            let shift: Float = 0.5 * (origin - 1)
            return [WarpMap(unit: simd_float3x3(x, y, SIMD3(shift, shift, origin)), in: frame)]
        }
    }

    @MemberwiseInit(.public) public struct Shake: WarpStep {
        public var travel: SIMD2<Float> = SIMD2(repeating: 0.001)
        public var turn: Angle = .degrees(0.05)
        public var zoom: Float = 0
        public var sway: Float = 0.8
        public var tremor: Float = 5
        public var tremble: Float = 0.25
        public var coupling: Float = 0.5
        public var roughness: Float = 0.5
        public var octaves: UInt32 = 3
        public var seed: UInt32 = 0
        public var share: Varying = 1

        public var drivers: EffectDriver { sway != 0 || tremor != 0 ? .clock : [] }

        public func maps(in frame: EffectFrame) -> [WarpMap] {
            let record = Warp_shake(
                amplitude: travel, rotation: Float(turn.radians), zoom: zoom, sway: sway, tremor: tremor, tremble: min(max(0, tremble), 1), coupling: min(max(0, coupling), 1),
                roughness: min(max(0, roughness), 1), octaves: max(1, octaves), seed: seed)
            return [WarpMap(Warp_homography(map: .init(), matrix: warp_shake_at(record, frame.context.time, frame.bounds.size.extent)))]
        }
    }
}

// --- [LENSES]

extension Warp {
    public enum Projection: Equatable, Sendable {
        case rectilinear(fieldOfView: Angle = .degrees(60))
        case equirectangular
        case cylindrical(sweep: Angle = .degrees(180), height: Float = 0)
        case equidistant(sweep: Angle = .degrees(180))
        case equisolid(sweep: Angle = .degrees(180), fullTurn: Float = 2 * 10.5 / 12)
        case mirrorBall
        case stereographic(sweep: Angle = .degrees(180))
        case panini(field: Angle = .degrees(60), distance: Float = 1, compression: Float = 0)

        fileprivate var edges: Edges { self == .equirectangular ? Edges(across: .periodic, down: .clamp) : .mirrored }

        fileprivate func layout(extent: SIMD2<Float>) -> shading_camera_lens? {
            func lens(_ kind: shading_camera_projection, factor: Float = 0, sweep: Angle = .zero, panini: SIMD2<Float> = .zero, size: SIMD2<Float> = .zero) -> shading_camera_lens {
                shading_camera_lens(
                    kind: kind, width: UInt32(min(extent.x.rounded(.up), Float(UInt32.max).nextDown)), height: UInt32(min(extent.y.rounded(.up), Float(UInt32.max).nextDown)), center: .zero, size: size,
                    factor: factor, sweep: Float(sweep.radians), panini: panini, distortion: .init())
            }
            func spanning(_ angle: Angle, _ lens: shading_camera_lens, over side: KeyPath<shading_camera_lens, UInt32> = \.width) -> shading_camera_lens {
                shading_camera_spanning(lens, Float(angle.radians), Float(lens[keyPath: side]))
            }
            func equisolid(sweep: Angle, fullTurn: Float) -> shading_camera_lens {
                lens(.fisheye, factor: -0.5, sweep: sweep, size: sweep.radians > 0 ? 4 * extent / (extent.min() * fullTurn) : .zero)
            }
            func projected() -> shading_camera_lens {
                switch self {
                case .rectilinear(let fieldOfView): return spanning(fieldOfView, lens(.rectilinear))
                case .equirectangular: return lens(.equirectangular, size: SIMD2(2 * .pi, .pi))
                case .cylindrical(let sweep, let height):
                    var raised = spanning(sweep, lens(.cylindrical))
                    raised.center.y = height
                    return raised
                case .equidistant(let sweep): return spanning(sweep, lens(.fisheye, sweep: sweep), over: extent.x < extent.y ? \.width : \.height)
                case .equisolid(let sweep, let fullTurn): return equisolid(sweep: sweep, fullTurn: fullTurn)
                case .mirrorBall: return equisolid(sweep: .radians(2 * .pi), fullTurn: 1)
                case .stereographic(let sweep): return spanning(sweep, lens(.fisheye, factor: 0.5))
                case .panini(let field, let distance, let compression): return spanning(field, lens(.panini, panini: SIMD2(distance, compression)))
                }
            }
            let lens: shading_camera_lens? = extent.x.isFinite && extent.y.isFinite && extent.min() > 0 ? projected() : nil
            return lens.flatMap { lens in shading_camera_exists(lens) ? lens : nil }
        }
    }

    @MemberwiseInit(.public) public struct Panorama: WarpStep {
        public var output: Projection = .rectilinear()
        public var input: Projection = .rectilinear()
        public var heading: Angle = .degrees(5)
        public var elevation: Angle = .zero
        public var roll: Angle = .zero
        public var share: Varying = 1

        public var edges: Edges { input.edges }

        public func maps(in frame: EffectFrame) -> [WarpMap] {
            let extent = frame.bounds.size.extent
            let about = { (angle: Angle, axis: SIMD3<Float>) in simd_quatf(angle: Float(angle.radians), axis: axis) }
            let turn = about(roll, SIMD3(0, 0, 1)) * about(elevation, SIMD3(1, 0, 0)) * about(-heading, SIMD3(0, 1, 0))
            return switch (output.layout(extent: extent), input.layout(extent: extent)) {
            case (let shown?, let held?): [WarpMap(Warp_lens(map: .init(), output: shown, input: held, turn: turn.inverse.vector))]
            case (nil, _), (_, nil): []
            }
        }
    }

    @MemberwiseInit(.public) public struct Lens: WarpStep {
        public enum Direction: Equatable, Sendable {
            case distort
            case correct
        }

        public var k1: CGFloat = -0.18
        public var k2: CGFloat = 0.04
        public var p1: CGFloat = 0
        public var p2: CGFloat = 0
        public var k3: CGFloat = 0
        public var zoom: CGFloat = 1
        public var fit: CGFloat = 1
        public var direction: Direction = .distort
        public var share: Varying = 1

        public func maps(in frame: EffectFrame) -> [WarpMap] {
            let extent = frame.bounds.size.extent
            let lens = shading_camera_folding(shading_camera_distortion(k1: Float(k1), k2: Float(k2), p1: Float(p1), p2: Float(p2), k3: Float(k3), k4: 0, fold: 0))
            let window = window(of: lens, extent: extent)
            let radius = simd_length(extent) / 2
            func projection(center: SIMD2<Float>, scale: SIMD2<Float>, isBent: Bool) -> shading_camera_lens {
                shading_camera_lens(
                    kind: .rectilinear, width: UInt32(max(1, extent.x.rounded(.up))), height: UInt32(max(1, extent.y.rounded(.up))),
                    center: SIMD2(center.x, -center.y), size: extent / radius * scale, factor: 0, sweep: 0, panini: .zero, distortion: isBent ? lens : .init())
            }
            let shown = projection(center: window.center, scale: window.scale, isBent: direction == .correct)
            let held = projection(center: .zero, scale: .one, isBent: direction == .distort)
            return [WarpMap(Warp_lens(map: .init(), output: shown, input: held, turn: SIMD4(0, 0, 0, 1)))]
        }

        private func window(of lens: shading_camera_distortion, extent: SIMD2<Float>) -> (center: SIMD2<Float>, scale: SIMD2<Float>) {
            let zoom = Float(max(0.01, zoom))
            let fit = Float(min(max(0, fit), 1))
            let base: (center: SIMD2<Float>, scale: SIMD2<Float>) = (.zero, SIMD2(repeating: 1 / zoom))
            func fitted() -> (center: SIMD2<Float>, scale: SIMD2<Float>) {
                let aspect = extent / simd_length(extent)
                let steps = 32
                let offsets = (0...steps).map { 2 * Float($0) / Float(steps) - 1 }
                func map(_ point: SIMD2<Float>) -> SIMD2<Float>? {
                    let place = direction == .distort ? shading_camera_undistorted(lens, point) : shading_camera_distorted(lens, point)
                    return place.x.isFinite && place.y.isFinite ? place : nil
                }
                func edge(_ normal: SIMD2<Float>) -> Float? {
                    let tangent = SIMD2(normal.y, normal.x)
                    let samples = offsets.compactMap { offset in map((normal + offset * tangent) * aspect).map { simd_dot($0, normal) } }
                    return samples.count == offsets.count ? samples.min() : nil
                }
                switch (edge(SIMD2(-1, 0)), edge(SIMD2(1, 0)), edge(SIMD2(0, -1)), edge(SIMD2(0, 1))) {
                case (let left?, let right?, let top?, let bottom?) where left + right > 0 && top + bottom > 0:
                    let center = 0.5 * SIMD2(right - left, bottom - top)
                    let scale = min((left + right) / (2 * aspect.x), (top + bottom) / (2 * aspect.y))
                    let corners = [SIMD2(-aspect.x, -aspect.y), SIMD2(aspect.x, -aspect.y), SIMD2(aspect.x, aspect.y), SIMD2(-aspect.x, aspect.y)]
                    let usable = direction == .correct || corners.allSatisfy { corner in shading_camera_holds(lens, center + corner * scale) }
                    return scale.isFinite && usable ? (center * fit, SIMD2(repeating: (1 + (scale - 1) * fit) / zoom)) : base
                default: return base
                }
            }
            return fit > 0 && extent.x.isFinite && extent.y.isFinite && extent.x > 0 && extent.y > 0 ? fitted() : base
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WarpMap {
    internal init(unit matrix: simd_float3x3, in frame: EffectFrame) {
        let extent = frame.bounds.size.extent
        let layer = simd_float3x3(diagonal: SIMD3(extent, 1)) * matrix * simd_float3x3(diagonal: SIMD3(1 / extent, 1))
        self.init(Warp_homography(map: .init(), matrix: metal_packed_float4x4(layer)))
    }
}

extension SurfaceEffect where Self == Warp.CornerPin { public static var cornerPin: Self { Self() } }
extension SurfaceEffect where Self == Warp.Tilt { public static var tilt: Self { Self() } }
extension SurfaceEffect where Self == Warp.Shake { public static var cameraShake: Self { Self() } }
extension SurfaceEffect where Self == Warp.Panorama { public static var panorama: Self { Self() } }
extension SurfaceEffect where Self == Warp.Lens { public static var lensWarp: Self { Self() } }
