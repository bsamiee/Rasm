public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Relighting_lamp {
    public static func distant(toward way: SIMD3<Float>, radiance: SIMD3<Float>, angularRadius: Float = 0, shadowDistance: Float = 0, rim: Float = 0) -> Self {
        Self(place: .init(way), range: 0, radiance: .init(radiance), angular_radius: angularRadius, shadow_distance: shadowDistance, rim: rim)
    }

    public static func placed(
        at place: SIMD3<Double>, in camera: Camera, range: Float, radiance: SIMD3<Float>, angularRadius: Float = 0, shadowDistance: Float = 0, rim: Float = 0
    ) -> Self {
        Self(place: .init(camera.scene(place)), range: range, radiance: .init(radiance), angular_radius: angularRadius, shadow_distance: shadowDistance, rim: rim)
    }
}

extension Present_light {
    public static func compared(within reach: Float = 0.4, likeness: Float = 0.08, taps: UInt32 = 96) -> Self {
        var light = Self()
        (light.reach, light.likeness, light.taps) = (reach, likeness, taps)
        return light
    }
}

extension Relighting {
    public func plan(
        of scene: any MTLTexture, depth: any MTLTexture, normals: (any MTLTexture)? = nil, albedo: (any MTLTexture)? = nil, light: (any MTLTexture)? = nil, estimating present: Present_light = .init(),
        under lamps: [Relighting_lamp], into picture: any MTLTexture
    ) -> Pass.Plan {
        var record = self
        record.lamps = UInt32(clamping: lamps.count)
        let reading: [relighting_role: Pass.Plan.Resource?] = [
            .scene: .texture(scene), .depth: .texture(depth), .normals: normals.map { .texture($0) }, .albedo: albedo.map { .texture($0) }, .light: light.map { .texture($0) }
        ]
        return Pass.Plan(reading: reading, writing: [.picture: .texture(picture)], library: .imaging) { [record] request, storage, size, refusal in
            unsafe lamps.withUnsafeBufferPointer { lamps in
                unsafe withUnsafePointer(to: Relit_scene(relighting: record, present: present, lamps: lamps.baseAddress)) { scene in
                    unsafe imaging_relight_plan(scene, request, storage, size, refusal)
                }
            }
        }
    }
}
