#pragma once

#include "../../shading/primitives.h"
#include "../stage.h"
#include "figure.h"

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
    material_weave_figure figure MEANING("Area the discs are sewn in, all over without one");
    uint32_t seed MEANING("Draw of the discs");
    STAGE
} material_sequins;

#ifdef __METAL_VERSION__

#include "../../shading/dual.h"
#include "../../shading/gradient_noise.h"
#include "../../shading/noise.h"
#include "../structure/strands.h"

struct Sequin {
    Dual<2> rise = 0.0F;
    float cover = 0.0F;
    float order = -INFINITY;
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
    const Sequin top = fold(Steps<across_most * rows_most>(seen > 0.0F ? across_most * rows : 0U), Sequin{}, [&](const uint index, const Sequin over) {
        const float row = lowest + float(index / across_most);
        const float shift = 0.5F * (row - 2.0F * metal::floor(0.5F * row));
        const float column = metal::rint(x.value / pitch.x - shift) + float(index % across_most) - 1.0F;
        const uint4 key = hashed(int4(int(column), int(row), 0, 0), seed);
        const float4 draw = normal_quantile(unit_draws(key));
        const Dual<2> u = x - (column + shift) * pitch.x;
        const Dual<2> v = y - row * pitch.y;
        const Dual<2> reach = length(u, v);
        const Dual<2> pierced = length(u, v - seat * radius);
        const Dual<2> outside = max(reach - radius, hole * radius - pierced);
        const float cover = coverage(outside).value;
        const auto walled = [&] {
            const float sector = math_tau / float(facets);
            const float middle = sector * metal::rint(metal::atan2(v.value, u.value) / sector);
            return facets > 0U ? u * metal::cos(middle) + v * metal::sin(middle) : reach;
        };
        const auto lying = [&]() -> Sequin {
            const Dual<2> rise = u * (lean * draw.x) + v * (lean * draw.y - overlap) + (cup != 0.0F ? walled() * cup : Dual<2>(0.0F)) + thickness;
            return {rise, cover, row, key};
        };
        const auto sewn = [&] { return !figure.drawn() || figure.share(float2((column + shift) * pitch.x, row * pitch.y)) > 0.5F; };
        return cover > 0.0F && row > over.order && sewn() ? lying() : over;
    });
    const float filled = M_PI_F * radius * radius * (1.0F - hole * hole) / (pitch.x * pitch.y);
    const float area = figure.drawn() ? figure.inside(at.point.xy, at.footprint()) : 1.0F;
    const float cover = metal::mix((1.0F - metal::exp(-filled)) * area, top.cover, seen);
    const float hidden = 2.0F * lean * lean + cup * cup;
    const float tone = metal::exp(shade * seen * normal_quantile(unit_draws(pcg(top.key))).x);
    const auto plain = dielectric_surface(metal::saturate(float3(color) * tone), roughness);
    const auto disc = with<&metal_surface_properties::conductor, &metal_surface_properties::film_weight, &metal_surface_properties::film_thickness, &metal_surface_properties::film_ior>(
        plain, float4(plain.base.rgb, metallic), float(film > 0.0F), film, film_ior);
    const Dual<2> leaned(
        top.rise.value * seen, top.rise.slope * seen, top.rise.curvature * seen, 0.0F, (1.0F - seen * seen) * hidden * 0.5F * (metal::length_squared(at.dx) + metal::length_squared(at.dy)));
    const Surface_state sewn = held.replaced(disc, cover, held.constituent + 1U).raised(leaned * cover);
    return sewn.with<&Surface_state::element>(cover > 0.5F ? top.key.x : held.element);
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_sequins material_sequins_gold = {.color = {0.94F, 0.66F, 0.28F}, .metallic = 1.0F, .roughness = 0.16F, .film_ior = 1.5F, .radius = 0.0025F, .pitch = {0.0046F, 0.0026F}, .hole = 0.16F, .seat = 0.6F, .lean = 0.09F, .shade = 0.06F, .thickness = 0.0001F, .seed = 1U};
PRESET material_sequins material_sequins_cupped = {.color = {0.78F, 0.8F, 0.82F}, .metallic = 1.0F, .roughness = 0.12F, .film_ior = 1.5F, .radius = 0.003F, .pitch = {0.0062F, 0.0054F}, .hole = 0.18F, .cup = 0.32F, .facets = 12U, .lean = 0.07F, .shade = 0.05F, .thickness = 0.0001F, .seed = 2U};
PRESET material_sequins material_sequins_iridescent = {.color = {0.9F, 0.9F, 0.92F}, .metallic = 0.35F, .roughness = 0.1F, .film = 0.00000038F, .film_ior = 1.6F, .radius = 0.0025F, .pitch = {0.0046F, 0.0026F}, .hole = 0.16F, .seat = 0.6F, .lean = 0.12F, .thickness = 0.0001F, .seed = 3U};
PRESET material_sequins material_sequins_paillette = {.color = {0.02F, 0.02F, 0.022F}, .roughness = 0.08F, .film_ior = 1.5F, .radius = 0.009F, .pitch = {0.0165F, 0.0105F}, .hole = 0.1F, .seat = 0.82F, .lean = 0.12F, .thickness = 0.00018F, .seed = 4U};
