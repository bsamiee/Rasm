internal import Encoding
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct ImagePainting: Ranged, RecordGroup, Sendable {
    public var sheet: imaging_paint_sheet
    public var media: [imaging_paint_medium]
    public var steps: [imaging_paint_step]
    public var light: imaging_sheet_light = imaging_sheet_light(toward: .init(x: 0, y: 0, z: 1), ambient: 1, spread: 0, polarized: 0, behind: 0)

    public mutating func hold(in holder: inout RecordHolder) {
        holder.hold(&sheet)
        holder.hold(&media)
        holder.hold(&steps)
        holder.hold(&light)
    }

    public func plan(
        of picture: (any MTLTexture)? = nil, reading pictures: [imaging_paint_role: any MTLTexture] = [:], along drawings: [(deposit: (any MTLTexture)?, contact: (any MTLTexture)?)] = [],
        wet depth: Float = 0, left medium: Int = 0, moving field: shading_motion_field = .init(), interval: Float = 0, surface: imaging_paint_map = .relief, into results: [imaging_paint_role: any MTLTexture],
        making made: Set<imaging_paint_role> = [], on stream: Pass.Plan.Stream? = nil, step: Int? = nil
    ) throws(RenderingError) -> Pass.Plan {
        let drawn = try imaging_paint_role.drawings.numbering(drawings.flatMap { drawing in [drawing.deposit, drawing.contact] }, limit: 2 * Int(imaging_paint_limit_drawings.rawValue))
        let given: [imaging_paint_role: (any MTLTexture)?] = pictures.mapValues { texture in texture }
        let shown: [imaging_paint_role: (any MTLTexture)?] = [.picture: picture ?? pictures[.picture]]
        let read = drawn.merging(given) { _, given in given }.merging(shown) { _, shown in shown }
        return Pass.Plan(reading: read.mapValues { texture in texture.map { .texture($0) } }, writing: results.mapValues { .texture($0) }, making: made, stream: stream, step: step, library: .imaging)
        { [sheet, media, steps, light] request, storage, size, refusal in
            let arena = RecordArena()
            let work = unsafe imaging_paint_work(
                sheet: sheet, light: light, map: surface, depth: depth, before: UInt32(clamping: medium), interval: interval, motion: field, media: arena.list(media), medium_count: UInt32(media.count),
                steps: arena.list(steps), step_count: UInt32(steps.count))
            return withExtendedLifetime(arena) { withUnsafePointer(to: work) { work in unsafe imaging_paint_plan(work, request, storage, size, refusal) } }
        }
    }
}
