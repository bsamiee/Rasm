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

    public var record: imaging_relighting_lamp { .init(light.record, range: range, shadowDistance: shadowDistance, rim: rim) }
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
        let reflectors = unsafe listed(cards.first, cards.count)
        var plain = unsafe self
        unsafe (plain.lamps, plain.cards) = (.init(), .init())
        nonisolated(unsafe) let stated = unsafe plain
        return unsafe Pass.Plan(imaging_rig_picture_plan, writing: [imaging_relighting_role.picture: target]) { arena in
            var rig = unsafe stated
            unsafe (rig.lamps.first, rig.lamps.count) = (arena.buffer(own), UInt32(own.count))
            unsafe (rig.cards.first, rig.cards.count) = (arena.buffer(reflectors), UInt32(reflectors.count))
            return unsafe imaging_rig_picture(rig: arena.value(rig), daylight: arena.value(daylight))
        }
    }
}

extension imaging_present_light { public static func compared(within reach: Float = 0.4, likeness: Float = 0.08, taps: UInt32 = 96) -> Self { Self(reach: reach, likeness: likeness, taps: taps) } }

extension imaging_relighting {
    public func plan(
        of scene: any MTLTexture, reading measures: [imaging_relighting_role: any MTLTexture], estimating present: imaging_present_light = .init(), under lamps: [imaging_relighting_lamp] = [],
        into results: [imaging_relighting_role: any MTLTexture]
    ) throws(RenderingError) -> Pass.Plan {
        try plan(of: scene, reading: measures, estimating: present, lit: lamps, into: results) { () throws(RenderingError) in
            try lamps.enumerated().forEach { index, lamp throws(RenderingError) in try SceneLamp(lamp.light).requirePortable(at: "lamps[\(index)].light") }
            return (lamps, [])
        }
    }

    public func plan(
        of scene: any MTLTexture, reading measures: [imaging_relighting_role: any MTLTexture], estimating present: imaging_present_light = .init(), under lamps: [RelightingLamp],
        into results: [imaging_relighting_role: any MTLTexture],
        opening open: (FieldPicture, any MTLDevice) throws(RenderingError) -> any MTLTexture = { picture, device throws(RenderingError) in try picture.texture(on: device) }
    ) throws(RenderingError) -> Pass.Plan {
        try plan(of: scene, reading: measures, estimating: present, lit: lamps.lazy.map(\.record), into: results) { () throws(RenderingError) in
            let bound = try lamps.enumerated().map { index, lamp throws(RenderingError) in
                do throws(RenderingError) {
                    let light = try lamp.light.binding(on: scene.device, opening: open)
                    var record = lamp.record
                    record.light = light.record
                    return (record: record, reaching: light.reaching)
                } catch .refused(let refusal) { throw .refused(refusal.inLamp(index, at: "light")) }
            }
            return (bound.map(\.record), bound.flatMap(\.reaching))
        }
    }

    private func plan(
        of scene: any MTLTexture, reading measures: [imaging_relighting_role: any MTLTexture], estimating present: imaging_present_light, lit lamps: some Collection<imaging_relighting_lamp>,
        into results: [imaging_relighting_role: any MTLTexture], binding bind: () throws(RenderingError) -> ([imaging_relighting_lamp], [any MTLResource])
    ) throws(RenderingError) -> Pass.Plan {
        try RenderingError.require(measures[.depth] != nil, .requiredInput)
        try RenderingError.require(measures[.picture] == nil && !results.isEmpty && results.keys.allSatisfy { $0 == .picture || $0 == .light }, .parameters)
        try RenderingError.require(results[.light] == nil || (measures[.light] == nil && present.taps > 0), .parameters)
        let inputs = measures.merging([.scene: scene]) { _, scene in scene }
        try RenderingError.requireMatchingExtent(Array(inputs.values) + results.values, scene)
        try RenderingError.require(lamps.count <= Int(shading_most_lamps), .capacity(lamps.count, limit: Int(shading_most_lamps)))
        var record = self
        record.lamps = UInt32(lamps.count)
        try RenderingError.require(none: record.refusals)
        try RenderingError.require(none: present.taps == 0 ? [] : present.refusals)
        try lamps.enumerated().forEach { index, lamp throws(RenderingError) in try lamp.refusals.first.map { RenderingError.refused($0.inLamp(index)) }?.raise() }
        let (bound, reaching) = try bind()
        return unsafe Pass.Plan(imaging_relight_plan, sampling: inputs, writing: results, reaching: reaching) { [record] arena in
            unsafe imaging_relit_scene(relighting: record, present: present, lamps: arena.buffer(bound))
        }
    }
}

extension RenderingError.Refusal {
    fileprivate func inLamp(_ index: Int, at member: String? = nil) -> Self {
        Self(reason, at: ["lamps[\(index)]", member, place].compactMap(\.self).joined(separator: "."), row: row, value: value, stating: description)
    }
}
