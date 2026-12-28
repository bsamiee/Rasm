#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/solids.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

enum { material_condensation_grades = 10 };

#ifdef __METAL_VERSION__
constexpr constant float wind_waves = 1.0F;
#endif

typedef enum __attribute__((enum_extensibility(closed))) material_liquid_constituent : uint32_t {
    material_liquid_constituent_liquid = material_solid_constituent_count,
    material_liquid_constituent_foam
} material_liquid_constituent;

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_foam {
    packed_float3 color COLOR("Color of a dry raft of bubbles, linear Rec.709");
    float returned PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light that raft turns back");
    float amount PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the liquid a raft covers at its edge, 0 for none");
    float parting PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Deviation of the logarithm of that share between places") USUAL(0.0F, 1.5F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Depth of liquid by which rafts have parted, 0 keeping them everywhere alike");
    float raft PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Size of a raft") USUAL(0.02F, 1.0F);
    float hole PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Size of the largest hole in the lace a raft breaks into") USUAL(0.005F, 0.1F);
    float bubble PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Diameter of the largest bubbles") USUAL(0.0005F, 0.01F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of a bubble's skin with the finer bubbles on it");
    uint32_t seed MEANING("Draw of the rafts");
#ifdef __METAL_VERSION__
    auto operator()(const Surface_state wet, const Dual<2> depth) const -> Surface_state;
#endif
} material_foam;

typedef struct ROLE(wear, 1.0F) material_liquid {
    material_constituent body;
    material_foam foam;
    float level PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Height the liquid stands at over the same zero as the ground, adding to what flowed there");
    float film PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Film left on ground above that level") USUAL(0.0F, 0.0002F);
    float wave PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Height of the waves on it, 0 for a still one");
    float wavelength PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Width of the longest wave");
    float contact PARAMETER(parameter_unit_radian, 0.0F, 1.57F, "Angle its edge meets the ground at");
    float capillary PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height surface tension lifts its edge over, 0.0027 for water");
    float rise PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Height above the level that pores draw it to") USUAL(0.0F, 0.1F);
    float porosity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the ground's light that passes through its pores, which a liquid darkens");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of its face");
    uint32_t seed MEANING("Draw of the waves");
    STAGE
} material_liquid;

typedef struct ROLE(wear, 0.1F) material_condensation {
    float largest PARAMETER(parameter_unit_meter, 0.00001F, 0.05F, "Diameter of the largest drops") USUAL(0.001F, 0.008F);
    uint32_t grades PARAMETER(parameter_unit_one, 1, material_condensation_grades, "Halvings from the largest drops to the finest");
    float coverage PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the free face drops of one size cover, each size filling the gaps larger ones left") USUAL(0.2F, 0.6F);
    float contact PARAMETER(parameter_unit_radian, 0.05F, 1.5F, "Angle a drop meets the face at, small on a clean one") USUAL(0.5F, 1.4F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of an outline over its radius");
    float ior PARAMETER(parameter_unit_one, 1.0F, 2.0F, "Index of refraction of the liquid, 1.333 for water");
    float fall PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction drops run in");
    float runs PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between drops that ran, 0 for none");
    float run_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of those places where one ran");
    float run_length PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Longest run");
    float tail PARAMETER(parameter_unit_one, 1.0F, 10.0F, "Length of the half a running drop trails over the half it leads with") USUAL(1.0F, 3.0F);
    float meander PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Steepest slope of a run against that direction") USUAL(0.0F, 0.4F);
    packed_float3 lime COLOR("Color of what the drops leave, linear Rec.709");
    float dried PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the liquid that dried and left a ring at the foot of each drop, 0 for a wet face");
    float tide PARAMETER(parameter_unit_meter, 0.000001F, 0.01F, "Height of a drop below which its lime settled") USUAL(0.00002F, 0.0005F);
    float crust PARAMETER(parameter_unit_meter, 0.0F, 0.0005F, "Thickness of that ring") USUAL(0.000001F, 0.00003F);
    uint32_t seed MEANING("Draw of the drops");
    STAGE
} material_condensation;

typedef struct ROLE(wear, 0.3F) material_stain {
    packed_float3 color COLOR("Color the liquid leaves on white cloth, linear Rec.709");
    float spacing PARAMETER(parameter_unit_meter, 0.005F, 10.0F, "Distance between spills") USUAL(0.05F, 1.0F);
    float size PARAMETER(parameter_unit_meter, 0.001F, 2.0F, "Radius of the largest spill") USUAL(0.01F, 0.1F);
    float strength PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Matter left inside a spill against a full stain") USUAL(0.05F, 1.0F);
    float tide PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Matter drying carried to the edge") USUAL(0.0F, 2.0F);
    float rim PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Width of that edge") USUAL(0.0005F, 0.004F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far the edge strays, over the radius") USUAL(0.05F, 0.4F);
    uint32_t seed MEANING("Draw of the spills");
    STAGE
} material_stain;

#ifdef __METAL_VERSION__

#include "fronts.h"
#include "graphics/materials/coatings/dye.h"
#include "graphics/materials/structure/relief.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto submerged(const metal_surface_properties bed, const material_constituent liquid, const float roughness, const float depth) -> metal_surface_properties {
    const material_constituent body = liquid.solved();
    const float3 absorption = 2.0F * float3(body.absorption);
    const float3 scattering = shading::two_stream_scattering * (1.0F - body.asymmetry) * float3(body.scattering);
    const float3 deep = kubelka_munk_reflectance(absorption, scattering);
    const float hidden = metal::dot(safe_div(kubelka_munk_reflectance(absorption * depth, scattering * depth, float3(0.0F)), deep), float3(1.0F / 3.0F));
    const float index = refractive_index(body.ior, body.dispersion)({float4(photopic_wavelength), 0.0F}).x;
    const auto beheld = [&](const metal_surface_properties below, const float3 passed) { return overlaid(below, passed, index, roughness, depth); };
    return phase_mixed(beheld(bed, metal::exp(-absorption * depth)), beheld(dielectric_surface(deep, 1.0F), float3(1.0F)), hidden);
}

inline auto material_foam::operator()(const Surface_state wet, const Dual<2> depth) const -> Surface_state {
    constexpr float ripened_area = 2.0F / 3.0F;
    const auto floating = [&] {
        const auto scattered = [&] {
            const Wander rafts = wander(wet.site.point, raft, brownian, 1.0F, wet.site.footprint(), branch(seed, 1U));
            return along(rafts.relief(0), wet.site) * (parting / rafts.deviation) - 0.5F * parting * parting * rafts.seen;
        };
        const Dual<2> spread = parting > 0.0F && raft > 0.0F ? scattered() : Dual<2>();
        const Dual<2> dense = min(max(amount * exp(spread - depth * safe_div(1.0F, reach)), FLT_EPSILON), 1.0F);
        const auto torn = [](const Dual<2> wall, const Boolean_element<2> place) { return wall * (1.0F - coverage(length(place.local) - metal::sqrt(1.0F - place.draw.x * place.draw.x))); };
        const auto laced = [&] {
            return boolean_fold<2>(Boolean_model{.share = -metal::log(dense.value) / ripened_area, .size = hole},
                wet.site,
                branch(seed, 2U),
                Dual<2>(1.0F),
                torn,
                [&](const Dual<2> wall, const Dual<2> drawn_wall, const Boolean_level sieve) { return wall * mix(dense, drawn_wall, sieve.seen); });
        };
        const Dual<2> lace = hole > 0.0F ? laced() : dense;
        const float packed = -metal::log(1.0F - 0.5F * M_PI_F * metal::rsqrt(3.0F));
        const auto domed = [](const Dual<2> over, const Boolean_element<2> place) {
            const Dual<2> inside = 1.0F - length_squared(place.local);
            return inside.value > 0.0F ? max(over, sqrt(inside) * place.radius) : over;
        };
        const Dual<2> domes = boolean_fold<2>(Boolean_model{.share = packed * float(bubble > 0.0F), .size = bubble, .least = 0.0F},
            wet.site,
            branch(seed, 3U),
            Dual<2>(0.0F),
            domed,
            [](const Dual<2> over, const Dual<2> drawn_domes, const Boolean_level sieve) { return over + drawn_domes * sieve.seen; });
        const Surface_state covered = wet.replaced(dielectric_surface(float3(color), roughness), lace * returned, material_liquid_constituent_foam);
        return covered.with<&Surface_state::coat>(covered.coat + domes * lace);
    };
    return amount > 0.0F && depth.value > 0.0F ? floating() : wet;
}

inline auto material_liquid::operator()(const Surface_state held) const -> Surface_state {
    const Dual<2> water = held.surroundings.water;
    const Dual<2> above = held.coat - level;
    const Dual<2> ground = select(above, min(above, 0.0F) - water, water.value > 0.0F);
    const auto wetted_edge = [&] {
        const Dual<2> steepness = length(slope_field(held.site, ground));
        const float2 angle = bearing(0.5F * (metal::atan(steepness.value) - contact));
        const float rate = 1.0F / (1.0F + steepness.value * steepness.value);
        const Dual<2> lifted = steepness.mapped(2.0F * capillary * angle.y, capillary * angle.x * rate, -capillary * rate * rate * (2.0F * steepness.value * angle.x + 0.5F * angle.y));
        const Dual<2> span = steepness * capillary;
        return ground.value >= lifted.value ? lifted : span.value > 0.0F ? exp((ground - lifted) / span) * lifted : Dual<2>();
    };
    const Dual<2> meniscus = capillary > 0.0F ? wetted_edge() : Dual<2>();
    const Dual<2> standing = meniscus - ground;
    const Dual<2> waves = swelled(held.site, 0.0F, material_swell{.height = wave, .width = wavelength}, wind_waves, seed) * saturate(standing * safe_div(0.5F, wave));
    const Dual<2> depth = max(standing + waves, film);
    const bool flooded = standing.value > film;
    const Dual<2> damp = flooded || rise <= 0.0F ? Dual<2>(float(flooded)) : 1.0F - smootherstep(saturate(ground / rise));
    const Surface_state soaked = held.with<&Surface_state::surface, &Surface_state::moisture>(
        porosity * damp.value > 0.0F ? wetted(held.surface, porosity, damp.value, body.index()) : held.surface, max(held.moisture.field(), damp));
    const auto poured = [&] {
        const auto liquid = submerged(soaked.surface, body, roughness, depth.value);
        const Dual<2> still = water.value > 0.0F ? max(held.coat, level) + water : Dual<2>(level);
        const Dual<2> top = max(still + meniscus + waves, held.coat + film);
        const Surface_state wet = soaked.with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::coat>(
            phase_mixed(soaked.surface, liquid, metal::max(float(film > 0.0F), coverage(-depth).value)), flooded ? uint(material_liquid_constituent_liquid) : held.constituent, top);
        return foam(wet, standing);
    };
    return depth.value > 0.0F ? poured() : soaked;
}

inline auto material_condensation::operator()(const Surface_state held) const -> Surface_state {
    struct Drops {
        Dual<2> rise;
        Dual<2> taken;
        float hidden = 0.0F;

        auto over(const Drops below) const -> Drops {
            const Dual<2> open = 1.0F - taken;
            return {max(rise, below.rise * open), taken + open * below.taken, hidden + open.value * below.hidden};
        }
    };

    const Surface_location at = held.site;
    const float pixel = at.footprint();
    const float cap = 1.0F / metal::tan(contact);
    const auto resting = [&](const Dual<2> radius, const float base) {
        const Dual<2> inside = max(1.0F - squared(radius), 0.0F);
        return Drops{inside * base / (sqrt(inside + cap * cap) + cap), ::coverage(radius - 1.0F)};
    };
    const auto trailed = [&] {
        const float2 downward = bearing(fall);
        const auto lanes = repeating(metal::float2x2(downward * (2.0F * run_length), float2(-downward.y, downward.x) * runs), held.period.length);
        const auto place = lanes.inverse * Dual_vector<2, 2>{{{plane_axis(at, float2(1.0F, 0.0F)), plane_axis(at, float2(0.0F, 1.0F))}}};
        const float span = metal::length(lanes.cell[0]);
        const float2 heading = lanes.cell[0] / span;
        const float pitch = wedge(heading, lanes.cell[1]);
        const float lean = metal::dot(heading, lanes.cell[1]);
        const float width = 0.5F * largest;
        const float longest = metal::max(metal::min(run_length, span - width * (1.0F + tail)), 0.0F);
        const float bend = 0.5F * runs;
        return fold(Steps<3U>(), Drops{}, [&](const uint index, const Drops over) {
            const int2 cell = int2(metal::floor(place.value())) + int2(0, int(index) - 1);
            const uint4 words = hashed(int4(lanes.wrapped(cell), 0, 5), seed);
            const float4 draw = unit_draws(words);
            const float trail = longest * draw.z;
            const Dual<2> aside = place[1] - float(cell.y) - draw.x;
            const Dual<2> down = (place[0] - float(cell.x)) * span + aside * lean;
            const Dual<2> stray = gradient_noise(branch(seed, 2U))(Place<2, 2>{{{{down * (1.0F / bend), float(words.x % 4096U) + 0.5F}}}, metal::float2x2(0.0F), int2(0), 0U, 0U});
            const Dual<2> across = aside * pitch - stray * (meander * bend);
            const Dual<2> beyond = down - metal::mix(trail + width * tail, metal::max(span - width, trail + width * tail), draw.y);
            const bool behind = beyond.value < 0.0F;
            const Dual<2> wiped = ::coverage(max(abs(across) - width, max(beyond, -beyond - trail)));
            const Drops head = resting(length(across, beyond * (behind ? 1.0F / tail : 1.0F)) * (1.0F / width), width);
            return draw.w < run_share ? over.over(Drops{head.rise, max(head.taken, wiped)}) : over;
        });
    };
    const float stretch = 1.0F + farthest_deviation * unevenness;
    const Wander outline = wander(at.point, largest, brownian, 1.0F, pixel, branch(seed, 1U));
    const auto strayed = Dual_vector<2, 2>::made([&](const int lane) { return along(outline.relief(lane), at) * (unevenness / outline.deviation); });
    const float steepness = -metal::log(metal::cos(contact)) * (1.0F + cap * cap) - 0.5F;
    const float crowd = -metal::log(metal::max(1.0F - coverage, FLT_EPSILON)) * stretch * stretch * float(grades);
    const auto grown = [&](const Drops over, const Boolean_element<2> place) { return over.over(resting(length(place.local * stretch + strayed), place.radius / stretch)); };
    const Drops still = boolean_fold<2>(Boolean_model{.share = crowd, .size = largest, .least = 0.5F, .levels = grades},
        at,
        branch(seed, 3U),
        Drops{},
        grown,
        [&](const Drops over, const Drops drawn_drops, const Boolean_level sieve) {
            const float lost = coverage * (1.0F - sieve.seen);
            return over.over(Drops{drawn_drops.rise * sieve.seen, lost + drawn_drops.taken * (sieve.seen * (1.0F - lost)), coverage * sieve.hidden() * steepness});
        });
    const Drops wet = (runs > 0.0F && run_length > 0.0F ? trailed() : Drops{}).over(still);
    const float left = 1.0F - dried;
    const float covered = left * float(wet.rise.value > 0.0F) * ::coverage(-wet.rise).value;
    const Dual<2> beaded = at.hidden(2.0F * wet.hidden * left);
    const Surface_state damp = held.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat, &Surface_state::moisture>(
        phase_mixed(held.surface, overlaid(held.surface, float3(1.0F), ior, 0.0F, wet.rise.value), covered),
        held.height + beaded,
        held.coat + wet.rise * left + beaded,
        max(held.moisture.field(), wet.taken * left));
    const auto spotted = [&] {
        const float foot = metal::min(4.0F * tide * cap / largest, 1.0F);
        const Dual<2> ring = mix(Dual<2>(foot), exp(max(wet.rise, 0.0F) * (-1.0F / tide)), frequency_clamp(pixel / largest)) * (dried * wet.taken);
        return damp.replaced(with<&metal_surface_properties::diffuse_roughness>(dielectric_surface(float3(lime), 1.0F), 1.0F), ring, held.constituent)
            .raised(ring * crust)
            .with<&Surface_state::deposit>(metal::max(held.deposit, ring.value));
    };
    return dried * tide > 0.0F ? spotted() : damp;
}

inline auto material_stain::operator()(const Surface_state held) const -> Surface_state {
    constexpr float smallest = 0.3F;
    constexpr float sharpness = 0.15F;
    const float stray = raggedness > 0.0F ? raggedness * ruggedness(held.stock, size, metal::exp2(-brownian), branch(seed, 1U)).value : 0.0F;
    const float edge = metal::max(sharpness * rim, held.stock.footprint());
    const auto spilled = [&](const float sum, const Boolean_element<2> spill) {
        const float inside = spill.radius * (1.0F + stray - metal::length(spill.local.value()));
        return sum + metal::smoothstep(-edge, edge, inside) * (strength + tide * metal::exp(-metal::max(inside, 0.0F) / rim));
    };
    const float left = boolean_fold<2>(Boolean_model{.size = 2.0F * size, .least = smallest, .spacing = spacing, .stray = raggedness},
        held.stock,
        seed,
        0.0F,
        spilled,
        [&](const float before, const float drawn, const Boolean_level level) { return before + metal::mix(level.share * strength, drawn, level.seen); });
    const Band_spectrum matter = Pigment::from(float3(color)).absorption * left;
    return left > 0.0F ? redyed(held, [&](const Band_spectrum own) { return own + matter; }) : held;
}

#endif
