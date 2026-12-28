#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_foam_openings = 3 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.05F) material_foaming {
    float size PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length of the largest cells, 0 for a solid face") USUAL(0.0003F, 0.01F);
    float least PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Smallest over largest length within a generation");
    float share PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Area all cells would take side by side, above 1 where they overlap");
    uint32_t generations PARAMETER(parameter_unit_one, 1, 16, "Generations of cells");
    float ratio PARAMETER(parameter_unit_one, 0.1F, 0.9F, "Size of each generation over the one before");
    float falloff PARAMETER(parameter_unit_one, 0.1F, 10.0F, "Area each generation takes over the one before");
    float depth PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Depth of a cell over half its width");
    float cut PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far that depth varies, as a blade cuts cells near their pole or their middle");
    float opening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a cell's wall that opens into the cells behind it, 0 for closed cells") USUAL(0.0F, 0.6F);
    float window PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the largest cells a film closes at the face, fewer of the smaller ones");
    float film PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth of that film over the depth of its cell");
    float stretch PARAMETER(parameter_unit_one, 1.0F, 10.0F, "Length over width of the slimmest cells, the others lying between it and round") USUAL(1.0F, 4.0F);
    float irregularity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of an outline over half its width") USUAL(0.0F, 0.3F);
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the foam rose in, along which cells are long");
    float swirl PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance over which that direction wanders, 0 for one direction");
    float skin PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far a closed skin levels the cells at the face");
    float glow PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Further times light meets the walls of the deepest cells before it leaves") USUAL(0.0F, 2.0F);
    uint32_t seed MEANING("Draw of the cells");
    STAGE
} material_foaming;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CELLS]

[[gnu::always_inline]] inline auto material_foaming::operator()(const Surface_state held) const -> Surface_state {
    const auto opened = [&] {
        constexpr float beyond = 0.8F;
        const Surface_location at = held.stock;
        const float pixel = at.footprint();
        const Dual<2> lean = swirl > 0.0F ? M_PI_4_F * wander<2U>(at.point, swirl, brownian, 1.0F, pixel, branch(seed, 1U)).uneven(0, at).standard : 0.0F;
        const auto axes = rotation(turn + lean.value);
        const Dual<2> cosine = lean.mapped(axes[0].x, -axes[0].y, -axes[0].x);
        const Dual<2> sine = lean.mapped(axes[0].y, axes[0].x, -axes[0].y);
        const auto strayed = [&](const uint stream) { return irregularity > 0.0F ? undulation(at, float3(0.5F * size), branch(seed, stream)) * irregularity : Dual<2>(); };
        const Dual_vector<2, 2> stray{{{strayed(2U), strayed(3U)}}};
        const float swollen = 1.0F + farthest_deviation * irregularity;
        const float width = safe_div(metal::log(stretch), stretch - 1.0F, 1.0F);
        const float slimness = width / (swollen * swollen);
        const float mean = (2.0F / 3.0F) * depth * (1.0F - 0.5F * cut) * (1.0F + beyond * opening) / (stretch * width);
        const float power = 2.0F * depth * depth * (1.0F - cut * (1.0F - cut / 3.0F));
        const float lengthwise_power = power * (1.0F + stretch) / (2.0F * stretch * stretch * width);
        const Dual<2> walls = hidden(plane_axis(at, axes[0]), lengthwise_power) + hidden(plane_axis(at, axes[1]), power);
        const auto through = [&](const Dual<2> lengthwise, const Dual<2> crosswise, const Dual<2> squared_radius, const uint4 words) {
            const Dual<2> inward = sqrt(max(1.0F - squared_radius, 0.0F) + FLT_EPSILON);
            const float rim = 1.0F - opening / float(material_foam_openings);
            return fold(Steps<material_foam_openings>(), Dual<2>(), [&](const uint index, const Dual<2> before) {
                const float2 draw = unit_draws(pcg(uint3(words.xy, index))).xy;
                const float slant = metal::mix(0.35F, 0.8F, draw.y);
                const float2 around = slant * bearing(math_tau * (float(index) + draw.x) / float(material_foam_openings));
                return max(before, shape_coverage(rim - (lengthwise * around.x + crosswise * around.y + inward * metal::sqrt(1.0F - slant * slant)), 0x1p-4F));
            });
        };
        const auto deepest = [&](const Dual<2> above, const Boolean_element<2> cell) {
            const float aspect = metal::mix(1.0F, stretch, cell.draw.w);
            const float radius = cell.radius / swollen;
            const Dual<2> lengthwise = (cell.local[0] * cosine + cell.local[1] * sine) * swollen + stray[0];
            const Dual<2> crosswise = (cell.local[1] * cosine - cell.local[0] * sine) * (swollen * aspect) + stray[1];
            const Dual<2> squared_radius = squared(lengthwise) + squared(crosswise);
            const bool filmed = cell.draw.z * size < 2.0F * window * radius;
            const Dual<2> behind = opening > 0.0F && !filmed && squared_radius.value < 1.0F ? through(lengthwise, crosswise, squared_radius, cell.words) : Dual<2>();
            const float kept = filmed ? film : 1.0F;
            return max(above, (1.0F - squared(squared_radius)) * (1.0F + behind * beyond) * (kept * depth * (1.0F - cut * cell.draw.y) * radius / aspect));
        };
        const auto joined = [&](const Dual<2> coarser, const Dual<2> drawn, const Boolean_level level) {
            const float taken = -expm1(-level.share * slimness);
            const float radius = level.radius / swollen;
            const float closed = window * 2.0F * radius / size;
            const float level_sunk = taken * mean * radius * (1.0F - closed * (1.0F - film));
            const float level_power = taken * (1.0F - closed * (1.0F - film * film)) * level.hidden();
            return coarser + mix(Dual<2>(level_sunk), drawn, level.seen) + walls * metal::sqrt(level_power);
        };
        const Boolean_model law{.share = share / slimness, .size = size * swollen, .least = least, .ratio = ratio, .falloff = falloff, .levels = generations};
        const Dual<2> sunk = boolean_fold<2>(law, at, branch(seed, 4U), Dual<2>(), deepest, joined) * (1.0F - skin);
        const Dual<2> buried = saturate(2.0F * sunk / (size * depth));
        const auto deepened = [&](const auto reflected) { return metal::powr(metal::max(reflected, 0.0F), 1.0F + glow * buried.value); };
        const auto shaded =
            with<&metal_surface_properties::conductor>(recolored(held.surface, deepened(held.surface.base.rgb)), float4(deepened(held.surface.conductor.rgb), held.surface.conductor.a));
        return held.raised(-sunk).with<&Surface_state::surface, &Surface_state::conductor, &Surface_state::pores, &Surface_state::pore_depth>(
            shaded, held.conductor.mapped(deepened), max(held.pores, buried), max(held.pore_depth, safe_div(sunk, buried)));
    };
    return size * depth * share * stretch > 0.0F && skin < 1.0F ? opened() : held;
}

#endif
