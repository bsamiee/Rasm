#include "graphics/imaging/relief/domain.h"
#include "graphics/imaging/relief/heights.h"
#include "graphics/imaging/relief/sky_view.h"
#include "graphics/materials/forming.h"
#include "graphics/materials/loss.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "placement.h"
#include "region.h"

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto wrapped_mesh(metal::texture2d<float, metal::access::read> mesh, const constant metal_grid_origin& first, const uint2 pixel) -> float4 {
    return mesh.read((uint2(first.x, first.y) + pixel) % texture_extent(mesh));
}

auto combine_curvatures(const float2 relief, const float2 mesh) -> float2 {
    const float2 spans(relief.x - relief.y, mesh.x - mesh.y);
    const float narrowing = safe_div(spans.x * spans.y, spans.x + spans.y + metal::length(spans));
    return relief + mesh + float2(-narrowing, narrowing);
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
    constant Material_region& region [[buffer(2)]],
    const device Surface_state* before [[buffer(3)]],
    device Surface_state* states [[buffer(4)]],
    const device uchar* reached [[buffer(5)]]) {
    const Bake_pixel texel{region};
    const auto surround = [&] {
        const Surface_state held = before != nullptr ? before[texel.index] : states[texel.index];
        const Raster_place seat = raster_place(texel.pixel, held.site, region);
        const float2 origin = float2(window_origin(region));
        const auto within = [&](const uint slot) { return (region.windowed >> slot & 1U) != 0U ? Relief_domain(region.measured) : Relief_domain(region.domain); };
        const auto place = [&](const uint slot) { return (region.windowed >> slot & 1U) != 0U ? seat.at + origin : seat.at; };
        const auto nearest = [&](const uint slot, const uint2 extent) { return Raster_place{place(slot)}.texel(within(slot), extent); };
        const uint2 pixel = seat.texel(region.domain, extent_of(region));
        const float2 raised = place(material_surrounding_heights);
        const metal::array<Surface_shape, material_shape_scales> stated{{{float2(0.0F), read_or(curvature, pixel, float4(0.0F)).xy}}};
        const bool has_curvature = !metal::is_null_texture(curvature);
        const bool measure_curvature = !has_curvature && region.finest > 0.0F;
        const auto measured = [&] {
            const float2 base = read_or(mesh, pixel, float4(0.0F)).xy;
            return fold(Steps<material_shape_scales>(), stated, [&](const uint scale, metal::array<Surface_shape, material_shape_scales> shapes) {
                const Dual<2> relief = relief_dual(heights, within(material_surrounding_heights), raised, metal::ldexp(region.finest, int(material_shape_octaves * scale)));
                const float2 convexity = principal_curvature(relief, region.domain.texel_size).convexity;
                shapes[scale] = {safe_div(relief.slope, float2(region.domain.texel_size)), metal::is_null_texture(mesh) ? convexity : combine_curvatures(convexity, base)};
                return shapes;
            });
        };
        const float2 open = place(material_surrounding_sky);
        const auto incident = metal::is_null_texture(sky) ? float4(held.surroundings.sky, held.surroundings.visibility.value) : sky.read(nearest(material_surrounding_sky, texture_extent(sky)));
        const auto gradient_at = [&](const auto image, const Relief_domain domain, const float2 from, const float2 scale) {
            const auto sample = [&](const float2 step) { return domain_sample(image, domain, (from + step) * scale, 0.0F); };
            const auto change = [&](const float2 step) { return 0.5F * (sample(step) - sample(-step)); };
            return metal::transpose(metal::float2x4(change(float2(1.0F, 0.0F)), change(float2(0.0F, 1.0F))));
        };
        const auto coarser = [&](const auto image) { return float2(texture_extent(image)) / float2(extent_of(region)); };
        const auto flowing = [&] {
            const float2 scale = coarser(runoff);
            const float2 flow = domain_sample(runoff, region.domain, seat.at * scale, 0.0F).xy;
            const auto rates = gradient_at(runoff, region.domain, seat.at, scale);
            return metal::array<Differential, 2>{{seat.seen(Dual<2>(flow.x, rates[0])), seat.seen(Dual<2>(flow.y, rates[1]))}};
        };
        const auto surrounded = [&](const Dual<2> loose, const Dual<2> water, const Dual<2> worn) -> Surface_surroundings {
            const auto seen = [&]() -> Differential { return seat.seen(Dual<2>(incident.w, gradient_at(sky, within(material_surrounding_sky), open, float2(1.0F))[3])); };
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
                incident.xyz,
                metal::is_null_texture(sky) ? held.surroundings.visibility : seen(),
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
                (metal::is_null_texture(washed) ? float4(held.surroundings.washed) : washed.read(nearest(material_surrounding_washed, texture_extent(washed))))[region.lane & 3U],
                read_or(regions, pixel, uint4(held.surroundings.region)).x);
        };
        const auto weathered = [&] {
            const auto levels = image_duals(ground, region.domain, seat.at);
            const Dual<2> worn = seat.seen(max(image_duals(heights, within(material_surrounding_heights), raised)[0] - levels[0], 0.0F));
            const Surface_state left =
                held.with<&Surface_state::surroundings>(surrounded(seat.seen(max(levels[1], 0.0F)), seat.seen(max(levels[2], 0.0F)), before != nullptr ? worn : held.surroundings.worn));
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
