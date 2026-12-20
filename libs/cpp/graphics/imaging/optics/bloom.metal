#include <metal_stdlib>

#include "graphics/imaging/grid.h"
#include "graphics/imaging/optics/bloom.h"
#include "graphics/shading/color.h"
#include "graphics/shading/filter.h"
#include "graphics/shading/sampling.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr metal::sampler linear_clamp(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);
constexpr metal::sampler linear_zero(metal::coord::normalized, metal::filter::linear, metal::address::clamp_to_zero);

// --- [OPERATIONS] ----------------------------------------------------------------------

[[stitchable]] auto bright_pass(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    const Bright_pass_parameters parameters = parameters_of<Bright_pass_parameters>(step);
    const float coverage = color.a > 0.0F && color.a < 1.0F ? color.a : 1.0F;
    return float4(bright_light(color.rgb, parameters.threshold * coverage, parameters.knee * coverage), 0.0F);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void bloom_downsample(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::sample> finer [[texture(1)]], constant Bloom_downsample& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const uint2 source = texture_extent(finer);
    const uint2 target = texture_extent(output);
    const bool2 reduced = source != target;
    const float2 scale = float2(source) / float2(target);
    const float2 center = (float2(position) + 0.5F) * scale;
    const auto tap = [&](const float2 at, const float weight) { return weight * metal::float2x4(finer.sample(linear_clamp, at), float4(1.0F)); };
    const auto response = [&](const float4 color) { return parameters.weighted != 0U ? 1.0F / (1.0F + metal::max(0.0F, metal::max3(color.r, color.g, color.b))) : 1.0F; };
    const float3 glow = metal::any(reduced) ? blur_karis(tap, center, metal::select(float2(0.0F), scale * 0.5F, reduced), response).rgb : finer.read(position).rgb;
    output.write(float4(glow, 0.0F), position);
}

[[kernel]] void bloom_merge(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> fine [[texture(1)]],
    metal::texture2d<float, metal::access::sample> coarse [[texture(2)]],
    constant Bloom_merge& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const auto expanded = [&] {
        const float2 uv = (float2(position) + 0.5F) / float2(texture_extent(output));
        const float2 extent = float2(texture_extent(coarse));
        const float3 glow = float3(parameters.tint) * cubic_bspline_pixel(coarse, uv * extent, texture_extent(coarse) != texture_extent(output)).rgb;
        return parameters.weight == 1.0F ? glow : metal::mix(fine.read(position).rgb, glow, parameters.weight);
    };
    output.write(float4(parameters.weight == 0.0F ? fine.read(position).rgb : expanded(), 0.0F), position);
}

[[kernel]] void ghost_copies(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> narrow [[texture(1)]],
    metal::texture2d<float, metal::access::sample> wide [[texture(2)]],
    constant Ghost_copies& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 extent = float2(texture_extent(output));
    const float2 center = extent / 2.0F;
    const float2 offset = pixel_offset(position, extent);
    const float2 detail = float2(metal::max(texture_extent(narrow), texture_extent(wide))) / extent;
    const auto copied = [&](const int copy) {
        const float place = float(copy) / float(metal::max(parameters.count - 1, 1));
        const float scale = metal::mix(parameters.first, parameters.last, place);
        const float2 radius = center * metal::abs(scale);
        const float2 low = metal::max(offset - 0.5F, -radius);
        const float2 high = metal::min(offset + 0.5F, radius);
        const float2 area = metal::max(high - low, 0.0F);
        const float2 delta = safe_div(0.5F * (low + high), scale * extent);
        const float2 footprint = safe_div(area, float2(metal::abs(scale)));
        const auto source = [&](const float2 centered_uv, const float shift) __attribute__((always_inline)) {
            const float2 at = metal::fma(centered_uv, float2(1.0F + shift), 0.5F);
            return place == 0.0F   ? narrow.sample(linear_zero, at).rgb
                   : place == 1.0F ? wide.sample(linear_zero, at).rgb
                                   : metal::mix(narrow.sample(linear_zero, at).rgb, wide.sample(linear_zero, at).rgb, place);
        };
        const float3 tint = metal::select(float3(1.0F - parameters.modulation), float3(1.0F), copy % 3 == int3(0, 1, 2));
        const auto light = [&](const float2 at) {
            const float fade = metal::saturate(1.0F - 4.0F * metal::length_squared(at));
            const auto dispersed = [&] { return parameters.shift == 0.0F ? source(at, 0.0F) : float3(source(at, -parameters.shift).r, source(at, 0.0F).g, source(at, parameters.shift).b); };
            return fade > 0.0F ? dispersed() * fade : float3(0.0F);
        };
        const auto integrated = [&] {
            const float2 size = footprint * detail * (1.0F + metal::abs(parameters.shift));
            const float2 band = metal::sqrt(1.0F - 1.0F / metal::max(size * size, 1.0F));
            const float2 node = (0.5F * metal::rsqrt(3.0F)) * footprint * band / extent;
            const uint2 count = 1U + uint2(size > 1.0F);
            return fold_grid(count, float3(0.0F), [&](const uint2 index, const float3 sum) { return sum + light(delta + (2.0F * float2(index) - 1.0F) * node); }) / float(count.x * count.y);
        };
        return metal::all(area > 0.0F) ? tint * integrated() * (area.x * area.y) : float3(0.0F);
    };
    const uint copies = uint(metal::max(parameters.count, 0));
    const float3 sum = fold(0U, copies, 1U, float3(0.0F), [&](const uint copy, const float3 held) { return held + copied(int(copy)); });
    output.write(float4(sum / float(metal::max(copies, 1U)), 0.0F), position);
}

[[kernel]] void spread_veiling(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Spread_veiling_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const int2 at = spread_position(parameters.block, position);
    const int2 size = spread_extent(parameters.block);
    const auto spencer = [&](const float2 offset) {
        constexpr float spread = 0.02F;
        const float angle = parameters.degrees_per_pixel;
        const float step = angle / spread;
        const float2 center = step * metal::abs(offset);
        const auto tail = [](const float2 t) {
            const float2 x = 1.0F / metal::fma(0.3275911F, t, 1.0F);
            const float2 polynomial = ((((1.061405429F * x - 1.453152027F) * x + 1.421413741F) * x - 0.284496736F) * x + 0.254829592F) * x;
            return polynomial * metal::exp(-t * t);
        };
        const auto integrated = [&] {
            const float2 upper = tail(center + 0.5F * step);
            const float2 lower = tail(metal::max(center - 0.5F * step, 0.0F));
            const float2 mass = metal::select(lower - upper, 2.0F * (1.0F - upper), offset == 0.0F) * (0.5F * metal::sqrt(M_PI_F) / step);
            return metal::max(mass.x, 0.0F) * metal::max(mass.y, 0.0F);
        };
        const auto scatter = [&](const float2 sample) {
            const float inverse = 1.0F / (angle * metal::length(sample) + spread);
            return (0.478F * 20.91F * inverse + 0.138F * 72.37F) * inverse * inverse;
        };
        const float node = 0.5F * metal::rsqrt(3.0F);
        const float2 diagonal(node, node);
        const float2 other(node, -node);
        const float halo = 0.25F * (scatter(offset - diagonal) + scatter(offset + diagonal) + scatter(offset - other) + scatter(offset + other));
        const float core = step > metal::sqrt(FLT_EPSILON) ? integrated() : metal::exp(-metal::length_squared(center));
        return 0.384F * 2.61e6F * core + halo;
    };
    output.write(float4(metal::all(at >= 0 && at < size) ? spencer(float2(at - spread_center(size))) : 0.0F), position);
}
