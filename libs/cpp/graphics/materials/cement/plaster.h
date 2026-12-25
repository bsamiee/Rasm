#pragma once

#include "../aggregates/matrix.h"
#include "../coatings/strokes.h"
#include "../stage.h"
#include "../structure/strands.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 1.0F) material_plaster_coat {
    material_matrix mix MEANING("Binder with its sand and pits, its grit the lumps a thrown coat stands in");
    material_strokes tool MEANING("Passes that spread the mix, marking it wherever their plane touches");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Mean thickness, a coat showing what lies under it wherever its relief dips lower, 0 for no coat") USUAL(0.0003F, 0.012F);
    float struck PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Depth below the highest lump of the plane the tool passes at, 0 for a coat left as thrown") USUAL(0.0F, 0.012F);
    float tear PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Distance passes and their marks stray from their line as the mix tears") USUAL(0.0F, 0.004F);
    float hiding PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Thickness of the mix that lets a third of what lies under it through, 0 for an opaque mix") USUAL(0.0F, 0.0006F);
    float burnish PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the roughness and the open pores a pass of mean load closes where it touches");
#ifdef __METAL_VERSION__
    auto over(const Surface_state ground, const Dual<2> datum) const -> Surface_state;
#endif
    STAGE
} material_plaster_coat;

typedef struct ROLE(substance, 1.0F) material_plaster {
    material_plaster_coat undercoat;
    material_plaster_coat top;
    STAGE
} material_plaster;

#ifdef __METAL_VERSION__

#include "../aggregates/packing.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto highest(const material_matrix mix) -> float {
    const auto crown = [](const material_spots lumps) { return metal::max(lumps.relief, 0.0F) * lumps.size * (1.0F - 0.5F * metal::exp2(-float(lumps.halvings))); };
    return crown(mix.sand) + crown(mix.grit) + farthest_deviation * mix.relief * (1.0F - mix.skin);
}

static inline auto strayed(const Surface_location at, const Dual<2> x, const Dual<2> y) -> Surface_location {
    return {at.point + float3(x.value, y.value, 0.0F), at.dx + float3(x.slope.x, y.slope.x, 0.0F), at.dy + float3(x.slope.y, y.slope.y, 0.0F)};
}

inline auto material_plaster_coat::over(const Surface_state ground, const Dual<2> datum) const -> Surface_state {
    const auto laid = [&] {
        const Surface_state thrown = mix(ground.with<&Surface_state::height, &Surface_state::coat>(Dual<2>(), Dual<2>()));
        const auto torn = [&] {
            const Unit_fields stray = unit_fields(ground.site, mix.pitch, brownian, branch(mix.seed, 3U));
            return strayed(ground.site, stray[0] * tear, stray[1] * tear);
        };
        const Stroked hand = tool.laid(tear > 0.0F ? torn() : ground.site, 0.0F);
        const float level = struck > 0.0F ? highest(mix) - struck : INFINITY;
        const Dual<2> plane = hand.rise + level;
        const float touched = coverage(plane - thrown.height).value;
        const Dual<2> face = datum + hand.load * thickness + min(thrown.height, plane) - metal::min(level, 0.0F);
        const auto filled = [&](const Dual<2> under) { return max(under, face) * hand.cover + under * (1.0F - hand.cover); };
        const Dual<2> top = filled(ground.coat);
        const float veiled = 1.0F - metal::exp(-safe_div(top.value - ground.coat.value, hiding, INFINITY));
        const float share = coverage(ground.coat - face).value * hand.cover.value * veiled;
        const float closed = metal::saturate(burnish * touched * hand.load.value);
        const auto surface = retoned(roughened(thrown.surface, hand.spread * touched, ground.site), 1.0F - thrown.pores * closed, closed);
        return ground.replaced(surface, share, ground.constituent + 1U)
            .with<&Surface_state::height, &Surface_state::coat, &Surface_state::pores>(filled(ground.height), top, metal::mix(ground.pores, thrown.pores * (1.0F - closed), share));
    };
    return thickness > 0.0F ? laid() : ground;
}

inline auto material_plaster_coat::operator()(const Surface_state held) const -> Surface_state { return over(held, held.coat); }

inline auto material_plaster::operator()(const Surface_state held) const -> Surface_state { return top.over(undercoat(held), held.coat + undercoat.thickness); }

#endif
