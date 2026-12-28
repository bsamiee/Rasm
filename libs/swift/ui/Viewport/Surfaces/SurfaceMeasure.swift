internal import Effects
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
internal import Rendering
public import ShadingLayout
internal import ViewportLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public enum SurfaceMeasure: Equatable, Sendable {
    case angle(from: SIMD3<Double>)
    case heading(around: SIMD3<Double>, from: SIMD3<Double>)
    case reflection(along: SIMD3<Double>)
    case height(along: SIMD3<Double>, from: SIMD3<Double>)
    case depth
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

extension metal_light: Equatable { public static func == (lhs: Self, rhs: Self) -> Bool { unsafe identical(lhs, rhs) } }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceMeasure {
    func pass(over faces: SurfacePicture.Faces, from camera: Camera, into target: any MTLTexture) throws(RenderingError) -> Pass {
        switch self {
        case .angle(let axis): try Self.read(.angle, against: axis, over: faces, from: camera, into: target)
        case .heading(let axis, let north): try Self.read(.heading, against: axis, north: north, over: faces, from: camera, into: target)
        case .reflection(let axis): try Self.read(.reflection, against: axis, over: faces, from: camera, into: target)
        case .height(let axis, let origin): try Self.read(.height, against: axis, origin: origin, over: faces, from: camera, into: target)
        case .depth: try Self.read(.depth, over: faces, from: camera, into: target)
        case .curvature(let reach): try Self.read(.curvature, reach: reach, over: faces, from: camera, into: target)
        case .light(let light): try light.pass(over: faces, from: camera, into: target)
        }
    }

    private static func read(
        _ reading: viewport_reading, against axis: SIMD3<Double> = SIMD3(0, 0, 1), north: SIMD3<Double>? = nil, origin: SIMD3<Double>? = nil, reach: Double = 0, over faces: SurfacePicture.Faces,
        from camera: Camera, into target: any MTLTexture
    ) throws(RenderingError) -> Pass {
        let up = simd_normalize(axis)
        let start = north.map { north in simd_normalize(north - up * simd_dot(north, up)) } ?? .zero
        try RenderingError.require([up, start].allSatisfy { direction in direction.x.isFinite && direction.y.isFinite && direction.z.isFinite }, .parameters)
        var record = viewport_measure.standard
        (record.camera, record.reading, record.reach) = (try camera.view(of: target), reading, Float(reach))
        (record.axis, record.north) = (packed_float3(SIMD3<Float>(up)), packed_float3(SIMD3<Float>(start)))
        record.origin = packed_float3(camera.scene(origin ?? camera.origin))
        return record.pass(over: faces, into: target)
    }
}

extension viewport_measure {
    fileprivate func pass(over faces: SurfacePicture.Faces, lamps: [metal_light] = [metal_light()], into target: any MTLTexture) -> Pass {
        Pass("viewport_measured", bindings: Pass.bindings([target] + faces.textures + [nil], buffers: [.value(self), .array(lamps)]), library: .bundle(EffectLibrary.bundle))
    }
}

extension SurfaceLight {
    fileprivate func pass(over faces: SurfacePicture.Faces, from camera: Camera, into target: any MTLTexture) throws(RenderingError) -> Pass {
        let limit = Int(metal_most_lamps)
        let offset = SIMD3<Float>(origin - camera.origin)
        let isMoved = offset != .zero
        try RenderingError.require(1...limit ~= lamps.count, .capacity(lamps.count, limit: limit))
        try RenderingError.require(lamps.allSatisfy { lamp in unsafe !isMoved || lamp.mask_count == 0 || lamp.shape == metal_light_shape_distant }, .parameters)
        let placed = unsafe lamps.map { lamp in
            var placed = unsafe lamp
            let center = unsafe SIMD3(lamp.center.x, lamp.center.y, lamp.center.z)
            unsafe placed.center = lamp.shape == metal_light_shape_distant ? lamp.center : packed_float3(center + offset)
            return unsafe placed
        }
        var record = viewport_measure.standard
        (record.camera, record.reading) = (try camera.view(of: target), .light)
        (record.ambient, record.aspect, record.lamps) = (ambient, aspect, UInt32(lamps.count))
        record.axis = packed_float3(ground.map { ground in SIMD3<Float>(simd_normalize(ground)) } ?? .zero)
        return record.pass(over: faces, lamps: placed, into: target)
    }
}
