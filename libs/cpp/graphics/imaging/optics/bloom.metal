#include <metal_stdlib>

#include "graphics/imaging/optics/bloom.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"

// --- [TYPES] ---------------------------------------------------------------------------

using Sampled = metal::texture2d<float, metal::access::sample>;

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constexpr metal::sampler linear_zero(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_zero);

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <int... Offset, typename F>
inline auto pyramid(const int2 at, const F weighted) -> float4 {
    const auto binomial = [parity = at & 1](const int offset) {
        const int2 reach = metal::abs(parity - offset);
        return metal::max(6 - reach * (reach + 3) / 2, 0);
    };
    const auto row = [&](const int down) __attribute__((always_inline)) {
        const auto tap = [&, lift = binomial(down).y](const int across) __attribute__((always_inline)) -> float4 {
            const int weight = binomial(across).x * lift;
            return weight > 0 ? weighted((at & ~1) + int2(across, down), float(weight)) : float4(0.0F);
        };
        return (... + tap(Offset));
    };
    return (... + row(Offset));
}

inline auto ghost_copy(const Write output, const uint2 position) {
    const float2 extent = float2(output.get_width(), output.get_height());
    const float2 offset = pixel_offset(position, extent);
    return [=, reach = metal::length(offset / (extent / 2.0F))](const Sampled source, const float scale) -> float4 {
        const float weight = 1.0F - metal::abs(scale) * reach;
        return weight > 0.0F ? weight * source.sample(linear_zero, extent / 2.0F + scale * offset) : float4(0.0F);
    };
}

inline auto spencer(const float degrees) -> float {
    const float core = degrees / 0.02F;
    const float halo = 1.0F / (degrees + 0.02F);
    return 0.384F * 2.61e6F * metal::exp(-core * core) + (0.478F * 20.91F * halo + 0.138F * 72.37F) * halo * halo;
}

}

[[stitchable]] auto bright_pass(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    const Bright_pass_parameters parameters = parameters_of<Bright_pass_parameters>(step);
    const float peak = metal::max3(color.r, color.g, color.b);
    const float soft = metal::min(parameters.knee, parameters.threshold);
    const float rise = metal::max(soft - metal::abs(peak - parameters.threshold), 0.0F);
    const float knee = metal::select(0.0F, rise * (0.25F * (rise / soft)), soft > 0.0F);
    const float passed = metal::max(peak, parameters.threshold) - parameters.threshold + knee;
    const float share = metal::select(passed / peak, 1.0F, metal::isinf(peak));
    return metal::select(float4(0.0F), float4(color.rgb * share, 0.0F), bool4(peak > 0.0F && passed > 0.0F));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void bloom_downsample(Write output [[texture(0)]], Read finer [[texture(1)]], constant Bloom_downsample& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float4 sum = pyramid<-2, -1, 0, 1, 2>(2 * int2(position), [&](const int2 index, const float weight) {
        const float4 color = clamped(finer, index);
        const float peak = metal::select(0.0F, metal::max3(color.r, color.g, color.b), parameters.weighted != 0);
        return weight / (1.0F + metal::max(0.0F, peak)) * float4(color.rgb, 1.0F);
    });
    output.write(metal::select(float4(0.0F), float4(sum.rgb / sum.a, 0.0F), bool4(sum.a > 0.0F)), position);
}

[[kernel]] void
bloom_merge(Write output [[texture(0)]], Read fine [[texture(1)]], Read coarse [[texture(2)]], constant Bloom_merge& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float4 spread = pyramid<-2, 0, 2>(int2(position), [&](const int2 index, const float weight) { return weight * clamped(coarse, index >> 1); });
    output.write(metal::fma(fine.read(position), parameters.fine, parameters.coarse / 64.0F * spread), position);
}

[[kernel]] void ghost_sources(Write output [[texture(0)]], Sampled narrow [[texture(1)]], Sampled wide [[texture(2)]], const uint2 position [[thread_position_in_grid]]) {
    const auto copied = ghost_copy(output, position);
    output.write(copied(narrow, 2.13F) + copied(wide, -0.97F), position);
}

[[kernel]] void ghost_copies(Write output [[texture(0)]], Sampled prior [[texture(1)]], constant Ghost_copies& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float4 held = prior.read(position);
    const auto light = [&, copied = ghost_copy(output, position)](const uint copy) -> float3 {
        const float remaining = float(parameters.iterations - parameters.pass) - (float(copy) + float(parameters.iterations % 2) / 2.0F) / 4.0F;
        const float spread = 2.1F * remaining / float(parameters.iterations);
        const float3 tint = metal::select(float3(1.0F - parameters.modulation), float3(1.0F), bool3(copy == 0U) || copy == uint3(1U, 3U, 2U)) / 4.0F;
        return metal::select(float3(0.0F), tint * copied(prior, metal::select(spread, -0.99F / spread, copy % 2U == 1U)).rgb, tint != 0.0F);
    };
    output.write(float4([&](const auto... copy) { return (held.rgb + ... + light(copy)); }(0U, 1U, 2U, 3U), held.a), position);
}

[[kernel]] void spread_veiling(Write output [[texture(0)]], constant Spread_veiling_parameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const int2 at = int2(position) + int2(parameters.block.left, parameters.block.top);
    const int2 size = int2(parameters.block.width, parameters.block.height);
    const float degrees = parameters.degrees_per_pixel * metal::length(pixel_offset(uint2(at), float2(size)));
    output.write(float4(metal::all(at >= 0 && at < size) ? spencer(degrees) : 0.0F), position);
}
