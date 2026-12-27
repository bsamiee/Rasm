public import EffectsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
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

    fileprivate var argument: Pass.Argument { .accelerationStructure(structure, accesses: dependencies.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) }) }
}

extension shader_ray_tracing {
    public static let standard = Self(lift: 0.01, reach: 1_000, mask: UInt32(UInt8.max), sequence: 0)

    fileprivate func reaching(_ scene: ViewportAcceleration, from sample: Int = 0) -> Self {
        let curves: UInt32 = scene.includesCurves ? 1 << UInt32(UInt8.bitWidth) : 0
        return Self(lift: lift, reach: reach, mask: (mask & UInt32(UInt8.max)) | curves, sequence: sequence &+ UInt32(truncatingIfNeeded: sample))
    }
}

extension shader_sun_shadow: ViewportRecord { public static let function = "viewport_sun_shadow" }
extension shader_sunlight: ViewportRecord { public static let function = "viewport_sunlight_hours" }
extension shader_sky_exposure: ViewportRecord { public static let function = "viewport_sky_exposure" }
extension shader_daylight_ramp: ViewportRecord { public static let function = "viewport_daylight_ramp" }

@MemberwiseInit(.public) public struct ViewportDaylight: Sendable {
    public enum SolarMeasure: Sendable {
        case hours
        case energy
    }

    public enum SkyMeasure: Sendable {
        case visibility
        case luminanceGradient(contrast: Float)
    }

    public static let raysPerPass = Int(shader_ray_most_samples)

    public let surface: ViewportSurfaces
    public let scene: ViewportAcceleration
    public let up: SIMD3<Float>
    public var rays: shader_ray_tracing = .standard

    // --- [SUN]

    public func sunShadow(from direction: SIMD3<Float>, angularRadius: Float = 0.00465, into target: any MTLTexture) throws(RenderingError) -> Pass {
        let (sun, vertical) = (try viewportDirection(direction), try viewportDirection(up))
        let record = shader_sun_shadow(sun: packed_float3(sun), edge: cos(angularRadius), tracing: rays.reaching(scene), up: packed_float3(vertical))
        return try record.pass(into: target, reading: surface.textures, arguments: [scene.argument])
    }

    public func sunlight(
        along path: [(direction: SIMD3<Float>, hours: Float, directIrradiance: Float)], measure: SolarMeasure, into target: any MTLTexture, adding previous: (any MTLTexture)? = nil
    ) throws(RenderingError) -> Pass { try pass(Self.positions(on: path, up: up, measure: measure)[...], measure: measure, into: target, adding: previous) }

    @discardableResult public func sunlight(
        along path: [(direction: SIMD3<Float>, hours: Float, directIrradiance: Float)], measure: SolarMeasure, into target: any MTLTexture, adding previous: (any MTLTexture)? = nil,
        on ring: FrameRing, within budget: SubmissionBudget = SubmissionBudget(ceiling: raysPerPass)
    ) async throws(RenderingError) -> SubmissionBudget {
        let positions = try Self.positions(on: path, up: up, measure: measure)
        return try await accumulate(positions.count, in: target, on: ring, within: budget, from: previous, label: shader_sunlight.function) { range, previous, target throws(RenderingError) in
            try pass(positions[range], measure: measure, into: target, adding: previous)
        }
    }

    // --- [SKY]

    public func skyExposure(rays count: Int, measure: SkyMeasure, into target: any MTLTexture, adding previous: (any MTLTexture)? = nil) throws(RenderingError) -> Pass {
        try pass(0..<max(1, count), measure: measure, into: target, adding: previous)
    }

    @discardableResult public func skyExposure(
        rays count: Int, measure: SkyMeasure, into target: any MTLTexture, adding previous: (any MTLTexture)? = nil, on ring: FrameRing,
        within budget: SubmissionBudget = SubmissionBudget(ceiling: raysPerPass)
    ) async throws(RenderingError) -> SubmissionBudget {
        try await accumulate(max(1, count), in: target, on: ring, within: budget, from: previous, label: shader_sky_exposure.function) { range, previous, target throws(RenderingError) in
            try pass(range, measure: measure, into: target, adding: previous)
        }
    }

    // --- [PRESENTATION]

    public static func map(
        _ accumulation: any MTLTexture, positions: any MTLTexture, isRelative: Bool, range: ClosedRange<Float>, palette: any MTLTexture, into target: any MTLTexture
    ) throws(RenderingError) -> Pass {
        try shader_daylight_ramp(range: SIMD2(range.lowerBound, range.upperBound), relative: isRelative ? 1 : 0).pass(into: target, reading: [accumulation, positions], tables: [palette])
    }

    // --- [ACCUMULATION]

    static func positions(on path: [(direction: SIMD3<Float>, hours: Float, directIrradiance: Float)], up: SIMD3<Float>, measure: SolarMeasure) throws(RenderingError) -> [shader_sun_position] {
        let vertical = try viewportDirection(up)
        let weighted = try path.map { sample throws(RenderingError) -> shader_sun_position? in
            let direction = try viewportDirection(sample.direction)
            let weight = sample.hours * (measure == .energy ? sample.directIrradiance : 1)
            try RenderingError.require(sample.hours >= 0 && weight.isFinite && weight >= 0, .parameters)
            return simd_dot(direction, vertical) > 0 && weight > 0 ? shader_sun_position(direction: packed_float3(direction), light: weight) : nil
        }
        let visible = weighted.compactMap(\.self)
        return visible.isEmpty ? [shader_sun_position()] : visible
    }

    private func accumulate(
        _ rays: Int, in target: any MTLTexture, on ring: FrameRing, within budget: SubmissionBudget, from previous: (any MTLTexture)?, label: String,
        _ pass: (Range<Int>, (any MTLTexture)?, any MTLTexture) throws(RenderingError) -> Pass
    ) async throws(RenderingError) -> SubmissionBudget {
        try RenderingError.require(budget.ceiling <= 2 * Self.raysPerPass, .capacity(budget.ceiling, limit: 2 * Self.raysPerPass))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: target.pixelFormat, width: target.width, height: target.height, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        let partial = try target.device.texture(descriptor, label: label)
        return try await ring.submit(units: rays, within: budget, label: label) { graph, range throws(RenderingError) in
            let middle = range.lowerBound + range.count / 2
            let first = try pass(range.lowerBound..<middle, range.lowerBound == 0 ? previous : target, partial)
            let second = try pass(middle..<range.upperBound, partial, target)
            try graph.encode([first, second], label: label)
        }
    }

    private func pass(_ positions: ArraySlice<shader_sun_position>, measure: SolarMeasure, into target: any MTLTexture, adding previous: (any MTLTexture)?) throws(RenderingError) -> Pass {
        try checkAccumulation(positions.count, target, previous: previous, format: .r32Float)
        return try shader_sunlight(tracing: rays.reaching(scene), count: UInt32(positions.count)).pass(
            into: target, reading: surface.textures, masks: [previous].compactMap(\.self), constants: [0: .bool(previous != nil), 1: .bool(measure == .energy)],
            arguments: [scene.argument, .array(positions.isEmpty ? [shader_sun_position()] : Array(positions))])
    }

    private func pass(_ samples: Range<Int>, measure: SkyMeasure, into target: any MTLTexture, adding previous: (any MTLTexture)?) throws(RenderingError) -> Pass {
        try checkAccumulation(samples.count, target, previous: previous, format: .rg32Float)
        let contrast: Float =
            switch measure {
            case .visibility: 0
            case .luminanceGradient(let contrast): contrast
            }
        let reached = rays.reaching(scene, from: samples.lowerBound)
        let vertical = try viewportDirection(up)
        return try shader_sky_exposure(up: packed_float3(vertical), contrast: contrast, tracing: reached, rays: UInt32(samples.count)).pass(
            into: target, reading: surface.textures, masks: [previous].compactMap(\.self), constants: [0: .bool(previous != nil)], arguments: [scene.argument])
    }

    private func checkAccumulation(_ rays: Int, _ target: any MTLTexture, previous: (any MTLTexture)?, format: MTLPixelFormat) throws(RenderingError) {
        try RenderingError.require(rays <= Self.raysPerPass, .capacity(rays, limit: Self.raysPerPass))
        switch [target, previous].compactMap(\.self).first(where: { $0.pixelFormat != format }) {
        case let other?: throw .unmet(.pixelFormat(other.pixelFormat))
        case nil: ()
        }
    }
}
