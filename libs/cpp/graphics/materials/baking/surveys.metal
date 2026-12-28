#include "graphics/imaging/relief/domain.h"
#include "graphics/imaging/relief/heights.h"
#include "graphics/materials/forming.h"
#include "graphics/materials/loss.h"
#include "graphics/materials/sampling/pages.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "region.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void material_open_sky(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> relief [[texture(1)]],
    constant Material_region& region [[buffer(2)]],
    constant Material_supply* supplies [[buffer(material_supplies_buffer), function_constant(material_supplies_stated)]]) {
    const uint2 pixel = grid_position();
    const Supplies known{supplies, Raster_place{shading::sample_position(pixel)}, region};
    output.write(float4(known.opened(held_lanes(relief.read(pixel)))[3].value), pixel);
}

[[kernel]] void material_surrounded(metal::texture2d<float, metal::access::sample> sky [[texture(0)]],
    metal::texture2d<float, metal::access::read> ground [[texture(1)]],
    metal::texture2d<float, metal::access::sample> runoff [[texture(2)]],
    metal::texture2d<uint, metal::access::read> regions [[texture(3)]],
    metal::texture2d<float, metal::access::sample> heights [[texture(4)]],
    metal::texture2d<float, metal::access::read> washed [[texture(5)]],
    metal::texture2d<float, metal::access::sample> soil [[texture(6)]],
    metal::texture2d<float, metal::access::sample> unworn [[texture(7)]],
    constant Material_region& region [[buffer(2)]],
    const device Surface_state* before [[buffer(3)]],
    device Surface_state* states [[buffer(4)]],
    const device float* reached [[buffer(5)]],
    const device Material_point* points [[buffer(material_points_buffer), function_constant(material_points_stated)]],
    constant Material_pages& table [[buffer(material_pages_buffer), function_constant(material_points_stated)]],
    const device Material_listed* listed [[buffer(material_listed_buffer), function_constant(material_points_stated)]],
    const device uint* slots [[buffer(material_slots_buffer), function_constant(material_points_stated)]],
    constant Material_supply* supplies [[buffer(material_supplies_buffer), function_constant(material_supplies_stated)]]) {
    const Bake_pixel texel{region};
    const auto surround = [&] {
        const Surface_state held = before != nullptr ? before[texel.index] : states[texel.index];
        const Raster_place seat = raster_place(texel.pixel, held.site, region);
        const float2 windowed = seat.at + float2(window_origin(region));
        const auto nearest = [&](const float2 at, const Relief_domain domain, const auto image) { return Raster_place{at}.texel(domain, texture_extent(image)); };
        const auto spread = [&](const auto image) { return spanning_duals(image, seat, region); };
        const auto pages = [&] { return Prepared_pages{table, listed, slots, points[texel.index].entry}; };
        const Supplies known{supplies, seat, region};
        const auto measured = [&] {
            const float2 pitch = material_has_points() ? float2(1.0F) : float2(region.domain.texel_size);
            return fold(Steps<material_shape_scales>(), held.surroundings.shapes, [&](const uint scale, metal::array<Surface_shape, material_shape_scales> shapes) {
                const float radius = metal::ldexp(region.finest, int(material_shape_octaves * scale));
                const Dual<2> relief = material_has_points() ? pages().relief(heights, within(held.site, region), radius) : relief_dual(heights, region.measured, windowed, radius);
                shapes[scale] = {safe_div(relief.slope, pitch), known.convexity(principal_curvature(relief, pitch).convexity, radius)};
                return shapes;
            });
        };
        const auto opened = [&] {
            const auto& around = held.surroundings;
            const auto over = [&] {
                const float4 found = sky.read(nearest(windowed, region.measured, sky));
                const float2 rate = 0.5F * central_difference([&](const float2 at) { return domain_sample(sky, region.measured, at, 0.0F).w; }, windowed, 1.0F);
                const auto lanes = held_lanes(float4(raster_up(found.xyz), 0.0F));
                return metal::array<Dual<2>, 4>{{lanes[0], lanes[1], lanes[2], seat.seen(Dual<2>(found.w, rate))}};
            };
            const auto joined = [&] { return known.opened(material_has_points() ? pages().seen(sky, within(held.site, region)) : over()); };
            return metal::is_null_texture(sky) ? metal::array<Dual<2>, 4>{{around.sky.x, around.sky.y, around.sky.z, around.visibility.field()}} : joined();
        }();
        const auto carried = [&] { return material_has_points() ? values_of(spread(washed)) : washed.read(nearest(windowed, region.measured, washed)); };
        const auto named = [&] { return regions.read(nearest(seat.at * float2(texture_extent(regions)) / float2(extent_of(region)), region.domain, regions)).x; };
        const auto flowing = [&] {
            const auto lanes = spread(runoff);
            return metal::array<Differential, 2>{{lanes[0], lanes[1]}};
        };
        const auto surrounded = [&](const Dual<2> loose, const Dual<2> water, const Dual<2> worn, const float laid) -> Surface_surroundings {
            return with<&Surface_surroundings::sky,
                &Surface_surroundings::visibility,
                &Surface_surroundings::shapes,
                &Surface_surroundings::finest,
                &Surface_surroundings::narrowest,
                &Surface_surroundings::runoff,
                &Surface_surroundings::loose,
                &Surface_surroundings::water,
                &Surface_surroundings::worn,
                &Surface_surroundings::washed,
                &Surface_surroundings::region>(held.surroundings,
                values_of(opened).xyz,
                opened[3],
                region.finest > 0.0F ? measured() : held.surroundings.shapes,
                region.finest > 0.0F ? region.finest : held.surroundings.finest,
                region.finest > 0.0F ? region.finest : held.surroundings.narrowest,
                metal::is_null_texture(runoff) ? held.surroundings.runoff : flowing(),
                loose,
                water,
                worn,
                !metal::is_null_texture(washed) ? carried()[region.lane & 3U]
                : laid > 0.0F                   ? laid
                                                : held.surroundings.washed,
                metal::is_null_texture(regions) ? held.surroundings.region : named());
        };
        const auto weathered = [&] {
            const auto levels = spread(ground);
            const auto formed = [&] { return seat.seen(image_duals(heights, region.measured, windowed)[0]); };
            const Dual<2> worn = max((metal::is_null_texture(unworn) ? formed() : spread(unworn)[0]) - levels[0], 0.0F);
            const Surface_state left =
                held.with<&Surface_state::surroundings>(surrounded(max(levels[1], 0.0F), max(levels[2], 0.0F), before != nullptr ? worn : held.surroundings.worn, levels[3].value));
            return before != nullptr ? left : lowered(left, worn);
        };
        const auto wetted = [&](const Surface_state left) {
            const auto lanes = spread(soil);
            return left.with<&Surface_state::surroundings, &Surface_state::moisture>(with<&Surface_surroundings::matter>(left.surroundings, values_of(lanes).rgb), saturate(lanes[3]));
        };
        const bool has_erosion = !metal::is_null_texture(ground);
        const Surface_state left = has_erosion ? weathered() : held.with<&Surface_state::surroundings>(surrounded(held.surroundings.loose, held.surroundings.water, held.surroundings.worn, 0.0F));
        states[texel.index] = metal::is_null_texture(soil) ? left : wetted(left);
    };
    (reached != nullptr && reached[texel.index] <= 0.0F) ? void() : surround();
}
