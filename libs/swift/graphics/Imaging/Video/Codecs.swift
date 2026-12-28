public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [VALUES] --------------------------------------------------------------------------

extension FieldTypes { fileprivate static let coded = unsafe Self(count: 1) { unsafe imaging_codec_measurement_type() } }

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [JPEG]

extension Jpeg_color_code { public var minimumCodedUnit: SIMD2<Int> { SIMD2(8 << Int(rawValue >> 8 & 3), 8 << Int(rawValue >> 12 & 3)) } }

extension imaging_jpeg_copy {
    public init(quality: Int32, color: Jpeg_color_code = .yCbCr420, size: SIMD2<UInt32> = .zero, cut: SIMD2<UInt32> = .zero) {
        self.init()
        (save.coding.quality, save.coding.color) = (quality, color)
        (save.left, save.top, width, height) = (cut.x, cut.y, size.x, size.y)
    }
}

extension [imaging_jpeg_copy] {
    public func plan(of picture: any MTLTexture, into saved: any MTLTexture) -> Pass.Plan {
        Pass.Plan(reading: [imaging_jpeg_role.picture: .texture(picture)], writing: [.saved: .texture(saved)], library: .imaging) { request, storage, size, refusal in
            unsafe withUnsafeBufferPointer { copies in
                unsafe withUnsafePointer(to: imaging_jpeg_history(copies: copies.baseAddress, copy_count: copies.count)) { history in unsafe imaging_jpeg_plan(history, request, storage, size, refusal) }
            }
        }
    }
}

// --- [STREAMS]

extension imaging_codec_measurement: FieldRecord {}

extension Field { public static func coded(_ quantity: imaging_codec_quantity) -> Self { Self(imaging_codec_measurement(quantity: quantity)) } }

extension imaging_codec_stream {
    public func plan(
        of picture: any MTLTexture, reading given: [imaging_codec_role: any MTLTexture] = [:], following controls: [FieldControl] = [], on stream: Pass.Plan.Stream, step: Int? = nil,
        made: (any PictureSource) throws(RenderingError) -> any MTLTexture = { _ throws(RenderingError) in throw .unmet(.requiredInput) }
    ) throws(RenderingError) -> Pass.Plan {
        let canvas = imaging_canvas(extent: .zero, time: time, shutter: 0)
        let (record, pictures) = try AuthoredRecord(self, controls.map(FieldMember.control)).chain(on: canvas, over: picture, types: .coded, made: made)
        try RenderingError.require(!record.readsContent, .requiredInput)
        let followed = zip(imaging_codec_role_followed.rawValue..., pictures).map { role, picture in (imaging_codec_role(rawValue: role), picture) }
        let fields = given.merging(followed) { _, followed in followed }.merging([imaging_codec_role_picture: picture]) { _, picture in picture }
        return Pass.Plan(size: SIMD2(picture.width, picture.height), reading: fields.mapValues { .texture($0) }, stream: stream, step: step, library: .imaging) { request, storage, size, refusal in
            unsafe record.chain.withUnsafeBytes { chain in
                unsafe withUnsafePointer(to: imaging_codec(stream: self, fields: chain.isEmpty ? nil : chain.baseAddress)) { clip in unsafe imaging_codec_plan(clip, request, storage, size, refusal) }
            }
        }
    }
}
