public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension shading_light {
    public static func distant(toward way: SIMD3<Float>, irradiance: SIMD3<Float>, angularRadius: Float = 0.00465) -> Self {
        shading_light_facing(shading_light_shape_distant, .init(way), angularRadius, .init(irradiance))
    }

    public static func ball(at place: SIMD3<Double>, in camera: Camera, irradiance: SIMD3<Float>, radius: Float = 0.05) -> Self {
        shading_light_facing(shading_light_shape_sphere, .init(camera.scene(place)), radius, .init(irradiance))
    }
}

extension imaging_relighting_lamp {
    public init(_ light: shading_light, range: Float = 0, shadowDistance: Float = 0, rim: Float = 0) {
        self.init(light: light, range: range, shadow_distance: shadowDistance, rim: rim, reserved: 0)
    }
}

extension shading_light_rig {
    public func picture(by daylight: shading_light_daylight = .measured, into target: any MTLTexture) -> Pass.Plan {
        let own = unsafe Array(UnsafeBufferPointer(start: lamps.first, count: Int(lamps.count)))
        nonisolated(unsafe) let stated = unsafe self
        return Pass.Plan(writing: [imaging_relighting_role.picture: .texture(target)], library: .imaging) { request, storage, size, refusal in
            own.withUnsafeBufferPointer { rows in
                var rig = unsafe stated
                unsafe rig.lamps.first = rows.baseAddress
                return withUnsafePointer(to: rig) { rig in
                    withUnsafePointer(to: daylight) { daylight in
                        unsafe withUnsafePointer(to: imaging_rig_picture(rig: rig, daylight: daylight)) { picture in unsafe imaging_rig_picture_plan(picture, request, storage, size, refusal) }
                    }
                }
            }
        }
    }
}

extension imaging_present_light {
    public static func compared(within reach: Float = 0.4, likeness: Float = 0.08, taps: UInt32 = 96) -> Self { Self(reach: reach, likeness: likeness, taps: taps) }
}

extension imaging_relighting {
    public func plan(
        of scene: any MTLTexture, reading measures: [imaging_relighting_role: any MTLTexture], estimating present: imaging_present_light = .init(), under lamps: [imaging_relighting_lamp] = [],
        into results: [imaging_relighting_role: any MTLTexture]
    ) -> Pass.Plan {
        var record = self
        record.lamps = UInt32(clamping: lamps.count)
        let reading: [imaging_relighting_role: Pass.Plan.Resource?] = measures.merging([.scene: scene]) { _, scene in scene }.mapValues { texture in .texture(texture) }
        return Pass.Plan(reading: reading, writing: results.mapValues { texture in .texture(texture) }, library: .imaging) { [record] request, storage, size, refusal in
            lamps.withUnsafeBufferPointer { lamps in
                unsafe withUnsafePointer(to: imaging_relit_scene(relighting: record, present: present, lamps: lamps.baseAddress)) { scene in
                    unsafe imaging_relight_plan(scene, request, storage, size, refusal)
                }
            }
        }
    }
}
