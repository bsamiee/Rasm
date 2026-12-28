public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Jpeg_color_code { public var minimumCodedUnit: SIMD2<Int> { SIMD2(8 << Int(rawValue >> 8 & 3), 8 << Int(rawValue >> 12 & 3)) } }

extension Jpeg_parameters {
    public init(quality: Int32, color: Jpeg_color_code) {
        self.init()
        (self.quality, self.color) = (quality, color)
    }

    public func plan(of picture: any MTLTexture, generations: Int = 1, codedSize: SIMD2<Int>? = nil, into saved: any MTLTexture) -> Pass.Plan {
        let size = SIMD2<UInt32>(clamping: codedSize ?? .zero)
        let copy = imaging_jpeg_copy(save: .init(coding: self, left: 0, top: 0), width: size.x, height: size.y)
        return [imaging_jpeg_copy](repeating: copy, count: max(generations, 0)).plan(of: picture, into: saved)
    }
}

extension [imaging_jpeg_copy] {
    public func plan(of picture: any MTLTexture, into saved: any MTLTexture) -> Pass.Plan {
        Pass.Plan(reading: [imaging_jpeg_role.picture: .texture(picture)], writing: [.saved: .texture(saved)], library: .imaging) { request, storage, size, refusal in
            unsafe withUnsafeBufferPointer { copies in
                unsafe withUnsafePointer(to: imaging_jpeg_history(copies: copies.baseAddress, copy_count: copies.count)) { history in unsafe imaging_jpeg_plan(history, request, storage, size, refusal)
                }
            }
        }
    }
}
