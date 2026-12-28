internal import Foundation
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ViewportLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct SurfaceExposure: Equatable, Sendable {
    @MemberwiseInit(.public) public struct Sun: Equatable, Sendable {
        public var toward: SIMD3<Double>
        public var light: Float = 1
    }

    public enum Source: Equatable, Sendable {
        case suns([Sun], angularRadius: Double = 0.00465)
        case sky(rays: Int = 256, contrast: Float = 0)
    }

    static let most = Int(viewport_exposure_most_rays)

    @Init(label: "_") public var source: Source
    public var record: viewport_exposure = .standard
    public var up: SIMD3<Double> = SIMD3(0, 0, 1)
    public var repeats: Int = 1
}

@MemberwiseInit(.public) public struct SurfaceRays: Sendable {
    @Init(label: "_") public var structure: any MTLAccelerationStructure
    public var dependencies: [any MTLAllocation]
    public var includesCurves: Bool = false
}

extension viewport_exposure: Equatable {
    public static let standard = Self(
        camera: .init(), up: packed_float3(x: 0, y: 0, z: 1), reading: .received, suns: 0, rim: 1, falloff: 0, rays: 1, contrast: 0, lift: 0.01, reach: 1_000, mask: UInt32(UInt8.max), sequence: 0,
        whole: 0)

    public static func == (lhs: Self, rhs: Self) -> Bool { identical(lhs, rhs) }
}

// --- [ROUNDS] --------------------------------------------------------------------------

extension SurfaceExposure {
    private var risen: [Sun] {
        switch source {
        case .suns(let suns, _): suns.filter { sun in simd_dot(sun.toward, up) > 0 && sun.light > 0 }
        case .sky: []
        }
    }

    private var spent: Int {
        switch source {
        case .suns: max(1, risen.count)
        case .sky(let rays, _): max(1, rays)
        }
    }

    public var rounds: Int { max(1, repeats) * ((spent + Self.most - 1) / Self.most) }

    func turn(_ number: Int, from camera: shading_camera_view) throws(RenderingError) -> (record: viewport_exposure, suns: [viewport_sun]) {
        var exposure = record
        (exposure.camera, exposure.up) = (camera, try direction(up))
        switch source {
        case .suns(_, let angularRadius):
            let share = Float(max(1, repeats))
            let lit = try risen.map { sun throws(RenderingError) in viewport_sun(direction: try direction(sun.toward), light: sun.light / share) }
            let suns = lit.isEmpty ? [viewport_sun()] : lit
            exposure.whole = risen.reduce(0) { sum, sun in sum + sun.light }
            (exposure.rim, exposure.suns, exposure.sequence) = (Float(cos(angularRadius)), UInt32(clamping: suns.count), record.sequence &+ UInt32(truncatingIfNeeded: number))
            return (exposure, suns)
        case .sky(_, let contrast):
            (exposure.suns, exposure.contrast, exposure.rays, exposure.sequence) = (0, contrast, UInt32(clamping: spent), record.sequence &+ UInt32(truncatingIfNeeded: number * spent))
            return (exposure, [])
        }
    }

    func round(_ number: Int, from camera: shading_camera_view) throws(RenderingError) -> (record: viewport_exposure, suns: [viewport_sun]) {
        let parts = rounds / max(1, repeats)
        let (turn, part) = number.quotientAndRemainder(dividingBy: parts)
        let whole = try self.turn(turn, from: camera)
        var exposure = whole.record
        switch source {
        case .suns:
            let suns = stride(from: part, to: whole.suns.count, by: parts).map { index in whole.suns[index] }
            exposure.suns = UInt32(suns.count)
            return (exposure, suns)
        case .sky:
            let first = part * Self.most
            (exposure.rays, exposure.sequence) = (UInt32(min(Self.most, spent - first)), exposure.sequence &+ UInt32(first))
            return (exposure, [viewport_sun()])
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfacePicture {
    public func exposed(
        by exposure: SurfaceExposure, round number: Int = 0, through rays: SurfaceRays, adding earlier: (any MTLTexture)? = nil, total: any MTLTexture, into values: any MTLTexture
    ) throws(RenderingError) -> Pass {
        try RenderingError.requireMatchingExtent([total, earlier, points.texture, normals, identities].compactMap(\.self), values)
        try RenderingError.require([total, earlier].compactMap(\.self).allSatisfy { sum in sum.pixelFormat == .rg32Float }, .pixelFormat(total.pixelFormat))
        let stated = try exposure.round(number, from: camera.view(of: values))
        var record = stated.record
        record.mask = record.mask & UInt32(UInt8.max) | (rays.includesCurves ? 1 << UInt32(UInt8.bitWidth) : 0)
        let places: [(any MTLTexture)?] =
            switch points {
            case .positions(let positions): [positions, normals, identities, nil]
            case .depths(let depths): [nil, normals, identities, depths]
            }
        let read = rays.dependencies.map { held in PassResourceUsage(resource: held, access: .read(stages: .dispatch)) }
        return Pass(
            "viewport_exposed", bindings: Pass.bindings([values, total] + places + [earlier], buffers: [.value(record), .accelerationStructure(rays.structure, accesses: read), .array(stated.suns)]),
            library: Self.library)
    }

    @discardableResult public func exposed(
        by exposure: SurfaceExposure, through rays: SurfaceRays, into values: any MTLTexture, on ring: FrameRing, within budget: SubmissionBudget = SubmissionBudget(ceiling: 4)
    ) async throws(RenderingError) -> SubmissionBudget {
        let totals = try (0..<2).map { _ throws(RenderingError) in
            try values.device.texture(SurfacePlanes.descriptor(.rg32Float, width: values.width, height: values.height, usage: [.shaderRead, .shaderWrite]), label: "Viewport.Exposure")
        }
        return try await ring.submit(units: exposure.rounds, within: budget, label: "Viewport.Exposure") { graph, range throws(RenderingError) in
            let passes = try range.map { round throws(RenderingError) in
                try exposed(by: exposure, round: round, through: rays, adding: round == 0 ? nil : totals[(round + 1) % 2], total: totals[round % 2], into: values)
            }
            try graph.encode(passes, label: "Viewport.Exposure")
        }
    }
}
