#pragma once

#include <Metal/MTLPixelFormat.h>
#import <Metal/MTLTexture.h>
#include <Metal/MTLTypes.h>
#import <MetalFX/MetalFX.h>
#include <objc/objc.h>
#include <simd/simd.h>
#include <simd/types.h>
#include <simd/vector_types.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <ranges>
#include <tuple>
#include <utility>

#pragma clang assume_nonnull begin

namespace graphics::denoising {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Guide : std::uint8_t { color, normal, diffuse_albedo, specular_albedo, depth, motion, roughness, hit_distance, strength, overlay, reactive };

struct Temporal_frame {
    std::array<id<MTLTexture> _Nullable, std::to_underlying(Guide::reactive) + 1UZ> textures{};
    id<MTLTexture> _Nullable exposure{};
    simd_float4x4 world_to_view{};
    simd_float4x4 view_to_clip{};
    simd_float2 unshift_pixels{};
    simd_float2 motion_to_previous_pixels{1.0F, 1.0F};
    float pre_exposure{1.0F};
    bool farthest_is_zero{true};
    bool restarts{};
};

struct Guide_slot {

    void (*describe)(MTLFXTemporalDenoisedScalerDescriptor*, MTLPixelFormat);
    MTLTextureUsage (*usage)(id<MTLFXTemporalDenoisedScalerBase>);
    void (*bind)(id<MTLFXTemporalDenoisedScalerBase>, id<MTLTexture> _Nullable);
};

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr std::array<Guide_slot, std::to_underlying(Guide::reactive) + 1UZ> guide_slots{{
    {.describe = [](auto made, auto format) static { made.colorTextureFormat = format; },
        .usage = [](auto held) static { return held.colorTextureUsage; },
        .bind = [](auto held, auto texture) static { held.colorTexture = texture; }},
    {.describe = [](auto made, auto format) static { made.normalTextureFormat = format; },
        .usage = [](auto held) static { return held.normalTextureUsage; },
        .bind = [](auto held, auto texture) static { held.normalTexture = texture; }},
    {.describe = [](auto made, auto format) static { made.diffuseAlbedoTextureFormat = format; },
        .usage = [](auto held) static { return held.diffuseAlbedoTextureUsage; },
        .bind = [](auto held, auto texture) static { held.diffuseAlbedoTexture = texture; }},
    {.describe = [](auto made, auto format) static { made.specularAlbedoTextureFormat = format; },
        .usage = [](auto held) static { return held.specularAlbedoTextureUsage; },
        .bind = [](auto held, auto texture) static { held.specularAlbedoTexture = texture; }},
    {.describe = [](auto made, auto format) static { made.depthTextureFormat = format; },
        .usage = [](auto held) static { return held.depthTextureUsage; },
        .bind = [](auto held, auto texture) static { held.depthTexture = texture; }},
    {.describe = [](auto made, auto format) static { made.motionTextureFormat = format; },
        .usage = [](auto held) static { return held.motionTextureUsage; },
        .bind = [](auto held, auto texture) static { held.motionTexture = texture; }},
    {.describe = [](auto made, auto format) static { made.roughnessTextureFormat = format; },
        .usage = [](auto held) static { return held.roughnessTextureUsage; },
        .bind = [](auto held, auto texture) static { held.roughnessTexture = texture; }},
    {.describe =
            [](auto made, auto format) static {
                made.specularHitDistanceTextureFormat = format;
                made.specularHitDistanceTextureEnabled = format != MTLPixelFormatInvalid;
            },
        .usage = [](auto held) static { return held.specularHitDistanceTextureUsage; },
        .bind = [](auto held, auto texture) static { held.specularHitDistanceTexture = texture; }},
    {.describe =
            [](auto made, auto format) static {
                made.denoiseStrengthMaskTextureFormat = format;
                made.denoiseStrengthMaskTextureEnabled = format != MTLPixelFormatInvalid;
            },
        .usage = [](auto held) static { return held.denoiseStrengthMaskTextureUsage; },
        .bind = [](auto held, auto texture) static { held.denoiseStrengthMaskTexture = texture; }},
    {.describe =
            [](auto made, auto format) static {
                made.transparencyOverlayTextureFormat = format;
                made.transparencyOverlayTextureEnabled = format != MTLPixelFormatInvalid;
            },
        .usage = [](auto held) static { return held.transparencyOverlayTextureUsage; },
        .bind = [](auto held, auto texture) static { held.transparencyOverlayTexture = texture; }},
    {.describe =
            [](auto made, auto format) static {
                made.reactiveMaskTextureFormat = format;
                made.reactiveMaskTextureEnabled = format != MTLPixelFormatInvalid;
            },
        .usage = [](auto held) static { return held.reactiveMaskTextureUsage; },
        .bind = [](auto held, auto texture) static { held.reactiveMaskTexture = texture; }},
}};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto described(const std::array<MTLPixelFormat, std::to_underlying(Guide::reactive) + 1UZ>& formats, MTLSize input, id<MTLTexture> output, bool exposed = false)
    -> MTLFXTemporalDenoisedScalerDescriptor* {
    MTLFXTemporalDenoisedScalerDescriptor* const made = [MTLFXTemporalDenoisedScalerDescriptor new];
    std::ranges::for_each(std::views::zip(guide_slots, formats), [&](const auto& pair) { std::get<0>(pair).describe(made, std::get<1>(pair)); });
    made.outputTextureFormat = output.pixelFormat;
    made.inputWidth = input.width;
    made.inputHeight = input.height;
    made.outputWidth = output.width;
    made.outputHeight = output.height;
    made.autoExposureEnabled = !exposed;
    return made;
}

inline auto required_usage(id<MTLFXTemporalDenoisedScalerBase> scaler, const std::array<MTLPixelFormat, std::to_underlying(Guide::reactive) + 1UZ>& formats) -> MTLTextureUsage {
    return std::ranges::fold_left(std::views::zip(guide_slots, formats), MTLTextureUsageUnknown, [&](MTLTextureUsage held, const auto& pair) {
        return held | (std::get<1>(pair) != MTLPixelFormatInvalid ? std::get<0>(pair).usage(scaler) : MTLTextureUsageUnknown);
    });
}

inline auto apply(id<MTLFXTemporalDenoisedScalerBase> scaler, const Temporal_frame& frame, id<MTLTexture> output) -> void {
    std::ranges::for_each(std::views::zip(guide_slots, frame.textures), [&](const auto& pair) { std::get<0>(pair).bind(scaler, std::get<1>(pair)); });
    scaler.outputTexture = output;
    scaler.exposureTexture = frame.exposure;
    scaler.preExposure = frame.pre_exposure;
    scaler.worldToViewMatrix = frame.world_to_view;
    scaler.viewToClipMatrix = frame.view_to_clip;
    scaler.jitterOffsetX = frame.unshift_pixels.x;
    scaler.jitterOffsetY = frame.unshift_pixels.y;
    scaler.motionVectorScaleX = frame.motion_to_previous_pixels.x;
    scaler.motionVectorScaleY = frame.motion_to_previous_pixels.y;
    scaler.depthReversed = frame.farthest_is_zero;
    scaler.shouldResetHistory = frame.restarts;
}

}

#pragma clang assume_nonnull end
