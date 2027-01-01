public import Color
internal import Concurrency
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct LightReadings: Sendable {
    public let table: any MTLTexture
    public let facings: (any MTLTexture)?

    public init(on device: any MTLDevice, shaped isShaped: Bool = false) throws(RenderingError) {
        let side = Int(imaging_light_facing_side)
        table = try device.texture(width: Int(imaging_measured_columns), height: Int(imaging_light_row.count.rawValue), storage: .shared)
        facings = isShaped ? try device.texture(width: side, height: side, storage: .shared) : nil
    }

    public func light(under lighting: imaging_lighting) throws(RenderingError) -> imaging_light? {
        let (rows, faces) = (try table.rgba32FloatTexels(), try facings?.rgba32FloatTexels() ?? [])
        return try lighting.light(readings: rows.span, facings: faces.span)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_lighting {
    public func light(readings: Span<SIMD4<Float>>, facings: Span<SIMD4<Float>> = .init()) throws(RenderingError) -> imaging_light? {
        let side = Int(imaging_light_facing_side)
        try RenderingError.require(readings.count == Int(imaging_measured_columns) * Int(imaging_light_row.count.rawValue), .matchingExtent)
        try RenderingError.require(facings.isEmpty || facings.count == side * side, .matchingExtent)
        var (lighting, light) = (self, imaging_light())
        Span<Float>(viewing: readings.bytes).withUnsafeBufferPointer { samples in
            Span<Float>(viewing: facings.bytes).withUnsafeBufferPointer { normals in
                unsafe imaging_light_read(&lighting, samples.baseAddress.unsafelyUnwrapped, normals.isEmpty ? nil : normals.baseAddress, &light)
            }
        }
        return light.found == 0 ? nil : light
    }

    public init(
        in gamut: Gamut, seen view: shading_camera_view = .init(), likeness: Float = 0.06, height: Float = 0.7, elapsed: Float = 0, settling: Float = 0, region: shading_sample_region = .init()
    ) {
        self.init(light: .init(gamut.luminanceWeights), to_xyz: shading_color_gamut(gamut).to_xyz, view: view, likeness: likeness, height: height, elapsed: elapsed, settling: settling, region: region)
    }

    public func plan(of scene: any MTLTexture, reading measures: [imaging_light_role: any MTLTexture] = [:], into readings: LightReadings, following stream: Pass.Plan.Stream? = nil) -> Pass.Plan {
        Pass.Plan(
            unsafe imaging_lighting_plan, self, size: scene.extent, sampling: measures.merging([.scene: scene]) { _, scene in scene }, writing: [.readings: readings.table, .facings: readings.facings],
            stream: stream)
    }

    public func light(
        of scene: any MTLTexture, reading measures: [imaging_light_role: any MTLTexture] = [:], following stream: Pass.Plan.Stream? = nil, using renderer: Renderer
    ) async throws(RenderingError) -> imaging_light? {
        try RenderingError.checkCancellation()
        try RenderingError.require(scene.device === renderer.device, .sameDevice)
        try RenderingError.requireCompatible(Array(measures.values), scene)
        try RenderingError.require(measures[.readings] == nil && measures[.facings] == nil, .parameters)
        let readings = try LightReadings(on: renderer.device, shaped: [imaging_light_role.subject, .normals, .depth].contains { role in measures[role] != nil })
        _ = try await renderer.run([.plan(plan(of: scene, reading: measures, into: readings, following: stream))])
        return try readings.light(under: self)
    }
}

extension imaging_light {
    public func lamp(seen view: shading_camera_view, albedo: Float = 0.18) -> shading_light { imaging_light_lamp(self, view.camera, albedo) }

    @unsafe public func followed<Result, Failure: Error>(
        by rig: shading_light_rig, under daylight: shading_light_daylight = .measured, accents: [imaging_light_accent] = [], most: Int = 3, _ body: (shading_light_rig) throws(Failure) -> Result
    ) throws(Failure) -> Result {
        try RecordArena.with { arena throws(Failure) in
            let count = unsafe min(max(most, 0), Int(UInt32.max), Int(rig.lamps.count) + 1 + accents.count)
            let lamps = unsafe count == 0 ? nil : arena.rows(count, of: shading_light_rig_lamp.self)
            let cards = unsafe rig.cards.count == 0 ? nil : arena.rows(Int(rig.cards.count), of: shading_light_rig_card.self)
            var (daylight, light) = (daylight, self)
            return try withUnsafePointer(to: rig) { rig throws(Failure) in try unsafe body(imaging_rig_follow(rig, &daylight, &light, accents.span, UInt32(count), lamps, cards)) }
        }
    }
}
