public import Encoding
@unsafe @preconcurrency public import Metal
public import Rendering
internal import simd

// --- [MODELS] --------------------------------------------------------------------------

public struct ViewportSurfaceStyle: Sendable {
    public enum Print: Sendable {
        case hatch(wobble: Float, crossThreshold: Float)
        case dots(contrast: Float, maximumRadius: Float)
    }

    public enum Angle: Sendable {
        case slope
        case aspect(north: SIMD3<Float>)
        case draft
    }

    public enum ScalarChannel: UInt32, Sendable {
        case red
        case green
        case blue
        case alpha
    }

    private let hatch: ViewportDispatch
    private let dots: ViewportDispatch
    private let grid: ViewportDispatch
    private let isolines: ViewportDispatch
    private let labeledIsolines: ViewportDispatch
    private let matcap: ViewportDispatch
    private let angleMap: ViewportDispatch
    private let coolWarm: ViewportDispatch
    private let zebra: ViewportDispatch

    public static func prepare(using library: PipelineLibrary) async throws(DomainError<MetalPipelineReason>) -> Self {
        try await Self(
            hatch: ViewportDispatch("viewport_surface_hatch", using: library), dots: ViewportDispatch("viewport_surface_dots", using: library),
            grid: ViewportDispatch("viewport_reference_grid", using: library), isolines: ViewportDispatch("viewport_isoline_band", using: library, constants: [0: .bool(false)]),
            labeledIsolines: ViewportDispatch("viewport_isoline_band", using: library, constants: [0: .bool(true)]), matcap: ViewportDispatch("viewport_matcap_shade", using: library),
            angleMap: ViewportDispatch("viewport_surface_angle_map", using: library), coolWarm: ViewportDispatch("viewport_cool_warm_shade", using: library),
            zebra: ViewportDispatch("viewport_reflection_lines", using: library))
    }

    public func printSurface(
        _ surface: ViewportSurfaces, shade: any MTLTexture, style: Print, spacing: Float, angle: Float, paper: SIMD4<Float>, ink: SIMD4<Float>, to target: any MTLTexture, into graph: inout PassGraph
    ) throws(DomainError<MetalPipelineReason>) {
        let (stage, controls): (ViewportDispatch, SIMD4<Float>) =
            switch style {
            case .hatch(let wobble, let crossThreshold): (hatch, SIMD4(max(1, spacing), angle, min(max(0, wobble), 0.45), min(max(0, crossThreshold), 1)))
            case .dots(let contrast, let maximumRadius): (dots, SIMD4(max(1, spacing), angle, max(0, contrast), min(max(0, maximumRadius), 0.707107)))
            }
        try stage.encode(to: target, from: surface.textures + [shade], uniforms: [controls, paper, ink], into: &graph)
    }

    public func referenceGrid(
        camera: ViewportCamera, plane: ViewportPlane, occlusion: any MTLTexture, unit: Float, subdivisions: Int, lineWidth: Float, fadeDistance: Float, minor: SIMD4<Float>, major: SIMD4<Float>,
        xAxis: SIMD4<Float>, yAxis: SIMD4<Float>, to target: any MTLTexture, into graph: inout PassGraph
    ) throws(DomainError<MetalPipelineReason>) {
        let controls = SIMD4(max(1e-6, unit), Float(max(2, subdivisions)), max(0, lineWidth), max(1e-4, fadeDistance))
        let uniforms = camera.uniforms + plane.uniforms + [controls, minor, major, xAxis, yAxis]
        try grid.encode(to: target, from: [occlusion], uniforms: uniforms, into: &graph)
    }

    public func isolineBands(
        _ scalar: any MTLTexture, ramp: any MTLTexture, interval: Float, indexEvery: Int, range: ClosedRange<Float>, fillBands: Float, lineWidth: Float, ink: SIMD4<Float>, to target: any MTLTexture,
        into graph: inout PassGraph, channel: ScalarChannel = .red, origin: Float = 0, labelMask: (any MTLTexture)? = nil
    ) throws(DomainError<MetalPipelineReason>) {
        let stage = labelMask == nil ? isolines : labeledIsolines
        let controls = SIMD4(max(1e-6, interval), Float(max(1, indexEvery)), max(0, lineWidth), min(max(0, fillBands), 1))
        let levels = SIMD4(range.lowerBound, max(range.lowerBound + 1e-6, range.upperBound), origin, Float(channel.rawValue))
        try stage.encode(to: target, from: [scalar], uniforms: [controls, levels, ink], into: &graph, tables: [ramp], optionalScreen: [labelMask])
    }

    public func materialCapture(
        _ surface: ViewportSurfaces, camera: ViewportCamera, sphere: any MTLTexture, objectTint: any MTLTexture, rotation: Float, to target: any MTLTexture, into graph: inout PassGraph
    ) throws(DomainError<MetalPipelineReason>) {
        try matcap.encode(to: target, from: surface.textures, uniforms: camera.uniforms + [SIMD4(rotation, 0, 0, 0)], into: &graph, tables: [sphere], optionalScreen: [objectTint])
    }

    public func surfaceAngleMap(
        _ surface: ViewportSurfaces, measurement: Angle, axis: SIMD3<Float>, rangeInRadians: ClosedRange<Float>, bands: Int, opacity: Float, faceNormalsFromPositions: Bool, palette: any MTLTexture,
        to target: any MTLTexture, into graph: inout PassGraph
    ) throws(DomainError<MetalPipelineReason>) {
        let normal = try viewportDirection(axis, label: "SurfaceAngleMap")
        let (north, mode): (SIMD3<Float>, Float) =
            switch measurement {
            case .slope: (.zero, 0)
            case .aspect(let north): (try viewportDirection(north - normal * simd_dot(north, normal), label: "SurfaceAngleMap.North"), 1)
            case .draft: (.zero, 2)
            }
        let lower = rangeInRadians.lowerBound
        let settings = SIMD4(lower, max(lower + 1e-6, rangeInRadians.upperBound), min(max(0, opacity), 1), Float(max(2, bands)))
        try angleMap.encode(to: target, from: surface.textures, uniforms: [SIMD4(normal, faceNormalsFromPositions ? 1 : 0), settings, SIMD4(north, mode)], into: &graph, tables: [palette])
    }

    public func coolWarmShade(
        _ surface: ViewportSurfaces, camera: ViewportCamera, material: any MTLTexture, lightDirection: SIMD3<Float>, cool: SIMD3<Float>, warm: SIMD3<Float>, materialInfluence: Float, highlight: Float,
        shininess: Float, to target: any MTLTexture, into graph: inout PassGraph
    ) throws(DomainError<MetalPipelineReason>) {
        let direction = try viewportDirection(lightDirection, label: "CoolWarmShade")
        let settings = [SIMD4(direction, max(0, highlight)), SIMD4(cool, max(1, shininess)), SIMD4(warm, min(max(0, materialInfluence), 1))]
        try coolWarm.encode(to: target, from: surface.textures + [material], uniforms: camera.uniforms + settings, into: &graph)
    }

    public func reflectionLines(
        _ surface: ViewportSurfaces, camera: ViewportCamera, stripeAxis: SIMD3<Float>, cycles: Int, softness: Float, dark: SIMD3<Float>, light: SIMD3<Float>, opacity: Float, to target: any MTLTexture,
        into graph: inout PassGraph
    ) throws(DomainError<MetalPipelineReason>) {
        let axis = try viewportDirection(stripeAxis, label: "ReflectionLines")
        let settings = [SIMD4(axis, Float(max(1, cycles))), SIMD4(dark, min(max(0, softness), 0.5)), SIMD4(light, min(max(0, opacity), 1))]
        try zebra.encode(to: target, from: surface.textures, uniforms: camera.uniforms + settings, into: &graph)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

func viewportDirection(_ vector: SIMD3<Float>, label: String) throws(DomainError<MetalPipelineReason>) -> SIMD3<Float> {
    let scale = simd_reduce_max(simd_abs(vector))
    return switch scale {
    case Float.leastNonzeroMagnitude...Float.greatestFiniteMagnitude where vector.x.isFinite && vector.y.isFinite && vector.z.isFinite: simd_normalize(vector / scale)
    default: throw .init(subject: label, reason: .invalidPassUsage("Expected a finite, nonzero direction"))
    }
}
