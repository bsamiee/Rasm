#include <metal_stdlib>

#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto merge_segments(const float4 nearer, const float4 farther) -> float4 { return float4(nearer.rgb + nearer.a * farther.rgb, nearer.a * farther.a); }

static inline auto trace_segment(const metal::texture2d<float, metal::access::read> scene, const float2 origin, const float2 direction, const float extent) -> float4 {
    const uint2 size(scene.get_width(), scene.get_height());
    const float2 inverse = 1.0F / metal::max(metal::abs(direction), 0x1p-24F);
    const bool2 positive = direction > 0.0F;
    const int2 step = metal::select(int2(-1), int2(1), positive);
    const float2 fraction = metal::fract(origin);
    const float2 crossings = metal::select(metal::select(fraction, 1.0F - fraction, positive) * inverse, float2(FLT_MAX), direction == 0.0F);
    const auto trace = [&](const auto& self, const int2 cell, const float2 next, const float t, const float4 ray) -> float4 {
        if (t < extent && ray.a > 0.0001F && metal::all(uint2(cell) < size)) {
            const float end = metal::min3(next.x, next.y, extent);
            const float distance = end - t;
            const float4 material = scene.read(uint2(cell));
            const float alpha = metal::saturate(material.a);
            const float opacity = distance <= 0.0F || alpha == 0.0F ? 0.0F
                                  : alpha == 1.0F                   ? 1.0F
                                  : alpha < 0x1p-10F                ? alpha * distance * (1.0F + 0.5F * (1.0F - distance) * alpha)
                                                                    : 1.0F - metal::powr(1.0F - alpha, distance);
            const float3 emitted = alpha > 0.0F ? material.rgb * (opacity / alpha) : float3(0.0F);
            const float4 merged = merge_segments(ray, float4(emitted, 1.0F - opacity));
            const bool2 crossed = next <= metal::min(next.x, next.y);
            [[clang::musttail]] return self(self, cell + metal::select(int2(0), step, crossed), next + metal::select(float2(0.0F), inverse, crossed), end, merged);
        }
        return ray;
    };
    const float4 empty(0.0F, 0.0F, 0.0F, 1.0F);
    const bool inside = metal::all(origin >= 0.0F) && metal::all(origin < float2(size));
    return inside ? trace(trace, int2(metal::floor(origin)), crossings, 0.0F, empty) : empty;
}

static inline auto cascade_sampler(const metal::texture2d<float, metal::access::sample> atlas, const uint angular_side) {
    const uint2 probes = uint2(atlas.get_width(), atlas.get_height()) / angular_side;
    return [atlas, probes, angular_side](const uint ray, const float2 uv) {
        constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
        const uint2 tile(ray % angular_side, ray / angular_side);
        const float2 p = float2(tile * probes) + metal::clamp(uv * float2(probes), 0.5F, float2(probes) - 0.5F);
        return atlas.sample(linear, p);
    };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void field_radiance_trace(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> scene [[texture(1)]],
    constant uint& level [[buffer(0)]],
    constant float& base_interval [[buffer(1)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const uint angular_side = 2U << level;
    const uint2 probes = uint2(output.get_width(), output.get_height()) / angular_side;
    const uint2 tile = gid / probes;
    const uint ray = tile.x + tile.y * angular_side;
    const float angle = (float(ray) + 0.5F) * (math_tau / float(angular_side * angular_side));
    const float2 direction = bearing(angle);
    const float2 position = (float2(gid % probes) + 0.5F) * (float2(scene.get_width(), scene.get_height()) / float2(probes));
    const float scale = metal::exp2(2.0F * float(level));
    const float start = base_interval * (scale - 1.0F) / 3.0F;
    output.write(trace_segment(scene, position + direction * start, direction, base_interval * scale), gid);
}

[[kernel]] void field_radiance_merge(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> local [[texture(1)]],
    metal::texture2d<float, metal::access::sample> upper [[texture(2)]],
    constant uint& level [[buffer(0)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const uint side = 2U << level;
    const uint2 probes = uint2(local.get_width(), local.get_height()) / side;
    const uint2 tile = gid / probes;
    const uint ray = 4U * (tile.x + tile.y * side);
    const float2 uv = (float2(gid % probes) + 0.5F) / float2(probes);
    const auto sample = cascade_sampler(upper, side * 2U);
    const float4 near_segment = local.read(gid);
    const float4 far_segment = (sample(ray, uv) + sample(ray + 1U, uv) + sample(ray + 2U, uv) + sample(ray + 3U, uv)) * 0.25F;
    output.write(merge_segments(near_segment, far_segment), gid);
}

[[kernel]] void field_radiance_resolve(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::sample> base [[texture(1)]], const uint2 gid [[thread_position_in_grid]]) {
#pragma METAL fp math_mode(relaxed)
    const float2 uv = (float2(gid) + 0.5F) / float2(output.get_width(), output.get_height());
    const auto sample = cascade_sampler(base, 2U);
    const float4 radiance = (sample(0U, uv) + sample(1U, uv) + sample(2U, uv) + sample(3U, uv)) * 0.25F;
    output.write(float4(radiance.rgb, 1.0F - radiance.a), gid);
}
