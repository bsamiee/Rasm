internal import Concurrency
internal import Darwin
internal import EffectsLayout
@unsafe @preconcurrency public import Metal
public import Rendering
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct ViewportAcceleration: Sendable {
    public let structure: any MTLAccelerationStructure
    public let dependencies: [any MTLAllocation]
    public let includesCurves: Bool

    public init(instance structure: any MTLAccelerationStructure, dependencies: [any MTLAllocation], includesCurves: Bool = false) {
        self.structure = structure
        self.dependencies = dependencies
        self.includesCurves = includesCurves
    }
}

public struct ViewportDaylight: Sendable {
    public enum SolarMeasure: Sendable {
        case hours
        case energy
    }

    public enum SkyMeasure: Sendable {
        case visibility
        case luminanceGradient(contrast: Float)
    }

    public enum Statistic: Sendable {
        case total
        case fraction
    }

    public struct RayOptions: Sendable {
        public let normalBias: Float
        public let maximumDistance: Float
        public let mask: UInt8

        public init(normalBias: Float, maximumDistance: Float, mask: UInt8 = .max) {
            self.normalBias = normalBias
            self.maximumDistance = maximumDistance
            self.mask = mask
        }

        fileprivate func uniforms(sequence: UInt32, scene: ViewportAcceleration) -> SIMD4<Float> {
            let rayMask = UInt32(mask) | (UInt32(scene.includesCurves ? 1 : 0) << UInt8.bitWidth)
            return SIMD4(max(0, normalBias), max(1e-6, maximumDistance), Float(bitPattern: rayMask), Float(bitPattern: sequence))
        }
    }

    public static let raysPerPass = 64

    private let sun: any MTLComputePipelineState
    private let solar: [any MTLComputePipelineState]
    private let sky: [any MTLComputePipelineState]
    private let colorize: any MTLComputePipelineState

    public static func prepare(using library: PipelineLibrary) async throws(RenderingError) -> Self {
        try RenderingError.require(library.device.supportsRaytracing, .rayTracing)
        let solar = try await accumulators("viewport_sunlight_hours", using: library)
        let sky = try await accumulators("viewport_sky_exposure", using: library)
        return try await Self(
            sun: library.computePipeline(functionName: "viewport_sun_shadow", reflection: PipelineLibrary.bindingReflection), solar: solar, sky: sky,
            colorize: library.computePipeline(functionName: "viewport_daylight_ramp", reflection: PipelineLibrary.bindingReflection))
    }

    private static func accumulators(_ entry: String, using library: PipelineLibrary) async throws(RenderingError) -> [any MTLComputePipelineState] {
        try await (0..<4).concurrentMap { index async throws(RenderingError) in
            try await library.computePipeline(functionName: entry, constantValues: [0: .bool(index >= 2), 1: .bool(!index.isMultiple(of: 2))], reflection: PipelineLibrary.bindingReflection)
        }
    }

    public func sunShadow(
        _ surface: ViewportSurfaces, scene: ViewportAcceleration, direction: SIMD3<Float>, up: SIMD3<Float>, angularRadius: Float, options: RayOptions, sequence: UInt32, to target: any MTLTexture,
        into graph: inout PassGraph
    ) throws(RenderingError) {
        let axis = try viewportDirection(direction)
        let vertical = try viewportDirection(up)
        let settings = SunShadowRecord(sun: SIMD4(axis, cos(min(max(0, angularRadius), .pi / 2))), tracing: options.uniforms(sequence: sequence, scene: scene), up: SIMD4(vertical, 0))
        try graph.encode(viewportComputePass(sun, to: target, from: surface.textures, uniforms: .value(settings), device: graph.commandQueue.device, acceleration: scene), label: "viewport_sun_shadow")
    }

    public func sunlight(
        _ surface: ViewportSurfaces, scene: ViewportAcceleration, path: [(direction: SIMD3<Float>, hours: Float, directIrradiance: Float)], up: SIMD3<Float>, measure: SolarMeasure,
        options: RayOptions, to target: any MTLTexture, into graph: inout PassGraph, previous: (any MTLTexture)? = nil
    ) throws(RenderingError) {
        let positions = try Self.positions(on: path, up: up, measure: measure)
        try encode(positions[...], over: surface, scene: scene, measure: measure, options: options, to: target, into: &graph, previous: previous)
    }

    @discardableResult public func sunlight(
        _ surface: ViewportSurfaces, scene: ViewportAcceleration, path: [(direction: SIMD3<Float>, hours: Float, directIrradiance: Float)], up: SIMD3<Float>, measure: SolarMeasure,
        options: RayOptions, to target: any MTLTexture, on ring: FrameRing, within budget: SubmissionBudget = SubmissionBudget(ceiling: raysPerPass), previous: (any MTLTexture)? = nil
    ) async throws(RenderingError) -> SubmissionBudget {
        let positions = try Self.positions(on: path, up: up, measure: measure)
        return try await accumulate(positions.count, in: target, on: ring, within: budget, from: previous, label: "viewport_sunlight_hours") { graph, range, previous, target throws(RenderingError) in
            try encode(positions[range], over: surface, scene: scene, measure: measure, options: options, to: target, into: &graph, previous: previous)
        }
    }

    public func skyExposure(
        _ surface: ViewportSurfaces, scene: ViewportAcceleration, up: SIMD3<Float>, measure: SkyMeasure, options: RayOptions, firstSample: UInt32, rays: Int, to target: any MTLTexture,
        into graph: inout PassGraph, previous: (any MTLTexture)? = nil
    ) throws(RenderingError) { try encode(0..<max(1, rays), from: firstSample, over: surface, scene: scene, up: up, measure: measure, options: options, to: target, into: &graph, previous: previous) }

    @discardableResult public func skyExposure(
        _ surface: ViewportSurfaces, scene: ViewportAcceleration, up: SIMD3<Float>, measure: SkyMeasure, options: RayOptions, firstSample: UInt32, rays: Int, to target: any MTLTexture,
        on ring: FrameRing, within budget: SubmissionBudget = SubmissionBudget(ceiling: raysPerPass), previous: (any MTLTexture)? = nil
    ) async throws(RenderingError) -> SubmissionBudget {
        try await accumulate(max(1, rays), in: target, on: ring, within: budget, from: previous, label: "viewport_sky_exposure") { graph, range, previous, target throws(RenderingError) in
            try encode(range, from: firstSample, over: surface, scene: scene, up: up, measure: measure, options: options, to: target, into: &graph, previous: previous)
        }
    }

    static func positions(on path: [(direction: SIMD3<Float>, hours: Float, directIrradiance: Float)], up: SIMD3<Float>, measure: SolarMeasure) throws(RenderingError) -> [SIMD4<Float>] {
        let vertical = try viewportDirection(up)
        let weighted = try path.map { sample throws(RenderingError) -> SIMD4<Float>? in
            let direction = try viewportDirection(sample.direction)
            let weight = sample.hours * (measure == .energy ? sample.directIrradiance : 1)
            try RenderingError.require(sample.hours >= 0 && weight.isFinite && weight >= 0, .parameters)
            return simd_dot(direction, vertical) > 0 && weight > 0 ? SIMD4(direction, weight) : nil
        }
        let visible = weighted.compactMap(\.self)
        return visible.isEmpty ? [.zero] : visible
    }

    private func accumulate(
        _ rays: Int, in target: any MTLTexture, on ring: FrameRing, within budget: SubmissionBudget, from previous: (any MTLTexture)?, label: String,
        encode: (inout PassGraph, Range<Int>, (any MTLTexture)?, any MTLTexture) throws(RenderingError) -> Void
    ) async throws(RenderingError) -> SubmissionBudget {
        try RenderingError.require(budget.ceiling <= 2 * Self.raysPerPass, .capacity(budget.ceiling, limit: 2 * Self.raysPerPass))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: target.pixelFormat, width: target.width, height: target.height, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        let partial = try target.device.texture(descriptor, label: label)
        return try await ring.submit(units: rays, within: budget, label: label) { graph, range throws(RenderingError) in
            let middle = range.lowerBound + range.count / 2
            try encode(&graph, range.lowerBound..<middle, range.lowerBound == 0 ? previous : target, partial)
            try encode(&graph, middle..<range.upperBound, partial, target)
        }
    }

    private func encode(
        _ positions: ArraySlice<SIMD4<Float>>, over surface: ViewportSurfaces, scene: ViewportAcceleration, measure: SolarMeasure, options: RayOptions, to target: any MTLTexture,
        into graph: inout PassGraph, previous: (any MTLTexture)?
    ) throws(RenderingError) {
        try RenderingError.require(positions.count <= Self.raysPerPass, .capacity(positions.count, limit: Self.raysPerPass))
        try checkAccumulation(target, previous: previous, format: .r32Float)
        let settings = SunlightRecord(tracing: options.uniforms(sequence: 0, scene: scene), count: UInt32(positions.count))
        try graph.encode(
            viewportComputePass(
                solar[(previous == nil ? 0 : 2) + (measure == .energy ? 1 : 0)], to: target, from: surface.textures, uniforms: .value(settings), device: graph.commandQueue.device,
                optionalScreen: [previous].compactMap(\.self), acceleration: scene, arguments: [.array(positions.isEmpty ? [.zero] : Array(positions))]), label: "viewport_sunlight_hours")
    }

    private func encode(
        _ samples: Range<Int>, from firstSample: UInt32, over surface: ViewportSurfaces, scene: ViewportAcceleration, up: SIMD3<Float>, measure: SkyMeasure, options: RayOptions,
        to target: any MTLTexture, into graph: inout PassGraph, previous: (any MTLTexture)?
    ) throws(RenderingError) {
        try RenderingError.require(samples.count <= Self.raysPerPass, .capacity(samples.count, limit: Self.raysPerPass))
        try checkAccumulation(target, previous: previous, format: .rg32Float)
        let (weighted, contrast): (Int, Float) =
            switch measure {
            case .visibility: (0, 0)
            case .luminanceGradient(let contrast): (1, min(max(0, contrast), 0.995))
            }
        let tracing = options.uniforms(sequence: firstSample &+ UInt32(truncatingIfNeeded: samples.lowerBound), scene: scene)
        let settings = SkyExposureRecord(sky: SIMD4(try viewportDirection(up), contrast), tracing: tracing, sampling: SIMD4(Float(samples.count), 0, 0, 0))
        try graph.encode(
            viewportComputePass(
                sky[(previous == nil ? 0 : 2) + weighted], to: target, from: surface.textures, uniforms: .value(settings), device: graph.commandQueue.device,
                optionalScreen: [previous].compactMap(\.self), acceleration: scene), label: "viewport_sky_exposure")
    }

    private func checkAccumulation(_ target: any MTLTexture, previous: (any MTLTexture)?, format: MTLPixelFormat) throws(RenderingError) {
        switch (target.pixelFormat, previous?.pixelFormat) {
        case (format, nil): ()
        case (format, let prior?) where prior == format: ()
        case (format, let prior?): throw .unmet(.pixelFormat(prior))
        case (let current, _): throw .unmet(.pixelFormat(current))
        }
    }

    public func mapDaylight(
        _ accumulation: any MTLTexture, positions: any MTLTexture, statistic: Statistic, range: ClosedRange<Float>, palette: any MTLTexture, to target: any MTLTexture, into graph: inout PassGraph
    ) throws(RenderingError) {
        let fraction: Float =
            switch statistic {
            case .total: 0
            case .fraction: 1
            }
        let settings = SIMD4(range.lowerBound, max(range.lowerBound + 1e-6, range.upperBound), fraction, 0)
        try graph.encode(
            viewportComputePass(colorize, to: target, from: [accumulation, positions], uniforms: .value(settings), device: graph.commandQueue.device, tables: [palette]),
            label: "viewport_daylight_ramp")
    }
}
