public import EffectsLayout
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct ViewportSurfaceStyle: Sendable {
    public enum Print: Sendable {
        case hatch(wobble: Float, crossThreshold: Float = 0.2, lineShare: Float = 0.43, crossSoftness: Float = 0.2)
        case dots(contrast: Float, maximumRadius: Float)
    }

    public enum Angle: Sendable {
        case slope
        case aspect(north: SIMD3<Float>)
        case draft
    }

    private let hatch: any MTLComputePipelineState
    private let dots: any MTLComputePipelineState
    private let grid: any MTLComputePipelineState
    private let isolines: any MTLComputePipelineState
    private let labeledIsolines: any MTLComputePipelineState
    private let matcap: any MTLComputePipelineState
    private let angles: any MTLComputePipelineState
    private let angleBands: any MTLComputePipelineState
    private let coolWarm: any MTLComputePipelineState
    private let zebra: any MTLComputePipelineState

    public static func prepare(using library: PipelineLibrary) async throws(RenderingError) -> Self {
        let print = "viewport_surface_print"
        return try await Self(
            hatch: library.computePipeline(functionName: print, constantValues: [1: .bool(false)], reflection: PipelineLibrary.bindingReflection),
            dots: library.computePipeline(functionName: print, constantValues: [1: .bool(true)], reflection: PipelineLibrary.bindingReflection),
            grid: library.computePipeline(functionName: "viewport_reference_grid", reflection: PipelineLibrary.bindingReflection),
            isolines: library.computePipeline(functionName: "viewport_isoline_band", constantValues: [0: .bool(false)], reflection: PipelineLibrary.bindingReflection),
            labeledIsolines: library.computePipeline(functionName: "viewport_isoline_band", constantValues: [0: .bool(true)], reflection: PipelineLibrary.bindingReflection),
            matcap: library.computePipeline(functionName: "viewport_matcap_shade", reflection: PipelineLibrary.bindingReflection),
            angles: library.computePipeline(functionName: "viewport_surface_angle", reflection: PipelineLibrary.bindingReflection),
            angleBands: library.computePipeline(functionName: "viewport_angle_bands", reflection: PipelineLibrary.bindingReflection),
            coolWarm: library.computePipeline(functionName: "viewport_cool_warm_shade", reflection: PipelineLibrary.bindingReflection),
            zebra: library.computePipeline(functionName: "viewport_reflection_lines", reflection: PipelineLibrary.bindingReflection))
    }

    public func printSurface(
        _ surface: ViewportSurfaces, shade: any MTLTexture, style: Print, spacing: Float, angle: Float, paper: SIMD4<Float>, ink: SIMD4<Float>, to target: any MTLTexture, into graph: inout PassGraph,
        projectionSharpness: Float = 0, toneGamma: Float = 1, minimumProjectionAspect: Float? = nil
    ) throws(RenderingError) {
        var marks = SurfaceMarkParameters()
        (marks.spacing, marks.angle, marks.paper, marks.ink) = (max(1, spacing), angle, paper, ink)
        let (stage, defaultAspect): (any MTLComputePipelineState, Float)
        switch style {
        case .hatch(let wobble, let threshold, let share, let softness):
            (marks.wobble, marks.width) = (min(max(0, wobble), 0.45), min(max(0, share), 0.5))
            (marks.crossThreshold, marks.crossSoftness) = (min(max(0, threshold), 1), max(0, softness))
            (stage, defaultAspect) = (hatch, 0.2)
        case .dots(let contrast, let maximumRadius):
            (marks.contrast, marks.radius) = (max(0, contrast), min(max(0, maximumRadius), Float(0.5).squareRoot()))
            (stage, defaultAspect) = (dots, 0.1)
        }
        let aspect = minimumProjectionAspect ?? defaultAspect
        try RenderingError.require(projectionSharpness.isFinite && projectionSharpness >= 0 && toneGamma.isFinite && toneGamma > 0 && (1 / toneGamma).isFinite && (0...1).contains(aspect), .parameters)
        marks.projection = PrintProjectionRecord(sharpness: projectionSharpness, gamma: toneGamma, minimumAspect: aspect)
        try graph.encode(viewportComputePass(stage, to: target, from: surface.textures + [shade], uniforms: .value(marks), device: graph.commandQueue.device))
    }

    public func referenceGrid(
        camera: ViewportCamera, plane: ViewportPlane, occlusion: any MTLTexture, unit: Float, subdivisions: Int, lineWidth: Float, fadeDistance: Float, minor: SIMD4<Float>, major: SIMD4<Float>,
        xAxis: SIMD4<Float>, yAxis: SIMD4<Float>, to target: any MTLTexture, into graph: inout PassGraph, majorWidthScale: Float = 1.4
    ) throws(RenderingError) {
        let width = max(0, lineWidth)
        let uniforms = ReferenceGridRecord(
            camera: camera.uniforms, plane: plane.uniforms, minor: minor, major: major, horizontal: xAxis, vertical: yAxis, spacing: max(1e-6, unit), subdivisions: Float(max(2, subdivisions)),
            minorWidth: width, majorWidth: width * max(0, majorWidthScale), reach: max(1e-4, fadeDistance))
        try graph.encode(viewportComputePass(grid, to: target, from: [occlusion], uniforms: .value(uniforms), device: graph.commandQueue.device), label: "viewport_reference_grid")
    }

    public func isolineBands(
        _ scalar: any MTLTexture, ramp: any MTLTexture, interval: Float, indexEvery: Int, range: ClosedRange<Float>, fillBands: Float, lineWidth: Float, ink: SIMD4<Float>, to target: any MTLTexture,
        into graph: inout PassGraph, channel: TextureChannel = .red, origin: Float = 0, labelMask: (any MTLTexture)? = nil, indexWidthScale: Float = 1.8
    ) throws(RenderingError) {
        let stage = labelMask == nil ? isolines : labeledIsolines
        let width = max(0, lineWidth)
        let lines = IsolineParameters(
            interval: max(1e-6, interval), indexEvery: Float(max(1, indexEvery)), origin: origin, width: width, indexWidth: width * max(0, indexWidthScale), banding: min(max(0, fillBands), 1),
            range: SIMD2(range.lowerBound, max(range.lowerBound + 1e-6, range.upperBound)), ink: ink)
        let settings = IsolineBandRecord(lines: lines, channel: channel)
        try graph.encode(
            viewportComputePass(stage, to: target, from: [scalar], uniforms: .value(settings), device: graph.commandQueue.device, tables: [ramp], optionalScreen: [labelMask].compactMap(\.self)),
            label: "viewport_isoline_band")
    }

    public func materialCapture(
        _ surface: ViewportSurfaces, camera: ViewportCamera, sphere: any MTLTexture, objectTint: any MTLTexture, rotation: Float, to target: any MTLTexture, into graph: inout PassGraph
    ) throws(RenderingError) {
        try graph.encode(
            viewportComputePass(
                matcap, to: target, from: surface.textures, uniforms: .value(MaterialCaptureRecord(camera: camera.uniforms, rotation: rotation)), device: graph.commandQueue.device,
                tables: [sphere], optionalScreen: [objectTint]), label: "viewport_matcap_shade")
    }

    public func surfaceAngleMap(
        _ surface: ViewportSurfaces, measurement: Angle, axis: SIMD3<Float>, rangeInRadians: ClosedRange<Float>, bands: Int, opacity: Float, faceNormalsFromPositions: Bool, palette: any MTLTexture,
        session: ComputeEffectSession, to target: any MTLTexture, into graph: inout PassGraph
    ) throws(RenderingError) {
        let normal = try viewportDirection(axis)
        let (north, offset, sense, period): (SIMD3<Float>, Float, Float, Float) =
            switch measurement {
            case .slope: (.zero, 0, 1, .infinity)
            case .aspect(let north): (try viewportDirection(north - normal * simd_dot(north, normal)), 0, 1, 2 * .pi)
            case .draft: (.zero, .pi / 2, -1, .infinity)
            }
        let device = graph.commandQueue.device
        let measured = try session.resources(of: Angle.self, for: (target.width, target.height), in: graph) { allocator throws(RenderingError) in
            try allocator.texture(width: target.width, height: target.height, pixelFormat: .rg32Float, label: "Viewport.Angles")
        }
        let lower = rangeInRadians.lowerBound
        let angle = SurfaceAngleRecord(axis: normal, north: north, offset: offset, sense: sense, faceted: faceNormalsFromPositions ? 1 : 0)
        let shades = AngleBandsRecord(lower: lower, upper: max(lower + 1e-6, rangeInRadians.upperBound), opacity: min(max(0, opacity), 1), bands: Float(max(2, bands)), period: period)
        try graph.encode(
            [
                viewportComputePass(angles, to: measured, from: surface.textures, uniforms: .value(angle), device: device),
                viewportComputePass(angleBands, to: target, from: [measured], uniforms: .value(shades), device: device, tables: [palette])
            ], label: "viewport_surface_angle")
    }

    public func coolWarmShade(
        _ surface: ViewportSurfaces, camera: ViewportCamera, material: any MTLTexture, lightDirection: SIMD3<Float>, cool: SIMD3<Float>, warm: SIMD3<Float>, materialInfluence: Float, highlight: Float,
        shininess: Float, to target: any MTLTexture, into graph: inout PassGraph
    ) throws(RenderingError) {
        let direction = try viewportDirection(lightDirection)
        let settings = CoolWarmRecord(
            camera: camera.uniforms, light: direction, cool: cool, warm: warm, highlight: max(0, highlight), shininess: max(1, shininess), material: min(max(0, materialInfluence), 1))
        try graph.encode(
            viewportComputePass(coolWarm, to: target, from: surface.textures + [material], uniforms: .value(settings), device: graph.commandQueue.device), label: "viewport_cool_warm_shade")
    }

    public func reflectionLines(
        _ surface: ViewportSurfaces, camera: ViewportCamera, stripeAxis: SIMD3<Float>, cycles: Int, softness: Float, dark: SIMD3<Float>, light: SIMD3<Float>, opacity: Float, to target: any MTLTexture,
        into graph: inout PassGraph
    ) throws(RenderingError) {
        let axis = try viewportDirection(stripeAxis)
        let settings = ReflectionLinesRecord(
            camera: camera.uniforms, axis: axis, dark: dark, light: light, cycles: Float(max(1, cycles)), softness: min(max(0, softness), 0.5), opacity: min(max(0, opacity), 1))
        try graph.encode(viewportComputePass(zebra, to: target, from: surface.textures, uniforms: .value(settings), device: graph.commandQueue.device), label: "viewport_reflection_lines")
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

func viewportDirection(_ vector: SIMD3<Float>) throws(RenderingError) -> SIMD3<Float> {
    let scale = simd_reduce_max(simd_abs(vector))
    return switch scale {
    case Float.leastNonzeroMagnitude...Float.greatestFiniteMagnitude where vector.x.isFinite && vector.y.isFinite && vector.z.isFinite: simd_normalize(vector / scale)
    default: throw .init(.unmet(.parameters))
    }
}
