#include <metal_stdlib>

#include "graphics/imaging/analysis/pyramids.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

#include "indirect_light.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint tile_halvings = effect_indirect_light_tile_halvings;
constexpr constant uint most_tiles = imaging_pyramid_tile_levels / tile_halvings;
constexpr constant uint most_cells = 2U * shading_grid_longest_side;
constexpr constant float least_open = 1e-4F;
constexpr constant float4 clear_way(0.0F, 0.0F, 0.0F, 1.0F);

// --- [TYPES] ---------------------------------------------------------------------------

struct Flat_scene {
    metal::texture2d<float, metal::access::read> matter;
    metal::texture2d<float, metal::access::read> occupied;
    float falloff;

    auto empty_tile(const int2 cell) const -> int {
        const Steps<most_tiles> tiles(metal::is_null_texture(occupied) ? 0U : (occupied.get_num_mip_levels() + tile_halvings - 1U) / tile_halvings);
        const auto widest = [&](const uint index, const int) {
            const uint halvings = (tiles.count - index) * tile_halvings;
            const uint mip = halvings - tile_halvings;
            const float4 greatest = occupied.read(metal::min(uint2(cell) >> halvings, texture_extent(occupied, mip) - 1U), mip);
            return metal::any(greatest > 0.0F) ? 0 : int((1U << halvings) - 1U);
        };
        return fold(tiles, 0, widest, [](const int found) { return found == 0; });
    }

    auto crossed(const float2 from, const float2 to, const float travelled, const bool leaves_matter = false) const -> float4 {
        struct Walk {
            int2 cell;
            float2 next;
            float at;
            bool inside;
            float4 light;
        };

        constexpr float slowest = 0x1p-24F;
        const float2 way = to - from;
        const float length = metal::length(way);
        const float2 direction = safe_div(way, float2(length));
        const float2 size = float2(texture_extent(matter));
        const bool2 positive = direction > 0.0F;
        const bool2 moving = metal::abs(direction) > slowest;
        const float2 speed = metal::max(metal::abs(direction), slowest);
        const float2 enter = metal::select(from - size, -from, positive) / speed;
        const float2 leave = metal::select(from, size - from, positive) / speed;
        const float first = metal::max3(enter.x, enter.y, 0.0F);
        const float last = metal::min3(leave.x, leave.y, length);
        const float2 start = from + first * direction;
        const int2 cell = metal::clamp(int2(metal::select(metal::ceil(start) - 1.0F, metal::floor(start), positive)), int2(0), int2(size) - 1);
        const float2 edge = metal::select(from - float2(cell), float2(cell + 1) - from, positive) / speed;

        const auto step = [&](const uint, const Walk held) {
            const float4 here = matter.read(uint2(held.cell));
            const int tile = metal::any(here > 0.0F) ? 0 : empty_tile(held.cell);
            const int2 remaining = metal::select(held.cell, ~held.cell, positive) & tile;
            const float2 boundary = held.next + float2(remaining) / speed;
            const float end = metal::min3(boundary.x, boundary.y, last);
            const bool inside = held.inside && here.a > 0.0F;
            const auto lit = [&] { return indirect_light_crossed(held.light, here, end - held.at, falloff, falloff * (travelled + held.at)); };
            const bool2 crosses(boundary.x <= boundary.y, boundary.y < boundary.x);
            const int2 within = int2(metal::clamp(metal::floor((end - held.next) * speed) + 1.0F, 0.0F, float2(remaining)));
            const int2 advance = metal::select(int2(0), metal::select(within, remaining + 1, crosses), moving);
            return Walk{held.cell + metal::select(-advance, advance, positive), held.next + float2(advance) / speed, end, inside, inside || metal::all(here == 0.0F) ? held.light : lit()};
        };
        const auto going = [&](const Walk held) { return held.at < last && held.light.a > least_open && metal::all(held.cell >= 0 && held.cell < int2(size)); };
        const Walk opened{cell, metal::select(float2(FLT_MAX), edge, moving), first, leaves_matter, clear_way};
        return first < last ? fold(Steps<most_cells>(uint(size.x + size.y)), opened, step, going).light : clear_way;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Sum, typename Value>
[[gnu::always_inline]] auto between_probes(const float2 place, const uint2 probes, const Sum none, const Value value) -> Sum {
    const float2 low = metal::floor(place - 0.5F);
    const float2 share = place - 0.5F - low;
    return fold(Steps<4U>(), none, [&](const uint corner, const Sum held) {
        const uint2 side(corner & 1U, corner >> 1U);
        const float2 weights = metal::select(1.0F - share, share, side == 1U);
        const float weight = weights.x * weights.y;
        const uint2 probe = uint2(metal::clamp(int2(low) + int2(side), int2(0), int2(probes) - 1));
        return weight > 0.0F ? held + value(probe, weight) : held;
    });
}

auto rays_of(const metal::texture2d<float, metal::access::read> level, const uint side, const uint first, const uint2 probe) -> metal::float4x4 {
    const uint2 probes = texture_extent(level) / side;
    const auto ray = [&](const uint index) { return level.read(uint2(index % side, index / side) * probes + probe); };
    return metal::float4x4(ray(first), ray(first + 1U), ray(first + 2U), ray(first + 3U));
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void effect_indirect_light_matter(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> scene [[texture(1)]],
    metal::texture2d<float, metal::access::read> sources [[texture(2)]],
    metal::texture2d<float, metal::access::read> walls [[texture(3)]],
    constant effect_indirect_light& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const effect_indirect_light light = parameters;
    const float4 color = display_decoded(scene.read(position), light.source);
    output.write(light.matter(color, read_or(sources, position, float4(1.0F)).r, read_or(walls, position, float4(0.0F)).r), position);
}

[[kernel]] void effect_indirect_light_rays(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> matter [[texture(1)]],
    metal::texture2d<float, metal::access::read> occupied [[texture(2)]],
    metal::texture2d<float, metal::access::read> farther [[texture(3)]],
    constant effect_indirect_light_level& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const effect_indirect_light_level level = parameters;
    const Flat_scene flat{matter, occupied, level.falloff};
    const uint2 probes = texture_extent(output) / level.side;
    const uint2 block = position / probes;
    const uint ray = block.y * level.side + block.x;
    const float2 heading = bearing((float(ray) + 0.5F) * math_tau / float(level.side * level.side));
    const float2 probe = graphics::shading::sample_position(position % probes) * level.spacing;
    const float2 from = probe + level.start * heading;
    const auto continued = [&] {
        const uint side = 2U * level.side;
        const float spacing = 2.0F * level.spacing;
        return between_probes(probe / spacing, texture_extent(farther) / side, float4(0.0F), [&](const uint2 next, const float weight) {
            const float4 near = flat.crossed(from, graphics::shading::sample_position(next) * spacing + level.end * heading, level.start);
            const auto beyond = [&] { return indirect_light_behind(near, rays_of(farther, side, 4U * ray, next) * float4(0.25F)); };
            return weight * (near.a > least_open ? beyond() : near);
        });
    };
    const float4 light = metal::is_null_texture(farther) ? flat.crossed(from, probe + level.end * heading, level.start) : continued();
    output.write(float4(metal::min(light.rgb, float(HALF_MAX)), light.a), position);
}

[[kernel]] void effect_indirect_light_gather(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> matter [[texture(1)]],
    metal::texture2d<float, metal::access::read> rays [[texture(2)]],
    metal::texture2d<float, metal::access::read> normals [[texture(3)]],
    constant effect_indirect_light& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const effect_indirect_light light = parameters;
    const Flat_scene flat{matter, {}, 0.0F};
    const float spacing = float(metal::max(light.spacing, 1U));
    const float2 at = graphics::shading::sample_position(position);
    const auto facing = [&] {
        const float3 normal = normals.read(position).xyz;
        const float4 across(0.5F * M_SQRT2_F * float4(1.0F, -1.0F, -1.0F, 1.0F));
        const float4 down(0.5F * M_SQRT2_F * float4(1.0F, 1.0F, -1.0F, -1.0F));
        return metal::max(normal.z + (normal.x * across + normal.y * down) / metal::tan(light.elevation), 0.0F);
    };
    const float4 faced = metal::is_null_texture(normals) ? float4(1.0F) : facing();
    const auto gathered = between_probes(at / spacing, texture_extent(rays) / 2U, metal::float2x4(0.0F), [&](const uint2 probe, const float weight) {
        const float seen = weight * flat.crossed(at, graphics::shading::sample_position(probe) * spacing, 0.0F, true).a;
        const metal::float4x4 four = rays_of(rays, 2U, 0U, probe);
        const float4 arriving = float4((four * (0.25F * faced)).rgb, (four * float4(0.25F)).a);
        return metal::float2x4(seen * arriving, float4(seen));
    });
    const float4 arriving = safe_div(gathered[0], gathered[1]);
    output.write(float4(arriving.rgb + arriving.a * float3(light.surroundings), 1.0F - arriving.a), position);
}

[[kernel]] void effect_indirect_light_join(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> scene [[texture(1)]],
    metal::texture2d<float, metal::access::read> arriving [[texture(2)]],
    metal::texture2d<float, metal::access::read> walls [[texture(3)]],
    constant effect_indirect_light& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const effect_indirect_light light = parameters;
    const float4 base = display_decoded(scene.read(position), light.source);
    const float wall = read_or(walls, position, float4(0.0F)).r;
    const float own = 1.0F - (1.0F - metal::saturate(light.opacity * base.a)) * (1.0F - metal::saturate(wall));
    output.write(display_encoded(light.joined(base, arriving.read(position), own), light.destination), position);
}
