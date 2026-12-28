#pragma once

#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/aggregates/packing.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/crests.h"
#include "graphics/materials/structure/detachment.h"
#include "graphics/materials/structure/fractures.h"
#include "graphics/materials/structure/impressions.h"
#include "graphics/materials/structure/relief.h"
#include "graphics/materials/structure/shrinkage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "tracks.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/gaussian_field.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/substances.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_terrain_crests = 3, material_terrain_tracks = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(wear, 1.0F) material_bedform {
    material_crests crests MEANING("Crests the wind, the water or a rake left");
    float sorting PARAMETER(parameter_unit_one, -2.0F, 2.0F, "Change of the logarithm of tone at a crest, where its coarse grains gather") USUAL(-0.3F, 0.3F);
    STAGE
} material_bedform;

typedef struct material_terrain {
    material_fracture_walls swell MEANING("Rise and fall of the ground before wind and traffic reached it");
    material_bedform crests MEANING("Crests from the broadest down, each riding on the ones before")[material_terrain_crests];
    material_tracks tracks MEANING("Feet, wheels and rakes in the order they crossed, each meeting what the last one packed")[material_terrain_tracks];
    material_bearing strength MEANING("Strength of the ground, which decides how deep they sank and how their walls stand");
#ifdef __METAL_VERSION__
    auto shaped(const Surface_location at, const metal::float3x3 bend, const Pattern_period period, const Dual<2>& moisture, const uint seed) const -> struct Terrain_shape;

    auto busy(const Surface_location at, const Pattern_period period) const -> Dual<2>;
#endif
} material_terrain;

typedef struct material_stones {
    material_aggregate aggregate;
    material_exposure exposure MEANING("Depth of open gaps down to what holds or bears the stones, and which fell out of it");
    material_fracture_walls face MEANING("Relief of a stone's own broken or worn face");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of a stone's face, low where tires or water polished it") USUAL(0.35F, 0.9F);
    float dusting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a stone's face the matter around it clings to, which a wheel or a foot clears") USUAL(0.0F, 0.6F);
#ifdef __METAL_VERSION__
    auto settled(const Particle_bed bed, const Dual<2> depth, const Dual<2> hold) const -> Surface_state;

    template <typename Finish>
    auto settled(const Particle_bed bed, const Dual<2> depth, const Dual<2> hold, const Finish finish) const -> Surface_state;
#endif
} material_stones;

typedef struct material_binder {
    float film PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Median thickness of the bitumen or resin over a stone, 0 for loose stones") USUAL(0.000006F, 0.0001F);
    float adhesion PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Standard deviation of the logarithm of that thickness between stones") USUAL(0.2F, 1.0F);
    float stripping PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the stones it never held to") USUAL(0.0F, 0.05F);
    float weathering PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Thickness sun, air and rain take off it in a year, the highest faces first") USUAL(0.0000003F, 0.000003F);
    float age PARAMETER(parameter_unit_year, 0.0F, 200.0F, "Years since it was laid") USUAL(0.0F, 25.0F);
    packed_float3 faded COLOR("Color it bleaches to as air hardens it, linear Rec.709");
    float flushing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the gaps between stones it rose to fill where the most wheels ran");
    uint32_t seed SEED("Draw of the film");
#ifdef __METAL_VERSION__
    auto aged(const material_matrix fines) const -> material_matrix;

    auto over(const Particle_bed& bed, const Particle_mineral& mineral, const Aggregate_sample& found, const Dual<2>& profile, const float amplitude, const float gap) const -> Particle_finish;
#endif
} material_binder;

typedef struct ROLE(substance, 1.0F) material_bed {
    material_matrix fines MEANING("Sand, silt and clay, or the mastic of asphalt");
    material_terrain terrain;
    material_stones stones MEANING("Gravel, crumbs or crushed rock in the fines, none for a bed of sand");
    material_binder binder MEANING("Bitumen or resin that holds the stones, none for loose ground");
    material_shrinkage layer MEANING("Layer that split into plates as it dried");
    material_shrinkage skin MEANING("Thin skin of settled fines that split again within each plate");
    material_fractures cracks MEANING("Cracks that cold, load or a poor base opened, where the layer did not dry apart");
    material_rind crust MEANING("Skin of settled fines or salt, gone in places");
    float raveling PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Depth of loose matter lost beside an open crack") USUAL(0.0F, 0.004F);
    float dried PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its water the ground had lost at its driest, whose cracks water since then closed in part");
    float evaporation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Variation in drying between places");
    float capillary PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Standing water depth that rewets the surface, 0 for no rewetting") USUAL(0.001F, 0.02F);
    STAGE
} material_bed;

#ifdef __METAL_VERSION__

struct Terrain_shape {
    Dual<2> rise MEANING("Meters over the level ground, its own swell with the crests and the prints");
    Dual<2> pressed MEANING("Share of the area under a foot or a wheel");
    Dual<2> closing MEANING("Share of the pores traffic left open") = 1.0F;
    float tone = 1.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TERRAIN]

[[gnu::always_inline]] inline auto material_bedform::operator()(const Surface_state held) const -> Surface_state {
    const Dual<2> level = crests(held.site);
    const auto sorted = held.with<&Surface_state::surface>(recolored(held.surface, held.surface.base.rgb * metal::exp(sorting * level.value)));
    return crests.active() ? sorted.raised(level * crests.height()) : held;
}

inline auto material_terrain::shaped(const Surface_location at, const metal::float3x3 bend, const Pattern_period period, const Dual<2>& moisture, const uint seed) const -> Terrain_shape {
    struct Crested {
        Dual<2> rise;
        float tone = 0.0F;
    };

    const Impression traffic = fold(Steps<material_terrain_tracks>(), Impression{}, [&](const uint index, const Impression& before) {
        const auto crossed = [&] { return before.joined(tracks[index].pressed(at, bend, period, {strength, max(moisture, tracks[index].wetness), before.pressed})); };
        return tracks[index].active() ? crossed() : before;
    });
    const Crested blown = fold(Steps<material_terrain_crests>(), Crested{}, [&](const uint index, const Crested& before) {
        const auto ridden = [&] {
            const float height = crests[index].crests.height();
            const Dual<2> level = crests[index].crests(at, bend) * (1.0F - traffic.pressed * saturate(-traffic.rise / height));
            return Crested{before.rise + level * height, before.tone + crests[index].sorting * level.value};
        };
        return crests[index].crests.active() ? ridden() : before;
    });
    const Dual<2> swells = swell.amplitude > 0.0F ? granular_field(swell, at, bend, branch(seed, 3U))(0) : Dual<2>();
    return {swells + blown.rise + traffic.rise, traffic.pressed, strength.closed(traffic.pressed), metal::exp(blown.tone)};
}

inline auto material_terrain::busy(const Surface_location at, const Pattern_period period) const -> Dual<2> {
    struct Traffic {
        Dual<2> load;
        float most = 0.0F;
    };

    const Traffic whole = fold(Steps<material_terrain_tracks>(), Traffic{}, [&](const uint index, const Traffic& before) {
        const float passes = metal::max(tracks[index].passes, 1.0F);
        const auto driven = [&] { return Traffic{before.load + tracks[index].passing(at, metal::float3x3(0.0F), period) * passes, metal::max(before.most, passes)}; };
        return tracks[index].active() && tracks[index].length == 0.0F ? driven() : before;
    });
    return whole.most > 0.0F ? min(whole.load / whole.most, 1.0F) : Dual<2>(1.0F);
}

// --- [MOISTURE]

static inline auto wet_substrate(const metal_surface_properties dry, const float porosity, const float moisture) -> metal_surface_properties {
    constexpr float sodium_line = 0.5893F;
    constexpr float crossed = 0.13F;
    const metal_refractive_index water = dielectric_water.index;
    return wetted(dry, 1.0F - metal::exp(-porosity / crossed), moisture, water({.length = float4(sodium_line)}).x);
}

// --- [STONES]

template <typename Finish>
[[gnu::always_inline]] inline auto material_stones::settled(const Particle_bed bed, const Dual<2> depth, const Dual<2> hold, const Finish finish) const -> Surface_state {
    const thread Surface_state& held = bed.state;
    const auto laid_out = [&] {
        const float clinging = dusting * (1.0F - bed.compaction.value);
        const auto weathered = [&](const Particle_mineral& mineral, const Aggregate_sample& found) {
            const Dual<2> profile = found.textured(face);
            const metal_surface_properties fresh = mineral.surface;
            const float spread = metal::length(float2(fresh.roughness * fresh.roughness, roughness * roughness));
            const auto dry = with<&metal_surface_properties::roughness, &metal_surface_properties::diffuse_roughness>(fresh, metal::sqrt(metal::saturate(spread)), roughness);
            const auto damp = held.moisture.value * held.pores.value > 0.0F ? wet_substrate(dry, held.pores.value, held.moisture.value) : dry;
            const Particle_finish dressed = finish(with<&Particle_mineral::surface>(mineral, phase_mixed(damp, held.surface, clinging)), found, profile);
            return with<&Particle_finish::relief>(dressed, dressed.relief + profile);
        };
        return aggregate(bed, {exposure, depth, hold}, weathered);
    };
    return aggregate.packing.volume > 0.0F ? laid_out() : bed.surface();
}

[[gnu::always_inline]] inline auto material_stones::settled(const Particle_bed bed, const Dual<2> depth, const Dual<2> hold) const -> Surface_state {
    const material_binder none{};
    return settled(bed, depth, hold, [&](const Particle_mineral& mineral, const Aggregate_sample& found, const Dual<2>& profile) {
        return none.over(bed, mineral, found, profile, face.amplitude, exposure.recess);
    });
}

// --- [BINDER]

inline auto material_binder::aged(const material_matrix fines) const -> material_matrix {
    const auto bleached = [&] {
        const float hardened = shading::removed_share(age * weathering / film);
        return with<&material_matrix::body>(fines, with<&material_constituent::color>(fines.body, packed_float3(metal::mix(float3(fines.body.solved().color), float3(faded), hardened))));
    };
    return age * weathering * film > 0.0F ? bleached() : fines;
}

[[gnu::always_inline]] inline auto material_binder::over(
    const Particle_bed& bed, const Particle_mineral& mineral, const Aggregate_sample& found, const Dual<2>& profile, const float amplitude, const float gap) const -> Particle_finish {
    constexpr float translucent = 3.0e-6F;
    const Dual<2> worn = bed.state.surroundings.worn;
    const bool distinct = found.share.value > 0.0F;
    const Dual<2> level = min(distinct ? found.crown + profile + mineral.relief : Dual<2>(mineral.relief.value, float2(0.0F), metal::float2x2(0.0F), amplitude * amplitude), 0.0F);
    const Dual<2> cut = max(worn + level, 0.0F);
    const auto coated = [&] {
        const float4 draw = unit_draws(found.element, seed, 1U);
        const float laid = film * (distinct ? lognormal(adhesion, normal_quantile(draw.x)) : 1.0F);
        const Dual<2> left = max(laid - cut - exp(level / metal::max(gap, finest_relief)) * (age * weathering), 0.0F);
        return distinct && draw.y < stripping ? Dual<2>() : left;
    };
    const Dual<2> coat = film > 0.0F ? coated() : Dual<2>();
    const float hidden_share = (1.0F - metal::exp(-coat.value / translucent)) * (distinct ? 1.0F : 1.0F - stripping);
    return {phase_mixed(mineral.surface, bed.state.surface, hidden_share), worn + coat - max(cut - film, 0.0F) * mineral.abrasion, film > 0.0F ? 1.0F - hidden_share : 0.0F};
}

// --- [BED]

[[gnu::always_inline]] inline auto material_bed::operator()(const Surface_state substrate) const -> Surface_state {
    constexpr float swelling = 0.3F;
    constexpr float smoothed = 0.6F;
    const Surface_location at = substrate.stock;
    const auto exposed = [&] { return wander(at.point, fines.patch, brownian, 1.0F, at.footprint(), branch(fines.seed, 5U)).uneven(0, at)(evaporation); };
    const Dual<2> dry = saturate((1.0F - fines.moisture) * (evaporation * fines.patch > 0.0F ? exposed() : Dual<2>(1.0F)));
    const Dual<2> driest = dry.value < dried ? dried + (dry - dried) * swelling : dry;
    const Dual<2> skinned = sqrt(dry);
    const Dual<2> wet = 1.0F - (capillary > 0.0F ? dry * exp(-max(substrate.surroundings.water, 0.0F) / capillary) : dry);
    const float grain = stones.aggregate.packing.grading.diameter();
    const material_matrix ground = binder.aged(fines);

    const auto laid = [&](const Surface_state plate, const Bedding bedding, const Dual<2>& loosened) {
        const Terrain_shape shape = terrain.shaped(plate.stock, bedding.bend, substrate.period, wet, fines.seed);
        const Dual<2> flushed = binder.flushing > 0.0F ? terrain.busy(substrate.site, substrate.period) * binder.flushing : Dual<2>();
        const Particle_bed spread = ground.formed(plate, {.diameter = grain, .openness = shape.closing, .standing = (1.0F - shape.pressed) * (1.0F - wet), .bend = bedding.bend});
        const Surface_state& set = spread.state;
        const auto dry_face = recolored(set.surface, set.surface.base.rgb * shape.tone, smoothed * flushed.value);
        const Surface_state level = set.with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::moisture, &Surface_state::hardness, &Surface_state::wear>(
                                           wet_substrate(dry_face, set.pores.value, wet.value),
                                           0U,
                                           max(plate.moisture.field(), wet),
                                           terrain.strength.pressure > 0.0F ? terrain.strength.hardness(wet, shape.pressed) : set.hardness,
                                           metal::max(set.wear, shape.pressed.value))
                                        .raised(shape.rise + plate.surroundings.loose);
        const Particle_bed bed =
            with<&Particle_bed::state, &Particle_bed::grain_tone, &Particle_bed::compaction, &Particle_bed::bedding>(spread, level, spread.grain_tone * shape.tone, shape.pressed, bedding);
        const Dual<2> gap = stones.exposure.recess * (1.0F - max(shape.pressed, flushed)) + raveling * loosened;
        const Surface_state paved = stones.settled(bed, gap, mix(stones.exposure.hold, 1.0F, loosened), [&](const Particle_mineral& mineral, const Aggregate_sample& found, const Dual<2>& profile) {
            return binder.over(bed, mineral, found, profile, stones.face.amplitude, stones.exposure.recess);
        });
        return metal::any(float3(crust.tint) > 0.0F) ? crust.over(paved, skinned) : paved;
    };
    const auto split = [&](const material_fractures& set, const bool open, const Surface_state held, const Dual<2>& opening, const float depth, const auto older) {
        const Fractured found = open ? fractures(set, held, opening, depth) : Fractured{.edge = INFINITY, .stock = held.stock};
        return fractured(set, found, held, [&](const Surface_state plate) { return older(plate, found); }, opening);
    };

    const Dual<2> shrunk = squared(driest);
    const bool drying = layer.active() && shrunk.value > 0.0F;
    const material_fractures coarse = drying ? layer.cracks() : cracks;
    const float torn = raveling * grain > 0.0F ? -metal::log(least_share) * metal::max(grain, coarse.network.maximum_opening()) : 0.0F;
    const bool parting = coarse.network.aperture > 0.0F && coarse.network.active();
    return split(coarse, parting, substrate, drying ? shrunk : Dual<2>(1.0F), torn, [&](const Surface_state plate, const Fractured& found) {
        const Dual<2> near = torn > 0.0F && found.presence.value > 0.0F ? found.presence * found.influence(max(grain, found.opening)) : Dual<2>();
        const Dual<2> loosened = near.value > 0.0F ? saturate(positive_share(ruggedness(at, grain, metal::exp2(-brownian), branch(fines.seed, 4U))) * near) : Dual<2>();
        const Bedding bedding = Bedding{at.normal()}.moved(found);
        const bool flaking = skin.active() && skinned.value > 0.0F;
        return split(flaking ? skin.cracks() : material_fractures{}, flaking, plate, sqrt(shrunk), 0.0F, [&](const Surface_state flake, const Fractured& finer) {
            return laid(flake, bedding.moved(finer), loosened);
        });
    });
}

#endif
