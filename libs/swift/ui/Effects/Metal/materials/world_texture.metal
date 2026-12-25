#include "graphics/effects/material.h"
#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/surface_location.h"

// --- [TYPES] ---------------------------------------------------------------------------

enum class Tile_map : uint { color, opaque, encoded_normal, signed_normal };

constant uint tile_map [[function_constant(0)]];

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto leading_shares(const float3 weight) -> float3 {
    const float3 kept = metal::select(float3(0.0F), weight, weight > 1e-3F * metal::max3(weight.x, weight.y, weight.z));
    return kept / metal::dot(kept, float3(1.0F));
}

static inline auto projection_for(const float3 normal, const uint axis) -> metal::float3x3 {
    const auto along = [](const uint at) { return float3(uint3(0U, 1U, 2U) == at % 3U); };
    const float side = normal[axis] < 0.0F ? -1.0F : 1.0F;
    return metal::float3x3(along(axis + 1U) * side, along(axis + 2U), along(axis) * side);
}

static inline auto maps_normals() -> bool { return tile_map >= uint(Tile_map::encoded_normal); }

static inline auto decoded(const float4 texel) -> float4 {
    const float3 normal = tile_map == uint(Tile_map::encoded_normal) ? texel.rgb * 2.0F - 1.0F : texel.rgb;
    return maps_normals() ? premultiply(float4(normal.xy, normal.z - 1.0F, texel.a)) : float4(texel.rgb, tile_map == uint(Tile_map::opaque) ? 1.0F : texel.a);
}

template <typename Tap>
static inline auto tiled(const Tap sample, const Surface_location at, const shader_world_texture record, const uint seed, const float4 mean) -> float4 {
    const auto placed = [&](const float4 draw) {
        const auto turn = rotation(record.rotation + record.rotation_variation * math_tau * draw.x);
        const float4 found = decoded(sample(turn * at.point.xy + record.variation * draw.yz, turn * at.dx.xy, turn * at.dy.xy));
        return maps_normals() ? float4(found.xy * turn, found.zw) : found;
    };
    const float4 blended = stochastic_tiling(at.point.xy, record.blend_exponent, seed, mean, placed);
    return maps_normals() ? blended : float4(metal::max(blended.rgb, 0.0F), metal::saturate(blended.a));
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void world_texture_associate(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::sample> image [[texture(1)]], const uint2 pixel [[thread_position_in_grid]]) {
    constexpr metal::sampler texel(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::nearest);
    output.write(premultiply(image.sample(texel, float2(pixel) + 0.5F)), pixel);
}

[[kernel]] void world_texture(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    metal::texture2d<uint, metal::access::read> ids [[texture(3)]],
    metal::texture2d<float, metal::access::sample> image [[texture(4)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(5)]],
    constant shader_world_texture& record [[buffer(0)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const float4 position = positions.read(pixel);
    const auto shade = [&]() {
        constexpr metal::sampler mipmapped(metal::coord::normalized, metal::address::repeat, metal::filter::linear, metal::mip_filter::linear, metal::max_anisotropy(8));
        const float3 normal = normals.read(pixel).xyz;
        const float3 world_normal = present(normal) && metal::length_squared(normal) > 1e-8F ? safe_normalize(normal) : float3(0.0F, 1.0F, 0.0F);
        const uint object = ids.read(pixel).x;
        const auto continuous = same_chart(charts, pixel);
        const auto steps = surface_steps(positions, pixel, position, [&](const uint2 neighbor) { return ids.read(neighbor).x == object && continuous(neighbor); });
        const auto place = Surface_location{position.xyz - record.origin.xyz, steps.dx, steps.dy} * float3(1.0F / record.tile);
        const float3 weight = leading_shares(metal::fast::powr(metal::max(metal::abs(world_normal), 1e-5F), float3(record.sharpness)));
        const float4 mean = decoded(image.sample(mipmapped, float2(0.5F), metal::level(float(image.get_num_mip_levels() - 1U))));
        const auto project = [&](const uint axis) -> float4 {
            const auto frame = projection_for(world_normal, axis);
            const auto tap = [&](const float2 uv, const float2 du, const float2 dv) { return image.sample(mipmapped, uv, metal::gradient2d(du, dv)); };
            const float4 result = tiled(tap, metal::transpose(frame) * place, record, branch(object ^ record.seed, axis), mean);
            const auto transported = [&] {
                const float3 detail = frame * float3(result.xy, 0.0F);
                return float4(detail + world_normal * (result.z - metal::dot(world_normal, detail)), result.a);
            };
            return (maps_normals() ? transported() : result) * weight[axis];
        };
        const auto blended = [&](const auto... axis) { return (... + (weight[axis] > 0.0F ? project(axis) : float4(0.0F))); };
        const float4 surface = blended(0U, 1U, 2U);
        return maps_normals() ? float4(safe_normalize(world_normal + record.normal_strength * unpremultiply(surface).rgb), position.w * surface.a) : surface * position.w;
    };
    output.write(position.w > 0.0F && present(position) ? shade() : float4(0.0F), pixel);
}
