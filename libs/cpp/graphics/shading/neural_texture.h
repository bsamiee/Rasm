#pragma once

#include "neural_network.h"
#include "parameter.h"
#include "primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { neural_texture_spacing = 4, neural_texture_layers = 2, neural_texture_inputs = 48 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct metal_neural_texture {
#ifdef __METAL_VERSION__
    metal::texture2d_array<half> fine;
    metal::texture2d_array<half> coarse;
    device uchar* weights;
#else
    uint64_t fine MEANING("Two layers of four numbers, a fourth of the maps along each edge, with mips");
    uint64_t coarse MEANING("Two layers of four numbers, an eighth of the maps along each edge, with mips");
    uint64_t weights MEANING("Address of half weights in the layout of a neural network of 48 inputs");
#endif
    metal_neural_network network;
    uint32_t reserved;

#ifdef __METAL_VERSION__
    template <int Width = 32>
    auto operator()(const float2 uv, const metal::gradient2d footprint) const -> metal::array<half4, uint(Width) / 4U>;
#endif
} metal_neural_texture;

static_assert(sizeof(metal_neural_texture) == 48U && alignof(metal_neural_texture) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
template <int Width>
inline auto metal_neural_texture::operator()(const float2 uv, const metal::gradient2d footprint) const -> metal::array<half4, uint(Width) / 4U> {
    constexpr metal::sampler nearest(metal::address::repeat, metal::filter::nearest, metal::mip_filter::nearest);
    constexpr metal::sampler smooth(metal::address::repeat, metal::filter::linear, metal::mip_filter::linear);
    const metal::float2x2 change(footprint.dPdx, footprint.dPdy);
    const float2 finest = float2(fine.get_width(), fine.get_height());
    const float reach = metal::max(metal::length(change[0] * finest), metal::length(change[1] * finest)) * float(neural_texture_spacing);
    const float lod = metal::clamp(metal::log2(metal::max(reach, FLT_MIN)), 0.0F, float(fine.get_num_mip_levels() - 1U));
    const float level = metal::rint(lod);
    const float2 extent = float2(fine.get_width(uint(level)), fine.get_height(uint(level)));
    const float2 place = uv * extent - 0.5F;
    const float2 phase = metal::fract(place);
    const auto corner = [&](const uint tap) {
        const float2 beside(tap & 1U, (tap >> 1U) & 1U);
        const float2 share = metal::mix(1.0F - phase, phase, beside);
        return fine.sample(nearest, (metal::floor(place) + beside + 0.5F) / extent, tap >> 2U, metal::level(level)) * half(share.x * share.y);
    };
    const auto broad = [&](const uint layer) { return coarse.sample(smooth, uv, layer, metal::level(lod)); };
    const half4 angle(half2(metal::cospi(2.0F * phase)), half2(metal::sinpi(2.0F * phase)));
    const metal::array<half4, neural_texture_inputs / 4U> features = {
        {corner(0U), corner(1U), corner(2U), corner(3U), corner(4U), corner(5U), corner(6U), corner(7U), broad(0U), broad(1U), angle, half4(half(lod - level), half3(0.0H))}};
    return shading::Neural_network<half, Width>{{network, weights}}(features);
}
#endif
