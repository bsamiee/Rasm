public import EffectsLayout
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
internal import simd

// --- [PRINT] ---------------------------------------------------------------------------

extension SurfacePrint: ViewportRecord {
    public static let function = "viewport_surface_print"

    public static let hatch = Self(
        paper: SIMD4(0.96, 0.94, 0.9, 1), ink: SIMD4(0.1, 0.1, 0.12, 1), spacing: 6, angle: 0.5, wobble: 0.2, crossThreshold: 0.2, lineShare: 0.43, crossSoftness: 0.2, contrast: 1, maximumRadius: 0.5,
        mark: .hatch, projection: PrintProjectionRecord(sharpness: 0, gamma: 1, minimumAspect: 0.2))

    public static let dots = hatch.with { print in
        print.mark = .dots
        print.projection.minimumAspect = 0.1
    }

    public func pass(_ surface: ViewportSurfaces, shade: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> Pass {
        let isValid = projection.sharpness.isFinite && projection.sharpness >= 0 && (1 / projection.gamma).isNormal && projection.gamma > 0 && (0...1).contains(projection.minimumAspect)
        try RenderingError.require(isValid, .parameters)
        return try pass(into: target, reading: surface.textures + [shade], constants: [1: .bool(mark == .dots)])
    }
}

// --- [ANALYSIS] ------------------------------------------------------------------------

extension ReferenceGrid: CameraRecord {
    public static let function = "viewport_reference_grid"

    public static let standard = Self(
        camera: .init(), plane: .init(), minor: SIMD4(0.4, 0.4, 0.45, 0.4), major: SIMD4(0.6, 0.6, 0.7, 0.7), horizontal: SIMD4(0.9, 0.2, 0.2, 1), vertical: SIMD4(0.2, 0.85, 0.3, 1), unit: 1,
        lineWidth: 1, majorWidthScale: 1.4, fadeDistance: 100, subdivisions: 10)

    public func pass(on plane: ViewportPlane, behind positions: any MTLTexture, camera: ViewportCamera, into target: any MTLTexture) throws(RenderingError) -> Pass {
        try seen(from: camera).with { $0.plane = plane.uniforms }.pass(into: target, reading: [positions])
    }
}

extension IsolineShade: ViewportRecord {
    public static let function = "viewport_isoline_band"

    public static let standard = Self(ink: SIMD4(0.08, 0.08, 0.1, 1), range: SIMD2(0, 1), origin: 0, interval: 0.1, lineWidth: 1, indexWidthScale: 1.8, fill: 0.5, indexEvery: 5, channel: .red)

    public func pass(_ scalar: any MTLTexture, ramp: any MTLTexture, labels: (any MTLTexture)? = nil, into target: any MTLTexture) throws(RenderingError) -> Pass {
        try pass(into: target, reading: [scalar], tables: [ramp], masks: [labels].compactMap(\.self), constants: [0: .bool(labels != nil)])
    }
}

extension AngleMap: ViewportRecord {
    public static let function = "viewport_surface_angle_map"

    public static let standard = Self(axis: SIMD3(0, 0, 1), north: SIMD3(0, 1, 0), range: SIMD2(0, .pi / 2), opacity: 1, bands: 12, measure: .slope, faceted: 0)

    public func pass(_ surface: ViewportSurfaces, palette: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> Pass {
        let up = try viewportDirection(axis)
        let heading =
            switch measure {
            case .aspect: try viewportDirection(north - up * simd_dot(north, up))
            case .slope, .draft: SIMD3<Float>.zero
            }
        return try with { map in
            map.axis = up
            map.north = heading
        }.pass(into: target, reading: surface.textures, tables: [palette])
    }
}

// --- [SHADING] -------------------------------------------------------------------------

extension MaterialCapture: CameraRecord {
    public static let function = "viewport_matcap_shade"

    public static let standard = Self(camera: .init(), rotation: 0)

    public func pass(_ surface: ViewportSurfaces, sphere: any MTLTexture, tint: any MTLTexture, camera: ViewportCamera, into target: any MTLTexture) throws(RenderingError) -> Pass {
        try seen(from: camera).pass(into: target, reading: surface.textures, tables: [sphere], masks: [tint])
    }
}

extension CoolWarmShade: CameraRecord {
    public static let function = "viewport_cool_warm_shade"

    public static let standard = Self(camera: .init(), light: SIMD3(0.4, 0.6, 0.7), cool: SIMD3(0.2, 0.35, 0.75), warm: SIMD3(0.95, 0.65, 0.3), materialInfluence: 0.4, highlight: 0.5, shininess: 32)

    public func pass(_ surface: ViewportSurfaces, material: any MTLTexture, camera: ViewportCamera, into target: any MTLTexture) throws(RenderingError) -> Pass {
        let direction = try viewportDirection(light)
        return try seen(from: camera).with { $0.light = direction }.pass(into: target, reading: surface.textures + [material])
    }
}

extension ReflectionLines: CameraRecord {
    public static let function = "viewport_reflection_lines"

    public static let standard = Self(camera: .init(), axis: SIMD3(0, 0, 1), dark: SIMD3(repeating: 0.08), light: SIMD3(repeating: 0.95), softness: 0.12, opacity: 1, cycles: 12)

    public func pass(_ surface: ViewportSurfaces, camera: ViewportCamera, into target: any MTLTexture) throws(RenderingError) -> Pass {
        let stripes = try viewportDirection(axis)
        return try seen(from: camera).with { $0.axis = stripes }.pass(into: target, reading: surface.textures)
    }
}
