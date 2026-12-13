#include <metal_stdlib>

#include "graphics/effects/pair.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constant bool shard_manual_filtering [[function_constant(0)]];

// --- [MODELS] --------------------------------------------------------------------------

struct Shard_varying {
    float4 position [[position]];
    float2 uv;
    float2 opening [[flat]];
    float2 edge [[flat]];
    float movement [[flat]];
    uint exterior [[flat]];
};

struct Shard_attachment {
    float4 working [[color(1)]];
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto shard_exterior_uv(const uint index) -> float2 { return float2(float((index << 1U) & 2U), float(index & 2U)); }

static inline auto shard_clip_position(const float2 uv, const float depth) -> float4 { return float4(uv * float2(2.0F, -2.0F) + float2(-1.0F, 1.0F), depth, 1.0F); }

// --- [COMPOSITION] ---------------------------------------------------------------------

[[vertex]] float4 transition_shard_resolve_vertex(const uint index [[vertex_id]]) { return shard_clip_position(shard_exterior_uv(index), 0.99F); }

[[vertex]] Shard_varying transition_shard_vertex(
    const uint index [[vertex_id]], constant shader_paired_transition_uniforms& uniforms [[buffer(0)]], const device shader_transition_shard* const triangles [[buffer(1)]]) {
    const float2 extent = uniforms.from_rect.xy;
    const auto exterior = [&] {
        const float2 uv = shard_exterior_uv(index);
        return Shard_varying{shard_clip_position(uv, 0.99F), uv, float2(0.0F), float2(0.0F), 0.0F, 1U};
    };
    const auto shard = [&] {
        const shader_transition_shard tile = triangles[index - 3U];
        const float p = metal::saturate((uniforms.progress - tile.delay) / (1.0F - tile.delay));
        const float2 arm = (tile.point - tile.pivot) * extent;
        const float turn = tile.spin * uniforms.parameters.x * p;
        const float2 swung = rotation(turn) * float2(arm.x * metal::cos(0.7F * turn), arm.y);
        const float2 fall = p * tile.velocity * uniforms.parameters.z + float2(0.0F, uniforms.parameters.y * p * p);
        const float2 uv = tile.pivot + (swung + fall) / extent;
        return Shard_varying{shard_clip_position(uv, 0.25F), tile.point, tile.opening, tile.edge, p, 0U};
    };
    return index < 3U ? exterior() : shard();
}

[[fragment]] Shard_attachment transition_shard_fragment(const Shard_varying pixel [[stage_in]],
    constant shader_paired_transition_uniforms& uniforms [[buffer(0)]],
    const metal::texture2d<float> from [[texture(0)]],
    const metal::texture2d<float> to [[texture(1)]]) {
    const bool manual = is_function_constant_defined(shard_manual_filtering) && shard_manual_filtering;
    const auto surface = [&] {
        const float2 extent = uniforms.from_rect.xy;
        const float2 edge = (pixel.edge - pixel.opening) * extent;
        const float2 point = (pixel.uv - pixel.opening) * extent;
        const float crack = metal::abs(point.x * edge.y - point.y * edge.x) / metal::max(1e-5F, metal::length(edge));
        const float alpha = 1.0F - metal::smoothstep(0.65F, 1.0F, pixel.movement);
        const float rim = (1.0F - metal::smoothstep(0.0F, 1.75F, crack)) * metal::smoothstep(0.0F, 0.08F, pixel.movement);
        const float4 image = pair_texture_sample(from, pixel.uv, Pair_pixel_format(uniforms.pixel_formats.x), manual);
        const float3 color = metal::mix(image.rgb, uniforms.tint.rgb * image.a, rim * uniforms.tint.a);
        return float4(color, image.a) * alpha;
    };
    return {pixel.exterior == 1U ? pair_texture_sample(to, pixel.uv, Pair_pixel_format(uniforms.pixel_formats.y), manual) * uniforms.progress : surface()};
}

[[fragment]] float4 transition_shard_resolve(
    const float4 position [[position]], const Shard_attachment tile, constant shader_paired_transition_uniforms& uniforms [[buffer(0)]], const metal::texture2d<float> image [[texture(0)]]) {
    const uint2 at = uint2(position.xy);
    const bool manual = is_function_constant_defined(shard_manual_filtering) && shard_manual_filtering;
    const auto endpoint = [&](const bool incoming) { return pair_texture_endpoint(image, uniforms.from_rect.xy, at, uniforms.pixel_formats[incoming ? 1U : 0U], uniforms.pixel_formats.z, manual); };
    return pair_transition(uniforms.progress, endpoint, [&] { return Pair_pixel_format(uniforms.pixel_formats.z).encode(tile.working); });
}
