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
#include <utility>

#pragma clang assume_nonnull begin

namespace graphics::reconstruction {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Guide : std::uint8_t { color, normal, diffuse_albedo, specular_albedo, depth, motion, roughness, hit_distance, strength, overlay, reactive };

struct Temporal_frame {
    std::array<id<MTLTexture> _Nullable, std::to_underlying(Guide::reactive) + 1UZ> textures{};
    id<MTLTexture> _Nullable exposure{};
    simd_float4x4 world_to_view{};
    simd_float4x4 view_to_clip{};
    simd_float2 jitter_offset_pixels{};
    simd_float2 motion_vector_scale{1.0F, 1.0F};
    float pre_exposure{1.0F};
    bool depth_reversed{true};
    bool reset_history{};
};

struct Guide_binding {
    void (*describe)(MTLFXTemporalDenoisedScalerDescriptor*, MTLPixelFormat);
    MTLTextureUsage (*usage)(id<MTLFXTemporalDenoisedScalerBase>);
    void (*bind)(id<MTLFXTemporalDenoisedScalerBase>, id<MTLTexture> _Nullable);
};

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr std::array<Guide_binding, std::to_underlying(Guide::reactive) + 1UZ> guide_bindings{{
    {.describe = [](auto descriptor, auto format) static { descriptor.colorTextureFormat = format; },
        .usage = [](auto scaler) static { return scaler.colorTextureUsage; },
        .bind = [](auto scaler, auto texture) static { scaler.colorTexture = texture; }},
    {.describe = [](auto descriptor, auto format) static { descriptor.normalTextureFormat = format; },
        .usage = [](auto scaler) static { return scaler.normalTextureUsage; },
        .bind = [](auto scaler, auto texture) static { scaler.normalTexture = texture; }},
    {.describe = [](auto descriptor, auto format) static { descriptor.diffuseAlbedoTextureFormat = format; },
        .usage = [](auto scaler) static { return scaler.diffuseAlbedoTextureUsage; },
        .bind = [](auto scaler, auto texture) static { scaler.diffuseAlbedoTexture = texture; }},
    {.describe = [](auto descriptor, auto format) static { descriptor.specularAlbedoTextureFormat = format; },
        .usage = [](auto scaler) static { return scaler.specularAlbedoTextureUsage; },
        .bind = [](auto scaler, auto texture) static { scaler.specularAlbedoTexture = texture; }},
    {.describe = [](auto descriptor, auto format) static { descriptor.depthTextureFormat = format; },
        .usage = [](auto scaler) static { return scaler.depthTextureUsage; },
        .bind = [](auto scaler, auto texture) static { scaler.depthTexture = texture; }},
    {.describe = [](auto descriptor, auto format) static { descriptor.motionTextureFormat = format; },
        .usage = [](auto scaler) static { return scaler.motionTextureUsage; },
        .bind = [](auto scaler, auto texture) static { scaler.motionTexture = texture; }},
    {.describe = [](auto descriptor, auto format) static { descriptor.roughnessTextureFormat = format; },
        .usage = [](auto scaler) static { return scaler.roughnessTextureUsage; },
        .bind = [](auto scaler, auto texture) static { scaler.roughnessTexture = texture; }},
    {.describe =
            [](auto descriptor, auto format) static {
                descriptor.specularHitDistanceTextureFormat = format;
                descriptor.specularHitDistanceTextureEnabled = format != MTLPixelFormatInvalid;
            },
        .usage = [](auto scaler) static { return scaler.specularHitDistanceTextureUsage; },
        .bind = [](auto scaler, auto texture) static { scaler.specularHitDistanceTexture = texture; }},
    {.describe =
            [](auto descriptor, auto format) static {
                descriptor.denoiseStrengthMaskTextureFormat = format;
                descriptor.denoiseStrengthMaskTextureEnabled = format != MTLPixelFormatInvalid;
            },
        .usage = [](auto scaler) static { return scaler.denoiseStrengthMaskTextureUsage; },
        .bind = [](auto scaler, auto texture) static { scaler.denoiseStrengthMaskTexture = texture; }},
    {.describe =
            [](auto descriptor, auto format) static {
                descriptor.transparencyOverlayTextureFormat = format;
                descriptor.transparencyOverlayTextureEnabled = format != MTLPixelFormatInvalid;
            },
        .usage = [](auto scaler) static { return scaler.transparencyOverlayTextureUsage; },
        .bind = [](auto scaler, auto texture) static { scaler.transparencyOverlayTexture = texture; }},
    {.describe =
            [](auto descriptor, auto format) static {
                descriptor.reactiveMaskTextureFormat = format;
                descriptor.reactiveMaskTextureEnabled = format != MTLPixelFormatInvalid;
            },
        .usage = [](auto scaler) static { return scaler.reactiveMaskTextureUsage; },
        .bind = [](auto scaler, auto texture) static { scaler.reactiveMaskTexture = texture; }},
}};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto scales(id<MTLDevice> device, MTLSize input, id<MTLTexture> output) -> bool {
    const auto within = [least = [MTLFXTemporalDenoisedScalerDescriptor supportedInputContentMinScaleForDevice:device],
                            most = [MTLFXTemporalDenoisedScalerDescriptor supportedInputContentMaxScaleForDevice:device]](NSUInteger from, NSUInteger into) {
        const auto growth = static_cast<float>(into) / static_cast<float>(from);
        return growth >= least && growth <= most;
    };
    return within(input.width, output.width) && within(input.height, output.height);
}

inline auto create_scaler_descriptor(const std::array<MTLPixelFormat, std::to_underlying(Guide::reactive) + 1UZ>& formats, MTLSize input, id<MTLTexture> output, bool manual_exposure = false)
    -> MTLFXTemporalDenoisedScalerDescriptor* {
    MTLFXTemporalDenoisedScalerDescriptor* const descriptor = [MTLFXTemporalDenoisedScalerDescriptor new];
    std::ranges::for_each(std::views::zip(guide_bindings, formats), [&](const auto& entry) {
        const auto& [guide, format] = entry;
        guide.describe(descriptor, format);
    });
    descriptor.outputTextureFormat = output.pixelFormat;
    descriptor.inputWidth = input.width;
    descriptor.inputHeight = input.height;
    descriptor.outputWidth = output.width;
    descriptor.outputHeight = output.height;
    descriptor.autoExposureEnabled = !manual_exposure;
    return descriptor;
}

inline auto bind_scaler_frame(id<MTLFXTemporalDenoisedScalerBase> scaler, const Temporal_frame& frame, id<MTLTexture> output) -> void {
    std::ranges::for_each(std::views::zip(guide_bindings, frame.textures), [&](const auto& entry) {
        const auto& [guide, texture] = entry;
        guide.bind(scaler, texture);
    });
    scaler.outputTexture = output;
    scaler.exposureTexture = frame.exposure;
    scaler.preExposure = frame.pre_exposure;
    scaler.worldToViewMatrix = frame.world_to_view;
    scaler.viewToClipMatrix = frame.view_to_clip;
    scaler.jitterOffsetX = frame.jitter_offset_pixels.x;
    scaler.jitterOffsetY = frame.jitter_offset_pixels.y;
    scaler.motionVectorScaleX = frame.motion_vector_scale.x;
    scaler.motionVectorScaleY = frame.motion_vector_scale.y;
    scaler.depthReversed = frame.depth_reversed;
    scaler.shouldResetHistory = frame.reset_history;
}

}

#pragma clang assume_nonnull end
