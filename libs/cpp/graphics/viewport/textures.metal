#include <metal_stdlib>

#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "marks.h"
#include "textures.h"
#include "view.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace viewport {

static inline auto holds_normals(const viewport_texture_map map) -> bool { return map == viewport_texture_map_normal || map == viewport_texture_map_signed_normal; }

static inline auto leading_shares(const float3 weight) -> float3 {
    const float3 kept = metal::select(float3(0.0F), weight, weight > 1e-3F * metal::max3(weight.x, weight.y, weight.z));
    return kept / metal::dot(kept, float3(1.0F));
}

static inline auto facing_plane(const float3 normal, const uint axis) -> metal::float3x3 {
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
    const viewport::View view = viewport::View::from(texture.camera);
    const viewport::Surface surface = given.surfaces(texture.camera).at(pixel, view);
    const bool raised = viewport::holds_normals(texture.map);
    const bool chosen = texture.material == viewport_every_surface || texture.material == surface.identity.material;
    const float4 lower = read_or(under, pixel, float4(0.0F));
    const auto laid = [&] {
        const metal::float3x3 frame(float3(texture.frame.across), float3(texture.frame.up), texture.frame.normal());
        const float3 point = surface.position * frame / texture.tile;
        const float3 across = surface.across * frame / texture.tile;
        const float3 down = surface.down * frame / texture.tile;
        const float3 normal = surface.normal * frame;
        const float3 weight = viewport::leading_shares(metal::powr(metal::max(metal::abs(normal), 1e-5F), float3(texture.sharpness)));
        const float4 mean = levels.sample(tiled, float2(0.5F), metal::level(float(levels.get_num_mip_levels() - 1U)));
        const auto facing = [&](const uint axis) {
            const metal::float3x3 plane = viewport::facing_plane(normal, axis);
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
            return weight[axis] * (raised ? float4(detail + normal * (mixed.z - metal::dot(normal, detail)), mixed.a) : float4(metal::max(mixed.rgb, 0.0F), metal::saturate(mixed.a)));
        };
        const auto summed = [&](const auto... axis) { return (... + (weight[axis] > 0.0F ? facing(axis) : float4(0.0F))); };
        const float4 mixed = summed(0U, 1U, 2U);
        return raised ? float4(safe_normalize(surface.normal + frame * (texture.relief * mixed.xyz)), 1.0F) : source_over(lower, mixed);
    };
    const float4 kept = raised ? float4(surface.normal, 1.0F) : lower;
    output.write(surface.coverage > 0.0F ? (chosen ? laid() : kept) : float4(0.0F), pixel);
}

[[kernel]] void viewport_boarded(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const viewport::Surface_textures given,
    const metal::texture2d<float> picture [[texture(5)]],
    const metal::texture2d<float, metal::access::read> scene [[texture(6)]],
    const metal::texture2d<float, metal::access::read> nearest [[texture(7)]],
    const constant viewport_board& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const viewport_board board = settings;
    const viewport::View view = viewport::View::from(board.camera);
    const float2 here = shading::sample_position(pixel);
    const float2 size(board.size);
    const auto point = [&](const float2 at) {
        const Ray ray = view.ray(at);
        return ray.origin + board.plane.hit(ray) * ray.direction;
    };
    const float4 behind = read_or(scene, pixel, float4(0.0F));
    const float3 middle = point(here);
    const float2 at = board.plane.place(middle);
    const metal::float2x2 steps(board.plane.place(point(here + float2(1.0F, 0.0F))) - at, board.plane.place(point(here + float2(0.0F, 1.0F))) - at);
    const float2 inside = metal::saturate(metal::min(at, size - at) / metal::max(metal::abs(steps[0]) + metal::abs(steps[1]), FLT_MIN) + 0.5F);
    const auto shown = [&] {
        const float2 texels = float2(texture_extent(picture)) / size * float2(1.0F, -1.0F);
        const float surface = metal::is_null_texture(nearest) ? view.distance(given.surfaces(board.camera).placed(view)(int2(pixel))) : nearest.read(pixel).r;
        const float seen = view.distance(middle) * (1.0F - board.bias) <= surface ? 1.0F : board.hidden;
        const float side = metal::dot(board.plane.normal(), view.ray(here).direction) < 0.0F ? 1.0F : board.back;
        const float share = board.opacity * seen * side * inside.x * inside.y;
        const float4 color = anisotropic(picture, (at - float2(0.0F, size.y)) * texels, metal::float2x2(steps[0] * texels, steps[1] * texels), metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp);
        return source_over(behind, share * color);
    };
    const bool met = present(middle) && view.distance(middle) > 0.0F && metal::all(inside > 0.0F);
    output.write(met ? shown() : behind, pixel);
}
