internal import Foundation
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [JPEG]

extension imaging_jpeg_color { public var minimumCodedUnit: SIMD2<Int> { SIMD2(8 << Int(rawValue >> 8 & 3), 8 << Int(rawValue >> 12 & 3)) } }

extension imaging_jpeg_copy {
    public init(quality: Int32, color: imaging_jpeg_color = .ycbcr_420, size: SIMD2<UInt32> = .zero, cut: SIMD2<UInt32> = .zero) {
        self.init()
        (coding.quality, coding.color) = (quality, color)
        (left, top, width, height) = (cut.x, cut.y, size.x, size.y)
    }
}

extension [imaging_jpeg_copy] {
    public func plan(of picture: any MTLTexture, holding pixels: shading_color_pixel, into saved: any MTLTexture) -> Pass.Plan {
        Pass.Plan(reading: [imaging_jpeg_role.picture: .texture(picture)], writing: [.saved: .texture(saved)], library: .imaging) { request, storage, size, refusal in
            self.withUnsafeBufferPointer { copies in
                var history = unsafe imaging_jpeg_history(copies: copies.baseAddress, copy_count: copies.count, pixels: pixels)
                return unsafe imaging_jpeg_plan(&history, request, storage, size, refusal)
            }
        }
    }
}

// --- [STREAMS]

extension imaging_canvas {
    func following<Record: BitwiseCopyable>(
        _ record: Record, _ members: [FieldMember<Record>], over picture: any MTLTexture, types: FieldTypes = .shared, made: (any PictureSource) throws(RenderingError) -> any MTLTexture
    ) throws(RenderingError) -> (record: Record, fields: Data, pictures: [any MTLTexture]) {
        let (lowered, pictures) = try AuthoredRecord(record, members).chain(on: self, over: picture, types: types, made: made)
        try RenderingError.require(!lowered.readsContent, .requiredInput)
        let value = unsafe lowered.bytes.withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: Record.self) }
        return (value, lowered.chain, pictures)
    }
}

extension imaging_codec_measurement: FieldRecord {}

extension Field { public static func coded(_ quantity: imaging_codec_quantity) -> Self { Self(imaging_codec_measurement(quantity: quantity)) } }

extension imaging_codec_stream {
    public func plan(
        of picture: any MTLTexture, holding pixels: shading_color_pixel, reading given: [imaging_codec_role: any MTLTexture] = [:], following members: [FieldMember<Self>] = [],
        on stream: Pass.Plan.Stream, step: Int? = nil, writing: [imaging_codec_role: any MTLTexture] = [:], making: Set<imaging_codec_role> = [],
        made: (any PictureSource) throws(RenderingError) -> any MTLTexture = { _ throws(RenderingError) in throw .unmet(.requiredInput) }
    ) throws(RenderingError) -> Pass.Plan {
        let canvas = imaging_canvas(extent: .zero, time: time, shutter: 0)
        let (record, fields, pictures) = try canvas.following(self, members, over: picture, types: .coded, made: made)
        let reading = try imaging_codec_role.followed.resources(following: pictures, beside: given.merging([.picture: picture]) { _, picture in picture })
        return unsafe Pass.Plan(imaging_codec_plan, size: picture.extent, reading: reading, writing: writing.resources, making: making, stream: stream, step: step, library: .imaging) { arena in
            unsafe imaging_codec(stream: record, fields: arena.chain(fields), pixels: pixels)
        }
    }
}

extension FieldTypes { fileprivate static let coded = unsafe Self(count: 1) { unsafe imaging_codec_measurement_type() } }

// --- [PLAYBACK]

extension imaging_video {
    public static let driveCount = 0...(imaging_video_role.first_drive.rawValue...imaging_video_role.fourth_drive.rawValue).count

    public init(
        path: imaging_video_path, display: imaging_display = .init(), view: imaging_display_viewing = .init(), seconds: Double = 0, interval: Float = 0, wear: Float = 0,
        origin: shading_kernel_origin = .init(), whole: shading_kernel_origin = .init()
    ) { self.init(seconds: seconds, path: path, display: display, view: view, interval: interval, wear: wear, width: 0, height: 0, origin: origin, whole: whole) }

    public static func inputs(
        drives: [(any MTLTexture)?] = [], later: (any MTLTexture)? = nil, tile: (any MTLTexture)? = nil, wall: (any MTLTexture)? = nil
    ) throws(RenderingError) -> [imaging_video_role: Pass.Plan.Resource] {
        let pictures: [imaging_video_role: (any MTLTexture)?] = [.later: later, .tile: tile, .wall: wall]
        return try imaging_video_role.first_drive.numbering(drives, limit: driveCount.upperBound).merging(pictures) { _, picture in picture }.resources
    }

    public func plan(
        of light: (any MTLTexture)? = nil, reading inputs: [imaging_video_role: Pass.Plan.Resource] = [:], into seen: any MTLTexture, keeping signals: [imaging_video_role: any MTLTexture] = [:],
        making: Set<imaging_video_role> = [], on stream: Pass.Plan.Stream? = nil, step: Int? = nil
    ) -> Pass.Plan {
        var record = self
        var reading = inputs
        let role: imaging_video_role = path.standard.raster.lines > 0 ? .picture : .shown
        reading[role] = light.map { .texture($0) } ?? reading[role]
        let shown = role == .shown ? reading[role]?.texture : nil
        (record.width, record.height) = shown.map { (UInt32($0.width), UInt32($0.height)) } ?? (width, height)
        var writing = signals.resources
        writing[.seen] = .texture(seen)
        return Pass.Plan(unsafe imaging_video_plan, record, size: seen.extent, reading: reading, writing: writing, making: making, stream: stream, step: step, library: .imaging)
    }
}
