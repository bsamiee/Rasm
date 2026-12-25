#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../aggregates/packing.h"
#include "../stage.h"
#include "../structure/fractures.h"
#include "../structure/relief.h"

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

typedef struct ROLE(wear, 2.0F) material_ruts {
    float width PARAMETER(parameter_unit_meter, 0.0F, 5.0F, "Width of a wheel") USUAL(0.03F, 0.35F);
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between places a wheel could run, 0 for ground nobody drove over") USUAL(0.2F, 1.6F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of those places where one ran");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth the heaviest wheel sinks") USUAL(0.003F, 0.1F);
    float rim PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Height of the matter it pushes up beside it") USUAL(0.0F, 0.03F);
    float steepness PARAMETER(parameter_unit_one, 0.0F, 50.0F, "Slope its walls stand at") USUAL(0.65F, 4.0F);
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Distance between the bars of its tread, 0 for a plain one") USUAL(0.0F, 0.06F);
    float tread PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Height those bars leave") USUAL(0.0F, 0.01F);
    float wander PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Standard deviation of the way from a straight line") USUAL(0.0F, 0.1F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between its bends") USUAL(1.0F, 10.0F);
    float crumbling PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of an edge as it breaks away") USUAL(0.0F, 0.01F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction driven in");
    uint32_t seed MEANING("Draw of the wheels");
#ifdef __METAL_VERSION__
    auto operator()(const Surface_location at) const -> struct Trodden;
#endif
    STAGE
} material_ruts;

typedef struct ROLE(substance, 1.0F) material_bed {
    material_constituent body MEANING("Fine matter of the bed while dry");
    material_fracture_walls swell MEANING("Rise and fall of the bed before wind and feet reached it");
    material_ripples ripples;
    material_treads treads;
    material_ruts ruts;
    float grain PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Distance between its coarsest grains, clods or crystals, 0 for a smooth bed") USUAL(0.0003F, 0.03F);
    float relief PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of its height over them") USUAL(0.00005F, 0.005F);
    float persistence PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Relief each halving of that distance keeps") USUAL(0.4F, 0.7F);
    float speckle PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of tone between grains") USUAL(0.0F, 0.25F);
    float mottle PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Standard deviation of the logarithm of tone between places") USUAL(0.0F, 0.2F);
    float patch PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between those places") USUAL(0.1F, 1.0F);
    float moisture PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pores water fills, which darkens the bed and levels its grains");
    float porosity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light that passes through those pores") USUAL(0.4F, 0.95F);
    uint32_t seed MEANING("Draw of the bed");
#ifdef __METAL_VERSION__
    auto grained(const Surface_location at) const -> Dual<2>;

    auto formed(const Surface_state held, const Dual<2> rough) const -> Surface_state;
#endif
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
    auto settled(const Surface_state held, const Recess recess, const Dual<2> beneath = Dual<2>()) const -> Surface_state;

    auto over(const Surface_state held, const material_bed bed) const -> Surface_state;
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
#include "../../shading/substances.h"
#include "../aggregates/matrix.h"
#include "../structure/solids.h"

struct Trodden {
    Dual<2> rise;
    Dual<2> pressed;

    auto sunk(const Dual<2> edge, const Dual<2> floor, const float depth, const float steepness, const float rim) const -> Trodden {
        constexpr float settled = 0.25F;
        const Dual<2> wall = edge * steepness + rim;
        const Dual<2> hole = (wall + floor + sqrt(squared(wall - floor) + settled * settled * depth * depth)) * 0.5F;
        const Dual<2> pushed = rim > 0.0F ? exp(max(edge, 0.0F) * (-steepness / rim)) * rim : Dual<2>();
        const bool trodden = pressed.value > 0.5F;
        return {edge.value < 0.0F ? (trodden ? min(rise, hole) : hole) : trodden ? rise : max(rise, pushed), max(pressed, coverage(edge))};
    }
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
    const float steepness = 13.0F / 12.0F * (1.0F / (1.0F - lee) + 1.0F / lee) * cycles * cycles;
    const float eased = metal::min(crowding * cycles / metal::max(metal::length(phase.slope), FLT_MIN), 1.0F);
    return (climb + squared(climb)) * (0.5F * eased) + Dual<2>(0.0F, 0.0F, metal::float2x2(0.0F), 0.0F, (1.0F - seen * seen) * steepness);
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
        return over.sunk(edge, floor, sunk, steepness, rim);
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

// --- [WHEELS]

inline auto material_ruts::operator()(const Surface_location at) const -> Trodden {
    const auto driven = [&] {
        constexpr float lightest = 0.6F;
        constexpr float strayed = 0.5F;
        const float2 heading = bearing(direction);
        const Dual<2> broken = crumbling > 0.0F ? ruggedness(at, width, 0.5F, branch(seed, 1U)) * crumbling : Dual<2>();
        const Dual<2> across = plane_axis(at, float2(-heading.y, heading.x)) + (wander * reach > 0.0F ? undulation(at, float3(reach), branch(seed, 2U)) * wander : Dual<2>());
        const float place = metal::rint(across.value / spacing);
        const float seen = noise_visibility(at.footprint() / spacing);
        const float lost = share * metal::min(width / spacing, 1.0F) * (1.0F - seen);
        const Trodden ground = fold(Steps<3U>(), Trodden{}, [&](const uint index, const Trodden so) {
            const float lane = place + float(index) - 1.0F;
            const float4 draw = unit_draws(int4(int(lane), 0, 0, 0), seed);
            const float sunk = depth * metal::mix(lightest, 1.0F, draw.y);
            const Dual<2> edge = abs(across - (lane + strayed * (draw.x - 0.5F)) * spacing) - 0.5F * width + broken;
            const Dual<2> bars = pitch > 0.0F ? cospi(plane_axis(at, heading) * (2.0F / pitch) + edge * (2.0F / width)) * (0.5F * tread * noise_visibility(2.0F * at.footprint() / pitch)) : Dual<2>();
            return draw.z < share ? so.sunk(edge, bars - sunk, sunk, steepness, rim) : so;
        });
        return Trodden{ground.rise * seen - lost * depth, ground.pressed * seen + lost};
    };
    return spacing * width * share > 0.0F ? driven() : Trodden{};
}

inline auto material_ruts::operator()(const Surface_state held) const -> Surface_state {
    const Trodden found = (*this)(held.stock);
    return held.with<&Surface_state::wear>(metal::max(held.wear, found.pressed.value)).raised(found.rise);
}

// --- [BED]

static inline auto watered(const metal_surface_properties dry, const float porosity, const float moisture) -> metal_surface_properties {
    constexpr float sodium_line = 0.5893F;
    const metal_refractive_index water = dielectric_water.index;
    return wetted(dry, porosity, moisture, water({.length = float4(sodium_line)}).x);
}

inline auto material_bed::grained(const Surface_location at) const -> Dual<2> { return (relief + speckle) * grain > 0.0F ? ruggedness(at, grain, persistence, branch(seed, 1U)) : Dual<2>(); }

inline auto material_bed::operator()(const Surface_state held) const -> Surface_state { return formed(held, grained(held.stock)); }

inline auto material_bed::formed(const Surface_state held, const Dual<2> rough) const -> Surface_state {
    const Surface_location at = held.stock;
    const Trodden walked = treads(at);
    const Trodden driven = ruts(at);
    const Trodden trodden{min(walked.rise, driven.rise) + max(max(walked.rise, driven.rise), 0.0F), max(walked.pressed, driven.pressed)};
    const Dual<2> untouched = 1.0F - trodden.pressed;
    const Dual<2> blown = ripples.wavelength > 0.0F ? ripples(at) * untouched : Dual<2>();
    const Dual<2> swells = swell.amplitude > 0.0F ? along(broken_face(swell, at, branch(seed, 2U)), at) : Dual<2>();
    const float tone = uneven(at.point, patch, brownian, mottle, at.footprint(), branch(seed, 3U)) * uneven(rough)(speckle) * metal::exp(ripples.sorting * blown.value);
    const auto dry = with<&metal_surface_properties::diffuse_roughness>(retoned(surfaced(body), tone), body.roughness);
    const auto damp = watered(dry, porosity, moisture);
    const Dual<2> grains = rough * untouched * (relief * (1.0F - moisture));
    const Dual<2> formed = swells + trodden.rise + blown * safe_div(ripples.wavelength, ripples.index) + grains + held.surroundings.loose;
    return held
        .with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::pores, &Surface_state::moisture, &Surface_state::wear>(
            damp, 0U, porosity, metal::max(held.moisture, moisture), metal::max(held.wear, trodden.pressed.value))
        .raised(formed);
}

// --- [STONES]

template <typename Recess>
inline auto material_stones::settled(const Surface_state held, const Recess recess, const Dual<2> beneath) const -> Surface_state {
    const auto laid_out = [&] {
        const auto weathered = [&](const metal_surface_properties fresh) {
            const auto dry = with<&metal_surface_properties::roughness, &metal_surface_properties::diffuse_roughness>(fresh, roughness, roughness);
            return phase_mixed(held.moisture * held.pores > 0.0F ? watered(dry, held.pores, held.moisture) : dry, held.surface, dusting);
        };
        const Surface_state laid = aggregate(held, held.stock, exposure, recess, unobstructed, weathered);
        const auto faced = [&] { return laid.raised(((face.amplitude > 0.0F ? along(broken_face(face, held.stock, laid.element), held.stock) : Dual<2>()) - beneath) * coverage(laid.edge)); };
        return laid.element != held.element ? faced() : laid;
    };
    return aggregate.packing.volume > 0.0F ? laid_out() : held;
}

inline auto material_stones::over(const Surface_state held, const material_bed bed) const -> Surface_state {
    const Dual<2> rough = bed.grained(held.stock);
    return settled(bed.formed(held, rough), level_recess(exposure.recess), rough * (bed.relief * (1.0F - bed.moisture)));
}

inline auto material_stones::operator()(const Surface_state held) const -> Surface_state { return settled(held, level_recess(exposure.recess)); }

inline auto material_rind::operator()(const Surface_state held) const -> Surface_state {
    const auto broken_away = [&] {
        const Dual<2> kept = exceeding(ruggedness(held.stock, reach, raggedness, seed), -normal_quantile(metal::min(share, 1.0F - FLT_EPSILON)));
        return held.replaced(recolored(held.surface, held.surface.base.rgb * float3(tint)), kept, held.constituent).raised(kept * thickness);
    };
    return share * reach > 0.0F ? broken_away() : held;
}

inline auto material_granular::operator()(const Surface_state held) const -> Surface_state { return stones.over(held, bed); }

#endif
