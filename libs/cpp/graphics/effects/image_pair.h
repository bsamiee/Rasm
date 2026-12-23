#pragma once

#ifdef __METAL_VERSION__

#include "graphics/shading/color.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Pair_location {
    float2 uv;
    float2 extent;
    float2 from_extent;
    float2 to_extent;
    float2 pixel_size = float2(1.0F);
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto pair_texture_extent(const metal::texture2d<float> texture) -> float2 { return metal::is_null_texture(texture) ? float2(0.0F) : float2(texture_extent(texture)); }

static inline auto pair_texture_sample(const metal::texture2d<float> texture,
    const float2 uv,
    const metal_pixel_encoding stored = {},
    const bool manual_filter = false,
    const metal_sampling_code reconstruction = metal_sampling_code_linear,
    const int reach = 2) -> float4 {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    constexpr auto clamp = metal_wrap_mode_code_clamp;
    const bool software = manual_filter || reconstruction != metal_sampling_code_linear || transferred(stored.encoding) || stored.alpha == metal_pixel_alpha_straight;
    const auto decoded = [stored](const float4 pixel) { return display_decoded(pixel, stored); };
    return metal::is_null_texture(texture) || !present(uv) ? float4(0.0F)
           : software                                      ? sampled_associated(texture, metal::saturate(uv) * float2(texture_extent(texture)), reconstruction, reach, clamp, clamp, decoded)
                                                           : decoded(texture.sample(linear, uv));
}

static inline auto pair_texture_endpoint(
    const metal::texture2d<float> image, const float2 extent, const uint2 at, const metal_pixel_encoding input, const metal_pixel_encoding output, const bool manual_filter = false) -> float4 {
    const auto aligned = [&] {
        const float4 texel = image.read(at);
        const bool preserve = input.encoding == output.encoding && input.alpha == output.alpha;
        const bool straight = input.alpha == metal_pixel_alpha_straight && output.alpha == metal_pixel_alpha_straight;
        return preserve   ? float4(texel.rgb, output.alpha == metal_pixel_alpha_opaque ? 1.0F : texel.a)
               : straight ? float4(display_encoded(display_decoded(texel.rgb, input.encoding), output.encoding), texel.a)
                          : display_encoded(display_decoded(texel, input), output);
    };
    return metal::all(pair_texture_extent(image) == extent) ? aligned() : display_encoded(pair_texture_sample(image, (float2(at) + 0.5F) / extent, input, manual_filter), output);
}

static inline auto pair_edge_envelope(const float2 uv, const float2 reach) -> float {
    const float2 inset = safe_div(metal::min(uv, 1.0F - uv), metal::abs(reach), float2(1.0F));
    return metal::saturate(metal::min(inset.x, inset.y));
}

template <typename Sources>
static inline auto pair_mix(const thread Sources& sources, const float2 from, const float2 to, const float weight) -> float4 {
    return weight <= 0.0F ? sources.from(from) : weight >= 1.0F ? sources.to(to) : metal::mix(sources.from(from), sources.to(to), weight);
}

template <typename Sources>
static inline auto displaced_pair(const thread Sources& sources, const float2 uv, const float2 travel, const float progress, const float weight) -> float4 {
    return pair_mix(sources, metal::fma(travel, float2(progress), uv), metal::fma(travel, float2(progress - 1.0F), uv), weight);
}

template <typename Endpoint, typename Apply>
static inline auto pair_transition(const float progress, const Endpoint endpoint, const Apply apply) -> float4 {
    return progress <= 0.0F ? endpoint(false) : progress >= 1.0F ? endpoint(true) : apply();
}

#endif
