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
        wet depth: Float = 0, left medium: Int = 0, moving field: shading_motion_field = .init(), interval: Float = 0, surface: imaging_paint_map = .relief,
        into results: [imaging_paint_role: any MTLTexture], making made: Set<imaging_paint_role> = [], on stream: Pass.Plan.Stream? = nil, step: Int? = nil
    ) throws(RenderingError) -> Pass.Plan {
        let drawn = try imaging_paint_role.drawings.numbering(drawings.flatMap { drawing in [drawing.deposit, drawing.contact] }, limit: 2 * Int(imaging_paint_limit_drawings.rawValue))
        var read = drawn.merging(pictures) { _, given in given }
        read[.picture] = picture ?? pictures[.picture]
        return Pass.Plan(reading: read.resources, writing: results.mapValues { .texture($0) }, making: made, stream: stream, step: step, library: .imaging) {
            [sheet, media, steps, light] request, storage, size, refusal in
            @unsafe func plan(_ materials: UnsafePointer<imaging_paint_medium>, _ actions: UnsafePointer<imaging_paint_step>) -> Int {
                var work = unsafe imaging_paint_work(
                    sheet: sheet, light: light, map: surface, depth: depth, before: UInt32(clamping: medium), interval: interval, motion: field, media: media.isEmpty ? nil : materials,
                    medium_count: UInt32(media.count), steps: steps.isEmpty ? nil : actions, step_count: UInt32(steps.count))
                return unsafe imaging_paint_plan(&work, request, storage, size, refusal)
            }
            return unsafe plan(media, steps)
        }
    }
}
