public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ImagePainting: Sendable {
    @MemberwiseInit(.public) public struct Layer: Sendable {
        public var medium: imaging_paint_medium
        public var steps: [imaging_paint_step]
    }

    public var sheet: imaging_paint_sheet
    public var layers: [Layer]
    public var light: Sheet_light = Sheet_light(toward: .init(x: 0, y: 0, z: 1), ambient: 1, spread: 0, polarized: 0, behind: 0)

    public func plan(
        of picture: (any MTLTexture)? = nil, reading pictures: [imaging_paint_role: any MTLTexture] = [:], along drawings: [(deposit: (any MTLTexture)?, contact: (any MTLTexture)?)] = [],
        wet depth: Float = 0, left layer: Int = 0, moving field: motion_field = .init(), interval: Float = 0, into results: [imaging_paint_role: any MTLTexture], making made: Set<imaging_paint_role> = [],
        on stream: Pass.Plan.Stream? = nil, step: Int? = nil
    ) throws(RenderingError) -> Pass.Plan {
        let drawn = try imaging_paint_role.drawings.numbering(drawings.flatMap { drawing in [drawing.deposit, drawing.contact] }, limit: 2 * Int(imaging_paint_limit_drawings.rawValue))
        let read = drawn.merging(pictures.mapValues(Optional.some)) { _, given in given }.merging([.picture: picture ?? pictures[.picture]]) { _, given in given }
        let steps = layers.enumerated().flatMap { index, layer in
            layer.steps.map { step in
                var step = step
                step.medium = UInt32(clamping: index)
                return step
            }
        }
        return Pass.Plan(
            reading: read.mapValues { texture in texture.map { .texture($0) } }, writing: results.mapValues { .texture($0) }, making: made, stream: stream, step: step, library: .imaging
        ) { [sheet, light, media = layers.map(\.medium)] request, storage, size, refusal in
            let arena = RecordArena()
            let work = unsafe imaging_paint_work(
                sheet: sheet, light: light, depth: depth, before: UInt32(clamping: layer), interval: interval, motion: field, media: arena.list(media), medium_count: UInt32(media.count),
                steps: arena.list(steps), step_count: UInt32(steps.count))
            return unsafe withExtendedLifetime(arena) { unsafe withUnsafePointer(to: work) { work in unsafe imaging_paint_plan(work, request, storage, size, refusal) } }
        }
    }
}
