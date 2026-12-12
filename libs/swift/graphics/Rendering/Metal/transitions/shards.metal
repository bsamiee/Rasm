#include <pair.h>

#include <metal_stdlib>

// --- [MODELS] --------------------------------------------------------------------------

struct Shard_varying {
    float4 position [[position]];
    float2 uv;
    float2 opening [[flat]];
    float2 edge [[flat]];
    float movement [[flat]];
    uint exterior [[flat]];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

[[vertex]] Shard_varying transition_shard_vertex(
    const uint index [[vertex_id]], constant shader_paired_transition_uniforms& uniforms [[buffer(0)]], const device shader_transition_shard* const triangles [[buffer(1)]]) {
    const float2 extent = uniforms.from_rect.xy;
    const auto exterior = [&] {
        const float2 uv = float2(float((index << 1U) & 2U), float(index & 2U));
        return Shard_varying{float4(2.0F * uv.x - 1.0F, 1.0F - 2.0F * uv.y, 0.99F, 1.0F), uv, float2(0.0F), float2(0.0F), 0.0F, 1U};
    };
    const auto shard = [&] {
        const shader_transition_shard tile = triangles[index - 3U];
        const float p = metal::saturate((uniforms.progress - tile.delay) / (1.0F - tile.delay));
        const float2 arm = (tile.point - tile.pivot) * extent;
        const float turn = tile.spin * uniforms.parameters.x * p;
        const float2 swung = rotation(turn) * float2(arm.x * metal::cos(0.7F * turn), arm.y);
        const float2 fall = p * tile.velocity * uniforms.parameters.z + float2(0.0F, uniforms.parameters.y * p * p);
        const float2 uv = tile.pivot + (swung + fall) / extent;
        return Shard_varying{float4(2.0F * uv.x - 1.0F, 1.0F - 2.0F * uv.y, 0.25F, 1.0F), tile.point, tile.opening, tile.edge, p, 0U};
    };
    return index < 3U ? exterior() : shard();
}

[[fragment]] float4 transition_shard_fragment(const Shard_varying pixel [[stage_in]],
    constant shader_paired_transition_uniforms& uniforms [[buffer(0)]],
    const metal::texture2d<float> from [[texture(0)]],
    const metal::texture2d<float> to [[texture(1)]]) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const auto exterior = [&] { return uniforms.progress <= 0.0F ? from.sample(linear, pixel.uv) : metal::is_null_texture(to) ? float4(0.0F) : to.sample(linear, pixel.uv); };
    const auto surface = [&] {
        const float2 extent = uniforms.from_rect.xy;
        const float2 edge = (pixel.edge - pixel.opening) * extent;
        const float2 point = (pixel.uv - pixel.opening) * extent;
        const float crack = metal::abs(point.x * edge.y - point.y * edge.x) / metal::max(1e-5F, metal::length(edge));
        const float alpha = 1.0F - metal::smoothstep(0.65F, 1.0F, pixel.movement);
        const float rim = (1.0F - metal::smoothstep(0.0F, 1.75F, crack)) * metal::smoothstep(0.0F, 0.08F, pixel.movement);
        const float4 image = from.sample(linear, pixel.uv);
        return pair_over(premultiply(uniforms.tint, rim * image.a), image) * alpha;
    };
    return pixel.exterior == 1U ? exterior() : surface();
}
