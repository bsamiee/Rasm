#include <metal_stdlib>

#include "data/parameters/vectors.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "graphics/vector/ribbons.h"
#include "terrain.h"
#include "view.h"
#include "visibility.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Height_cell {
    static constexpr constant uint side = 5U;
    static constexpr constant uint count = side * side;

    metal::array<float, count> heights;
    int2 cell;

    static auto read(const metal::texture2d<float, metal::access::read> picture, const uint2 cell) -> Height_cell {
        const float own = picture.read(cell).r;
        const auto height = [&](const uint index) {
            const float stored = clamped(picture, int2(cell), int2(uint2(index % side, index / side)) - int(side / 2U)).r;
            return metal::isfinite(stored) ? stored : own;
        };
        return {collected<count>(height), int2(cell)};
    }

    auto held() const thread -> bool { return metal::isfinite(heights[count / 2U]); }

    auto bounds() const thread -> float2 {
        constexpr float overshoot = 9.0F / 32.0F;
        const float2 range = fold(Steps<count>(), float2(-INFINITY), [&](const uint index, const float2 held) { return metal::fmax(held, float2(-heights[index], heights[index])); });
        const float past = overshoot * (range.x + range.y);
        return this->held() ? float2(-range.x - past, range.y + past) : float2(INFINITY, -INFINITY);
    }

    auto at(const float2 point) const thread -> float3 {
        const float2 base = metal::floor(point - 0.5F);
        const float2 share = point - 0.5F - base;
        const int2 first = metal::select(int2(0), int2(1), base >= float2(cell));
        const auto weights = [](const float t) { return 0.5F * float4(t * (t * (2.0F - t) - 1.0F), t * t * (3.0F * t - 5.0F) + 2.0F, t * (t * (4.0F - 3.0F * t) + 1.0F), t * t * (t - 1.0F)); };
        const auto rates = [](const float t) { return 0.5F * float4(t * (4.0F - 3.0F * t) - 1.0F, t * (9.0F * t - 10.0F), t * (8.0F - 9.0F * t) + 1.0F, t * (3.0F * t - 2.0F)); };
        const float4 across = weights(share.x);
        const float4 leaning = rates(share.x);
        const auto rowed = [&](const float4 weight) {
            const auto row = [&](const int down) {
                const uint start = uint(first.y + down) * side + uint(first.x);
                return metal::dot(weight, float4(heights[start], heights[start + 1U], heights[start + 2U], heights[start + 3U]));
            };
            return float4(row(0), row(1), row(2), row(3));
        };
        const float4 rows = rowed(across);
        const float4 down = weights(share.y);
        return float3(metal::dot(down, rows), metal::dot(down, rowed(leaning)), metal::dot(rates(share.y), rows));
    }
};

struct Terrain {
    viewport_terrain ground;
    metal::texture2d<float, metal::access::read> heights;
    metal::texture2d<float, metal::access::read> ceilings;

    auto extent() const thread -> uint2 { return texture_extent(heights); }

    auto local(const float3 way) const thread -> float3 {
        return float3(metal::dot(way, float3(ground.plane.across)) / ground.cell[0], -metal::dot(way, float3(ground.plane.up)) / ground.cell[1], metal::dot(way, ground.plane.normal()));
    }

    auto surface(const float2 point, const float3 eye) const thread -> graphics::viewport::Surface {
        const uint2 cell = uint2(metal::clamp(point, float2(0.0F), float2(extent() - 1U)));
        const Height_cell read = Height_cell::read(heights, cell);
        const float3 found = ground.rise * read.at(point);
        const float2 slope = found.yz / float2(ground.cell);
        const float3 across(ground.plane.across);
        const float3 up(ground.plane.up);
        const float3 position = float3(ground.plane.origin) + across * (point.x * ground.cell[0]) - up * (point.y * ground.cell[1]) + ground.plane.normal() * found.x;
        const bool inside = metal::all(point >= 0.0F && point <= float2(extent())) && read.held();
        return {position, safe_normalize(ground.plane.normal() - slope.x * across + slope.y * up), eye, float(inside), ground.identity};
    }

    auto crossing(const Ray ray, const float farthest) const thread -> float3 {
        constexpr uint parts = 4U;
        constexpr uint halvings = 10U;

        struct March {
            float distance;
            uint level;
            bool hit;
        };

        const float3 start = local(ray.origin - float3(ground.plane.origin));
        const float3 way = local(ray.direction);
        const float2 size = float2(extent());
        const uint coarsest = ceilings.get_num_mip_levels() - 1U;
        const float2 near = safe_div(-start.xy, way.xy, metal::select(float2(INFINITY), float2(-INFINITY), start.xy >= 0.0F));
        const float2 far = safe_div(size - start.xy, way.xy, metal::select(float2(-INFINITY), float2(INFINITY), start.xy <= size));
        const float2 first = metal::min(near, far);
        const float2 last = metal::max(near, far);
        const float enter = metal::max(metal::max(first.x, first.y), 0.0F);
        const float leave = metal::min(metal::min(last.x, last.y), farthest);
        const auto place = [&](const float distance) { return start + distance * way; };
        const auto refined = [&](const uint2 cell, const float2 crossed) {
            constexpr float margin = 1e-4F;
            const Height_cell read = Height_cell::read(heights, cell);
            const float floor = ground.rise * read.bounds().x;
            const float below = way.z < 0.0F ? (floor - margin * metal::max(metal::abs(floor), 1.0F) - start.z) / way.z : INFINITY;
            const float2 span(crossed.x, metal::max(metal::min(crossed.y, below), crossed.x));
            const auto over = [&](const float distance, const float) {
                const float3 point = place(distance);
                return point.z - ground.rise * read.at(point.xy).x;
            };
            const auto next = [&](const uint index, const Crossing<float>) { return metal::mix(span.x, span.y, float(index + 1U) / float(parts)); };
            const Crossing<float> met = first_crossing<halvings>(Steps<parts>(), Crossing<float>{span.x, span.x, over(span.x, 0.0F)}, next, over);
            return present(0.5F * (met.before + met.at), met.met);
        };
        const auto marched = [&](const uint, const March held) {
            const float3 point = place(held.distance);
            const float2 ahead = metal::clamp(metal::select(metal::nextafter(point.xy, float2(-INFINITY)), metal::nextafter(point.xy, float2(INFINITY)), way.xy >= 0.0F), float2(0.0F), size);
            const graphics::viewport::Mip_grid grid{extent(), held.level};
            const uint2 cell = grid.cell(uint2(ahead));
            const float2 reached = safe_div(grid.walls(cell, way.xy >= 0.0F) - start.xy, way.xy, float2(INFINITY));
            const float exit = metal::max(metal::min(metal::min(reached.x, reached.y), leave), metal::nextafter(held.distance, INFINITY));
            const float lowest = metal::min(point.z, place(exit).z);
            const bool beneath = lowest <= ground.rise * ceilings.read(cell, held.level).r;
            const auto leaf = [&] {
                const float met = refined(cell, float2(held.distance, exit));
                return metal::isfinite(met) ? March{met, 0U, true} : March{exit, metal::min(1U, coarsest), false};
            };
            return !beneath ? March{exit, metal::min(held.level + 1U, coarsest), false} : held.level > 0U ? March{held.distance, held.level - 1U, false} : leaf();
        };
        const March ended = fold(Steps<viewport_terrain_most_steps>(ground.steps), March{enter, coarsest, false}, marched, [&](const March held) { return !held.hit && held.distance < leave; });
        return present(float3(ended.distance, place(ended.distance).xy), ended.hit);
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void viewport_water_lines_numbered(const metal::texture2d<float, metal::access::write> field [[texture(0)]],
    const metal::texture2d<float, metal::access::read> distances [[texture(1)]],
    const metal::texture2d<float, metal::access::read> heights [[texture(2)]],
    const constant viewport_water_lines& water [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const float distance = distances.read(pixel).r;
    const float past = metal::max(0.0F, distance - water.first);
    const float rate = water.first + 0.5F * water.growth;
    const float number = distance <= water.first ? distance / water.first : 1.0F + 2.0F * past / (rate + metal::sqrt(rate * rate + 2.0F * water.growth * past));
    field.write(float4(metal::isfinite(heights.read(pixel).r) ? number : NAN), pixel);
}

[[kernel]] void viewport_terrain_hachures(const metal::texture2d<float, metal::access::read> heights [[texture(0)]],
    device vector_ribbon_path* const paths [[buffer(0)]],
    device vector_joint* const joints [[buffer(1)]],
    const device viewport_hachure* const starts [[buffer(2)]],
    const constant viewport_hachures& settings [[buffer(3)]]) {
    struct Station {
        float2 point;
        float3 ground;
        float length;
        uint count;
        bool running;
    };

    const uint row = grid_index().x;
    const uint first = row * (settings.steps + 1U);
    const viewport_hachure start = starts[row];
    const float2 cell(settings.cell);
    const float2 extent(texture_extent(heights));
    const float3 light = safe_normalize(float3(settings.light));
    const auto sampled = [&](const float2 point) {
        const auto inside = [&] { return Height_cell::read(heights, uint2(point)).at(point); };
        return metal::all(point >= 0.0F && point < extent) ? inside() : float3(NAN);
    };
    const float3 top = sampled(float2(start.place));
    const float foot = (metal::isfinite(start.level) ? start.level : top.x) - start.fall;
    const auto placed = [&](const float2 point, const float3 ground, const float length, const uint count) {
        const float2 slope = settings.rise * ground.yz / cell;
        const float sun = metal::saturate(metal::dot(safe_normalize(float3(-slope, 1.0F)), light));
        const float width = metal::mix(1.0F, settings.minimum, sun);
        joints[first + count] = {packed_float3(point, 0.0F), width, packed_float4(length, ground.x, slope)};
        return Station{point, ground, length, count + 1U, ground.x > foot};
    };
    const float2 tangent = cell * float2(start.tangent);
    const float2 across = safe_normalize(float2(tangent.y, -tangent.x) / cell);
    const auto descended = [&](const uint index, const Station held) {
        const float2 slope = held.ground.yz;
        const float2 way = index == 0U ? -metal::copysign(1.0F, metal::dot(across, slope)) * across : -safe_normalize(slope / cell / cell);
        const float2 ahead = held.point + settings.step * way;
        const float3 next = sampled(ahead);
        const Station stopped{held.point, held.ground, held.length, held.count, false};
        const auto ended = [&] {
            const auto before = [&](const float at) { return sampled(metal::mix(held.point, ahead, at)).x > foot; };
            const float share = bisected<10U>(Bisection<float>{0.0F, 1.0F}, before).middle();
            const float2 point = metal::mix(held.point, ahead, share);
            const float length = held.length + metal::distance(held.point, point);
            return length > held.length ? placed(point, float3(foot, sampled(point).yz), length, held.count) : stopped;
        };
        return !(next.x < held.ground.x) ? stopped : next.x <= foot ? ended() : placed(ahead, next, held.length + metal::distance(held.point, ahead), held.count);
    };
    const auto initial = placed(float2(start.place), top, 0.0F, 0U);
    const auto last = fold(Steps<viewport_terrain_most_steps>(settings.steps), initial, descended, [](const Station held) { return held.running; });
    paths[row] = {first, last.count > 1U ? last.count : 0U, 0U};
}

[[kernel]] void viewport_terrain_ceiling(const metal::texture2d<float, metal::access::write> output [[texture(0)]], const metal::texture2d<float, metal::access::read> heights [[texture(1)]]) {
    const uint2 pixel = grid_position();
    output.write(float4(Height_cell::read(heights, pixel).bounds().y), pixel);
}

[[kernel]] void viewport_terrain_drawn(const metal::texture2d<float, metal::access::write> positions [[texture(0)]],
    const metal::texture2d<float, metal::access::write> normals [[texture(1)]],
    const metal::texture2d<uint, metal::access::write> identities [[texture(2)]],
    const metal::texture2d<float, metal::access::read> heights [[texture(3)]],
    const metal::texture2d<float, metal::access::read> ceilings [[texture(4)]],
    const constant viewport_terrain& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const Terrain terrain{settings, heights, ceilings};
    const float2 at = graphics::shading::sample_position(pixel);
    const auto mapped = [&] { return terrain.surface(at * float2(terrain.extent()) / float2(texture_extent(positions)), terrain.ground.plane.normal()); };
    const auto seen = [&] {
        const Ray ray = world_ray(terrain.ground.camera, at);
        const float3 met = metal::any(ray.direction != 0.0F) ? terrain.crossing(ray, INFINITY) : float3(NAN);
        const auto surface = [&] { return terrain.surface(met.yz, -ray.direction); };
        return present(met) ? surface() : graphics::viewport::Surface{};
    };
    const graphics::viewport::Surface surface = metal::is_null_texture(ceilings) ? mapped() : seen();
    const bool held = surface.coverage > 0.0F;
    const simd_uint2 name = viewport_identity_packed(surface.identity);
    positions.write(held ? float4(surface.position, surface.coverage) : float4(0.0F), pixel);
    write_bound(normals, held ? float4(surface.normal, 0.0F) : float4(0.0F), pixel);
    write_bound(identities, held ? uint4(name, 0U, 0U) : uint4(0U), pixel);
}

[[kernel]] void viewport_terrain_exposed(const graphics::viewport::Exposure_textures given,
    const metal::texture2d<float, metal::access::read> heights [[texture(7)]],
    const metal::texture2d<float, metal::access::read> ceilings [[texture(8)]],
    const constant viewport_exposure& settings [[buffer(0)]],
    const constant viewport_terrain& ground [[buffer(1)]],
    constant viewport_sun* const suns [[buffer(2)]]) {
    const Terrain terrain{ground, heights, ceilings};
    given.expose(settings, suns, [&](const Ray ray) { return !present(terrain.crossing(ray, settings.reach)); });
}
