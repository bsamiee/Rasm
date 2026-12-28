#pragma once

#include "graphics/materials/aggregates/packing.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/fractures.h"
#include "graphics/materials/structure/relief.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/aggregates/matrix.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/gradient_noise.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/surfaces/substances.h"
#endif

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
    auto operator()(const Surface_location at, const metal::float3x3 bend = metal::float3x3(0.0F)) const -> Dual<2>;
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
    auto operator()(const Surface_location at, const metal::float3x3 bend = metal::float3x3(0.0F)) const -> struct Impression_relief;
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
    auto operator()(const Surface_location at, const metal::float3x3 bend = metal::float3x3(0.0F)) const -> struct Impression_relief;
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
    auto formed(const Surface_state held, const float diameter, const Dual<2> saturation, const Dual<2> openness, const Bedding bedding) const -> Particle_bed;

    auto formed(const Surface_state held, const float diameter = 0.0F) const -> Particle_bed { return formed(held, diameter, moisture, 1.0F, {held.stock.normal()}); }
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
    auto settled(const Particle_bed bed, const Dual<2> depth, const Dual<2> hold) const -> Surface_state;

    template <typename Finish>
    auto settled(const Particle_bed bed, const Dual<2> depth, const Dual<2> hold, const Finish finish) const -> Surface_state;

    auto over(const Particle_bed bed) const -> Surface_state;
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
#ifdef __METAL_VERSION__
    auto settled(const Surface_state held, const Dual<2> dryness) const -> Surface_state;
#endif
    STAGE
} material_rind;

typedef struct ROLE(substance, 1.0F) material_granular {
    material_bed bed MEANING("Sand and dust beneath the stones, or the whole of a bed of sand");
    material_stones stones;
    STAGE
} material_granular;

#ifdef __METAL_VERSION__

struct Impression_relief {
    Dual<2> rise;
    Dual<2> compaction;

    auto apply(const Surface_state ground) const -> Surface_state { return ground.with<&Surface_state::wear>(metal::max(ground.wear, compaction.value)).raised(rise); }

    static auto reach(const float steepness, const float rim) -> float { return safe_div(-metal::log(unseen_energy) * rim, steepness); }

    template <typename Floor>
    auto imprint(const Dual<2> edge, const Floor floor, const float steepness, const float rim) const -> Impression_relief {
        const Dual<2> inside = coverage(edge);
        const auto sunk = [&] {
            const Dual<2> bottom = floor();
            const Dual<2> wall = edge * steepness + rim;
            const Dual<2> hole = steepness > 0.0F ? mix(bottom, wall, coverage(bottom - wall)) : bottom;
            return mix(hole, min(rise, hole), compaction);
        };
        const auto displaced = [&] {
            const Dual<2> pushed = rim * steepness > 0.0F ? exp(max(edge, 0.0F) * (-steepness / rim)) * rim : Dual<2>();
            return mix(max(rise, pushed), rise, compaction);
        };
        const Dual<2> outside = inside.value == 1.0F ? rise : displaced();
        return {inside.value > 0.0F ? mix(outside, sunk(), inside) : outside, max(compaction, inside)};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto ground_axis(const Surface_location at, const metal::float3x3 bend, const float2 heading) -> Dual<2> {
    const float3 change = float3(heading, 0.0F) * bend;
    return with<&Dual<2>::curvature>(plane_axis(at, heading), metal::float2x2(change.xy, change.yz));
}

// --- [RIPPLES]

struct Ripple_profile {
    float lee;

    auto flank(const float x) const {
        struct Flank {
            float trough;
            float run;
            float climb;
        };

        const float trough = metal::floor(x + lee);
        const float run = x < trough ? -lee : 1.0F - lee;
        return Flank{trough, run, (x - trough) / run};
    }

    auto feature() const -> float { return lee; }

    auto integral(const float x) const -> float4 {
        const auto [trough, run, q] = flank(x);
        const float area = trough * (5.0F / 12.0F) + run * q * q * (0.25F + q / 6.0F);
        const float power = trough * (31.0F / 120.0F) + run * q * q * q * (1.0F / 12.0F + q * (0.125F + q / 20.0F));
        return float4(area, power, 0.5F * q * (1.0F + q), (0.5F + q) / run);
    }

    auto steepness(const float x) const -> float {
        const auto [trough, run, q] = flank(x);
        return trough * (13.0F / 12.0F) / (lee * (1.0F - lee)) + q * (0.25F + q * (0.5F + q / 3.0F)) / run;
    }

    auto bend(const float x) const -> float {
        const float run = flank(x).run;
        return 1.0F / (run * run);
    }

    auto averaged(const float x, const Blur blur) const -> Response<float> {
        const auto side = flank(x);
        const float q = side.climb;
        const float span = blur.width / metal::abs(side.run);
        const auto unbroken = [&] {
            const float square = span * span;
            const float second = square * (1.0F / 12.0F + 2.0F * blur.shoulder);
            const float fourth = square * square * (1.0F / 80.0F + 3.0F * blur.shoulder);
            const float slope = (0.5F + q) / side.run;
            const float variance = second * (0.5F + q) * (0.5F + q) + 0.25F * (fourth - second * second);
            return Response<float>{0.5F * (q * (1.0F + q) + second), slope, bend(x), variance, second * bend(x), float2(safe_div(second, blur.width), square)};
        };
        return metal::min(q, 1.0F - q) >= 1.5F * span ? unbroken() : Profile<Ripple_profile>{*this}.averaged(x, blur);
    }
};

inline auto material_ripples::operator()(const Surface_location at, const metal::float3x3 bend) const -> Dual<2> {
    constexpr float waves = 2.0F;
    constexpr uint impulses = 3U;
    constexpr float crowding = 2.0F;
    const float2 heading = bearing(wind);
    const Dual<2> downwind = ground_axis(at, bend, heading) * (1.0F / (waves * wavelength));
    const Dual<2> crosswind = ground_axis(at, bend, float2(-heading.y, heading.x)) * (1.0F / (metal::max(run, 1.0F) * wavelength));
    const Place<2, 2, true> place{{{{downwind, crosswind}}}, metal::float2x2(1.0F), int2(0), 0U, 0U};
    const auto wave = Wavelets<>{waves, spread, impulses, {0.0F}}(place.branched(seed));
    const Dual<2> phase = turn(wave[0], wave[1]);
    const Ripple_profile ridge{metal::min(safe_div(2.0F, index * metal::tan(repose), 0.5F), 0.5F)};
    const Dual<2> climb = place.averaged(ridge, phase);
    const Dual<2> cycles = waves * length(gradient(downwind));
    const float seen = noise_visibility(cycles.value);
    const float steepness = ridge.steepness(1.0F) * waves * waves;
    const Dual<2> eased = min(crowding * cycles / max(length(gradient(phase.without_unresolved_variance())), FLT_MIN), 1.0F);
    return climb * eased + hidden(downwind, steepness, seen);
}

// --- [FOOTPRINTS]

inline auto material_treads::operator()(const Surface_location at, const metal::float3x3 bend) const -> Impression_relief {
    constexpr float heel_width = 0.36F;
    constexpr float ball_width = 0.5F;
    constexpr float waist = 0.4F;
    constexpr float inward = 0.35F;
    constexpr float lightest = 0.5F;
    constexpr float chevron = 0.35F;
    constexpr float flank = 0.2F;
    constexpr float arch = 1.6F;
    constexpr float printed = 0.7F;
    const float heel = heel_width * width - 0.5F * size;
    const float stretch = metal::max(size - (heel_width + ball_width) * width, 0.0F);
    const bool active = spacing * width * size * share > 0.0F;
    const Dual<2> strayed = active && crumbling > 0.0F ? ruggedness(at, width, metal::exp2(-brownian), branch(seed, 1U), bend) * crumbling : Dual<2>();
    const auto barred = [&, bars = wave_form(flank, flank, flank)](const Dual<2> across) {
        const Place<2, 2, true> sole{.pixel = metal::float2x2(1.0F)};
        return sole.averaged(bars, across - metal::rint(across.value)) * tread;
    };
    const auto stepped = [&](const Impression_relief over, const Strewn<2> step) {
        const auto local = Dual_vector<2, 2>::made([&](const int axis) {
            const metal::float2x2 curvature(bend[0][axis], bend[1][axis], bend[1][axis], bend[2][axis]);
            return Dual<2>(step.local[axis].value * step.radius, float2(at.dx[axis], at.dy[axis]), curvature);
        });
        const auto foot = rotation(-direction - disorder * (2.0F * step.draw.y - 1.0F)) * local;
        const float hand = metal::copysign(1.0F, step.draw.z - 0.5F);
        const Dual<2> forward = stretch > 0.0F ? saturate((foot[0] - heel) / stretch) : Dual<2>(1.0F);
        const Dual<2> beside = forward * (1.0F - forward);
        const Dual<2> middle = beside * beside * 4.0F;
        const Dual<2> radius = (forward * (ball_width - heel_width) + heel_width - middle * waist) * width;
        const Dual<2> edge = length(foot[1] - middle * (hand * inward * width), foot[0] - heel - forward * stretch) - radius + strayed;
        const auto floor = [&] {
            const float imprint_depth = depth * metal::mix(lightest, 1.0F, step.draw.w);
            const Dual<2> bars = pitch * tread > 0.0F ? barred((foot[0] + abs(foot[1]) * chevron) * (1.0F / pitch)) : Dual<2>();
            return bars - (1.0F - middle * arch) * imprint_depth;
        };
        return over.imprint(edge, floor, steepness, rim);
    };
    const float walked = 1.0F - metal::exp(-share * safe_div(printed * width * size, spacing * spacing));
    const auto worn = [&](const Impression_relief, const Impression_relief drawn, const Strewn_level level) {
        const float lost = walked * (1.0F - level.seen);
        return Impression_relief{drawn.rise * level.seen - lost * depth * metal::mix(lightest, 1.0F, 0.5F), drawn.compaction * level.seen + lost};
    };
    const auto sample_footprints = [&] {
        const Strewing footprints{.share = share, .size = size + 2.0F * Impression_relief::reach(steepness, rim), .spacing = spacing * metal::rsqrt(share)};
        return strewn<2>(footprints, at, seed, Impression_relief{}, stepped, worn);
    };
    return active ? sample_footprints() : Impression_relief{};
}

inline auto material_treads::operator()(const Surface_state held) const -> Surface_state { return (*this)(held.stock).apply(held); }

// --- [RUTS]

inline auto material_ruts::operator()(const Surface_location at, const metal::float3x3 bend) const -> Impression_relief {
    const auto driven = [&] {
        constexpr float lightest = 0.6F;
        const float2 heading = bearing(direction);
        const Dual<2> broken = crumbling > 0.0F ? ruggedness(at, width, metal::exp2(-brownian), branch(seed, 1U), bend) * crumbling : Dual<2>();
        const float strayed = metal::min(metal::sqrt(reach > 0.0F ? 6.0F : 12.0F) * wander, spacing);
        const float sway = metal::sqrt(metal::max(wander * wander - strayed * strayed / 12.0F, 0.0F));
        const Dual<2> across = ground_axis(at, bend, float2(-heading.y, heading.x)) + (sway * reach > 0.0F ? undulation(at, float3(reach), branch(seed, 2U)) * sway : Dual<2>());
        const Dual<2> pixel = length(gradient(across.without_unresolved_variance()));
        const Dual<2> span = 0.5F * (width + strayed + pixel + length(gradient(broken.without_unresolved_variance()))) + Impression_relief::reach(steepness, rim) - broken;
        const float first = metal::ceil((across.value - span.value) / spacing);
        const float count = metal::floor((across.value + span.value) / spacing) - first + 1.0F;
        const Dual<2> seen = noise_visibility(max(pixel / spacing, (1.0F + 2.0F * span / spacing) / float(strewn_visits)));
        const float tracks = width / spacing;
        const float whole = metal::floor(tracks);
        const float clear = whole > 0.0F ? metal::powr(1.0F - share, whole) : 1.0F;
        const Dual<2> lost = (1.0F - clear * (1.0F - share * (tracks - whole))) * (1.0F - seen);
        const bool barred = pitch * tread > 0.0F;
        const Dual<2> along = barred ? ground_axis(at, bend, heading) / pitch : Dual<2>();
        const Impression_relief ground = fold(Steps<strewn_visits>(seen.value > 0.0F ? count : 0.0F), Impression_relief{}, [&](const uint index, const Impression_relief& so) {
            const float lane = first + float(index);
            const float4 draw = unit_draws(int4(int(lane), 0, 0, 0), seed);
            const auto pressed = [&] {
                const Dual<2> edge = abs(across - lane * spacing - strayed * (draw.x - 0.5F)) - 0.5F * width + broken;
                const auto bars = [&] {
                    const Dual<2> phase = along + edge / width;
                    return cospi(2.0F * phase) * (0.5F * tread * noise_visibility(length(gradient(phase.without_unresolved_variance()))));
                };
                const auto floor = [&] { return (barred ? bars() : Dual<2>()) - depth * metal::mix(lightest, 1.0F, draw.y); };
                return so.imprint(edge, floor, steepness, rim);
            };
            return draw.z < share ? pressed() : so;
        });
        return Impression_relief{ground.rise * seen - lost * depth * metal::mix(lightest, 1.0F, 0.5F), ground.compaction * seen + lost};
    };
    return spacing * width * share > 0.0F ? driven() : Impression_relief{};
}

inline auto material_ruts::operator()(const Surface_state held) const -> Surface_state { return (*this)(held.stock).apply(held); }

// --- [SUBSTRATE]

static inline auto wet_substrate(const metal_surface_properties dry, const float porosity, const float moisture) -> metal_surface_properties {
    constexpr float sodium_line = 0.5893F;
    const metal_refractive_index water = dielectric_water.index;
    return wetted(dry, porosity, moisture, water({.length = float4(sodium_line)}).x);
}

inline auto material_bed::operator()(const Surface_state held) const -> Surface_state { return formed(held).surface(); }

inline auto material_bed::formed(const Surface_state held, const float diameter, const Dual<2> saturation, const Dual<2> openness, const Bedding bedding) const -> Particle_bed {
    const Surface_location at = held.stock;
    const metal::float3x3 bend = bedding.bend;
    const Relief_bands rough = (relief + speckle) * grain > 0.0F ? relief_bands(at, grain, persistence, branch(seed, 1U), diameter, bend) : Relief_bands{};
    const Impression_relief walked = treads(at, bend);
    const Impression_relief driven = ruts(at, bend);
    const Impression_relief traffic{min(walked.rise, driven.rise) + max(max(walked.rise, driven.rise), 0.0F), max(walked.compaction, driven.compaction)};
    const Dual<2> untouched = 1.0F - traffic.compaction;
    const Dual<2> blown = ripples.wavelength * ripples.index > 0.0F ? ripples(at, bend) * untouched : Dual<2>();
    const Dual<2> swells = swell.amplitude > 0.0F ? granular_field(swell, at, bend, branch(seed, 2U))(0) : Dual<2>();
    const float grain_tone = uneven(rough.height * openness)(speckle) * metal::exp(ripples.sorting * blown.value);
    const float tone = uneven(at.point, patch, brownian, mottle, at.footprint(), branch(seed, 3U)) * grain_tone;
    const auto dry = with<&metal_surface_properties::diffuse_roughness>(recolored(body.surface(), float3(body.color) * tone), body.roughness);
    const Dual<2> pores = porosity * openness;
    const auto damp = wet_substrate(dry, pores.value, saturation.value);
    const Dual<2> amplitude = openness * untouched * (relief * (1.0F - saturation));
    const Dual<2> formed = body.relief + swells + traffic.rise + blown * safe_div(ripples.wavelength, ripples.index) + held.surroundings.loose;
    return {
        held.with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::pores, &Surface_state::moisture, &Surface_state::wear>(
                damp, 0U, pores, max(held.moisture.field(), saturation), metal::max(held.wear, traffic.compaction.value))
            .raised(formed + rough.support * amplitude),
        (rough.height - rough.support) * amplitude,
        grain_tone,
        traffic.compaction,
        bedding
    };
}

// --- [AGGREGATE]

template <typename Finish>
inline auto material_stones::settled(const Particle_bed bed, const Dual<2> depth, const Dual<2> hold, const Finish finish) const -> Surface_state {
    const thread Surface_state& held = bed.state;
    const auto laid_out = [&] {
        const auto weathered = [&](const Particle_mineral& mineral, const Aggregate_sample& found) {
            const Dual<2> profile = found.share.value > 0.0F && face.amplitude * face.reach > 0.0F ? granular_field(face, found.stock, found.bend, found.element, found.origin)(0) : Dual<2>();
            const metal_surface_properties fresh = mineral.surface;
            const float spread = metal::length(float2(fresh.roughness * fresh.roughness, roughness * roughness));
            const auto dry = with<&metal_surface_properties::roughness, &metal_surface_properties::diffuse_roughness>(fresh, metal::sqrt(metal::saturate(spread)), roughness);
            const auto damp = held.moisture.value * held.pores.value > 0.0F ? wet_substrate(dry, held.pores.value, held.moisture.value) : dry;
            const Particle_finish dressed = finish(with<&Particle_mineral::surface>(mineral, phase_mixed(damp, held.surface, dusting)), found, profile);
            return with<&Particle_finish::relief>(dressed, dressed.relief + profile);
        };
        return aggregate(bed, {exposure, depth, hold}, weathered);
    };
    return aggregate.packing.volume > 0.0F ? laid_out() : bed.surface();
}

inline auto material_stones::settled(const Particle_bed bed, const Dual<2> depth, const Dual<2> hold) const -> Surface_state {
    const Dual<2> worn = bed.state.surroundings.worn;
    return settled(bed, depth, hold, [&](const Particle_mineral& mineral, const Aggregate_sample& found, const Dual<2>& profile) {
        const Dual<2> contact = max(worn + min(found.crown + profile + mineral.relief, 0.0F), 0.0F);
        return Particle_finish{.surface = mineral.surface, .relief = worn - contact * mineral.abrasion};
    });
}

inline auto material_stones::over(const Particle_bed bed) const -> Surface_state { return settled(bed, exposure.recess, exposure.hold); }

inline auto material_stones::operator()(const Surface_state held) const -> Surface_state { return over({held, {}}); }

// --- [SURFACE_CRUST]

inline auto material_rind::settled(const Surface_state held, const Dual<2> dryness) const -> Surface_state {
    const Dual<2> portion = min(share * dryness, 1.0F - FLT_EPSILON);
    const auto broken_away = [&] {
        const float quantile = normal_quantile(portion.value);
        const float rate = metal::sqrt(math_tau) * metal::exp(0.5F * quantile * quantile);
        const Dual<2> threshold = portion.mapped(quantile, rate, quantile * rate * rate);
        const Dual<2> kept = exceeding(ruggedness(held.stock, reach, raggedness, seed) + threshold, 0.0F);
        return held.replaced(recolored(held.surface, held.surface.base.rgb * float3(tint)), kept, held.constituent).raised(kept * thickness * dryness);
    };
    return portion.value * reach > 0.0F ? broken_away() : held;
}

inline auto material_rind::operator()(const Surface_state held) const -> Surface_state { return settled(held, 1.0F); }

// --- [DEPOSITION]

inline auto material_granular::operator()(const Surface_state held) const -> Surface_state {
    const auto settle = [&](thread Surface_state& state) __attribute__((noinline)) { state = stones.over(bed.formed(state, stones.aggregate.packing.grading.diameter())); };
    Surface_state placed = held;
    settle(placed);
    return placed;
}

#endif
