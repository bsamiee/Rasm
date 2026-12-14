#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "materials/surface_words.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto leading_shares(const float3 weight) -> float3 {
    const float3 kept = metal::select(float3(0.0F), weight, weight > 1e-3F * metal::max3(weight.x, weight.y, weight.z));
    return kept / metal::dot(kept, float3(1.0F));
}

static inline auto projection_for(const float3 normal, const uint axis) -> metal::float3x3 {
    const float3 across = axis == 0U ? float3(0.0F, 1.0F, 0.0F) : axis == 1U ? float3(0.0F, 0.0F, 1.0F) : float3(1.0F, 0.0F, 0.0F);
    const float3 up = axis == 0U ? float3(0.0F, 0.0F, 1.0F) : axis == 1U ? float3(1.0F, 0.0F, 0.0F) : float3(0.0F, 1.0F, 0.0F);
    const float side = normal[axis] < 0.0F ? -1.0F : 1.0F;
    return metal::float3x3(across * side, up, metal::cross(across, up) * side);
}

template <bool Normal, typename Tap>
static inline auto hex_tiled(const Tap sample, const Surface_location at, const float4 controls, const uint seed) -> float4 {
    const float2 uv = at.point.xy;
    const float2 triangle = float2(uv.x - uv.y * (1.0F / material_sqrt_three), uv.y * (2.0F / material_sqrt_three));
    const float2 base = metal::floor(triangle);
    const float2 phase = metal::fract(triangle);
    const bool upper = phase.x + phase.y > 1.0F;
    const float3 weights = upper ? float3(phase.x + phase.y - 1.0F, 1.0F - phase.y, 1.0F - phase.x) : float3(1.0F - phase.x - phase.y, phase.x, phase.y);
    const float3 shaped = leading_shares(weights * weights);
    const auto tiled = [&](const uint corner, const float2 cell) -> float4 {
        const float4 random = unit_draws(lattice_split(float4(cell, 0.0F, 0.0F)).cell, seed);
        const float angle = controls.z + controls.w * (2.0F * M_PI_F) * random.x;
        const auto turn = rotation(angle);
        const float2 offset = controls.w * random.yz;
        const float4 sampled = sample(turn * uv + offset, turn * at.dx.xy, turn * at.dy.xy);
        const float3 decoded = sampled.rgb * 2.0F - 1.0F;
        const float3 bumped = float3(metal::transpose(turn) * decoded.xy, decoded.z);
        return (Normal ? float4(bumped, sampled.a) : sampled) * shaped[corner];
    };
    const auto mixed = [&](const uint corner, const float2 cell) -> float4 { return shaped[corner] > 0.0F ? tiled(corner, base + cell) : float4(0.0F); };
    return mixed(0U, float2(upper)) + mixed(1U, float2(1.0F, 0.0F)) + mixed(2U, float2(0.0F, 1.0F));
}

template <bool Normal>
static inline auto world_material(const metal::texture2d<float, metal::access::read> positions,
    const metal::texture2d<float, metal::access::read> normals,
    const metal::texture2d<uint, metal::access::read> ids,
    const metal::texture2d<float, metal::access::sample> map,
    const uint2 pixel,
    const Surface_words words) -> float4 {
    const float4 position = positions.read(pixel);
    const auto shade = [&]() {
        constexpr metal::sampler mipmapped(metal::coord::normalized, metal::address::repeat, metal::filter::linear, metal::mip_filter::linear, metal::max_anisotropy(8));
        const float4 control = words[0];
        const float3 normal = normals.read(pixel).xyz;
        const float3 world_normal = metal::length_squared(normal) > 1e-8F ? safe_normalize(normal) : float3(0.0F, 1.0F, 0.0F);
        const uint object = ids.read(pixel).x;
        const uint2 limit = uint2(positions.get_width(), positions.get_height()) - 1U;
        const auto neighbor = [&](const uint2 offset) {
            const uint2 ahead = metal::min(limit, pixel + offset);
            const uint2 back = pixel - metal::min(pixel, offset);
            const float4 next = positions.read(ahead);
            const float4 prior = positions.read(back);
            return metal::any(ahead != pixel) && next.w > 0.0F && ids.read(ahead).x == object ? next.xyz - position.xyz
                   : prior.w > 0.0F && ids.read(back).x == object                             ? position.xyz - prior.xyz
                                                                                              : float3(0.0F);
        };
        const float3 dx = neighbor(uint2(1, 0)) / control.x;
        const float3 dy = neighbor(uint2(0, 1)) / control.x;
        const float3 weight = leading_shares(metal::fast::powr(metal::max(metal::abs(world_normal), 1e-5F), float3(control.y)));
        const auto project = [&](const uint axis) -> float4 {
            const auto frame = projection_for(world_normal, axis);
            const auto local = metal::transpose(frame);
            const Surface_location at{local * position.xyz / control.x, local * dx, local * dy};
            const float4 result =
                hex_tiled<Normal>([&](const float2 uv, const float2 du, const float2 dv) { return map.sample(mipmapped, uv, metal::gradient2d(du, dv)); }, at, control, branch(object, axis));
            const float3 perturbation = frame * float3(result.xy, result.z - 1.0F);
            return (Normal ? float4(perturbation, result.a) : result) * weight[axis];
        };
        const auto blended = [&](const auto... axis) { return (... + (weight[axis] > 0.0F ? project(axis) : float4(0.0F))); };
        const float4 surface = blended(0U, 1U, 2U);
        return Normal ? float4(safe_normalize(world_normal + surface.rgb), position.w * surface.a) : premultiply(float4(surface.rgb, position.w * surface.a));
    };
    return position.w > 0.0F ? shade() : float4(0.0F);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

template <bool Normal>
[[kernel]] void world_texture(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    metal::texture2d<uint, metal::access::read> ids [[texture(3)]],
    metal::texture2d<float, metal::access::sample> image [[texture(4)]],
    const device float* const values [[buffer(0)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    output.write(world_material<Normal>(positions, normals, ids, image, pixel, {values}), pixel);
}

template [[host_name("finish_world_texture_color")]] [[kernel]] decltype(world_texture<false>) world_texture<false>;
template [[host_name("finish_world_texture_normal")]] [[kernel]] decltype(world_texture<true>) world_texture<true>;
