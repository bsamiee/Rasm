#pragma once

#include "../../shading/primitives.h"
#include "../../shading/substances.h"
#include "../aggregates/matrix.h"
#include "../aggregates/minerals.h"
#include "../aggregates/packing.h"
#include "../structure/relief.h"
#include "../structure/solids.h"
#include "../stage.h"
#include "../structure/fractures.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_ripples {
    float wavelength PARAMETER(parameter_unit_meter, 0.0F, 30.0F, "Distance between crests along the wind, 0 for a still bed") USUAL(0.05F, 0.3F);
    float index PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Wavelength over height") USUAL(12.0F, 25.0F);
    float repose PARAMETER(parameter_unit_radian, 0.0F, 1.5F, "Steepest slope of the slip face, at its crest") USUAL(0.52F, 0.6F);
    float wind PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the wind blows toward");
    float run PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Length a crest runs over the wavelength before it forks, bends or ends on its neighbor") USUAL(4.0F, 20.0F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of half a turn the crests spread over") USUAL(0.05F, 0.4F);
    float sorting PARAMETER(parameter_unit_one, -2.0F, 2.0F, "Change of the logarithm of tone at a crest, where the wind leaves its coarse grains") USUAL(-0.3F, 0.3F);
    uint32_t seed MEANING("Draw of the crests");
#ifdef __METAL_VERSION__
    auto operator()(const Surface_location at) const -> Dual<2>;
#endif
} material_ripples;

typedef struct ROLE(wear, 1.0F) material_treads {
    float width PARAMETER(parameter_unit_meter, 0.0F, 2.0F, "Width of a sole at its ball") USUAL(0.08F, 0.12F);
    float size PARAMETER(parameter_unit_meter, 0.0F, 2.0F, "Length of a sole") USUAL(0.22F, 0.32F);
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance between the bars of a sole, 0 for a plain one") USUAL(0.0F, 0.02F);
    float tread PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Height those bars leave") USUAL(0.0F, 0.006F);
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between places a foot could fall, 0 for untrodden ground") USUAL(0.4F, 1.5F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of those places where one fell");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth the heaviest step sinks") USUAL(0.003F, 0.1F);
    float rim PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Height of the matter a foot pushes up beside it, 0 where the ground gives way by packing") USUAL(0.0F, 0.01F);
    float steepness PARAMETER(parameter_unit_one, 0.0F, 50.0F, "Slope the walls of a print stand at, 0.65 in dry sand and steeper in ground that holds together") USUAL(0.65F, 8.0F);
    float crumbling PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of an outline as its edge breaks away") USUAL(0.0F, 0.005F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of the walk");
    float disorder PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Largest turn of a foot from that direction");
    uint32_t seed MEANING("Draw of the steps");
#ifdef __METAL_VERSION__
    auto operator()(const Surface_location at) const -> struct Trodden;
#endif
    STAGE
} material_treads;

typedef struct ROLE(substance, 1.0F) material_bed {
    material_constituent body MEANING("Fine matter of the bed while dry");
    material_fracture_walls swell MEANING("Rise and fall of the bed before wind and feet reached it");
    material_ripples ripples;
    material_treads treads;
    float grain PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Distance between its coarsest grains, clods or crystals, 0 for a smooth bed") USUAL(0.0003F, 0.03F);
    float relief PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of its height over them") USUAL(0.00005F, 0.005F);
    float persistence PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Relief each halving of that distance keeps") USUAL(0.4F, 0.7F);
    float speckle PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of tone between grains") USUAL(0.0F, 0.25F);
    float mottle PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Standard deviation of the logarithm of tone between places") USUAL(0.0F, 0.2F);
    float patch PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between those places") USUAL(0.1F, 1.0F);
    float moisture PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pores water fills, which darkens the bed and levels its grains");
    float porosity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light that passes through those pores") USUAL(0.4F, 0.95F);
    uint32_t seed MEANING("Draw of the bed");
    STAGE
} material_bed;

typedef struct ROLE(substance, 1.0F) material_stones {
    material_aggregate aggregate;
    material_exposure exposure MEANING("Depth of open gaps down to what holds or bears the stones, and which fell out of it");
    material_fracture_walls face MEANING("Relief of a stone's own broken or worn face");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of a stone's face, low where tires or water polished it") USUAL(0.35F, 0.9F);
    float dusting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a stone's face the matter around it clings to") USUAL(0.0F, 0.6F);
#ifdef __METAL_VERSION__
    template <typename Recess>
    auto settled(const Surface_state held, const Recess recess) const -> Surface_state;
#endif
    STAGE
} material_stones;

typedef struct ROLE(wear, 0.5F) material_rind {
    packed_float3 tint TINT("Color of a thin outer skin over that of the body beneath");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face that kept its skin");
    float thickness PARAMETER(parameter_unit_meter, -0.05F, 0.05F, "Height the skin stands above the body where it broke away") USUAL(0.0F, 0.002F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Longest distance between places that lost it") USUAL(0.02F, 0.3F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Departure of its border each halving of that distance keeps") USUAL(0.4F, 0.75F);
    uint32_t seed MEANING("Draw of the losses");
    STAGE
} material_rind;

typedef struct ROLE(substance, 1.0F) material_granular {
    material_bed bed MEANING("Sand and dust beneath the stones, or the whole of a bed of sand");
    material_stones stones;
    STAGE
} material_granular;

#ifdef __METAL_VERSION__

#include "../../shading/pigment.h"
#include "../../shading/strewing.h"

struct Trodden {
    Dual<2> rise;
    Dual<2> pressed;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WIND]

inline auto material_ripples::operator()(const Surface_location at) const -> Dual<2> {
    constexpr float waves = 2.0F;
    constexpr uint impulses = 3U;
    constexpr float crowding = 2.0F;
    const float2 heading = bearing(wind);
    const Dual<2> downwind = plane_axis(at, heading) * (1.0F / (waves * wavelength));
    const Dual<2> crosswind = plane_axis(at, float2(-heading.y, heading.x)) * (1.0F / (metal::max(run, 1.0F) * wavelength));
    const Place<2, 2, true> place{{{{downwind, crosswind}}}, metal::float2x2(1.0F), int2(0), 0U, 0U};
    const Dual<2> phase = phasor_noise(Wavelets<>{waves, spread, impulses, {0.0F}}, seed)(place);
    const float lee = metal::min(2.0F / (index * metal::tan(repose)), 0.5F);
    const Dual<2> climb = place.averaged(wave_form(1.0F - lee, 0.0F, lee), phase);
    const float cycles = waves * metal::length(downwind.slope);
    const float seen = noise_visibility(cycles);
    const float steepness = 4.0F / 3.0F * (1.0F / (1.0F - lee) + 1.0F / lee) * cycles * cycles;
    const float eased = metal::min(crowding * cycles / metal::max(metal::length(phase.slope), FLT_MIN), 1.0F);
    return climb * climb * eased + Dual<2>(0.0F, 0.0F, metal::float2x2(0.0F), 0.0F, (1.0F - seen * seen) * steepness);
}

// --- [FEET]

inline auto material_treads::operator()(const Surface_location at) const -> Trodden {
    constexpr float heel_width = 0.36F;
    constexpr float ball_width = 0.5F;
    constexpr float waist = 0.4F;
    constexpr float inward = 0.35F;
    constexpr float lightest = 0.5F;
    constexpr float faded = 8.0F;
    constexpr float chevron = 0.35F;
    constexpr float flank = 0.2F;
    constexpr float arch = 1.6F;
    constexpr float settled = 0.25F;
    constexpr float printed = 0.7F;
    const float heel = heel_width * width - 0.5F * size;
    const float stretch = size - (heel_width + ball_width) * width;
    const Dual<2> strayed = crumbling > 0.0F ? ruggedness(at, width, 0.5F, branch(seed, 1U)) * crumbling : Dual<2>();
    const auto barred = [&, bars = wave_form(flank, flank, flank)](const Dual<2> across) {
        const Response mean = bars.averaged(across.value, Blur::of(across.slope, 0.0F));
        return across.mapped(mean.level, mean.rate, mean.bend) * tread;
    };
    const auto stepped = [&](const Trodden over, const Strewn<2> step) {
        const auto foot = rotation(-direction - disorder * (2.0F * step.draw.y - 1.0F)) * (step.local * step.radius);
        const float hand = metal::copysign(1.0F, step.draw.z - 0.5F);
        const Dual<2> forward = saturate((foot[0] - heel) * (1.0F / stretch));
        const Dual<2> beside = forward * (1.0F - forward);
        const Dual<2> middle = beside * beside * 4.0F;
        const Dual<2> radius = (forward * (ball_width - heel_width) + heel_width - middle * waist) * width;
        const Dual<2> edge = length(foot[1] - middle * (hand * inward * width), foot[0] - heel - forward * stretch) - radius + strayed;
        const float sunk = depth * metal::mix(lightest, 1.0F, step.draw.w);
        const Dual<2> floor = (pitch > 0.0F ? barred((foot[0] + abs(foot[1]) * chevron) * (1.0F / pitch)) : Dual<2>()) - (1.0F - middle * arch) * sunk;
        const Dual<2> wall = edge * steepness + rim;
        const Dual<2> apart = wall - floor;
        const Dual<2> hole = (wall + floor + sqrt(apart * apart + settled * settled * sunk * sunk)) * 0.5F;
        const Dual<2> pushed = rim > 0.0F ? exp(max(edge, 0.0F) * (-steepness / rim)) * rim : Dual<2>();
        const bool trodden = over.pressed.value > 0.5F;
        return Trodden{edge.value < 0.0F ? (trodden ? min(over.rise, hole) : hole) : trodden ? over.rise : max(over.rise, pushed), max(over.pressed, coverage(edge))};
    };
    const float walked = 1.0F - metal::exp(-share * safe_div(printed * width * size, spacing * spacing));
    const auto worn = [&](const Trodden, const Trodden drawn, const Strewn_level level) {
        const float lost = walked * (1.0F - level.seen);
        return Trodden{drawn.rise * level.seen - lost * depth * metal::mix(lightest, 1.0F, 0.5F), drawn.pressed * level.seen + lost};
    };
    const auto trod = [&] { return strewn<2>({.share = share, .size = size + 2.0F * safe_div(faded * rim, steepness), .spacing = spacing * metal::rsqrt(share)}, at, seed, Trodden{}, stepped, worn); };
    return spacing * width * size * share > 0.0F ? trod() : Trodden{};
}

inline auto material_treads::operator()(const Surface_state held) const -> Surface_state {
    const Trodden found = (*this)(held.stock);
    return held.with<&Surface_state::wear>(metal::max(held.wear, found.pressed.value)).raised(found.rise);
}

// --- [BED]

inline auto material_bed::operator()(const Surface_state held) const -> Surface_state {
    const Surface_location at = held.stock;
    const Trodden trodden = treads(at);
    const Dual<2> untouched = 1.0F - trodden.pressed;
    const Dual<2> blown = ripples.wavelength > 0.0F ? ripples(at) * untouched : Dual<2>();
    const Dual<2> rough = (relief + speckle) * grain > 0.0F ? ruggedness(at, grain, persistence, branch(seed, 1U)) : Dual<2>();
    const Dual<2> swells = swell.amplitude > 0.0F ? along(broken_face(swell, at, branch(seed, 2U)), at) : Dual<2>();
    const float tone = uneven(at.point, patch, brownian, mottle, at.footprint(), branch(seed, 3U)) * uneven(rough)(speckle) * metal::exp(ripples.sorting * blown.value);
    const auto dry = with<&metal_surface_properties::diffuse_roughness>(retoned(surfaced(body), tone), body.roughness);
    constexpr float sodium_line = 0.5893F;
    const metal_refractive_index water = dielectric_water.index;
    const auto damp = wetted(dry, porosity, moisture, water({.length = float4(sodium_line)}).x);
    const Dual<2> grains = rough * untouched * (relief * (1.0F - moisture));
    const Dual<2> formed = swells + trodden.rise + blown * safe_div(ripples.wavelength, ripples.index) + grains + held.surroundings.loose;
    return held
        .with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::pores, &Surface_state::moisture, &Surface_state::wear>(damp, 0U, porosity, metal::max(held.moisture, moisture), metal::max(held.wear, trodden.pressed.value))
        .raised(formed);
}

// --- [STONES]

template <typename Recess>
inline auto material_stones::settled(const Surface_state held, const Recess recess) const -> Surface_state {
    const auto laid_out = [&] {
        const auto weathered = [&](const metal_surface_properties fresh) { return phase_mixed(with<&metal_surface_properties::roughness, &metal_surface_properties::diffuse_roughness>(fresh, roughness, roughness), held.surface, dusting); };
        const Surface_state laid = aggregate(held, held.stock, exposure, recess, unobstructed, weathered);
        const auto faced = [&] { return laid.raised(along(broken_face(face, held.stock, laid.element), held.stock) * coverage(laid.edge)); };
        return laid.element != held.element && face.amplitude > 0.0F ? faced() : laid;
    };
    return aggregate.packing.volume > 0.0F ? laid_out() : held;
}

inline auto material_stones::operator()(const Surface_state held) const -> Surface_state { return settled(held, level_recess(exposure.recess)); }

inline auto material_rind::operator()(const Surface_state held) const -> Surface_state {
    const auto broken_away = [&] {
        const Dual<2> kept = exceeding(ruggedness(held.stock, reach, raggedness, seed), -normal_quantile(metal::min(share, 1.0F - FLT_EPSILON)));
        return held.replaced(recolored(held.surface, held.surface.base.rgb * float3(tint)), kept, held.constituent).raised(kept * thickness);
    };
    return share * reach > 0.0F ? broken_away() : held;
}

inline auto material_granular::operator()(const Surface_state held) const -> Surface_state { return held >> bed >> stones; }

#endif

// --- [PRESETS] -------------------------------------------------------------------------

// --- [FEET]

PRESET material_treads material_treads_boots = {.width = 0.105F, .size = 0.3F, .pitch = 0.013F, .tread = 0.004F, .spacing = 0.65F, .share = 0.6F, .depth = 0.02F, .rim = 0.002F, .steepness = 3.0F, .crumbling = 0.0015F, .direction = 1.2F, .disorder = 0.35F, .seed = 1U};

// --- [PARTS]

PRESET material_bed material_bed_rippled_sand = {
    .body = {.color = {0.285F, 0.212F, 0.155F}, .roughness = 0.92F, .ior = 1.5F}, .swell = {.amplitude = 0.006F, .reach = 0.9F, .hurst = 0.8F, .ductility = 1.0F},
    .ripples = {.wavelength = 0.09F, .index = 18.0F, .repose = 0.576F, .wind = 1.5708F, .run = 6.0F, .spread = 0.3F, .sorting = 0.14F, .seed = 7U}, .grain = 0.0009F, .relief = 0.00008F, .persistence = 0.6F, .speckle = 0.12F, .mottle = 0.03F, .patch = 0.5F, .porosity = 0.8F, .seed = 8U
};
PRESET material_stones material_stones_sand = {.aggregate = material_aggregate_sand, .exposure = {.recess = 0.0005F}, .roughness = 0.55F};
PRESET material_rind material_rind_silt = {.tint = {1.2F, 1.22F, 1.24F}, .share = 0.6F, .thickness = 0.0007F, .reach = 0.11F, .raggedness = 0.7F, .seed = 6U};

// --- [GRAVEL]

PRESET material_granular material_granular_river_pebbles = {
    .bed = {.body = {.color = {0.24F, 0.185F, 0.125F}, .roughness = 0.92F, .ior = 1.5F}, .swell = {.amplitude = 0.012F, .reach = 0.6F, .hurst = 0.7F, .ductility = 1.0F}, .grain = 0.003F, .relief = 0.0005F, .persistence = 0.6F, .speckle = 0.2F, .mottle = 0.1F, .patch = 0.3F, .porosity = 0.8F, .seed = 1U},
    .stones = {.aggregate = {.packing = {.grading = {.sieves = {{.opening = 0.14F, .passing = 1.0F}, {.opening = 0.075F, .passing = 0.78F}, {.opening = 0.038F, .passing = 0.42F}, {.opening = 0.018F, .passing = 0.16F}}, .finest = 0.008F}, .shape = material_particle_shape_river, .volume = 0.62F, .film = 0.0002F, .alignment = 0.35F, .patch = 0.5F, .segregation = 0.3F, .seed = 2U},
            .parts = {{.kind = material_particle_kind_limestone, .share = 0.18F, .fining = -0.1F}, {.kind = material_particle_kind_sandstone, .share = 0.36F, .fining = 0.1F}, {.kind = material_particle_kind_granite, .share = 0.12F}, {.kind = material_particle_kind_verona, .share = 0.16F, .fining = 0.1F}, {.kind = material_particle_kind_basalt, .share = 0.18F}}},
        .exposure = {.recess = 0.055F}, .face = {.amplitude = 0.0006F, .reach = 0.02F, .hurst = 0.7F, .ductility = 0.7F}, .roughness = 0.62F, .dusting = 0.08F}
};
PRESET material_granular material_granular_crushed_stone = {
    .bed = {.body = {.color = {0.17F, 0.145F, 0.125F}, .roughness = 0.92F, .ior = 1.5F}, .swell = {.amplitude = 0.006F, .reach = 0.35F, .hurst = 0.6F, .ductility = 0.8F}, .grain = 0.002F, .relief = 0.0004F, .persistence = 0.6F, .speckle = 0.2F, .porosity = 0.8F, .seed = 3U},
    .stones = {.aggregate = {.packing = {.grading = {.sieves = {{.opening = 0.016F, .passing = 1.0F}, {.opening = 0.0125F, .passing = 0.72F}, {.opening = 0.008F, .passing = 0.14F}, {.opening = 0.004F, .passing = 0.03F}}, .finest = 0.002F}, .shape = material_particle_shape_crushed, .volume = 0.6F, .film = 0.0001F, .alignment = 0.2F, .seed = 4U},
            .parts = {{.kind = material_particle_kind_granite, .share = 0.58F}, {.kind = material_particle_kind_sandstone, .share = 0.08F}, {.kind = material_particle_kind_limestone, .share = 0.03F}, {.kind = material_particle_kind_basalt, .share = 0.29F}, {.kind = material_particle_kind_ironstone, .share = 0.02F}}},
        .exposure = {.recess = 0.016F}, .face = {.amplitude = 0.0004F, .reach = 0.006F, .hurst = 0.8F, .ductility = 0.15F}, .roughness = 0.78F, .dusting = 0.15F}
};
PRESET material_granular material_granular_scree = {
    .bed = {.body = {.color = {0.31F, 0.15F, 0.08F}, .roughness = 0.92F, .ior = 1.5F}, .swell = {.amplitude = 0.02F, .reach = 0.7F, .hurst = 0.7F, .ductility = 0.9F}, .grain = 0.006F, .relief = 0.0012F, .persistence = 0.62F, .speckle = 0.12F, .mottle = 0.1F, .patch = 0.3F, .porosity = 0.8F, .seed = 5U},
    .stones = {.aggregate = {.packing = {.grading = {.sieves = {{.opening = 0.1F, .passing = 1.0F}, {.opening = 0.045F, .passing = 0.75F}, {.opening = 0.02F, .passing = 0.4F}, {.opening = 0.009F, .passing = 0.15F}}, .finest = 0.004F}, .shape = material_particle_shape_weathered, .volume = 0.42F, .film = 0.0002F, .alignment = 0.3F, .patch = 0.6F, .segregation = 0.8F, .seed = 6U},
            .parts = {{.kind = {.body = {.color = {0.55F, 0.47F, 0.38F}, .roughness = 0.85F, .ior = 1.55F}, .figure = {.color = {0.4F, 0.31F, 0.22F}, .roughness = 0.85F, .ior = 1.55F}, .variety = 0.14F, .clouding = 0.3F, .veining = 0.03F, .pitch = 0.012F, .stretch = 1.6F}, .share = 0.8F}, {.kind = material_particle_kind_limestone, .share = 0.2F}}},
        .exposure = {.recess = 0.022F, .fillet = 0.0015F}, .face = {.amplitude = 0.002F, .reach = 0.03F, .hurst = 0.75F, .ductility = 0.35F}, .roughness = 0.88F, .dusting = 0.12F}
};

// --- [MULCH]

PRESET material_granular material_granular_wood_chips = {
    .bed = {.body = {.color = {0.075F, 0.045F, 0.026F}, .roughness = 0.95F, .ior = 1.5F}, .swell = {.amplitude = 0.012F, .reach = 0.4F, .hurst = 0.7F, .ductility = 1.0F}, .grain = 0.005F, .relief = 0.001F, .persistence = 0.6F, .speckle = 0.25F, .mottle = 0.1F, .patch = 0.3F, .porosity = 0.9F, .seed = 21U},
    .stones = {.aggregate = {.packing = {.grading = {.sieves = {{.opening = 0.03F, .passing = 1.0F}, {.opening = 0.018F, .passing = 0.6F}, {.opening = 0.01F, .passing = 0.28F}, {.opening = 0.005F, .passing = 0.1F}}, .finest = 0.0025F}, .shape = {.flatness = 0.25F, .flatness_spread = 0.1F, .elongation = 0.4F, .elongation_spread = 0.1F, .roundness = 0.1F, .roundness_spread = 0.05F, .facets = 0.25F, .facets_spread = 0.15F, .breakage = 0.45F}, .volume = 0.5F, .film = 0.0001F, .alignment = 0.75F, .seed = 22U},
            .parts = {{.kind = {.body = {.color = {0.33F, 0.19F, 0.1F}, .roughness = 0.85F, .ior = 1.53F}, .figure = {.color = {0.2F, 0.1F, 0.05F}, .roughness = 0.88F, .ior = 1.53F}, .variety = 0.35F, .clouding = 0.35F, .veining = 0.12F, .pitch = 0.0012F, .stretch = 24.0F}, .share = 0.75F}, {.kind = {.body = {.color = {0.07F, 0.042F, 0.028F}, .roughness = 0.95F, .ior = 1.53F}, .figure = {.color = {0.13F, 0.085F, 0.058F}, .roughness = 0.95F, .ior = 1.53F}, .variety = 0.3F, .clouding = 0.4F, .veining = 0.08F, .pitch = 0.003F, .stretch = 6.0F}, .share = 0.25F}}},
        .exposure = {.recess = 0.02F}, .face = {.amplitude = 0.0005F, .reach = 0.006F, .hurst = 0.7F, .ductility = 0.3F}, .roughness = 0.88F, .dusting = 0.05F}
};

// --- [SAND]

PRESET material_granular material_granular_rippled_sand = {.bed = material_bed_rippled_sand, .stones = material_stones_sand};
PRESET material_granular material_granular_trodden_sand = {
    .bed = {.body = {.color = {0.32F, 0.205F, 0.115F}, .roughness = 0.92F, .ior = 1.5F}, .swell = {.amplitude = 0.012F, .reach = 0.5F, .hurst = 0.8F, .ductility = 1.0F},
        .ripples = {.wavelength = 0.075F, .index = 22.0F, .repose = 0.576F, .wind = 1.2F, .run = 5.0F, .spread = 0.34F, .sorting = 0.06F, .seed = 9U},
        .treads = {.width = 0.1F, .size = 0.29F, .spacing = 0.7F, .share = 0.55F, .depth = 0.017F, .rim = 0.004F, .steepness = 0.65F, .crumbling = 0.003F, .direction = 0.4F, .disorder = 0.5F, .seed = 10U}, .grain = 0.0009F, .relief = 0.00008F, .persistence = 0.6F, .speckle = 0.12F, .mottle = 0.03F, .patch = 0.5F, .porosity = 0.8F, .seed = 11U},
    .stones = material_stones_sand
};
