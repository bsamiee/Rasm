#include "graphics/imaging/relief/domain.h"
#include "graphics/imaging/relief/heights.h"
#include "graphics/imaging/relief/sky_view.h"
#include "graphics/materials/forming.h"
#include "graphics/materials/loss.h"
#include "graphics/materials/sampling/pages.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "region.h"

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto supplied_under(constant Material_supply* const rows, const Relief_domain domain, constant metal_grid_origin* const raster, const uint2 pixel) {
    const uint2 extent(raster[1].x, raster[1].y);
    const float2 at = shading::sample_position((uint2(raster[0].x, raster[0].y) + pixel) % extent) / float2(extent);
    return Supplies{rows, [=](const metal_table_texture map) { return held_lanes(bilinear(map, at * float2(texture_extent(map)), domain.across, domain.down)); }};
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void material_sky(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> heights [[texture(1)]],
    constant Relief_sky_view& settings [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]],
    constant metal_grid_origin* raster [[buffer(2)]],
    constant Material_supply* supplies [[buffer(material_supplies_buffer), function_constant(material_has_supplies)]]) {
    const uint2 pixel = grid_position();
    output.write(supplied_under(supplies, domain, raster, pixel).sky(sky_view(heights, domain, settings, pixel)), pixel);
}

[[kernel]] void material_curvature(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> heights [[texture(1)]],
    constant Relief_curvature& settings [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]],
    constant metal_grid_origin* raster [[buffer(2)]],
    constant Material_supply* supplies [[buffer(material_supplies_buffer), function_constant(material_has_supplies)]]) {
    const uint2 pixel = grid_position();
    const auto [convexity, axis] = principal_curvature(relief_dual(heights, domain, shading::sample_position(pixel), settings.radius), domain.texel_size);
    output.write(float4(supplied_under(supplies, domain, raster, pixel).convexity(convexity, settings.radius), axis), pixel);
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
    const device uchar* reached [[buffer(5)]],
    const device Material_point* points [[buffer(material_points_buffer), function_constant(material_has_points)]],
    constant Material_pages& table [[buffer(material_pages_buffer), function_constant(material_has_points)]],
    const device Material_listed* listed [[buffer(material_listed_buffer), function_constant(material_has_points)]],
    const device uint* slots [[buffer(material_slots_buffer), function_constant(material_has_points)]],
    constant Material_supply* supplies [[buffer(material_supplies_buffer), function_constant(material_has_supplies)]]) {
    const Bake_pixel texel{region};
    const auto surround = [&] {
        const Surface_state held = before != nullptr ? before[texel.index] : states[texel.index];
        const Raster_place seat = raster_place(texel.pixel, held.site, region);
        const float2 windowed = seat.at + float2(window_origin(region));
        const auto nearest = [&](const float2 at, const Relief_domain domain, const auto image) { return Raster_place{at}.texel(domain, texture_extent(image)); };
        const auto spread = [&](const auto image) { return spanning_duals(image, seat, region); };
        const auto pages = [&] { return Prepared_pages{table, listed, slots, points[texel.index].entry}; };
        const auto measured = [&] {
            const auto around = supplied_over(supplies, seat, region);
            const float2 pitch = material_has_points ? float2(1.0F) : float2(region.domain.texel_size);
            return fold(Steps<material_shape_scales>(), held.surroundings.shapes, [&](const uint scale, metal::array<Surface_shape, material_shape_scales> shapes) {
                const float radius = metal::ldexp(region.finest, int(material_shape_octaves * scale));
                const Dual<2> relief = material_has_points ? pages().relief(heights, within(held.site, region), radius) : relief_dual(heights, region.measured, windowed, radius);
                shapes[scale] = {safe_div(relief.slope, pitch), around.convexity(principal_curvature(relief, pitch).convexity, radius)};
                return shapes;
            });
        };
        const auto opened = [&] {
            struct Opening {
                float3 sky;
                Differential visibility;
            };

            const auto paged = [&]() -> Opening {
                const auto lanes = pages().seen(sky, within(held.site, region));
                return {safe_normalize(values_of(lanes).xyz), lanes[3]};
            };
            const auto over = [&]() -> Opening {
                const float4 found = sky.read(nearest(windowed, region.measured, sky));
                const float2 rate = 0.5F * central_difference([&](const float2 at) { return domain_sample(sky, region.measured, at, 0.0F).w; }, windowed, 1.0F);
                return {found.xyz, seat.seen(Dual<2>(found.w, rate))};
            };
            return metal::is_null_texture(sky) ? Opening{held.surroundings.sky, held.surroundings.visibility} : material_has_points ? paged() : over();
        }();
        const auto carried = [&] { return material_has_points ? values_of(spread(washed)) : washed.read(nearest(windowed, region.measured, washed)); };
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
                &Surface_surroundings::runoff,
                &Surface_surroundings::loose,
                &Surface_surroundings::water,
                &Surface_surroundings::worn,
                &Surface_surroundings::washed,
                &Surface_surroundings::region>(held.surroundings,
                opened.sky,
                opened.visibility,
                region.finest > 0.0F ? measured() : held.surroundings.shapes,
                region.finest > 0.0F ? region.finest : held.surroundings.finest,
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
    (reached != nullptr && reached[texel.index] == 0U) ? void() : surround();
}
