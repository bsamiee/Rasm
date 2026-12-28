public import EffectsLayout
internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import ViewportLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ViewportAcceleration: Sendable {
    @Init(label: "instance") public let structure: any MTLAccelerationStructure
    public let dependencies: [any MTLAllocation]
    @Init(default: false) public let includesCurves: Bool

    fileprivate var argument: Pass.Argument { .accelerationStructure(structure, accesses: dependencies.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) }) }
}

extension viewport_exposure: CameraRecord {
    public static let function = "viewport_exposed"

    public static let standard = Self(
        camera: .init(), up: packed_float3(x: 0, y: 0, z: 1), reading: .received, suns: 0, rim: 1, falloff: 0, rays: 1, contrast: 0, lift: 0.01, reach: 1_000, mask: UInt32(UInt8.max), sequence: 0)

    fileprivate func reaching(_ scene: ViewportAcceleration) -> Self {
        let curves: UInt32 = scene.includesCurves ? 1 << UInt32(UInt8.bitWidth) : 0
        return with { $0.mask = ($0.mask & UInt32(UInt8.max)) | curves }
    }
}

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

    public static let raysPerPass = Int(viewport_exposure_most_rays)

    public let surface: ViewportSurfaces
    public let scene: ViewportAcceleration
    public let up: SIMD3<Float>
    public let camera: Camera
    public var rays: viewport_exposure = .standard

    // --- [SUN]

    public func sunShadow(from direction: SIMD3<Float>, angularRadius: Float = 0.00465, into target: any MTLTexture, total: any MTLTexture) throws(RenderingError) -> Pass {
        let sun = viewport_sun(direction: packed_float3(try viewportDirection(direction)), light: 1)
        let record = rays.with { exposure in
            exposure.reading = .shade
            exposure.rim = cos(angularRadius)
        }
        return try pass(record, suns: [sun][...], into: target, total: total)
    }

    public func sunlight(
        along path: [(direction: SIMD3<Float>, hours: Float, directIrradiance: Float)], measure: SolarMeasure, into target: any MTLTexture, total: any MTLTexture, adding previous: (any MTLTexture)? = nil
    ) throws(RenderingError) -> Pass { try pass(counting(measure), suns: Self.positions(on: path, up: up, measure: measure)[...], into: target, total: total, adding: previous) }

    @discardableResult public func sunlight(
        along path: [(direction: SIMD3<Float>, hours: Float, directIrradiance: Float)], measure: SolarMeasure, into target: any MTLTexture, total: any MTLTexture, adding previous: (any MTLTexture)? = nil,
        on ring: FrameRing, within budget: SubmissionBudget = SubmissionBudget(ceiling: raysPerPass)
    ) async throws(RenderingError) -> SubmissionBudget {
        let suns = try Self.positions(on: path, up: up, measure: measure)
        return try await accumulate(suns.count, in: total, on: ring, within: budget, from: previous, label: "Viewport.Sunlight") { range, previous, total throws(RenderingError) in
            try pass(counting(measure), suns: suns[range], into: target, total: total, adding: previous)
        }
    }

    private func counting(_ measure: SolarMeasure) -> viewport_exposure { rays.with { $0.falloff = measure == .energy ? 1 : 0 } }

    // --- [SKY]

    public func skyExposure(rays count: Int, measure: SkyMeasure, into target: any MTLTexture, total: any MTLTexture, adding previous: (any MTLTexture)? = nil) throws(RenderingError) -> Pass {
        try pass(0..<max(1, count), measure: measure, into: target, total: total, adding: previous)
    }

    @discardableResult public func skyExposure(
        rays count: Int, measure: SkyMeasure, into target: any MTLTexture, total: any MTLTexture, adding previous: (any MTLTexture)? = nil, on ring: FrameRing,
        within budget: SubmissionBudget = SubmissionBudget(ceiling: raysPerPass)
    ) async throws(RenderingError) -> SubmissionBudget {
        try await accumulate(max(1, count), in: total, on: ring, within: budget, from: previous, label: "Viewport.SkyExposure") { range, previous, total throws(RenderingError) in
            try pass(range, measure: measure, into: target, total: total, adding: previous)
        }
    }

    // --- [PRESENTATION]

    public static func map(
        _ measured: any MTLTexture, positions: any MTLTexture, range: ClosedRange<Float>, palette: any MTLTexture, into target: any MTLTexture
    ) throws(RenderingError) -> Pass {
        try shader_daylight_ramp(range: SIMD2(range.lowerBound, range.upperBound), relative: 0).pass(into: target, reading: [measured, positions], tables: [palette])
    }

    // --- [ACCUMULATION]

    static func positions(on path: [(direction: SIMD3<Float>, hours: Float, directIrradiance: Float)], up: SIMD3<Float>, measure: SolarMeasure) throws(RenderingError) -> [viewport_sun] {
        let vertical = try viewportDirection(up)
        let weighted = try path.map { sample throws(RenderingError) -> viewport_sun? in
            let direction = try viewportDirection(sample.direction)
            let weight = sample.hours * (measure == .energy ? sample.directIrradiance : 1)
            try RenderingError.require(sample.hours >= 0 && weight.isFinite && weight >= 0, .parameters)
            return simd_dot(direction, vertical) > 0 && weight > 0 ? viewport_sun(direction: packed_float3(direction), light: weight) : nil
        }
        let visible = weighted.compactMap(\.self)
        return visible.isEmpty ? [viewport_sun()] : visible
    }

    private func accumulate(
        _ rays: Int, in target: any MTLTexture, on ring: FrameRing, within budget: SubmissionBudget, from previous: (any MTLTexture)?, label: String,
        _ pass: (Range<Int>, (any MTLTexture)?, any MTLTexture) throws(RenderingError) -> Pass
    ) async throws(RenderingError) -> SubmissionBudget {
        try RenderingError.require(budget.ceiling <= 2 * Self.raysPerPass, .capacity(budget.ceiling, limit: 2 * Self.raysPerPass))
        return try await ring.submit(units: rays, within: budget, label: label) { graph, range throws(RenderingError) in
            let source: (any MTLTexture)?
            switch (range.lowerBound, range.count) {
            case (0, ...Self.raysPerPass) where previous.map({ StorageIdentity.overlaps($0, target) }) != true:
                return try graph.encode(pass(range, previous, target), label: label)
            case (0, _): source = previous
            default: source = target
            }
            let partial = try graph.effectTexture(like: target, label: label)
            let middle = range.upperBound - range.count / 2
            let first = try pass(range.lowerBound..<middle, source, partial)
            let remaining = switch middle {
            case range.upperBound: try ImagePresentation.copy(partial, into: target)
            default: [try pass(middle..<range.upperBound, partial, target)]
            }
            try graph.encode([first] + remaining, label: label)
        }
    }

    private func pass(_ samples: Range<Int>, measure: SkyMeasure, into target: any MTLTexture, total: any MTLTexture, adding previous: (any MTLTexture)?) throws(RenderingError) -> Pass {
        let contrast: Float =
            switch measure {
            case .visibility: 0
            case .luminanceGradient(let contrast): contrast
            }
        let record = rays.with { exposure in
            exposure.reading = .share
            exposure.contrast = contrast
            exposure.rays = UInt32(samples.count)
            exposure.sequence &+= UInt32(truncatingIfNeeded: samples.lowerBound)
        }
        try RenderingError.require(samples.count <= Self.raysPerPass, .capacity(samples.count, limit: Self.raysPerPass))
        return try pass(record, suns: [], into: target, total: total, adding: previous)
    }

    private func pass(
        _ exposure: viewport_exposure, suns: ArraySlice<viewport_sun>, into target: any MTLTexture, total: any MTLTexture, adding previous: (any MTLTexture)? = nil
    ) throws(RenderingError) -> Pass {
        try RenderingError.require(suns.count <= Self.raysPerPass, .capacity(suns.count, limit: Self.raysPerPass))
        try total.requireFormat(in: [.rg32Float])
        try previous?.requireFormat(in: [.rg32Float])
        let vertical = try viewportDirection(up)
        let record = try exposure.reaching(scene).seen(from: camera, in: target).with { exposure in
            exposure.up = packed_float3(vertical)
            exposure.suns = UInt32(suns.count)
        }
        return try record.pass(into: target, reading: [total] + surface.textures, tables: [previous], arguments: [scene.argument, .array(suns.isEmpty ? [viewport_sun()] : Array(suns))])
    }
}
