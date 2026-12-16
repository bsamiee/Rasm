#include <metal_stdlib>

#include "graphics/imaging/optics/bloom.h"
#include "graphics/shading/color.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"

#pragma METAL fp math_mode(relaxed)

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr metal::sampler linear_clamp(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);
constexpr metal::sampler nearest_clamp(metal::coord::pixel, metal::address::clamp_to_edge);
constexpr metal::sampler linear_zero(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_zero);

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <int... Step, typename Tap>
inline auto crossed(const Tap tap) -> float4 {
    const auto row = [&](const int down) __attribute__((always_inline)) { return (... + tap(int2(Step, down))); };
    return (... + row(Step));
}

inline auto ghost_copy(const metal::texture2d<float, metal::access::write> output, const uint2 position) {
    const float2 extent = float2(texture_extent(output));
    const float2 offset = pixel_offset(position, extent);
    return [=, reach = metal::fast::length(offset / (extent / 2.0F))](const metal::texture2d<float, metal::access::sample> source, const float scale) -> float4 {
        const float weight = 1.0F - metal::abs(scale) * reach;
        return weight > 0.0F ? weight * source.sample(linear_zero, extent / 2.0F + scale * offset) : float4(0.0F);
    };
}

}

[[stitchable]] auto bright_pass(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    const Bright_pass_parameters parameters = parameters_of<Bright_pass_parameters>(step);
    const float peak = metal::max3(color.r, color.g, color.b);
    const float passed = soft_knee(peak, parameters.threshold, metal::min(parameters.knee, parameters.threshold));
    return peak > 0.0F && passed > 0.0F ? float4(color.rgb * (metal::isinf(peak) ? 1.0F : passed / peak), 0.0F) : float4(0.0F);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void bloom_downsample(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> finer [[texture(1)]],
    constant Bloom_downsample& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float2 center = 2.0F * float2(position) + 0.5F;
    const auto tent = [&](const int2 step) __attribute__((always_inline)) {
        const int2 weight = 6 - metal::abs(step);
        return float(weight.x * weight.y) / 256.0F * finer.sample(linear_clamp, center + 1.2F * float2(step));
    };
    const auto damped = [&](const int2 step) __attribute__((always_inline)) {
        const int2 reach = metal::abs(step);
        const int2 weight = 6 - reach * (reach + 3) / 2;
        const float3 color = finer.sample(nearest_clamp, center + float2(step)).rgb;
        return float(weight.x * weight.y) / (1.0F + metal::max(0.0F, metal::max3(color.r, color.g, color.b))) * float4(color, 1.0F);
    };
    const float3 glow = parameters.weighted != 0U ? unpremultiply(crossed<-2, -1, 0, 1, 2>(damped)).rgb : crossed<-1, 0, 1>(tent).rgb;
    output.write(float4(glow, 0.0F), position);
}

[[kernel]] void bloom_merge(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> fine [[texture(1)]],
    metal::texture2d<float, metal::access::sample> coarse [[texture(2)]],
    constant Bloom_merge& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float2 center = 0.5F * float2(position) + 0.5F;
    const float2 lean = 0.25F * float2(1U - (position & 1U));
    const auto pair = [&](const float2 step) { return (coarse.sample(linear_clamp, center - step) + coarse.sample(linear_clamp, center + step)) * 0.5F; };
    const auto spread = [&] { return metal::all(lean > 0.0F) ? 0.5F * (pair(lean) + pair(float2(-lean.x, lean.y))) : pair(lean); };
    const float4 glow = metal::any(lean > 0.0F) ? spread() : coarse.sample(linear_clamp, center);
    output.write(parameters.fine * fine.read(position) + parameters.coarse * glow, position);
}

[[kernel]] void ghost_sources(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> narrow [[texture(1)]],
    metal::texture2d<float, metal::access::sample> wide [[texture(2)]],
    const uint2 position [[thread_position_in_grid]]) {
    const auto copied = ghost_copy(output, position);
    output.write(copied(narrow, 2.13F) + copied(wide, -0.97F), position);
}

[[kernel]] void ghost_copies(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> prior [[texture(1)]],
    constant Ghost_copies& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float4 held = prior.read(position);
    const auto light = [&, copied = ghost_copy(output, position)](const uint copy) -> float3 {
        const float remaining = float(parameters.iterations - parameters.pass) - (float(copy) + float(parameters.iterations % 2) / 2.0F) / 4.0F;
        const float spread = 2.1F * remaining / float(parameters.iterations);
        const float3 tint = metal::select(float3(1.0F - parameters.modulation), float3(1.0F), bool3(copy == 0U) || copy == uint3(1U, 3U, 2U)) / 4.0F;
        return metal::select(float3(0.0F), tint * copied(prior, copy % 2U == 1U ? -0.99F / spread : spread).rgb, tint != 0.0F);
    };
    output.write(float4([&](const auto... copy) { return (held.rgb + ... + light(copy)); }(0U, 1U, 2U, 3U), held.a), position);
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
