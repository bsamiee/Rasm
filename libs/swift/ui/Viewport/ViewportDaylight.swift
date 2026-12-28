internal import Algorithms
internal import Effects
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import Rendering
public import ViewportLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ViewportAcceleration: Sendable {
    @Init(label: "_") public var structure: any MTLAccelerationStructure
    public var dependencies: [any MTLAllocation]
    public var includesCurves: Bool = false
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ViewportSurfaces {
    public func sunlight(
        from path: [(toward: SIMD3<Float>, light: Float)], as exposure: viewport_exposure = .standard, through scene: ViewportAcceleration, adding earlier: (any MTLTexture)? = nil,
        total: any MTLTexture, into values: any MTLTexture
    ) throws(RenderingError) -> Pass {
        let suns = try path.map { sun throws(RenderingError) in viewport_sun(direction: try packed_float3(sun.toward).unit(), light: sun.light) }
        try RenderingError.require(suns.allSatisfy { sun in sun.light.isFinite && sun.light >= 0 }, .parameters)
        let risen = suns.filter { sun in sun.light > 0 && simd_dot(sun.direction.vector, exposure.up.vector) > 0 }
        return try exposed(as: exposure, to: risen.isEmpty ? [viewport_sun()] : risen, through: scene, adding: earlier, total: total, into: values)
    }

    public func skyExposure(
        as exposure: viewport_exposure = .standard, through scene: ViewportAcceleration, adding earlier: (any MTLTexture)? = nil, total: any MTLTexture, into values: any MTLTexture
    ) throws(RenderingError) -> Pass { try exposed(as: exposure, to: [], through: scene, adding: earlier, total: total, into: values) }

    private func exposed(
        as exposure: viewport_exposure, to suns: [viewport_sun], through scene: ViewportAcceleration, adding earlier: (any MTLTexture)?, total: any MTLTexture, into values: any MTLTexture
    ) throws(RenderingError) -> Pass {
        try RenderingError.requireMatchingExtent([total, earlier, points.texture, normals, identities].compactMap(\.self), values)
        try RenderingError.require([total, earlier].compactMap(\.self).allSatisfy { sum in sum.pixelFormat == .rg32Float }, .pixelFormat(total.pixelFormat))
        try RenderingError.require(earlier !== total, .parameters)
        var record = exposure.held
        (record.camera, record.up) = (try camera.view(of: values), try exposure.up.unit())
        let curves: UInt32 = scene.includesCurves ? 1 << UInt32(UInt8.bitWidth) : 0
        record.mask = record.mask & UInt32(UInt8.max) | curves
        let places: [(any MTLTexture)?] =
            switch points {
            case .positions(let positions): [positions, normals, identities, nil]
            case .depths(let depths): [nil, normals, identities, depths]
            }
        let read = scene.dependencies.map { held in PassResourceUsage(resource: held, access: .read(stages: .dispatch)) }
        let most = Int(viewport_exposure_most_rays)
        let turns = (0..<(suns.isEmpty ? Int(record.rays) : suns.count)).chunks(ofCount: most).map { rays -> (record: viewport_exposure, suns: [viewport_sun]) in
            var turn = record
            (turn.suns, turn.rays, turn.sequence) = (suns.isEmpty ? 0 : UInt32(rays.count), UInt32(rays.count), record.sequence &+ UInt32(rays.lowerBound))
            return (turn, suns.isEmpty ? [viewport_sun()] : Array(suns[rays]))
        }
        @Sendable func pass(_ number: Int, from before: (any MTLTexture)?, into sum: any MTLTexture) -> Pass {
            let inputs: [[(any MTLTexture)?]] = [[values, sum], places, [before]]
            let bindings = Pass.bindings(Array(inputs.joined()), buffers: [.value(turns[number].record), .accelerationStructure(scene.structure, accesses: read), .array(turns[number].suns)])
            return Pass("viewport_exposed", bindings: bindings, library: Self.library)
        }
        switch turns.count {
        case 1: return pass(0, from: earlier, into: total)
        case let count:
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg32Float, width: values.width, height: values.height, mipmapped: false)
            (descriptor.usage, descriptor.storageMode) = ([.shaderRead, .shaderWrite], .private)
            return .transient(descriptor, label: "Viewport.Exposure") { spare in
                turns.indices.map { number in
                    let (before, sum) = (count - number).isMultiple(of: 2) ? (total, spare) : (spare, total)
                    return pass(number, from: number == 0 ? earlier : before, into: sum)
                }
            }
        }
    }
}
