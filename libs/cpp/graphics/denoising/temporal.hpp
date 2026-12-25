#pragma once

#import <Metal/MTLTexture.h>
#import <MetalFX/MetalFX.h>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <ranges>
#include <tuple>
#include <utility>
#include <Metal/MTLPixelFormat.h>
#include <Metal/MTLTypes.h>
#include <objc/objc.h>
#include <simd/types.h>
#include <simd/vector_types.h>

#pragma clang assume_nonnull begin

namespace graphics::denoising {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Guide : std::uint8_t { color, normal, diffuse_albedo, specular_albedo, depth, motion, roughness, hit_distance, strength, overlay, reactive };

template <typename Value>
using Per_guide = std::array<Value, std::to_underlying(Guide::reactive) + 1UZ>;

struct Temporal_frame {
    Per_guide<id<MTLTexture> _Nullable> textures{};
    id<MTLTexture> _Nullable exposure{};
    simd_float4x4 world_to_view;
    simd_float4x4 view_to_clip;
    simd_float2 unshift_pixels{};
    simd_float2 motion_to_previous_pixels{1.0F, 1.0F};
    float pre_exposure{1.0F};
    bool farthest_is_zero{true};
    bool restarts{};
};

struct Guide_slot {
    using Descriptor = MTLFXTemporalDenoisedScalerDescriptor*;
    using Scaler = id<MTLFXTemporalDenoisedScalerBase>;

    void (*describe)(Descriptor, MTLPixelFormat);
    MTLTextureUsage (*usage)(Scaler);
    void (*bind)(Scaler, id<MTLTexture> _Nullable);
};

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr Per_guide<Guide_slot> guide_slots{{
    {[](auto made, auto format) static { made.colorTextureFormat = format; }, [](auto held) static { return held.colorTextureUsage; }, [](auto held, auto texture) static { held.colorTexture = texture; }},
    {[](auto made, auto format) static { made.normalTextureFormat = format; }, [](auto held) static { return held.normalTextureUsage; }, [](auto held, auto texture) static { held.normalTexture = texture; }},
    {[](auto made, auto format) static { made.diffuseAlbedoTextureFormat = format; }, [](auto held) static { return held.diffuseAlbedoTextureUsage; }, [](auto held, auto texture) static { held.diffuseAlbedoTexture = texture; }},
    {[](auto made, auto format) static { made.specularAlbedoTextureFormat = format; }, [](auto held) static { return held.specularAlbedoTextureUsage; }, [](auto held, auto texture) static { held.specularAlbedoTexture = texture; }},
    {[](auto made, auto format) static { made.depthTextureFormat = format; }, [](auto held) static { return held.depthTextureUsage; }, [](auto held, auto texture) static { held.depthTexture = texture; }},
    {[](auto made, auto format) static { made.motionTextureFormat = format; }, [](auto held) static { return held.motionTextureUsage; }, [](auto held, auto texture) static { held.motionTexture = texture; }},
    {[](auto made, auto format) static { made.roughnessTextureFormat = format; }, [](auto held) static { return held.roughnessTextureUsage; }, [](auto held, auto texture) static { held.roughnessTexture = texture; }},
    {[](auto made, auto format) static { made.specularHitDistanceTextureFormat = format; made.specularHitDistanceTextureEnabled = format != MTLPixelFormatInvalid; }, [](auto held) static { return held.specularHitDistanceTextureUsage; }, [](auto held, auto texture) static { held.specularHitDistanceTexture = texture; }},
    {[](auto made, auto format) static { made.denoiseStrengthMaskTextureFormat = format; made.denoiseStrengthMaskTextureEnabled = format != MTLPixelFormatInvalid; }, [](auto held) static { return held.denoiseStrengthMaskTextureUsage; }, [](auto held, auto texture) static { held.denoiseStrengthMaskTexture = texture; }},
    {[](auto made, auto format) static { made.transparencyOverlayTextureFormat = format; made.transparencyOverlayTextureEnabled = format != MTLPixelFormatInvalid; }, [](auto held) static { return held.transparencyOverlayTextureUsage; }, [](auto held, auto texture) static { held.transparencyOverlayTexture = texture; }},
    {[](auto made, auto format) static { made.reactiveMaskTextureFormat = format; made.reactiveMaskTextureEnabled = format != MTLPixelFormatInvalid; }, [](auto held) static { return held.reactiveMaskTextureUsage; }, [](auto held, auto texture) static { held.reactiveMaskTexture = texture; }},
}};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto described(const Per_guide<MTLPixelFormat>& formats, MTLSize input, id<MTLTexture> output, bool exposed = false) -> MTLFXTemporalDenoisedScalerDescriptor* {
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

inline auto required_usage(id<MTLFXTemporalDenoisedScalerBase> scaler, const Per_guide<MTLPixelFormat>& formats) -> MTLTextureUsage {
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
