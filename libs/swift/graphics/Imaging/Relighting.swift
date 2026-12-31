internal import Encoding
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct RelightingLamp: Equatable, Sendable {
    @Init(label: "_") public var light: SceneLamp
    public var range: Float = 0
    public var shadowDistance: Float = 0
    public var rim: Float = 0

    package var record: imaging_relighting_lamp { .init(light.record, range: range, shadowDistance: shadowDistance, rim: rim) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension shading_light {
    public static func distant(toward way: SIMD3<Float>, irradiance: SIMD3<Float>, angularRadius: Float = 0.00465) -> Self {
        shading_light_facing(.distant, .init(way), angularRadius, .init(irradiance))
    }

    public static func ball(at place: SIMD3<Double>, in camera: Camera, irradiance: SIMD3<Float>, radius: Float = 0.05) -> Self {
        shading_light_facing(.sphere, .init(camera.scene(place)), radius, .init(irradiance))
    }
}

extension imaging_relighting_lamp {
    public init(_ light: shading_light, range: Float = 0, shadowDistance: Float = 0, rim: Float = 0) { self.init(light: light, range: range, shadow_distance: shadowDistance, rim: rim, reserved: 0) }
}

extension shading_light_rig {
    public func picture(by daylight: shading_light_daylight = .measured, into target: any MTLTexture) -> Pass.Plan {
        let own = unsafe listed(lamps.first, lamps.count)
        var plain = unsafe self
        unsafe (plain.lamps, plain.cards) = (.init(), .init())
        nonisolated(unsafe) let stated = unsafe plain
        return unsafe Pass.Plan(imaging_rig_picture_plan, writing: [imaging_relighting_role.picture: target]) { arena in
            var rig = unsafe stated
            unsafe (rig.lamps.first, rig.lamps.count) = (arena.buffer(own), UInt32(own.count))
            return unsafe imaging_rig_picture(rig: arena.value(rig), daylight: arena.value(daylight))
        }
    }
}

extension imaging_present_light { public static func compared(within reach: Float = 0.4, likeness: Float = 0.08, taps: UInt32 = 96) -> Self { Self(reach: reach, likeness: likeness, taps: taps) } }

extension RenderingError {
    fileprivate func inLamp(_ index: Int, at place: String = "") -> Self {
        switch self {
        case .refused(let refusal): .refused(refusal.inLamp(index, at: place))
        default: self
        }
    }
}

extension RenderingError.Refusal {
    fileprivate func inLamp(_ index: Int, at place: String = "") -> Self {
        Self(reason, at: "lamps[\(index)].\(place)\(self.place ?? "")", row: row, value: value, stating: description)
    }
}

// --- [RELIGHTING]

extension imaging_relighting {
    public func plan(
        of scene: any MTLTexture, reading measures: [imaging_relighting_role: any MTLTexture], estimating present: imaging_present_light = .init(), under lamps: [imaging_relighting_lamp] = [],
        into results: [imaging_relighting_role: any MTLTexture]
    ) throws(RenderingError) -> Pass.Plan {
        let bare = lamps.firstIndex { lamp in lamp.light.picture.handle != 0 || lamp.light.profile.handle != 0 || lamp.light.emitter != 0 || lamp.light.masks != 0 || lamp.light.mask_count != 0 }
        try RenderingError.require(
            bare == nil, .unfit, at: "lamps[\(bare ?? 0)].light", stating: "A lamp whose picture, profile, spectrum or masks lie on the GPU keeps nothing resident. State it as a RelightingLamp")
        return try plan(of: scene, reading: measures, estimating: present, lit: lamps, reaching: [], into: results)
    }

    public func plan(
        of scene: any MTLTexture, reading measures: [imaging_relighting_role: any MTLTexture], estimating present: imaging_present_light = .init(), under lamps: [RelightingLamp],
        into results: [imaging_relighting_role: any MTLTexture],
        opening open: (FieldPicture, any MTLDevice) throws(RenderingError) -> any MTLTexture = { picture, device throws(RenderingError) in try picture.texture(on: device) }
    ) throws(RenderingError) -> Pass.Plan {
        let bound = try lamps.enumerated().map { index, lamp throws(RenderingError) in
            let light = try Result { () throws(RenderingError) in try lamp.light.binding(on: scene.device, opening: open) }.mapError { error in error.inLamp(index, at: "light.") }.get()
            var record = lamp.record
            record.light = light.record
            return (record: record, reaching: light.reaching)
        }
        return try plan(of: scene, reading: measures, estimating: present, lit: bound.map(\.record), reaching: bound.flatMap(\.reaching), into: results)
    }

    private func plan(
        of scene: any MTLTexture, reading measures: [imaging_relighting_role: any MTLTexture], estimating present: imaging_present_light, lit lamps: [imaging_relighting_lamp],
        reaching: [any MTLResource], into results: [imaging_relighting_role: any MTLTexture]
    ) throws(RenderingError) -> Pass.Plan {
        var record = self
        record.lamps = try RenderingError.require(
            UInt32(exactly: lamps.count).flatMap { count in count <= shading_most_lamps ? count : nil }, or: .unmet(.capacity(lamps.count, limit: Int(shading_most_lamps))))
        try RenderingError.require(rays <= UInt32(imaging_relighting_most_rays), .capacity(Int(rays), limit: Int(imaging_relighting_most_rays)))
        try RenderingError.require(none: lamps.enumerated().flatMap { index, lamp in lamp.refusals.map { refusal in refusal.inLamp(index) } })
        return unsafe Pass.Plan(imaging_relight_plan, sampling: measures.merging([.scene: scene]) { _, scene in scene }, writing: results, reaching: reaching) { [record] arena in
            unsafe imaging_relit_scene(relighting: record, present: present, lamps: arena.buffer(lamps))
        }
    }
}
