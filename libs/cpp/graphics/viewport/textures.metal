#include <metal_stdlib>

#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "textures.h"
#include "view.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto facing_plane(const float3 normal, const uint axis) -> metal::float3x3 {
    const auto along = [](const uint at) { return float3(uint3(0U, 1U, 2U) == at); };
    const float side = normal[axis] < 0.0F ? -1.0F : 1.0F;
    const float3 right = axis == 0U ? -side * along(2U) : axis == 1U ? along(0U) : side * along(0U);
    return {right, axis == 1U ? -side * along(2U) : along(1U), side * along(axis)};
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void viewport_texture_read(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    const constant viewport_texture_map& map [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const float4 stored = picture.read(pixel);
    const auto leaning = [&](const float3 normal) { return premultiply(float4(normal.xy, normal.z - 1.0F, stored.a)); };
    const auto read = [&] {
        switch (map) {
        case viewport_texture_map_color:
            return premultiply(stored);
        case viewport_texture_map_opaque:
            return float4(stored.rgb, 1.0F);
        case viewport_texture_map_normal:
            return leaning(2.0F * stored.rgb - 1.0F);
        case viewport_texture_map_signed_normal:
            return leaning(stored.rgb);
        }
    };
    output.write(read(), pixel);
}

[[kernel]] void viewport_textured(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const viewport::Surface_textures given,
    const metal::texture2d<float, metal::access::sample> levels [[texture(5)]],
    const metal_table_texture table [[texture(6)]],
    const metal::texture2d<float, metal::access::read> under [[texture(7)]],
    const constant viewport_texture& settings [[buffer(0)]],
    constant viewport_texture_start* const starts [[buffer(1)]]) {
    constexpr int most_taps = 8;
    constexpr metal::sampler tiled(metal::coord::normalized, metal::address::repeat, metal::filter::linear, metal::mip_filter::linear, metal::max_anisotropy(most_taps));
    const uint2 pixel = grid_position();
    const viewport_texture texture = settings;
    const viewport::Surfaces<viewport::View> surfaces = given.surfaces(texture.camera);
    const viewport::Surface surface = surfaces.at(pixel);
    const bool raised = texture.map == viewport_texture_map_normal || texture.map == viewport_texture_map_signed_normal;
    const bool chosen = texture.material == viewport_every_surface || texture.material == surface.identity.material;
    const float4 lower = read_or(under, pixel, float4(0.0F));
    const auto laid = [&] {
        const metal::float3x3 frame(float3(texture.frame.across), float3(texture.frame.up), texture.frame.normal());
        const float3 point = surface.position * frame / texture.tile;
        const metal::float2x3 steps = surfaces.view.steps(surface);
        const float3 across = steps[0] * frame / texture.tile;
        const float3 down = steps[1] * frame / texture.tile;
        const float3 normal = surface.normal * frame;
        const float4 mean = levels.sample(tiled, float2(0.5F), metal::level(float(levels.get_num_mip_levels() - 1U)));
        const auto facing = [&](const uint axis) {
            const metal::float3x3 plane = facing_plane(normal, axis);
            const auto on_plane = [&](const float3 way) { return (way * plane).xy; };
            const float2 place = on_plane(point);
            const viewport_texture_start start = starts[2U * axis + uint(normal[axis] < 0.0F)];
            const auto copied = [&](const float4 draw, const float2 corner) {
                constexpr float2 upward(1.0F, -1.0F);
                const auto turn = rotation(texture.turn + texture.turning * math_tau * draw.x);
                const float2 at = float2(start.turned) + corner * rotation(texture.turn) + (place - corner) * turn;
                const metal::float2x2 step(on_plane(across) * turn * upward, on_plane(down) * turn * upward);
                const float4 found = levels.sample(tiled, at * upward + texture.shifting * draw.yz, metal::gradient2d(step[0], step[1]));
                return raised ? float4(turn * found.xy, found.zw) : found;
            };
            const uint seed = branch(surface.identity.object ^ texture.seed, axis);
            const bool plain = texture.shifting <= 0.0F && texture.turning <= 0.0F;
            const Tiling_start ahead{float2(start.ahead), int2(start.cell[0], start.cell[1])};
            const auto recolored = [&] {
                const float2 size = float2(texture_extent(levels));
                const auto turn = rotation(texture.turn);
                const float2 axes = footprint_axes(metal::float2x2(on_plane(across) * turn * size, on_plane(down) * turn * size));
                const float level = 0.5F * metal::log2(metal::max(axes.x * metal::max(axes.y, axes.x / float(most_taps)), 1.0F));
                return stochastic_tiling(place, ahead, texture.blend, seed, Normal_scores{table}, copied, level);
            };
            const float4 mixed = plain ? copied(float4(0.0F), float2(0.0F)) : metal::is_null_texture(table) ? stochastic_tiling(place, ahead, texture.blend, seed, mean, copied) : recolored();
            const float3 detail = plane * float3(mixed.xy, 0.0F);
            return raised ? float4(detail + normal * (mixed.z - metal::dot(normal, detail)), mixed.a) : float4(metal::max(mixed.rgb, 0.0F), metal::saturate(mixed.a));
        };
        const float4 mixed = viewport::facing_planes(normal, texture.sharpness, facing);
        return raised ? float4(safe_normalize(surface.normal + frame * (texture.relief * mixed.xyz)), 1.0F) : source_over(lower, mixed);
    };
    const float4 kept = raised ? float4(surface.normal, 1.0F) : lower;
    output.write(surface.coverage > 0.0F ? (chosen ? laid() : kept) : float4(0.0F), pixel);
}
