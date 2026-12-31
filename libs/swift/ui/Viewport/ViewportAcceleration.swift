internal import Algorithms
internal import Containers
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

extension viewport_exposure {
    func risen(_ path: [(toward: SIMD3<Float>, light: Float)]) throws(RenderingError) -> [viewport_sun] {
        let up = try up.unit()
        let suns = try path.map { sun throws(RenderingError) in viewport_sun(direction: try packed_float3(sun.toward).unit(), light: sun.light) }
        try RenderingError.require(suns.allSatisfy { sun in sun.light.isFinite && sun.light >= 0 }, .parameters)
        let risen = suns.filter { sun in sun.light > 0 && simd_dot(SIMD3<Float>(sun.direction), SIMD3<Float>(up)) > 0 }
        return risen.isEmpty ? [viewport_sun(direction: up, light: 0)] : risen
    }
}

extension ViewportSurfaces {
    public func sunlight(
        from path: [(toward: SIMD3<Float>, light: Float)], as exposure: viewport_exposure = .standard, through scene: ViewportAcceleration, adding earlier: (any MTLTexture)? = nil,
        total: any MTLTexture, into values: any MTLTexture
    ) throws(RenderingError) -> Pass { try exposed(as: exposure, to: exposure.risen(path), through: scene, adding: earlier, total: total, into: values) }

    public func skyExposure(
        as exposure: viewport_exposure = .standard, through scene: ViewportAcceleration, adding earlier: (any MTLTexture)? = nil, total: any MTLTexture, into values: any MTLTexture
    ) throws(RenderingError) -> Pass { try exposed(as: exposure, to: [], through: scene, adding: earlier, total: total, into: values) }

    private func exposed(
        as exposure: viewport_exposure, to suns: [viewport_sun], through scene: ViewportAcceleration, adding earlier: (any MTLTexture)?, total: any MTLTexture, into values: any MTLTexture
    ) throws(RenderingError) -> Pass {
        let sums = [total, earlier].compactMap(\.self)
        try RenderingError.require(values.device.supportsRaytracing, .rayTracing)
        try RenderingError.requireMatchingExtent(sums + [points.texture, normals, identities].compactMap(\.self), values)
        try RenderingError.require(sums.allSatisfy { sum in sum.pixelFormat == .rg32Float }, .pixelFormat(.rg32Float))
        try RenderingError.requireDisjoint([earlier].compactMap(\.self), from: total)
        let record = try exposure.held.with { record throws(RenderingError) in
            (record.camera, record.up) = (try view, try exposure.up.unit())
            record.mask = exposure.mask & UInt32(UInt8.max) | (scene.includesCurves ? 1 << UInt32(UInt8.bitWidth) : 0)
        }
        let places = points.bound(0, 3)
        let read = scene.dependencies.map { held in PassResourceUsage(resource: held, access: .read(stages: .dispatch)) }
        let turns = Array((0..<(suns.isEmpty ? Int(record.rays) : suns.count)).chunks(ofCount: Int(viewport_exposure_most_rays)))
        @Sendable func pass(_ number: Int, from before: (any MTLTexture)?, into sum: any MTLTexture) -> Pass {
            let rays = turns[number]
            let turn = record.with { turn in (turn.suns, turn.rays, turn.sequence) = (suns.isEmpty ? 0 : UInt32(rays.count), UInt32(rays.count), record.sequence &+ UInt32(rays.lowerBound)) }
            let textures = [number == turns.count - 1 ? values : nil, sum, places[0], normals, identities, places[3], before]
            let rows: Pass.Argument = .array(suns.isEmpty ? [viewport_sun()] : Array(suns[rays]))
            return Pass(
                "viewport_exposed", bindings: Pass.bindings(textures, buffers: [.value(turn), .accelerationStructure(scene.structure, accesses: read), rows]), library: EffectLibrary.planLibrary,
                grid: .threads(MTLSize(width: sum.width, height: sum.height, depth: 1)))
        }
        return turns.count == 1
            ? pass(0, from: earlier, into: total)
            : .transient(.plane(.rg32Float, over: values.extent), label: "Viewport.Exposure") { spare in
                turns.indices.map { number in
                    let (before, sum) = (turns.count - number).isMultiple(of: 2) ? (total, spare) : (spare, total)
                    return pass(number, from: number == 0 ? earlier : before, into: sum)
                }
            }
    }
}
