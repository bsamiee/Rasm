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
        brushes: [(any MTLTexture)?] = [], wet depth: Float = 0, left medium: Int = 0, moving field: shading_motion_field = .init(), interval: Float = 0, surface: imaging_paint_map = .relief,
        into results: [imaging_paint_role: any MTLTexture], making made: Set<imaging_paint_role> = [], on stream: Pass.Plan.Stream? = nil, step: Int? = nil
    ) throws(RenderingError) -> Pass.Plan {
        let limit = Int(imaging_paint_limit.media.rawValue)
        try RenderingError.require((1...limit).contains(media.count), .capacity(media.count, limit: limit))
        try RenderingError.require((0...media.count).contains(medium) && steps.count <= Int(UInt32.max), .parameters)
        try RenderingError.require(none: refusals)
        let slots = Int(imaging_paint_limit.drawings.rawValue)
        let first = try RenderingError.require(imaging_paint_role(rawValue: imaging_paint_role.drawings.rawValue + UInt32(2 * slots)), or: .unmet(.parameters))
        var read = try imaging_paint_role.drawings.numbering(pairs: drawings, limit: slots) { ($0.deposit, $0.contact) }
        try read.merge(first.numbering(brushes, limit: Int(imaging_paint_limit.brushes.rawValue))) { _, brush in brush }
        read.merge(pictures) { _, given in given }
        read[.picture] = picture ?? pictures[.picture]
        return Pass.Plan(reading: read.resources, writing: results.resources, making: made, stream: stream, step: step, library: .imaging) { request, storage, bytes, refusal in
            media.withUnsafeBufferPointer { media in
                steps.withUnsafeBufferPointer { steps in
                    var work = unsafe imaging_paint_work(
                        sheet: sheet, light: light, map: surface, depth: depth, before: UInt32(medium), interval: interval, motion: field, media: media.baseAddress, medium_count: UInt32(media.count),
                        steps: steps.baseAddress, step_count: UInt32(steps.count))
                    return unsafe imaging_paint_plan(&work, request, storage, bytes, refusal)
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_paint_role: @retroactive CodingKeyRepresentable {}

extension RawRepresentable<UInt32> where Self: Hashable {
    func numbering<Pair, Value>(pairs: [Pair], limit: Int, by split: (Pair) -> (Value, Value)) throws(RenderingError) -> [Self: Value] {
        try RenderingError.require(pairs.count <= limit, .capacity(pairs.count, limit: limit))
        let values = [Value](capacity: 2 * pairs.count) { output in
            pairs.forEach { pair in
                let (first, second) = split(pair)
                output.append(first)
                output.append(second)
            }
        }
        return try numbering(values)
    }
}
