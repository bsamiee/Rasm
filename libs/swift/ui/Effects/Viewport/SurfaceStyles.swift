public import EffectsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import ViewportLayout
internal import simd

// --- [PRINT] ---------------------------------------------------------------------------

extension metal_surface_marks: ViewportRecord {
    public static let function = "viewport_surface_print"

    public static let standard = Self(
        spacing: 6, angle: 0.5, wobble: 0.2, width: 0.43, cross_threshold: 0.2, cross_softness: 0.2, contrast: 1, radius: 0.5, paper: SIMD4(0.96, 0.94, 0.9, 1), ink: SIMD4(0.1, 0.1, 0.12, 1),
        projection: metal_print_projection(sharpness: 0, gamma: 1, minimum_aspect: 0.2))

    public func pass(_ surface: ViewportSurfaces, shade: any MTLTexture, as mark: metal_surface_mark_code = .hatch, into target: any MTLTexture) throws(RenderingError) -> Pass {
        let isShaped = projection.sharpness.isFinite && projection.sharpness >= 0 && (0...1).contains(projection.minimum_aspect)
        try RenderingError.require(isShaped && projection.gamma > 0 && (1 / projection.gamma).isNormal && spacing >= 1, .parameters)
        return try pass(into: target, reading: surface.textures + [shade], constants: [1: .bool(mark == .dots)])
    }
}

// --- [ANALYSIS] ------------------------------------------------------------------------

extension shader_reference_grid: CameraRecord {
    public static let function = "viewport_reference_grid"

    public static let standard = Self(
        camera: .init(), plane: .init(), minor: SIMD4(0.4, 0.4, 0.45, 0.4), major: SIMD4(0.6, 0.6, 0.7, 0.7), horizontal: SIMD4(0.9, 0.2, 0.2, 1), vertical: SIMD4(0.2, 0.85, 0.3, 1), spacing: 1,
        subdivisions: 10, minor_width: 1, major_width: 1.4, reach: 100)

    public func pass(on plane: ViewportPlane, behind positions: any MTLTexture, camera: ViewportCamera, into target: any MTLTexture) throws(RenderingError) -> Pass {
        try seen(from: camera, in: target).with { $0.plane = plane.uniforms }.pass(into: target, reading: [positions])
    }
}

extension shader_isoline_band: ViewportRecord {
    public static let function = "viewport_isoline_band"

    public static let standard = Self(
        lines: metal_isolines(interval: 0.1, index_every: 5, origin: 0, width: 1, index_width: 1.8, banding: 0.5, range: SIMD2(0, 1), ink: SIMD4(0.08, 0.08, 0.1, 1)), channel: .red)

    public func pass(_ scalar: any MTLTexture, ramp: any MTLTexture, labels: (any MTLTexture)? = nil, into target: any MTLTexture) throws(RenderingError) -> Pass {
        try pass(into: target, reading: [scalar], tables: [ramp], masks: [labels].compactMap(\.self), constants: [0: .bool(labels != nil)])
    }
}

extension viewport_measure: CameraRecord {
    public static let function = "viewport_measured"

    public static let standard = Self(
        camera: .init(), reading: .angle, axis: packed_float3(x: 0, y: 0, z: 1), north: packed_float3(x: 0, y: 1, z: 0), origin: .init(), tolerance: 0.02, reach: 0.01, faceted: 0)

    public func pass(_ surface: ViewportSurfaces, behind scene: (any MTLTexture)? = nil, camera: ViewportCamera, into target: any MTLTexture) throws(RenderingError) -> Pass {
        let direction = try viewportDirection(axis)
        return try seen(from: camera, in: target).with { $0.axis = direction }.pass(into: target, reading: surface.textures, tables: [scene])
    }
}

extension viewport_light: CameraRecord {
    public static let function = "viewport_lit"

    public static let standard = Self(camera: .init(), ground: packed_float3(x: 0, y: 0, z: 1), ambient: 0, aspect: 1, lamps: 0)

    public func pass(_ surface: ViewportSurfaces, lamps lights: [metal_light], camera: ViewportCamera, into target: any MTLTexture) throws(RenderingError) -> Pass {
        try RenderingError.require(1...Int(metal_most_lamps) ~= lights.count, .capacity(lights.count, limit: Int(metal_most_lamps)))
        return try seen(from: camera, in: target).with { $0.lamps = UInt32(lights.count) }.pass(into: target, reading: surface.textures, arguments: [.array(lights)])
    }
}

extension shader_angle_bands: ViewportRecord { public static let function = "viewport_angle_bands" }

@MemberwiseInit(.public) public struct AngleMap: Sendable {
    public enum Measure: Sendable {
        case slope
        case aspect(north: SIMD3<Float>)
        case draft
    }

    public static let standard = Self()

    public var measure: Measure = .slope
    public var axis: SIMD3<Float> = SIMD3(0, 0, 1)
    public var range: ClosedRange<Float> = 0...(.pi / 2)
    public var opacity: Float = 1
    public var bands: Int = 12
    public var isFaceted: Bool = false

    public func passes(_ surface: ViewportSurfaces, palette: any MTLTexture, camera: ViewportCamera, through angles: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let up = try viewportDirection(axis)
        let (reading, against, north, shift, period): (viewport_reading, SIMD3<Float>, SIMD3<Float>, Float, Float) =
            switch measure {
            case .slope: (.angle, up, .zero, 0, .infinity)
            case .aspect(let north): (.heading, up, try viewportDirection(north - up * simd_dot(north, up)), 0, 2 * .pi)
            case .draft: (.angle, -up, .zero, .pi / 2, .infinity)
            }
        let measured = viewport_measure.standard.with { record in
            record.reading = reading
            record.axis = packed_float3(against)
            record.north = packed_float3(north)
            record.faceted = isFaceted ? 1 : 0
        }
        let (lowest, highest) = (range.lowerBound + shift, range.upperBound + shift)
        let colored = shader_angle_bands(lower: lowest, upper: max(lowest + 1e-6, highest), opacity: held(opacity, in: 0...1), bands: Float(max(2, bands)), period: period)
        return [try measured.pass(surface, camera: camera, into: angles), try colored.pass(into: target, reading: [angles], tables: [palette])]
    }
}

// --- [SHADING] -------------------------------------------------------------------------

extension viewport_tone_table: CameraRecord {
    public static let function = "viewport_toned"

    public static let captured = Self(
        camera: .init(), across: .init(tone: .right, range: SIMD2(-1, 1)), down: .init(tone: .up, range: SIMD2(1, -1)), light: packed_float3(x: 0.4, y: 0.6, z: 0.7), turn: 0, material: 1,
        highlight: 0, shininess: 32)

    public static let lit = Self.captured.with { table in
        table.across = .init(tone: .light, range: SIMD2(-1, 1))
        table.down = .init(tone: .depth, range: SIMD2(0, .infinity))
        table.material = 0.4
        table.highlight = 0.5
    }

    public func pass(
        _ surface: ViewportSurfaces, table: any MTLTexture, object: (any MTLTexture)? = nil, measure: (any MTLTexture)? = nil, camera: ViewportCamera, into target: any MTLTexture
    ) throws(RenderingError) -> Pass {
        let direction = try viewportDirection(light)
        return try seen(from: camera, in: target).with { $0.light = direction }.pass(into: target, reading: surface.textures, tables: [table, object, measure])
    }
}

extension viewport_relief: CameraRecord {
    public static let function = "viewport_relieved"

    public static let creased = Self(camera: .init(), ridge: 0.6, valley: 0.8, edge: 0, reach: 0.5, near_radius: 1, far_radius: 1, far_share: 0)
    public static let edged = Self(camera: .init(), ridge: 0, valley: 0, edge: 1.4, reach: .infinity, near_radius: 2, far_radius: 8, far_share: 0.45)

    public func pass(_ surface: ViewportSurfaces, color: any MTLTexture, camera: ViewportCamera, into target: any MTLTexture) throws(RenderingError) -> Pass {
        try seen(from: camera, in: target).pass(into: target, reading: [color] + surface.textures)
    }

    public func pass(depth: any MTLTexture, color: any MTLTexture, camera: ViewportCamera, into target: any MTLTexture) throws(RenderingError) -> Pass {
        try seen(from: camera, in: target).pass(into: target, reading: [color], tables: [nil, nil, depth])
    }
}

extension shader_reflection_lines: CameraRecord {
    public static let function = "viewport_reflection_lines"

    public static let standard = Self(camera: .init(), axis: SIMD3(0, 0, 1), dark: SIMD3(repeating: 0.08), light: SIMD3(repeating: 0.95), cycles: 12, softness: 0.12, opacity: 1)

    public func pass(_ surface: ViewportSurfaces, camera: ViewportCamera, into target: any MTLTexture) throws(RenderingError) -> Pass {
        let stripes = try viewportDirection(axis)
        return try seen(from: camera, in: target).with { $0.axis = stripes }.pass(into: target, reading: surface.textures)
    }
}
