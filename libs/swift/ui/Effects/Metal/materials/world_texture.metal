#include "graphics/effects/material.h"
#include "graphics/effects/surface.h"
#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/noise.h"
#include "materials/surface_words.h"

// --- [TYPES] ---------------------------------------------------------------------------

enum class Tile_map : uint { color, opaque, encoded_normal, signed_normal };

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto leading_shares(const float3 weight) -> float3 {
    const float3 kept = metal::select(float3(0.0F), weight, weight > 1e-3F * metal::max3(weight.x, weight.y, weight.z));
    return kept / metal::dot(kept, float3(1.0F));
}

static inline auto projection_for(const float3 normal, const uint axis) -> metal::float3x3 {
    const auto unit = [](const uint at) { return float3(uint3(0U, 1U, 2U) == at % 3U); };
    const float side = normal[axis] < 0.0F ? -1.0F : 1.0F;
    return metal::float3x3(unit(axis + 1U) * side, unit(axis + 2U), unit(axis) * side);
}

template <Tile_map Map, typename Tap>
static inline auto hex_tiled(const Tap sample, const Surface_location at, const shader_world_texture record, const uint seed) -> float4 {
    const float2 uv = at.point.xy;
    const float2 triangle = float2(uv.x - uv.y * (1.0F / material_sqrt_three), uv.y * (2.0F / material_sqrt_three));
    const float2 base = metal::floor(triangle);
    const float2 phase = triangle - base;
    const bool upper = phase.x + phase.y > 1.0F;
    const float3 weights = upper ? float3(phase.x + phase.y - 1.0F, 1.0F - phase.y, 1.0F - phase.x) : float3(1.0F - phase.x - phase.y, phase.x, phase.y);
    const float3 shaped = leading_shares(record.blend_exponent == 2.0F ? weights * weights : metal::fast::powr(metal::max(weights, 0.0F), float3(record.blend_exponent)));
    const auto tiled = [&](const uint corner, const float2 cell) -> float4 {
        const float4 random = white(cell, seed);
        const float angle = record.rotation + record.rotation_variation * math_tau * random.x;
        const auto turn = rotation(angle);
        const float2 offset = record.variation * random.yz;
        const float4 sampled = sample(turn * uv + offset, turn * at.dx.xy, turn * at.dy.xy);
        const auto normal = [&] {
            const float3 decoded = Map == Tile_map::encoded_normal ? sampled.rgb * 2.0F - 1.0F : sampled.rgb;
            const float3 detail = float3(metal::transpose(turn) * decoded.xy, decoded.z - 1.0F);
            return premultiply(float4(detail, sampled.a));
        };
        switch (Map) {
        case Tile_map::color:
            return sampled * shaped[corner];
        case Tile_map::opaque:
            return float4(sampled.rgb, 1.0F) * shaped[corner];
        case Tile_map::encoded_normal:
        case Tile_map::signed_normal:
            return normal() * shaped[corner];
        }
    };
    const auto mixed = [&](const uint corner, const float2 cell) -> float4 { return shaped[corner] > 0.0F ? tiled(corner, base + cell) : float4(0.0F); };
    return mixed(0U, float2(upper)) + mixed(1U, float2(1.0F, 0.0F)) + mixed(2U, float2(0.0F, 1.0F));
}

template <Tile_map Map>
static inline auto world_material(const metal::texture2d<float, metal::access::read> positions,
    const metal::texture2d<float, metal::access::read> normals,
    const metal::texture2d<uint, metal::access::read> ids,
    const metal::texture2d<float, metal::access::sample> map,
    const metal::texture2d<uint, metal::access::read> charts,
    const uint2 pixel,
    const shader_world_texture record) -> float4 {
    constexpr bool normal_map = Map == Tile_map::encoded_normal || Map == Tile_map::signed_normal;
    const float4 position = positions.read(pixel);
    const auto shade = [&]() {
        constexpr metal::sampler mipmapped(metal::coord::normalized, metal::address::repeat, metal::filter::linear, metal::mip_filter::linear, metal::max_anisotropy(8));
        const float3 normal = normals.read(pixel).xyz;
        const float3 world_normal = present(normal) && metal::length_squared(normal) > 1e-8F ? safe_normalize(normal) : float3(0.0F, 1.0F, 0.0F);
        const uint object = ids.read(pixel).x;
        const auto continuous = same_chart(charts, pixel);
        const auto steps = surface_steps(positions, pixel, position, [&](const uint2 neighbor) { return ids.read(neighbor).x == object && continuous(neighbor); });
        const float3 point = (position.xyz - record.origin.xyz) / record.tile;
        const float3 dx = steps.at.dx / record.tile;
        const float3 dy = steps.at.dy / record.tile;
        const float3 weight = leading_shares(metal::fast::powr(metal::max(metal::abs(world_normal), 1e-5F), float3(record.sharpness)));
        const auto project = [&](const uint axis) -> float4 {
            const auto frame = projection_for(world_normal, axis);
            const auto local = metal::transpose(frame);
            const Surface_location at{local * point, local * dx, local * dy};
            const float4 result =
                hex_tiled<Map>([&](const float2 uv, const float2 du, const float2 dv) { return map.sample(mipmapped, uv, metal::gradient2d(du, dv)); }, at, record, branch(object ^ record.seed, axis));
            const auto transported = [&] {
                const float3 detail = frame * result.rgb;
                const float3 rotation_axis = metal::cross(frame[2], world_normal);
                const float3 turned = metal::cross(rotation_axis, detail);
                return float4(detail + turned + metal::cross(rotation_axis, turned) / (1.0F + metal::dot(frame[2], world_normal)), result.a);
            };
            return (normal_map ? transported() : result) * weight[axis];
        };
        const auto blended = [&](const auto... axis) { return (... + (weight[axis] > 0.0F ? project(axis) : float4(0.0F))); };
        const float4 surface = blended(0U, 1U, 2U);
        return normal_map ? float4(safe_normalize(world_normal + record.normal_strength * unpremultiply(surface).rgb), position.w * surface.a) : surface * position.w;
    };
    return position.w > 0.0F && present(position) ? shade() : float4(0.0F);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void world_texture_associate(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::sample> image [[texture(1)]], const uint2 pixel [[thread_position_in_grid]]) {
    constexpr metal::sampler texel(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::nearest);
    output.write(premultiply(image.sample(texel, float2(pixel) + 0.5F)), pixel);
}

template <Tile_map Map>
[[kernel]] void world_texture(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    metal::texture2d<uint, metal::access::read> ids [[texture(3)]],
    metal::texture2d<float, metal::access::sample> image [[texture(4)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(5)]],
    constant shader_world_texture& record [[buffer(0)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    output.write(world_material<Map>(positions, normals, ids, image, charts, pixel, record), pixel);
}

INSTANTIATE_KERNEL("world_texture_color", world_texture, Tile_map::color);
INSTANTIATE_KERNEL("world_texture_opaque", world_texture, Tile_map::opaque);
INSTANTIATE_KERNEL("world_texture_normal", world_texture, Tile_map::encoded_normal);
INSTANTIATE_KERNEL("world_texture_signed_normal", world_texture, Tile_map::signed_normal);
