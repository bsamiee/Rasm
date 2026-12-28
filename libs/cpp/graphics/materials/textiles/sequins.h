#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"
#include "motif.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.1F) material_sequins {
    packed_float3 color COLOR("Color of the disc, the metal behind a clear one, linear Rec.709");
    float metallic PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the disc that mirrors as metal, plain plastic at 0");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the disc") USUAL(0.05F, 0.4F);
    float film PARAMETER(parameter_unit_meter, 0.0F, 0.00001F, "Thickness of a film that gives colors changing with the view, 0 for none") USUAL(0.0F, 0.0000006F);
    float film_ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Refractive index of that film");
    float radius PARAMETER(parameter_unit_meter, 0.0002F, 0.1F, "Radius of a disc") USUAL(0.0015F, 0.01F);
    simd_float2 pitch PARAMETER(parameter_unit_meter, 0.0002F, 0.2F, "Distance between discs along a row and between rows, the discs of a row lying over the next one below") USUAL(0.001F, 0.02F);
    float hole PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Radius of the hole the thread passes, over that of the disc") USUAL(0.1F, 0.25F);
    float seat PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Distance of that hole from the middle toward the top of the disc, over its radius");
    float cup PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Slope of the wall of a cupped disc, 0 for a flat one") USUAL(0.0F, 0.5F);
    uint32_t facets PARAMETER(parameter_unit_one, 0U, 32U, "Flat facets pressed into that wall, 0 for a round one");
    float lean PARAMETER(parameter_unit_radian, 0.0F, 1.0F, "Standard deviation of the lean of a disc, which makes each flash alone") USUAL(0.03F, 0.3F);
    float shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of tone between discs") USUAL(0.0F, 0.2F);
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Thickness of a disc") USUAL(0.00005F, 0.0003F);
    uint32_t seed MEANING("Draw of the discs");
    material_weave_figure figure MEANING("Area the discs are sewn in, all over without one");
    STAGE
} material_sequins;

#ifdef __METAL_VERSION__

#include "graphics/materials/structure/strands.h"
#include "graphics/shading/fields/gradient_noise.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"

struct Sequin {
    Dual<2> rise = 0.0F;
    Dual<2> cover = 0.0F;
    uint4 key = 0U;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_sequins::operator()(const Surface_state held) const -> Surface_state {
    constexpr uint across_most = 3U;
    constexpr uint rows_most = 7U;
    const Surface_location at = held.stock;
    const Dual<2> x = plane_axis(at, float2(1.0F, 0.0F));
    const Dual<2> y = plane_axis(at, float2(0.0F, 1.0F));
    const float seen = noise_visibility(at.footprint() / radius);
    const float overlap = metal::saturate(thickness / metal::max(pitch.y, FLT_MIN));
    const float below = metal::ceil(radius / pitch.y);
    const uint rows = uint(metal::clamp(2.0F * below + 1.0F, 1.0F, float(rows_most)));
    const float lowest = metal::floor(y.value / pitch.y) - float(rows / 2U);
    const Sequin top = fold(
        Steps<across_most * rows_most>(seen > 0.0F ? across_most * rows : 0U),
        Sequin{},
        [&](const uint index, const Sequin over) {
            const float row = lowest + float(rows - 1U - index / across_most);
            const float shift = 0.5F * (row - 2.0F * metal::floor(0.5F * row));
            const float column = metal::rint(x.value / pitch.x - shift) + float(index % across_most) - 1.0F;
            const Dual<2> u = x - (column + shift) * pitch.x;
            const Dual<2> v = y - row * pitch.y;
            const Dual<2> reach = length(u, v);
            const Dual<2> pierced = length(u, v - seat * radius);
            const Dual<2> outside = max(reach - radius, hole * radius - pierced);
            const Dual<2> cover = coverage(outside);
            const auto walled = [&] {
                const float sector = math_tau / float(facets);
                const float middle = sector * metal::rint(metal::precise::atan2(v.value, u.value) / sector);
                return u * metal::cos(middle) + v * metal::sin(middle);
            };
            const auto lying = [&]() -> Sequin {
                const uint4 key = hashed(int4(int(column), int(row), 0, 0), seed);
                const float2 draw = normal_quantile(unit_draws(key.xy));
                const Dual<2> rise = u * (lean * draw.x) + v * (lean * draw.y - overlap) + (cup != 0.0F && facets > 0U ? walled() : reach) * cup + thickness;
                return {rise, cover, key};
            };
            const auto sewn = [&] { return !figure.drawn() || figure.share(float2((column + shift) * pitch.x, row * pitch.y)).value > 0.5F; };
            return cover.value > 0.0F && sewn() ? lying() : over;
        },
        [](const Sequin over) { return over.cover.value <= 0.0F; });
    const float filled = M_PI_F * radius * radius * (1.0F - hole * hole) / (pitch.x * pitch.y);
    const Dual<2> area = figure.drawn() && seen < 1.0F ? figure.inside(at.point.xy, at.footprint()).pulled_back(metal::float2x2(at.dx.xy, at.dy.xy)) : Dual<2>(1.0F);
    const Dual<2> cover = mix(-expm1(-filled) * area, top.cover, seen);
    const float hidden = 2.0F * lean * lean + cup * cup;
    const float tone = seen * shade > 0.0F ? metal::exp(shade * seen * normal_quantile(unit_draws(pcg(top.key)).x)) : 1.0F;
    const auto plain = dielectric_surface(metal::saturate(float3(color) * tone), roughness);
    const auto disc = with<&metal_surface_properties::conductor, &metal_surface_properties::film_weight, &metal_surface_properties::film_thickness, &metal_surface_properties::film_ior>(
        plain, float4(plain.base.rgb, metallic), float(film > 0.0F), film, film_ior);
    const Dual<2> leaned(
        top.rise.value * seen, top.rise.slope * seen, top.rise.curvature * seen, 0.0F, (1.0F - seen * seen) * hidden * 0.5F * (metal::length_squared(at.dx) + metal::length_squared(at.dy)));
    const Surface_state sewn = held.replaced(disc, cover, held.constituent + 1U).raised(leaned * cover);
    return sewn.with<&Surface_state::element>(cover.value > 0.5F ? top.key.x : held.element);
}

#endif
