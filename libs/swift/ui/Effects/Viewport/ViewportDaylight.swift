public import Encoding
@unsafe @preconcurrency public import Metal
public import Rendering
internal import Darwin

// --- [MODELS] --------------------------------------------------------------------------

public struct ViewportAcceleration: Sendable {
    public let structure: any MTLAccelerationStructure
    public let dependencies: [any MTLAllocation]

    public init(instance structure: any MTLAccelerationStructure, dependencies: [any MTLAllocation]) {
        self.structure = structure
        self.dependencies = dependencies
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

    public struct SunInterval: Sendable {
        public let startDirection: SIMD3<Float>
        public let endDirection: SIMD3<Float>
        public let startDirectIrradiance: Float
        public let endDirectIrradiance: Float
        public let hours: Float

        public init(startDirection: SIMD3<Float>, endDirection: SIMD3<Float>, hours: Float, startDirectIrradiance: Float = 1, endDirectIrradiance: Float = 1) {
            self.startDirection = startDirection
            self.endDirection = endDirection
            self.hours = hours
            self.startDirectIrradiance = startDirectIrradiance
            self.endDirectIrradiance = endDirectIrradiance
        }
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

        fileprivate func uniforms(sequence: UInt32) -> SIMD4<Float> { SIMD4(max(0, normalBias), max(1e-6, maximumDistance), Float(bitPattern: UInt32(mask)), Float(bitPattern: sequence)) }
    }

    private let sun: ViewportDispatch
    private let solar: [ViewportDispatch]
    private let sky: [ViewportDispatch]
    private let colorize: ViewportDispatch

    public static func prepare(using library: PipelineLibrary) async throws(DomainError<MetalPipelineReason>) -> Self {
        let _: Void =
            switch library.device.supportsRaytracing {
            case true: ()
            case false: throw .init(subject: "ViewportDaylight", reason: .invalidPassUsage("The device does not support Metal ray tracing"))
            }
        let solar = try await accumulators("viewport_sunlight_hours", using: library)
        let sky = try await accumulators("viewport_sky_exposure", using: library)
        return try await Self(sun: ViewportDispatch("viewport_sun_shadow", using: library), solar: solar, sky: sky, colorize: ViewportDispatch("viewport_daylight_ramp", using: library))
    }

    public func sunShadow(
        _ surface: ViewportSurfaces, scene: ViewportAcceleration, direction: SIMD3<Float>, up: SIMD3<Float>, angularRadius: Float, options: RayOptions, sequence: UInt32, to target: any MTLTexture,
        into graph: inout PassGraph
    ) throws(DomainError<MetalPipelineReason>) {
        let axis = try viewportDirection(direction, label: sun.label)
        let vertical = try viewportDirection(up, label: sun.label)
        let settings = [SIMD4(axis, cos(min(max(0, angularRadius), .pi / 2))), options.uniforms(sequence: sequence), SIMD4(vertical, 0)]
        try sun.encode(to: target, from: surface.textures, uniforms: settings, into: &graph, acceleration: scene)
    }

    public func sunlight(
        _ surface: ViewportSurfaces, scene: ViewportAcceleration, interval: SunInterval, up: SIMD3<Float>, measure: SolarMeasure, options: RayOptions, sequence: UInt32, to target: any MTLTexture,
        into graph: inout PassGraph, previous: (any MTLTexture)? = nil
    ) throws(DomainError<MetalPipelineReason>) {
        let energy =
            switch measure {
            case .hours: false
            case .energy: true
            }
        let stage = solar[(previous == nil ? 0 : 2) + (energy ? 1 : 0)]
        try checkAccumulation(target, previous: previous, format: .r32Float, label: stage.label)
        let start = try viewportDirection(interval.startDirection, label: stage.label)
        let end = try viewportDirection(interval.endDirection, label: stage.label)
        let vertical = try viewportDirection(up, label: stage.label)
        let settings = [
            SIMD4(start, max(0, interval.startDirectIrradiance)), SIMD4(end, max(0, interval.endDirectIrradiance)), options.uniforms(sequence: sequence),
            SIMD4(max(0, interval.hours), vertical.x, vertical.y, vertical.z)
        ]
        try stage.encode(to: target, from: surface.textures, uniforms: settings, into: &graph, optionalScreen: [previous], acceleration: scene)
    }

    public func skyExposure(
        _ surface: ViewportSurfaces, scene: ViewportAcceleration, up: SIMD3<Float>, measure: SkyMeasure, options: RayOptions, firstSample: UInt32, rays: Int, to target: any MTLTexture,
        into graph: inout PassGraph, previous: (any MTLTexture)? = nil
    ) throws(DomainError<MetalPipelineReason>) {
        let (weighted, contrast): (Bool, Float) =
            switch measure {
            case .visibility: (false, 0)
            case .luminanceGradient(let contrast): (true, min(max(0, contrast), 0.995))
            }
        let stage = sky[(previous == nil ? 0 : 2) + (weighted ? 1 : 0)]
        try checkAccumulation(target, previous: previous, format: .rg32Float, label: stage.label)
        let vertical = try viewportDirection(up, label: stage.label)
        let settings = [SIMD4(vertical, contrast), options.uniforms(sequence: firstSample), SIMD4(Float(min(max(1, rays), 64)), 0, 0, 0)]
        try stage.encode(to: target, from: surface.textures, uniforms: settings, into: &graph, optionalScreen: [previous], acceleration: scene)
    }

    public func mapDaylight(
        _ accumulation: any MTLTexture, positions: any MTLTexture, statistic: Statistic, range: ClosedRange<Float>, palette: any MTLTexture, to target: any MTLTexture, into graph: inout PassGraph
    ) throws(DomainError<MetalPipelineReason>) {
        let fraction: Float =
            switch statistic {
            case .total: 0
            case .fraction: 1
            }
        let settings = SIMD4(range.lowerBound, max(range.lowerBound + 1e-6, range.upperBound), fraction, 0)
        try colorize.encode(to: target, from: [accumulation, positions], uniforms: [settings], into: &graph, tables: [palette])
    }

    private func checkAccumulation(_ target: any MTLTexture, previous: (any MTLTexture)?, format: MTLPixelFormat, label: String) throws(DomainError<MetalPipelineReason>) {
        switch (target.pixelFormat, previous?.pixelFormat) {
        case (format, nil): ()
        case (format, let prior?) where prior == format: ()
        default: throw .init(subject: label, reason: .invalidPassUsage("Daylight accumulation requires \(format) for the current and previous results"))
        }
    }

    private static func accumulators(_ entry: String, using library: PipelineLibrary) async throws(DomainError<MetalPipelineReason>) -> [ViewportDispatch] {
        let first = try await ViewportDispatch(entry, using: library, constants: [0: .bool(false), 1: .bool(false)])
        let weighted = try await ViewportDispatch(entry, using: library, constants: [0: .bool(false), 1: .bool(true)])
        let accumulated = try await ViewportDispatch(entry, using: library, constants: [0: .bool(true), 1: .bool(false)])
        let both = try await ViewportDispatch(entry, using: library, constants: [0: .bool(true), 1: .bool(true)])
        return [first, weighted, accumulated, both]
    }
}
