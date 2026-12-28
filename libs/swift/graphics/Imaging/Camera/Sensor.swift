public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_sensor_capture {
    public func plan(of scene: any MTLTexture, infrared: (any MTLTexture)? = nil, lamp: (any MTLTexture)? = nil, into picture: any MTLTexture) -> Pass.Plan {
        let reading: [imaging_sensor_role: Pass.Plan.Resource?] = [.scene: .texture(scene), .infrared: infrared.map { .texture($0) }, .lamp: lamp.map { .texture($0) }]
        return Pass.Plan(imaging_sensor_plan, self, reading: reading, writing: [.picture: .texture(picture)], library: .imaging)
    }

    public func development(of raw: any MTLTexture, into picture: any MTLTexture) -> Pass.Plan {
        Pass.Plan(imaging_sensor_plan, self, reading: [.raw: .texture(raw)], writing: [imaging_sensor_role.picture: .texture(picture)], library: .imaging)
    }
}
