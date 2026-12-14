@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DisplayEncoding {
    var linear: Self {
        switch self {
        case .linearSRGB, .srgb: .linearSRGB
        case .linearDisplayP3, .displayP3: .linearDisplayP3
        }
    }
}

extension PixelColorSpace {
    var displayEncoding: DisplayEncoding {
        switch self {
        case .extendedLinearSRGB: .linearSRGB
        case .extendedLinearDisplayP3: .linearDisplayP3
        case .displayP3: .displayP3
        case .extendedSRGB, .sRGB: .srgb
        }
    }

    func stored(in format: MTLPixelFormat) -> Self { format.appliesSRGBTransfer ? (self == .displayP3 || self == .extendedLinearDisplayP3 ? .extendedLinearDisplayP3 : .extendedLinearSRGB) : self }
}

extension MTLPixelFormat {
    var appliesSRGBTransfer: Bool {
        switch self {
        case .r8Unorm_srgb, .rg8Unorm_srgb, .bgra8Unorm_srgb, .rgba8Unorm_srgb, .bgra10_xr_srgb, .bgr10_xr_srgb, .bc1_rgba_srgb, .bc2_rgba_srgb, .bc3_rgba_srgb, .bc7_rgbaUnorm_srgb, .eac_rgba8_srgb,
            .etc2_rgb8_srgb, .etc2_rgb8a1_srgb, .astc_4x4_srgb, .astc_5x4_srgb, .astc_5x5_srgb, .astc_6x5_srgb, .astc_6x6_srgb, .astc_8x5_srgb, .astc_8x6_srgb, .astc_8x8_srgb, .astc_10x5_srgb,
            .astc_10x6_srgb, .astc_10x8_srgb, .astc_10x10_srgb, .astc_12x10_srgb, .astc_12x12_srgb:
            true
        default: false
        }
    }
}
