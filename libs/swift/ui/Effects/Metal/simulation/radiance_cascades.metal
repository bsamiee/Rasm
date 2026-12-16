#include <metal_stdlib>

#include "graphics/shading/primitives.h"

#pragma METAL fp math_mode(relaxed)

// --- [CONSTANTS] -----------------------------------------------------------------------

constant bool radiance_merges [[function_constant(0)]];

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto merge_segments(const float4 nearer, const float4 farther) -> float4 { return float4(nearer.rgb + nearer.a * farther.rgb, nearer.a * farther.a); }

static inline auto trace_segment(const metal::texture2d<float, metal::access::read> scene,
    const metal::texture2d<float, metal::access::read> occupied,
    const float2 origin,
    const float2 direction,
    const float extent,
    const float falloff,
    const float start) -> float4 {
    const uint2 size(scene.get_width(), scene.get_height());
    const float2 inverse = 1.0F / metal::max(metal::abs(direction), 0x1p-24F);
    const bool2 positive = direction > 0.0F;
    const int2 step = metal::select(int2(-1), int2(1), positive);
    const float2 fraction = metal::fract(origin);
    const float2 crossings = metal::select(metal::select(fraction, 1.0F - fraction, positive) * inverse, float2(FLT_MAX), direction == 0.0F);
    const auto trace = [&](const auto& self, const int2 cell, const float2 next, const float t, const float4 ray) -> float4 {
        const bool active = t < extent && ray.a > 0.0001F && metal::all(uint2(cell) < size);
        const float4 material = active ? scene.read(uint2(cell)) : float4(0.0F);
        const float alpha = metal::saturate(material.a);
        const auto vacant = [&](const uint shift) { return occupied.read(uint2(cell) >> shift, shift - 2U).a == 0.0F; };
        const int mask = active && alpha == 0.0F && !metal::is_null_texture(occupied) ? (vacant(8U) ? 255 : vacant(6U) ? 63 : vacant(4U) ? 15 : vacant(2U) ? 3 : 0) : 0;
        const int2 remaining = metal::select(cell, ~cell, positive) & mask;
        const float2 boundary = metal::fma(float2(remaining), inverse, next);
        const float end = metal::min3(boundary.x, boundary.y, extent);
        const float distance = end - t;
        const float opacity = distance <= 0.0F || alpha == 0.0F ? 0.0F
                              : alpha == 1.0F                   ? 1.0F
                              : alpha < 0x1p-10F                ? alpha * distance * (1.0F + 0.5F * (1.0F - distance) * alpha)
                                                                : 1.0F - metal::fast::powr(1.0F - alpha, distance);
        const float attenuation = falloff == 0.0F ? 1.0F : metal::fast::exp(-falloff * (start + t + 0.5F * distance));
        const float3 emitted = alpha > 0.0F ? material.rgb * (attenuation * opacity / alpha) : float3(0.0F);
        const float4 merged = merge_segments(ray, float4(emitted, 1.0F - opacity));
        const bool2 crossed = boundary <= metal::min(boundary.x, boundary.y);
        const int2 traversed = mask == 0 ? int2(0) : metal::clamp(int2(metal::floor((end - next) * metal::abs(direction))) + 1, int2(0), remaining);
        const int2 advance = metal::select(traversed, remaining + 1, crossed);
        return active ? self(self, cell + step * advance, next + float2(advance) * inverse, end, merged) : ray;
    };
    const float4 empty(0.0F, 0.0F, 0.0F, 1.0F);
    const bool inside = metal::all(origin >= 0.0F) && metal::all(origin < float2(size));
    return inside ? trace(trace, int2(metal::floor(origin)), crossings, 0.0F, empty) : empty;
}

static inline auto cone_average(const metal::texture2d<float, metal::access::sample> atlas, const uint side, const uint first, const float2 uv) -> float4 {
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    const float2 probes = float2(uint2(atlas.get_width(), atlas.get_height()) / side);
    const float2 within = metal::clamp(uv * probes, 0.5F, probes - 0.5F);
    const auto sample = [&](const uint ray) { return atlas.sample(linear, float2(ray % side, ray / side) * probes + within); };
    return 0.25F * (sample(first) + sample(first + 1U) + sample(first + 2U) + sample(first + 3U));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void field_radiance_occupancy(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> input [[texture(1)]], const uint2 gid [[thread_position_in_grid]]) {
    const uint2 limit(input.get_width() - 1U, input.get_height() - 1U);
    const auto row = [&](const uint y) {
        const auto present = [&](const uint x) { return input.read(metal::min(4U * gid + uint2(x, y), limit)).a > 0.0F; };
        return present(0U) || present(1U) || present(2U) || present(3U);
    };
    output.write(float4(float(row(0U) || row(1U) || row(2U) || row(3U))), gid);
}

[[kernel]] void field_radiance_trace(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> scene [[texture(1)]],
    metal::texture2d<float, metal::access::sample> upper [[texture(2)]],
    metal::texture2d<float, metal::access::read> occupied [[texture(3)]],
    constant uint& level [[buffer(0)]],
    constant float& base_interval [[buffer(1)]],
    constant float& falloff [[buffer(2)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const uint side = 2U << level;
    const uint2 probes = uint2(output.get_width(), output.get_height()) / side;
    const uint2 tile = gid / probes;
    const uint ray = tile.x + tile.y * side;
    const float2 direction = bearing((float(ray) + 0.5F) * (math_tau / float(side * side)));
    const float2 uv = (float2(gid % probes) + 0.5F) / float2(probes);
    const float scale = float(1U << (2U * level));
    const float start = base_interval * (scale - 1.0F) / 3.0F;
    const float4 near = trace_segment(scene, occupied, uv * float2(scene.get_width(), scene.get_height()) + direction * start, direction, base_interval * scale, falloff, start);
    const auto merged = [&] { return merge_segments(near, cone_average(upper, side * 2U, 4U * ray, uv)); };
    output.write(is_function_constant_defined(radiance_merges) && radiance_merges && near.a > 0.0F ? merged() : near, gid);
}

[[kernel]] void field_radiance_resolve(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::sample> base [[texture(1)]], const uint2 gid [[thread_position_in_grid]]) {
    const float2 uv = (float2(gid) + 0.5F) / float2(output.get_width(), output.get_height());
    const float4 radiance = cone_average(base, 2U, 0U, uv);
    output.write(float4(radiance.rgb, 1.0F - radiance.a), gid);
}
