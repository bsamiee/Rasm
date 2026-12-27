public import EffectsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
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

extension shader_surface_angle: ViewportRecord { public static let function = "viewport_surface_angle" }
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

    public func passes(_ surface: ViewportSurfaces, palette: any MTLTexture, through angles: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let up = try viewportDirection(axis)
        let (north, offset, sense, period): (SIMD3<Float>, Float, Float, Float) =
            switch measure {
            case .slope: (.zero, 0, 1, .infinity)
            case .aspect(let north): (try viewportDirection(north - up * simd_dot(north, up)), 0, 1, 2 * .pi)
            case .draft: (.zero, .pi / 2, -1, .infinity)
            }
        let measured = shader_surface_angle(axis: up, north: north, offset: offset, sense: sense, faceted: isFaceted ? 1 : 0)
        let colored = shader_angle_bands(lower: range.lowerBound, upper: max(range.lowerBound + 1e-6, range.upperBound), opacity: held(opacity, in: 0...1), bands: Float(max(2, bands)), period: period)
        return [try measured.pass(into: angles, reading: surface.textures), try colored.pass(into: target, reading: [angles], tables: [palette])]
    }
}

// --- [SHADING] -------------------------------------------------------------------------

extension shader_material_capture: CameraRecord {
    public static let function = "viewport_matcap_shade"

    public static let standard = Self(camera: .init(), rotation: 0)

    public func pass(_ surface: ViewportSurfaces, sphere: any MTLTexture, tint: any MTLTexture, camera: ViewportCamera, into target: any MTLTexture) throws(RenderingError) -> Pass {
        try seen(from: camera, in: target).pass(into: target, reading: surface.textures, tables: [sphere], masks: [tint])
    }
}

extension shader_cool_warm: CameraRecord {
    public static let function = "viewport_cool_warm_shade"

    public static let standard = Self(camera: .init(), light: SIMD3(0.4, 0.6, 0.7), cool: SIMD3(0.2, 0.35, 0.75), warm: SIMD3(0.95, 0.65, 0.3), highlight: 0.5, shininess: 32, material: 0.4)

    public func pass(_ surface: ViewportSurfaces, material: any MTLTexture, camera: ViewportCamera, into target: any MTLTexture) throws(RenderingError) -> Pass {
        let direction = try viewportDirection(light)
        return try seen(from: camera, in: target).with { $0.light = direction }.pass(into: target, reading: surface.textures + [material])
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
