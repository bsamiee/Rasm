internal import Containers
public import CoreGraphics
internal import Encoding
internal import Imaging
public import ImagingLayout
internal import MemberwiseInit
internal import ParametersLayout
public import Rendering
internal import ShadingLayout
public import SwiftUI
internal import Synchronization
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

// --- [HOMOGRAPHIES]

extension Warp {
    @DefaultedCodable @MemberwiseInit(.public) public struct Affine: WarpStep {
        public var transform: CGAffineTransform = CGAffineTransform(a: 1.02, b: 0, c: 0, d: 1.02, tx: -0.01, ty: -0.01)
        public var share: Varying = 1

        public func maps(in frame: EffectFrame) -> [WarpMap] {
            let area = transform.a * transform.d - transform.b * transform.c
            let source = transform.inverted()
            let across = SIMD3(Float(source.a), Float(source.b), 0)
            let down = SIMD3(Float(source.c), Float(source.d), 0)
            let finite = [source.a, source.b, source.c, source.d, source.tx, source.ty].allSatisfy { value in Float(value).isFinite }
            return area.isNormal && finite
                ? [WarpMap(unit: simd_float3x3(across, down, SIMD3(Float(source.tx), Float(source.ty), 1)), in: frame)]
                : [.refused(.refused(.init(.unfit, at: "transform", value: Double(area), stating: "A transform needs a finite inverse to read the picture")), in: frame)]
        }
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct CornerPin: WarpStep {
        public var topLeft: UnitPoint = UnitPoint(x: 0.03, y: 0.02)
        public var topRight: UnitPoint = UnitPoint(x: 0.97, y: 0.02)
        public var bottomRight: UnitPoint = .bottomTrailing
        public var bottomLeft: UnitPoint = .bottomLeading
        public var inverse: Bool = false
        public var border: Border = .open
        public var share: Varying = 1

        public func maps(in frame: EffectFrame) -> [WarpMap] {
            let extent = frame.bounds.size.extent
            func corners(_ first: UnitPoint, _ second: UnitPoint, _ third: UnitPoint, _ fourth: UnitPoint) -> imaging_warp_corners {
                imaging_warp_corners(places: (first.vector * extent, second.vector * extent, third.vector * extent, fourth.vector * extent))
            }
            let pinned = corners(topLeft, topRight, bottomRight, bottomLeft)
            let whole = corners(.topLeading, .topTrailing, .bottomTrailing, .bottomLeading)
            let view = inverse ? imaging_warp_corners_pinned(whole, pinned) : imaging_warp_corners_pinned(pinned, whole)
            return view.fits != 0
                ? [WarpMap(imaging_warp_homography(map: .init(), matrix: view.matrix))]
                : [.refused(.refused(.init(.unfit, at: "topLeft", stating: "The four corners of a pin go around a shape that bends outward at each of them")), in: frame)]
        }
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Tilt: WarpStep {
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
            return Float(zoom).isFinite && gradient.x.isFinite && gradient.y.isFinite && origin.isFinite
                ? [WarpMap(unit: simd_float3x3(x, y, SIMD3(shift, shift, origin)), in: frame)]
                : [.refused(.refused(.init(.invalid, at: "tilt", stating: "Tilt needs finite slopes and zoom")), in: frame)]
        }
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Shake: WarpStep {
        @Init(label: "_") public var shake: imaging_warp_shake = .handheld
        public var share: Varying = 1

        public var drivers: EffectDriver { share.drivers.union(shake.sway != 0 || shake.tremor != 0 ? .clock : []) }

        public func maps(in frame: EffectFrame) -> [WarpMap] {
            [WarpMap(imaging_warp_homography(map: .init(), matrix: imaging_warp_shake_at(shake.held, frame.context.time, frame.bounds.size.extent)), refusals: shake.refusals)]
        }
    }
}

// --- [LENSES]

extension Warp {
    @TaggedCodable(tag: "kind") public enum Projection: Equatable, Sendable {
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
            func placed(
                _ lens: CameraLens, spanning angle: Angle? = nil, over side: KeyPath<shading_camera_lens, UInt32> = \.width, size: SIMD2<Float>? = nil, raised: Float = 0
            ) -> shading_camera_lens {
                var projection = lens.projection
                (projection.width, projection.height, projection.size) = (UInt32(extent.x.rounded(.up)), UInt32(extent.y.rounded(.up)), size ?? projection.size)
                var spanned = angle.map { angle in shading_camera_spanning(projection, Float(angle.radians), Float(projection[keyPath: side])) } ?? projection
                spanned.center.y = raised
                return spanned
            }
            func equisolid(sweep: Angle, fullTurn: Float) -> shading_camera_lens {
                placed(.fisheye(height: 1, factor: -0.5, sweep: sweep.radians), size: sweep.radians > 0 ? 4 * extent / (extent.min() * fullTurn) : .zero)
            }
            func projected() -> shading_camera_lens {
                switch self {
                case .rectilinear(let fieldOfView): placed(.perspective(height: 1), spanning: fieldOfView)
                case .equirectangular: placed(.panorama(), size: SIMD2(2 * .pi, .pi))
                case .cylindrical(let sweep, let height): placed(.cylindrical(height: 1), spanning: sweep, raised: height)
                case .equidistant(let sweep): placed(.fisheye(height: 1, sweep: sweep.radians), spanning: sweep, over: extent.x < extent.y ? \.width : \.height)
                case .equisolid(let sweep, let fullTurn): equisolid(sweep: sweep, fullTurn: fullTurn)
                case .mirrorBall: equisolid(sweep: .radians(2 * .pi), fullTurn: 1)
                case .stereographic(let sweep): placed(.fisheye(height: 1, factor: 0.5), spanning: sweep)
                case .panini(let field, let distance, let compression): placed(.panini(height: 1, distance: Double(distance), straightening: Double(compression)), spanning: field)
                }
            }
            let lens = extent.min() > 0 && extent.max() < Float(UInt32.max) ? projected() : nil
            return lens.flatMap { lens in shading_camera_exists(lens) ? lens : nil }
        }
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Panorama: WarpStep {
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
            func refused(_ place: String) -> [WarpMap] { [.refused(.refused(.init(.unfit, at: place, stating: "No lens spans the angles this projection states")), in: frame)] }
            return switch (output.layout(extent: extent), input.layout(extent: extent)) {
            case (let shown?, let held?): [WarpMap(imaging_warp_lens(map: .init(), output: shown, input: held, turn: turn.inverse.vector))]
            case (nil, _): refused("output")
            case (_, nil): refused("input")
            }
        }
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Lens: WarpStep {
        public enum Direction: String, Codable, Equatable, Sendable {
            case distort
            case correct
        }

        private struct Fit: Hashable {
            let lens: [CGFloat]
            let direction: Direction
            let extent: SIMD2<Float>
            let pixels: SIMD2<Int>
        }

        private static let fits = Mutex(BoundedCache<Fit, (center: SIMD2<Float>, scale: SIMD2<Float>)>(capacity: 64))

        public var k1: CGFloat = -0.18
        public var k2: CGFloat = 0.04
        public var p1: CGFloat = 0
        public var p2: CGFloat = 0
        public var k3: CGFloat = 0
        public var k4: CGFloat = 0
        public var zoom: CGFloat = 1
        public var fit: CGFloat = 1
        public var direction: Direction = .distort
        public var share: Varying = 1

        public func maps(in frame: EffectFrame) -> [WarpMap] {
            let extent = frame.bounds.size.extent
            let lens = shading_camera_folding(shading_camera_distortion(k1: Float(k1), k2: Float(k2), p1: Float(p1), p2: Float(p2), k3: Float(k3), k4: Float(k4), fold: 0))
            let key = Fit(lens: [k1, k2, p1, p2, k3, k4, zoom, fit], direction: direction, extent: extent, pixels: frame.pixels)
            let window = Self.fits.value(forKey: key) { window(of: lens, extent: extent, pixels: frame.pixels) }
            let radius = simd_length(extent) / 2
            func projection(center: SIMD2<Float>, scale: SIMD2<Float>, isBent: Bool) -> shading_camera_lens {
                shading_camera_lens(
                    kind: .rectilinear, width: UInt32(max(1, extent.x.rounded(.up))), height: UInt32(max(1, extent.y.rounded(.up))), center: SIMD2(center.x, -center.y), size: extent / radius * scale,
                    factor: 0, sweep: 0, panini: .zero, distortion: isBent ? lens : .init())
            }
            let shown = projection(center: window.center, scale: window.scale, isBent: direction == .correct)
            let held = projection(center: .zero, scale: .one, isBent: direction == .distort)
            return [WarpMap(imaging_warp_lens(map: .init(), output: shown, input: held, turn: SIMD4(0, 0, 0, 1)))]
        }

        private func window(of lens: shading_camera_distortion, extent: SIMD2<Float>, pixels: SIMD2<Int>) -> (center: SIMD2<Float>, scale: SIMD2<Float>) {
            let zoom = Float(max(0.01, zoom))
            let fit = Float(min(max(0, fit), 1))
            let base: (center: SIMD2<Float>, scale: SIMD2<Float>) = (.zero, SIMD2(repeating: 1 / zoom))
            func fitted() -> (center: SIMD2<Float>, scale: SIMD2<Float>) {
                let aspect = extent / simd_length(extent)
                func edge(_ normal: SIMD2<Float>) -> Float? {
                    let tangent = SIMD2(normal.y, normal.x)
                    let steps = max(1, normal.x == 0 ? pixels.x : pixels.y)
                    return (0...steps).reduce(Float?.some(.infinity)) { least, step in
                        least.flatMap { least in
                            let offset = 2 * Float(step) / Float(steps) - 1
                            let point = (normal + offset * tangent) * aspect
                            let place = direction == .distort ? shading_camera_undistorted(lens, point) : shading_camera_distorted(lens, point)
                            return place.x.isFinite && place.y.isFinite ? min(least, simd_dot(place, normal)) : nil
                        }
                    }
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
            return fit > 0 && shading_camera_bends(lens) && extent.x.isFinite && extent.y.isFinite && extent.x > 0 && extent.y > 0 ? fitted() : base
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WarpMap {
    init(unit matrix: simd_float3x3, in frame: EffectFrame) {
        let extent = frame.bounds.size.extent
        let layer = simd_float3x3(diagonal: SIMD3(extent, 1)) * matrix * simd_float3x3(diagonal: SIMD3(1 / extent, 1))
        self.init(imaging_warp_homography(map: .init(), matrix: packed_float4x4(layer)))
    }
}
