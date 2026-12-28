public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_sensor_capture {
    public func plan(
        of scene: any MTLTexture, infrared: (any MTLTexture)? = nil, lamp: (any MTLTexture)? = nil, smearing columns: (any MTLTexture)? = nil, into picture: (any MTLTexture)? = nil,
        making made: Set<imaging_sensor_role> = []
    ) -> Pass.Plan {
        let reading: [imaging_sensor_role: Pass.Plan.Resource?] = [
            .scene: .texture(scene), .infrared: infrared.map { .texture($0) }, .lamp: lamp.map { .texture($0) }, .columns: columns.map { .texture($0) }
        ]
        let writing: [imaging_sensor_role: Pass.Plan.Resource] = picture.map { picture in [.picture: .texture(picture)] } ?? [:]
        let shown = picture ?? scene
        return Pass.Plan(unsafe imaging_sensor_plan, self, size: SIMD2(shown.width, shown.height), reading: reading, writing: writing, making: made, library: .imaging)
    }

    public func development(of raw: any MTLTexture, into picture: any MTLTexture) -> Pass.Plan {
        Pass.Plan(unsafe imaging_sensor_plan, self, reading: [.raw: .texture(raw)], writing: [imaging_sensor_role.picture: .texture(picture)], library: .imaging)
    }
}
