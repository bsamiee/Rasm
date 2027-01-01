public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_sensor_capture {
    public func plan(
        of scene: any MTLTexture, infrared: (any MTLTexture)? = nil, lamp: (any MTLTexture)? = nil, smearing columns: (any MTLTexture)? = nil, into picture: (any MTLTexture)? = nil,
        making made: Set<imaging_sensor_role> = []
    ) -> Pass.Plan { Pass.Plan(unsafe imaging_sensor_plan, self, sampling: [.scene: scene, .infrared: infrared, .lamp: lamp, .columns: columns], writing: [.picture: picture], making: made) }

    public func development(of raw: any MTLTexture, into picture: any MTLTexture, making made: Set<imaging_sensor_role> = []) -> Pass.Plan {
        Pass.Plan(unsafe imaging_sensor_plan, self, sampling: [imaging_sensor_role.raw: raw], writing: [.picture: picture], making: made)
    }

    public func plan(
        size: SIMD2<Int>? = nil, reading: [imaging_sensor_role: Pass.Plan.Resource?], writing: [imaging_sensor_role: Pass.Plan.Resource] = [:], making: Set<imaging_sensor_role> = []
    ) -> Pass.Plan { Pass.Plan(unsafe imaging_sensor_plan, self, size: size, reading: reading, writing: writing, making: making, library: .imaging) }
}
