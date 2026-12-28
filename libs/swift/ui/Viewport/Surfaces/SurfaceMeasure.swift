public import Effects
internal import Foundation
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
internal import Rendering
public import ShadingLayout
public import SwiftUI
public import ViewportLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public enum SurfaceMeasure: Equatable, Sendable {
    case angle(from: SIMD3<Double>)
    case heading(around: SIMD3<Double>, from: SIMD3<Double>)
    case reflection(along: SIMD3<Double>)
    case height(along: SIMD3<Double>, from: SIMD3<Double>)
    case depth
    case hidden(behind: SurfacePicture.Points, by: Float = 0.005)
    case curvature(over: Double)
    case light(SurfaceLight)
}

@MemberwiseInit(.public) public struct SurfaceLight: Equatable, Sendable {
    @Init(label: "_") public var lamps: [metal_light]
    public var origin: SIMD3<Double> = .zero
    public var ground: SIMD3<Double>? = SIMD3(0, 0, 1)
    public var ambient: Float = 0
    public var aspect: Float = 1
}

@MemberwiseInit(.public) public struct SurfaceShade: Equatable, Sendable {
    @Init(label: "_") public var light: SurfaceLight
    public var levels: SIMD2<Float> = SIMD2(0.25, 1)
}

// --- [LIGHTS] --------------------------------------------------------------------------

extension SurfaceLight {
    public init(from suns: [(toward: SIMD3<Double>, weight: Float)], ground: SIMD3<Double>? = SIMD3(0, 0, 1), ambient: Float = 0, aspect: Float = 1, angularRadius: Angle = .radians(0.00465)) {
        let shone = Self.shining(suns)
        let whole: Float = shone.reduce(0) { sum, sun in sum + sun.weight }
        let radius = Float(angularRadius.radians)
        let height: Float = sin(radius)
        let covered: Float = .pi * height * height
        let lamps = shone.map { sun in
            var lamp = metal_light()
            (lamp.shape, lamp.angular_radius) = (metal_light_shape_distant, radius)
            (lamp.center, lamp.radiance) = (packed_float3(SIMD3<Float>(simd_normalize(sun.toward))), packed_float3(SIMD3<Float>(repeating: sun.weight / (whole * covered))))
            return lamp
        }
        self.init(lamps, ground: ground, ambient: ambient, aspect: aspect)
    }

    fileprivate static func shining(_ suns: [(toward: SIMD3<Double>, weight: Float)]) -> [(toward: SIMD3<Double>, weight: Float)] {
        suns.filter { sun in sun.weight > 0 && simd_length(sun.toward) > 0 }
    }

    fileprivate func placed(in camera: Camera) throws(RenderingError) -> [metal_light] {
        let offset = SIMD3<Float>(origin - camera.origin)
        try RenderingError.require(lamps.allSatisfy { lamp in offset == .zero || lamp.mask_count == 0 || lamp.shape == metal_light_shape_distant }, .parameters)
        return lamps.map { lamp in
            var placed = lamp
            let center = SIMD3(lamp.center.x, lamp.center.y, lamp.center.z)
            placed.center = lamp.shape == metal_light_shape_distant ? lamp.center : packed_float3(center + offset)
            return placed
        }
    }
}

extension SurfaceShade {
    public static func hill(_ suns: [(toward: SIMD3<Double>, weight: Float)], up: SIMD3<Double> = SIMD3(0, 0, 1), ambient: Float = 0.25, strength: Float = 1, aspect: Float = 0.25) -> Self {
        let lit: Float = 1 - min(max(ambient, 0), 1)
        let depth: Float = min(max(strength, 0), 1) * lit
        let (shone, risen) = (SurfaceLight.shining(suns), simd_normalize(up))
        let whole: Float = shone.reduce(0) { sum, sun in sum + sun.weight }
        let flat: Float = shone.reduce(0) { sum, sun in
            let facing: Double = simd_dot(simd_normalize(sun.toward), risen)
            return sum + sun.weight * Float(max(facing, 0))
        }
        let level: Float = whole > 0 ? 1 - depth + depth * flat / whole : 1
        return Self(SurfaceLight(from: suns, ground: up, ambient: 1e-6, aspect: aspect), levels: SIMD2(1 - depth, level))
    }
}

// --- [MEASURES] ------------------------------------------------------------------------

func direction(_ vector: SIMD3<Double>) throws(RenderingError) -> packed_float3 {
    let unit = simd_normalize(vector)
    try RenderingError.require(unit.x.isFinite && unit.y.isFinite && unit.z.isFinite, .parameters)
    return packed_float3(SIMD3<Float>(unit))
}

extension SurfaceMeasure {
    func plan(over surface: SurfacePicture, into values: any MTLTexture) throws(RenderingError) -> Pass.Plan {
        let view = try surface.camera.view(of: values)
        func read(
            _ reading: viewport_reading, against axis: SIMD3<Double> = SIMD3(0, 0, 1), north: SIMD3<Double>? = nil, origin: SIMD3<Double>? = nil, reach: Double = 0, tolerance: Float = 0,
            behind scene: SurfacePicture.Points? = nil
        ) throws(RenderingError) -> Pass.Plan {
            var record = viewport_measure.standard
            (record.camera, record.reading, record.axis, record.north) = (view, reading, try direction(axis), try north.map(direction) ?? .init())
            (record.origin, record.reach, record.tolerance) = (packed_float3(surface.camera.scene(origin ?? surface.camera.origin)), Float(reach), tolerance)
            return record.plan(over: surface, behind: scene, into: values)
        }
        func level(_ way: SIMD3<Double>, across axis: SIMD3<Double>) -> SIMD3<Double> { way - axis * simd_dot(way, axis) }
        return switch self {
        case .angle(let axis): try read(.angle, against: axis)
        case .heading(let axis, let north): try read(.heading, against: axis, north: level(north, across: simd_normalize(axis)))
        case .reflection(let axis): try read(.reflection, against: axis)
        case .height(let axis, let origin): try read(.height, against: axis, origin: origin)
        case .depth: try read(.depth)
        case .hidden(let scene, let tolerance): try read(.hidden, tolerance: tolerance, behind: scene)
        case .curvature(let reach): try read(.curvature, reach: reach)
        case .light(let light): try light.plan(over: surface, seen: view, into: values)
        }
    }
}

extension SurfaceLight {
    fileprivate func plan(over surface: SurfacePicture, seen view: shading_camera_view, into values: any MTLTexture) throws(RenderingError) -> Pass.Plan {
        var record = viewport_measure.standard
        (record.camera, record.reading, record.axis) = (view, .light, try ground.map(direction) ?? .init())
        (record.ambient, record.aspect, record.lamps) = (ambient, aspect, UInt32(clamping: lamps.count))
        return record.plan(over: surface, under: try placed(in: surface.camera), into: values)
    }
}

extension viewport_measure {
    fileprivate func plan(over surface: SurfacePicture, behind scene: SurfacePicture.Points? = nil, under lamps: [metal_light] = [], into values: any MTLTexture) -> Pass.Plan {
        let hiding = scene.map { scene in [SurfaceRole(scene.role == .depths ? viewport_measure_role.scene_depths : .scene): scene.texture] } ?? [:]
        return Pass.Plan(reading: surface.reading(hiding), writing: [SurfaceRole(viewport_measure_role.picture): .texture(values)], library: SurfacePicture.library) {
            request, storage, size, refusal in
            lamps.withUnsafeBufferPointer { lamps in
                unsafe withUnsafePointer(to: viewport_measuring(measure: self, lamps: lamps.baseAddress)) { measuring in unsafe viewport_measure_plan(measuring, request, storage, size, refusal) }
            }
        }
    }
}

// --- [SCALES] --------------------------------------------------------------------------

extension ColorScale {
    public static func reflectionLines(
        _ cycles: Float = 12, softness: Float = 0.12, dark: EffectColor = .light(SIMD4(0.08, 0.08, 0.08, 1)), light: EffectColor = .light(SIMD4(0.95, 0.95, 0.95, 1))
    ) -> Self {
        let turns: Float = min(max(cycles, 1), Float(field_rows_limit / 16))
        let fade: Float = min(max(softness, 0), 0.25)
        let last = Int(2 * turns)
        let stops = (-last...last).reversed().flatMap { edge -> [Stop] in
            let middle = Float(edge) / 2
            let sides: [(phase: Float, stripe: Int)] = [(middle + fade, edge), (middle - fade, edge - 1)]
            return sides.map { side in
                let height: Float = min(max(side.phase / turns, -1), 1)
                return Stop(share: acos(height) / .pi, color: side.stripe.isMultiple(of: 2) ? dark : light)
            }
        }
        return Self(scale: value_scale(from: 0, to: .pi), stops: stops, blend: .linear)
    }
}
