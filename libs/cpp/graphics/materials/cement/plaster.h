#pragma once

#include "../aggregates/matrix.h"
#include "../coatings/strokes.h"
#include "../stage.h"
#include "../structure/fractures.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 1.0F) material_plaster_coat {
    material_matrix mix MEANING("Binder with its sand and pits, its grit the lumps a thrown coat stands in");
    material_strokes tool MEANING("Passes that spread the mix, marking it wherever their plane touches");
    material_fractures checking MEANING("Cracks opening in the coat as it sets, their filling depth the depth of the break");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Mean thickness, a coat showing what lies under it wherever its relief dips lower, 0 for no coat") USUAL(0.0003F, 0.012F);
    float struck PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Depth below the highest lump of the plane the tool passes at, 0 for a coat left as thrown") USUAL(0.0F, 0.012F);
    float tear PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Distance the tool runs off its path when grit catches under it") USUAL(0.0F, 0.004F);
    float hiding PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Thickness of the mix that lets a third of what lies under it through, 0 for an opaque mix") USUAL(0.0F, 0.0006F);
    float penetration PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth the liquid mix sinks into open pores, leaving pigment below the wearing surface");
    float abrasion PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Thickness rubbed from the coat on a level ground");
    float compliance PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth below the nominal face over which rubbing pressure falls away, 0 for uniform wear");
    float burnish PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the roughness and the open pores a pass of mean load closes where it touches");
#ifdef __METAL_VERSION__
    auto over(const Surface_state ground, const Dual<2> backing, const float undercoat) const -> Surface_state;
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

// --- [COAT_APPLICATION]

static inline auto maximum_matrix_relief(const material_matrix mix) -> float {
    const auto crown = [](const material_spots lumps) { return lumps.share > 0.0F ? metal::max(lumps.relief, 0.0F) * lumps.size * (1.0F - 0.5F * metal::exp2(-float(lumps.halvings))) : 0.0F; };
    return crown(mix.sand) + crown(mix.grit) + farthest_deviation * mix.relief * (1.0F - mix.skin);
}

static inline auto plaster_support(const Surface_state ground, const Dual<2> area) -> Dual<2> { return mix(ground.height, ground.coat, area, 1.0F); }

inline auto material_plaster_coat::over(const Surface_state ground, const Dual<2> backing, const float undercoat) const -> Surface_state {
    const auto plastered = [&] {
        const Surface_state thrown = mix(unformed(ground.site));
        const float peak = maximum_matrix_relief(mix);
        const auto torn = [&] {
            const float2 heading = bearing(tool.direction);
            const float2 side(-heading.y, heading.x);
            const metal::float3x3 travel(float3(heading.x, side.x, 0.0F), float3(heading.y, side.y, 0.0F), float3(0.0F, 0.0F, 1.0F));
            const float grain = metal::max3(mix.sand.size, mix.grit.size, mix.pitch);
            const float run = metal::max(grain, tool.pass.x);
            const Dual<2> dragged = ruggedness(travel * ground.site, float3(run, grain, grain), mix.persistence, branch(mix.seed, 3U));
            const Dual<2> shift = dragged * saturate(thrown.height / peak) * tear;
            const float3 direction(side, 0.0F);
            return Surface_location{ground.site.point + direction * shift.value, ground.site.dx + direction * shift.slope.x, ground.site.dy + direction * shift.slope.y};
        };
        const Stroke_sample hand = tool.laid(tear * peak > 0.0F ? torn() : ground.site, 0.0F);
        const float level = peak - struck;
        const Dual<2> plane = hand.rise + level;
        const Dual<2> contact = struck > 0.0F ? coverage(plane - thrown.height) : Dual<2>(1.0F);
        const Dual<2> struck_off = struck > 0.0F ? min(thrown.height, plane) - metal::min(level, 0.0F) : thrown.height + hand.rise;
        const bool checks = checking.aperture > 0.0F && checking.sized();
        const Filled crack = checks ? filled(checking, fractures(checking, ground.site)) : Filled{.kept = float3(1.0F)};
        const Dual<2> deposit = hand.load * thickness + struck_off + crack.rise;
        const Dual<2> load = undercoat > 0.0F ? deposit + backing + undercoat - ground.coat : deposit;
        const float capacity = penetration * ground.pores;
        const float absorbed = metal::clamp(load.value, 0.0F, capacity);
        const Dual<2> dry = load - capacity;
        const auto rubbed = [&] {
            const float loss = safe_div(abrasion * (1.0F - mix.porosity), 1.0F - thrown.pores, metal::max(dry.value, 0.0F));
            const float pressure = compliance > 0.0F ? loss / (compliance + loss) : 0.0F;
            const Dual<2> high = backing + deposit - capacity - thickness;
            return dry - max(loss + high * pressure, 0.0F);
        };
        const Dual<2> film = (abrasion > 0.0F ? rubbed() : dry) - ground.surroundings.worn;
        const float span = metal::sqrt(metal::length_squared(film.slope) + 12.0F * film.variance);
        const float fraction = span > 0.0F ? metal::saturate(0.5F + film.value / span) : float(film.value > 0.0F);
        const auto crossing = [&] { return film.mapped(0.5F * span * fraction * fraction, fraction, 1.0F / span); };
        const Dual<2> remaining = fraction == 0.0F ? Dual<2>() : fraction == 1.0F ? film : crossing();
        const Dual<2> contact_area = fraction > 0.0F && fraction < 1.0F ? film.mapped(fraction, 1.0F / span) * hand.cover : hand.cover * fraction;
        const float share = contact_area.value;
        const float closed = metal::saturate(burnish * contact.value * hand.load.value);
        const auto paste = retoned(roughened(thrown.surface, hand.spread * contact.value, ground.site), 1.0F - thrown.pores * closed, closed);
        const auto weathered = [&] {
            const auto walls = recolored(paste, paste.base.rgb * crack.kept);
            const auto repaired = crack.share.value > 0.0F ? phase_mixed(walls, surfaced(crack.body), crack.share.value * crack.opacity) : walls;
            return crack.margin.value > 0.0F ? phase_mixed(repaired, surfaced(crack.residue), crack.margin.value) : repaired;
        };
        const auto surface = checks ? weathered() : paste;
        const Surface_state coated = ground.replaced(surface, share, ground.constituent + 1U);
        const auto stained = [&] {
            const float filled = hiding > 0.0F ? 1.0F - metal::exp(-metal::log(3.0F) * absorbed / hiding) : safe_div(absorbed, penetration);
            const float depth = safe_div(remaining.value, fraction);
            const float opaque = hiding > 0.0F ? 1.0F - metal::exp(-metal::log(3.0F) * depth / hiding) : 1.0F;
            const float opacity = hand.cover.value * metal::mix(filled, 1.0F, fraction * opaque);
            return recolored(coated.surface, metal::mix(ground.surface.base.rgb, surface.base.rgb, opacity));
        };
        const float worn = metal::saturate(safe_div(dry.value - remaining.value, metal::max(dry.value, 0.0F))) * hand.cover.value;
        const Dual<2> rise = remaining * hand.cover;
        return coated.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat, &Surface_state::pores, &Surface_state::wear>(
            hiding > 0.0F || absorbed > 0.0F ? stained() : coated.surface,
            plaster_support(ground, contact_area) + rise,
            ground.coat + rise,
            metal::mix(ground.pores, thrown.pores * (1.0F - closed), share),
            metal::max(ground.wear, worn));
    };
    return thickness > 0.0F ? plastered() : ground;
}

inline auto material_plaster_coat::operator()(const Surface_state held) const -> Surface_state { return over(held, held.coat, 0.0F); }

// --- [COAT_STACK]

inline auto material_plaster::operator()(const Surface_state held) const -> Surface_state {
    const auto exposure = with<&Surface_surroundings::worn>(held.surroundings, max(held.surroundings.worn - top.thickness, 0.0F));
    const Surface_state ground = undercoat(held.with<&Surface_state::surroundings>(exposure));
    return top.over(ground.with<&Surface_state::surroundings>(held.surroundings), held.coat, undercoat.thickness);
}

#endif
