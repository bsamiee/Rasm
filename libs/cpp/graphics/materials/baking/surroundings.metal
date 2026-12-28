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
#include "placement.h"
#include "region.h"
#include "surroundings.h"

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto wrapped_mesh(metal::texture2d<float, metal::access::read> mesh, const constant metal_grid_origin& first, const uint2 pixel) -> float4 {
    return mesh.read((uint2(first.x, first.y) + pixel) % texture_extent(mesh));
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void material_sky(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> heights [[texture(1)]],
    metal::texture2d<float, metal::access::read> mesh [[texture(2)]],
    constant Relief_sky_view& settings [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]],
    constant metal_grid_origin& first [[buffer(2)]]) {
    const uint2 pixel = grid_position();
    const float4 sky = sky_view(heights, domain, settings, pixel);
    output.write(float4(sky.xyz, sky.w * wrapped_mesh(mesh, first, pixel).z), pixel);
}

[[kernel]] void material_curvature(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> heights [[texture(1)]],
    metal::texture2d<float, metal::access::read> mesh [[texture(2)]],
    constant Relief_curvature& settings [[buffer(0)]],
    constant Relief_domain& domain [[buffer(1)]],
    constant metal_grid_origin& first [[buffer(2)]]) {
    const uint2 pixel = grid_position();
    const auto [convexity, axis] = principal_curvature(relief_dual(heights, domain, shading::sample_position(pixel), settings.radius), domain.texel_size);
    output.write(float4(combine_curvatures(convexity, wrapped_mesh(mesh, first, pixel).xy), axis), pixel);
}

[[kernel]] void material_surrounded(metal::texture2d<float, metal::access::sample> sky [[texture(0)]],
    metal::texture2d<float, metal::access::read> curvature [[texture(1)]],
    metal::texture2d<float, metal::access::read> ground [[texture(2)]],
    metal::texture2d<float, metal::access::sample> runoff [[texture(3)]],
    metal::texture2d<uint, metal::access::read> regions [[texture(4)]],
    metal::texture2d<float, metal::access::sample> heights [[texture(5)]],
    metal::texture2d<float, metal::access::read> washed [[texture(6)]],
    metal::texture2d<float, metal::access::read> mesh [[texture(7)]],
    metal::texture2d<float, metal::access::sample> soil [[texture(8)]],
    metal::texture2d<float, metal::access::sample> unworn [[texture(9)]],
    constant Material_region& region [[buffer(2)]],
    const device Surface_state* before [[buffer(3)]],
    device Surface_state* states [[buffer(4)]],
    const device uchar* reached [[buffer(5)]],
    const device Material_point* points [[buffer(material_points_buffer), function_constant(material_has_points)]],
    constant Material_pages& table [[buffer(material_pages_buffer), function_constant(material_has_points)]],
    const device Material_listed* listed [[buffer(material_listed_buffer), function_constant(material_has_points)]],
    const device uint* slots [[buffer(material_slots_buffer), function_constant(material_has_points)]]) {
    const Bake_pixel texel{region};
    const auto surround = [&] {
        const Surface_state held = before != nullptr ? before[texel.index] : states[texel.index];
        const Raster_place seat = raster_place(texel.pixel, held.site, region);
        const float2 origin = float2(window_origin(region));
        const auto windowed = [&](const uint slot) { return (region.windowed >> slot & 1U) != 0U; };
        const auto domain_of = [&](const uint slot) { return windowed(slot) ? Relief_domain(region.measured) : Relief_domain(region.domain); };
        const auto coarser = [&](const auto image) { return float2(texture_extent(image)) / float2(extent_of(region)); };
        const auto place = [&](const uint slot, const auto image) { return windowed(slot) ? seat.at + origin : seat.at * coarser(image); };
        const auto nearest = [&](const uint slot, const auto image) { return Raster_place{place(slot, image)}.texel(domain_of(slot), texture_extent(image)); };
        const auto spread = [&](const auto image) {
            const float2 scale = coarser(image);
            const auto lanes = image_duals(image, region.domain, seat.at * scale);
            return collected<4>([&](const uint lane) { return seat.seen(lanes[lane].pulled_back(metal::float2x2(float2(scale.x, 0.0F), float2(0.0F, scale.y)))); });
        };
        const auto values = [](const metal::array<Dual<2>, 4> lanes) { return float4(lanes[0].value, lanes[1].value, lanes[2].value, lanes[3].value); };
        const auto read_over = [&](const uint slot, const auto image, const float4 absent) {
            return metal::is_null_texture(image) ? absent : material_has_points ? values(spread(image)) : image.read(nearest(slot, image));
        };
        const auto pages = [&] { return Prepared_pages{table, listed, slots, points[texel.index].object}; };
        const metal::array<Surface_shape, material_shape_scales> stated{{{float2(0.0F), read_over(1U, curvature, float4(0.0F)).xy}}};
        const bool has_curvature = !metal::is_null_texture(curvature);
        const bool measure_curvature = !has_curvature && region.finest > 0.0F;
        const auto measured = [&] {
            const float2 base = read_over(7U, mesh, float4(0.0F)).xy;
            const float2 pitch = material_has_points ? float2(1.0F) : float2(region.domain.texel_size);
            return fold(Steps<material_shape_scales>(), stated, [&](const uint scale, metal::array<Surface_shape, material_shape_scales> shapes) {
                const float radius = metal::ldexp(region.finest, int(material_shape_octaves * scale));
                const Dual<2> relief = material_has_points ? pages().relief(heights, within(held.site, region), radius)
                                                           : relief_dual(heights, domain_of(material_surrounding_heights), place(material_surrounding_heights, heights), radius);
                const float2 convexity = principal_curvature(relief, pitch).convexity;
                shapes[scale] = {safe_div(relief.slope, pitch), metal::is_null_texture(mesh) ? convexity : combine_curvatures(convexity, base)};
                return shapes;
            });
        };
        const auto gradient_at = [&](const auto image, const Relief_domain domain, const float2 from, const float2 scale) {
            const auto sample = [&](const float2 step) { return domain_sample(image, domain, (from + step) * scale, 0.0F); };
            const auto change = [&](const float2 step) { return 0.5F * (sample(step) - sample(-step)); };
            return metal::transpose(metal::float2x4(change(float2(1.0F, 0.0F)), change(float2(0.0F, 1.0F))));
        };
        const auto opened = [&] {
            struct Opening {
                float3 sky;
                Differential visibility;
            };

            const auto around = [&]() -> Opening {
                const auto lanes = windowed(material_surrounding_sky) ? pages().seen(sky, within(held.site, region)) : spread(sky);
                return {safe_normalize(values(lanes).xyz), lanes[3]};
            };
            const auto over = [&]() -> Opening {
                const float4 found = sky.read(nearest(material_surrounding_sky, sky));
                return {found.xyz, seat.seen(Dual<2>(found.w, gradient_at(sky, domain_of(material_surrounding_sky), place(material_surrounding_sky, sky), float2(1.0F))[3]))};
            };
            return metal::is_null_texture(sky) ? Opening{held.surroundings.sky, held.surroundings.visibility} : material_has_points ? around() : over();
        }();
        const auto flowing = [&] {
            const float2 scale = coarser(runoff);
            const float2 flow = domain_sample(runoff, region.domain, seat.at * scale, 0.0F).xy;
            const auto rates = gradient_at(runoff, region.domain, seat.at, scale);
            return metal::array<Differential, 2>{{seat.seen(Dual<2>(flow.x, rates[0])), seat.seen(Dual<2>(flow.y, rates[1]))}};
        };
        const auto surrounded = [&](const Dual<2> loose, const Dual<2> water, const Dual<2> worn) -> Surface_surroundings {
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
                has_curvature       ? stated
                : measure_curvature ? measured()
                                    : held.surroundings.shapes,
                has_curvature       ? 0.0F
                : measure_curvature ? region.finest
                                    : held.surroundings.finest,
                metal::is_null_texture(runoff) ? held.surroundings.runoff : flowing(),
                loose,
                water,
                worn,
                read_over(material_surrounding_washed, washed, float4(held.surroundings.washed))[region.lane & 3U],
                metal::is_null_texture(regions) ? held.surroundings.region : regions.read(nearest(4U, regions)).x);
        };
        const auto weathered = [&] {
            const auto levels = spread(ground);
            const auto formed = [&] { return seat.seen(image_duals(heights, domain_of(material_surrounding_heights), place(material_surrounding_heights, heights))[0]); };
            const Dual<2> worn = max((metal::is_null_texture(unworn) ? formed() : spread(unworn)[0]) - levels[0], 0.0F);
            const Surface_state left = held.with<&Surface_state::surroundings>(surrounded(max(levels[1], 0.0F), max(levels[2], 0.0F), before != nullptr ? worn : held.surroundings.worn));
            return before != nullptr ? left : lowered(left, worn);
        };
        const auto wetted = [&](const Surface_state left) {
            const float2 scale = coarser(soil);
            const auto rates = gradient_at(soil, region.domain, seat.at, scale);
            const float4 found = domain_sample(soil, region.domain, seat.at * scale, 0.0F);
            return left.with<&Surface_state::surroundings, &Surface_state::moisture>(
                with<&Surface_surroundings::matter>(left.surroundings, found.rgb), seat.seen(saturate(Dual<2>(found.a, rates[3]))));
        };
        const bool has_erosion = !metal::is_null_texture(ground);
        const Surface_state left = has_erosion ? weathered() : held.with<&Surface_state::surroundings>(surrounded(held.surroundings.loose, held.surroundings.water, held.surroundings.worn));
        states[texel.index] = metal::is_null_texture(soil) ? left : wetted(left);
    };
    (reached != nullptr && reached[texel.index] == 0U) ? void() : surround();
}
