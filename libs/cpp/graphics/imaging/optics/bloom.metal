#include <metal_stdlib>

#include "graphics/imaging/optics/bloom.h"
#include "graphics/shading/color.h"
#include "graphics/shading/filter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"

#pragma METAL fp math_mode(relaxed)

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr metal::sampler linear_clamp(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);
constexpr metal::sampler linear_zero(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_zero);

// --- [OPERATIONS] ----------------------------------------------------------------------

[[stitchable]] auto bright_pass(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    const Bright_pass_parameters parameters = parameters_of<Bright_pass_parameters>(step);
    const float coverage = color.a > 0.0F && color.a < 1.0F ? color.a : 1.0F;
    return float4(bright_light(color.rgb, parameters.threshold * coverage, parameters.knee * coverage), 0.0F);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void bloom_downsample(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> finer [[texture(1)]],
    constant Bloom_downsample& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float2 scale = float2(texture_extent(finer)) / float2(texture_extent(output));
    const float2 center = (float2(position) + 0.5F) * scale;
    const auto tap = [&](const float2 at, const float weight) __attribute__((always_inline)) { return metal::float2x4(float4(finer.sample(linear_clamp, at).rgb, 1.0F) * weight, float4(weight)); };
    const auto karis = [](const float4 color) { return 1.0F / (1.0F + metal::max(0.0F, metal::max3(color.r, color.g, color.b))); };
    const auto unit = [](const float4) { return 1.0F; };
    const float2 spacing = scale * 0.5F;
    const float3 glow = parameters.weighted != 0U ? blur_karis(tap, center, spacing, karis).rgb : blur_karis(tap, center, spacing, unit).rgb;
    output.write(float4(glow, 0.0F), position);
}

[[kernel]] void bloom_merge(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> fine [[texture(1)]],
    metal::texture2d<float, metal::access::sample> coarse [[texture(2)]],
    constant Bloom_merge& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const auto expanded = [&] {
        const float2 uv = (float2(position) + 0.5F) / float2(texture_extent(output));
        const float3 glow = float3(parameters.tint) * cubic_bspline(coarse, uv).rgb;
        return parameters.weight == 1.0F ? glow : metal::mix(fine.read(position).rgb, glow, parameters.weight);
    };
    output.write(float4(parameters.weight == 0.0F ? fine.read(position).rgb : expanded(), 0.0F), position);
}

[[kernel]] void ghost_copies(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> narrow [[texture(1)]],
    metal::texture2d<float, metal::access::sample> wide [[texture(2)]],
    constant Ghost_copies& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float2 extent = float2(texture_extent(output));
    const float2 center = extent / 2.0F;
    const float2 offset = pixel_offset(position, extent);
    const auto copied = [&](const int copy) {
        const float place = float(copy) / float(metal::max(parameters.count - 1, 1));
        const float scale = metal::mix(parameters.first, parameters.last, place);
        const float2 delta = scale == 0.0F ? float2(0.0F) : offset / scale;
        const auto source = [&](const float shift) __attribute__((always_inline)) {
            const float2 at = metal::fma(delta, float2(1.0F + shift), center);
            return place == 0.0F   ? narrow.sample(linear_zero, at).rgb
                   : place == 1.0F ? wide.sample(linear_zero, at).rgb
                                   : metal::mix(narrow.sample(linear_zero, at).rgb, wide.sample(linear_zero, at).rgb, place);
        };
        const float3 tint = metal::select(float3(1.0F - parameters.modulation), float3(1.0F), copy % 3 == int3(0, 1, 2));
        const float fade = scale == 0.0F ? 0.0F : metal::saturate(1.0F - metal::length_squared(delta / center));
        const auto dispersed = [&] { return parameters.shift == 0.0F ? source(0.0F) : float3(source(-parameters.shift).r, source(0.0F).g, source(parameters.shift).b); };
        return fade > 0.0F ? tint * dispersed() * fade : float3(0.0F);
    };
    const auto sum = [&](const auto& self, const int copy, const float3 held) -> float3 {
        return copy < parameters.count ? self(self, copy + 1, held + copied(copy)) : held / float(metal::max(parameters.count, 1));
    };
    output.write(float4(sum(sum, 0, float3(0.0F)), 0.0F), position);
}

[[kernel]] void spread_veiling(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Spread_veiling_parameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const int2 at = int2(position) + int2(parameters.block.left, parameters.block.top);
    const int2 size = int2(parameters.block.width, parameters.block.height);
    const auto spencer = [&] {
        const float degrees = parameters.degrees_per_pixel * metal::fast::length(pixel_offset(uint2(at), float2(size)));
        const float core = degrees / 0.02F;
        const float halo = 1.0F / (degrees + 0.02F);
        return 0.384F * 2.61e6F * metal::fast::exp(-core * core) + (0.478F * 20.91F * halo + 0.138F * 72.37F) * halo * halo;
    };
    output.write(float4(metal::all(at >= 0 && at < size) ? spencer() : 0.0F), position);
}
