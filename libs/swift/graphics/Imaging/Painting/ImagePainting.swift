public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ImagePainting: Sendable {
    @MemberwiseInit(.public) public struct Stroke: Sendable {
        public var deposit: any MTLTexture
        public var contact: (any MTLTexture)? = nil
    }

    @MemberwiseInit(.public) public struct Layers: Sendable {
        public var painting: any MTLTexture
        public var ground: any MTLTexture
        public var wet: Float = 0
    }

    public var palette: imaging_paint_palette
    public var sheet: imaging_paint_sheet
    public var water: imaging_paint_water
    public var steps: [imaging_paint_step]
    public var light: Sheet_light = Sheet_light(toward: .init(x: 0, y: 0, z: 1), ambient: 1, spread: 0, polarized: 0, behind: 0)
    public var relief: (any MTLTexture)? = nil
    public var regions: (any MTLTexture)? = nil
    public var form: (any MTLTexture)? = nil
    public var air: (any MTLTexture)? = nil
    public var strokes: [Stroke] = []

    public func plan(
        of picture: (any MTLTexture)? = nil, over earlier: Layers? = nil, into pictures: [imaging_paint_role: any MTLTexture], making made: Set<imaging_paint_role> = []
    ) -> Pass.Plan {
        let drawn = strokes.enumerated().flatMap { index, stroke in
            [(0, Optional(stroke.deposit)), (1, stroke.contact)].compactMap { place, texture in
                imaging_paint_role(rawValue: imaging_paint_role.drawings.rawValue + 2 * UInt32(index) + place).map { role in (role, texture) }
            }
        }
        let fields: [imaging_paint_role: (any MTLTexture)?] = [
            .picture: picture, .relief: relief, .regions: regions, .form: form, .air: air, .painted_before: earlier?.painting, .ground_before: earlier?.ground
        ]
        return Pass.Plan(
            reading: fields.merging(drawn) { field, _ in field }.mapValues { field in field.map { .texture($0) } }, writing: pictures.mapValues { .texture($0) }, making: made, library: .imaging
        ) { [palette, sheet, water, light, steps, labeled = regions.labeled, wet = earlier?.wet ?? 0] request, storage, size, refusal in
            unsafe steps.withUnsafeBufferPointer { steps in
                let work = unsafe imaging_paint_work(
                    palette: palette, sheet: sheet, water: water, light: light, depth: wet, labeled: labeled, steps: steps.baseAddress, step_count: UInt32(steps.count))
                return unsafe withUnsafePointer(to: work) { work in unsafe imaging_paint_plan(work, request, storage, size, refusal) }
            }
        }
    }
}
