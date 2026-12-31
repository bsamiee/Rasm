#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/breakage/fractures.h"
#include "graphics/materials/fibers/strands.h"
#include "graphics/materials/layouts/fixings.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/tooling/tool_marks.h"
#include "graphics/materials/weathering/liquids.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/materials/weathering/fronts.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"

#include "log.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.3F) SUBJECT(relief) material_tooling {
    material_tool_marks_rows tools MEANING("Saws, planes, gouges, scrapers and wires in the order they met the board, their directions turned from its length");
    material_strands tears MEANING("Splits a knife levers open where the fibers dive ahead of its edge, the chip breaking off at their far end, none at a density of 0");
    float heading PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Way that knife went, turned from the length of the board. Half a turn planes it from its other end");
    float clean_angle PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Dive it still cuts clean, wider behind a cap iron. At twice that splits are as deep as stated") USUAL(0.05F, 0.4F);
    float proud PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height the densest wood stands over the softest where damp or an edge raised it, until a tool levels it") USUAL(0.0F, 0.001F);
    float fuzz PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the way to a matte face without its flash that loose fibers take it, all of the way in a split") USUAL(0.0F, 0.4F);
    float dust PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Share of the face under dust of its own wood, as a sander leaves it, which spreads the light that leaves the fibers until an oil or a film wets it")
        USUAL(0.0F, 0.05F);
    uint32_t seed SEED("Draw of the marks");
    uint32_t reserved;
#ifdef __METAL_VERSION__
    auto worked(const Surface_state& held, const Dual<2> taken = 0.0F) const -> struct Tooled_wood;
#endif
    WEAR
} material_tooling;

typedef struct ROLE(finish, 0.5F) SUBJECT(age) material_charring {
    packed_float3 color COLOR("Color of charcoal, linear Rec.709");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of charcoal") USUAL(0.4F, 0.8F);
    material_fracture_network cracks MEANING("Cracks that open as the charcoal shrinks, no deeper than it");
    material_fracture_motion motion MEANING("Movement of the charcoal scales and lift of their edges");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height burnt away from the softest wood") USUAL(0.0002F, 0.003F);
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Depth of the charcoal under it, where the wood reached 300 degrees Celsius, dense wood charring slower") USUAL(0.0003F, 0.005F);
    float scorch PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Depth over which the heat below the charcoal falls to 1/e, browning the wood it reached") USUAL(0.0003F, 0.003F);
    float degree PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that fire this place took, the soft wood catching first");
    float crown PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height a scale of charcoal rises above the cracks around it") USUAL(0.0F, 0.002F);
    float reach PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Distance from a crack over which it rises") USUAL(0.001F, 0.01F);
#ifdef __METAL_VERSION__
    auto cracked(const Surface_state& held) const -> struct Grain_split;
#endif
    WEAR
} material_charring;

typedef struct ROLE(wear, 1.0F) SUBJECT(age) material_greying {
    packed_float3 color COLOR("Color of the pale cellulose sun and rain leave, before any mildew");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of its loose fibers") USUAL(0.6F, 1.0F);
    packed_float3 browned COLOR("Color of wood the sun reached and no rain washed, as under an eave");
    packed_float3 mildew COLOR("Color of the mildew in open wood");
    float mildew_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the washed wood it darkens: 0.1 where a face dries fast, 0.4 to the north, all of it where water stays") USUAL(0.0F, 0.4F);
    material_fracture_network checks MEANING("Splits that open along the grain as the face dries, on fresh wood too, fine ones between wide ones, and along the rays on an end");
    material_strands splinters MEANING("Splinters and slabs that came off along the grain, each baring wood of an age of its own, none at a density of 0");
    material_fracture_network blocks MEANING("Cracks that part an old end along its rays and its years instead, their rounding the depth to which the edges between them wore round. None by default");
    float years PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Time outdoors, no longer than since the face was laid") USUAL(0.0F, 50.0F);
    float brightness PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Light on the face over open daylight: 1.2 on a wall to the south, 0.5 to the north, 1.6 on a roof") USUAL(0.05F, 2.0F);
    float rain PARAMETER(parameter_unit_meter, 0.0F, 12.0F, "Rain a year drives to the face before the object keeps any off: 0.4 on a wet wall, 0 under a roof") USUAL(0.0F, 0.6F);
    float wet PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the year the air keeps the face wet, half near the sea and a thirtieth in the desert") USUAL(0.03F, 0.6F);
    float lifetime PARAMETER(parameter_unit_year, 0.001F, 1000.0F, "Time in open daylight that leaves 1/e of its lignin") USUAL(0.1F, 3.0F);
    float washing PARAMETER(parameter_unit_meter, 0.0001F, 100.0F, "Rain that leaves 1/e of what the sun browned") USUAL(0.01F, 1.0F);
    float settling PARAMETER(parameter_unit_year, 0.001F, 1000.0F, "Time wet in which mildew takes hold of the washed wood, little of it showing in the first half") USUAL(0.1F, 2.0F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth of the gray fibers, the brown under them reaching some 8 times deeper") USUAL(0.0001F, 0.0003F);
    float erosion PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth a year of open daylight frees from the softest wood for the rain to take, the grain left as ridges") USUAL(0.0F, 0.0001F);
    float patch PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Width of a place the weather reached more or less") USUAL(0.02F, 1.0F);
    float patch_length PARAMETER(parameter_unit_one, 0.1F, 100.0F, "Length of such a place along the stem over its width") USUAL(1.0F, 10.0F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of the weather between those places, soft wood taking more of it");
    uint32_t seed SEED("Draw of the places reached by the weather");
#ifdef __METAL_VERSION__
    auto met(const Surface_state& held) const -> struct Weathered_wood;
#endif
    WEAR
} material_greying;

typedef struct ROLE(wear, 1.0F) SUBJECT(age) material_iron_stain {
    material_fixings fixings MEANING("Nails, screws or cramps it comes from, in the rows their heads are set in");
    packed_float3 color COLOR("Color of wood full of its iron: blue-black where tannin holds it, rust brown in wood without");
    float strength PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Iron beside a head once the stain is full, 1 for as much as that color shows, 0 for metal that never rusts") USUAL(0.0F, 2.0F);
    float strength_spread PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Halvings and doublings a stain reaches from one head to the next");
    float halo PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance iron soaks along the grain from a head") USUAL(0.0F, 0.03F);
    float narrowing PARAMETER(parameter_unit_one, 1.0F, 20.0F, "Times farther it soaks along the grain than across") USUAL(1.0F, 5.0F);
    float washed PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Iron open rain carries down the face below a head, over that the wood beside it holds, 0 on a floor");
    material_run run MEANING("Shape of that streak and the years it takes to fill");
    float years PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Time they were wet, no longer than since the face was laid") USUAL(0.0F, 50.0F);
    STAGE
} material_iron_stain;

#ifdef __METAL_VERSION__

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float3 charring_temperatures(293.0F, 573.0F, 873.0F);

template <>
inline constexpr constant bool separate_formation<material_charring> = false;

// --- [TYPES] ---------------------------------------------------------------------------

struct Tooled_wood {
    Wood_sample wood;
    Worked_relief marks MEANING("Face left, its dense wood proud and its splits open");
    Lumen_sample split;
};

struct Grain_split {
    Dual<2> share MEANING("Share of the face the cracks open") = 0.0F;
    Dual<2> depth = 0.0F;
    Dual<2> loss MEANING("Meters lost to the cracks after the pieces move") = 0.0F;
    float light = 1.0F;
};

struct Splintered {
    Dual<2> depth MEANING("Meters it lies under the furrows of the face it came off") = 0.0F;
    Dual<2> share = 0.0F;
    float age MEANING("Years since it came off, over those of the face") = 1.0F;
};

struct Weathered_wood {
    Wood_sample wood;
    Dual<2> browned MEANING("Share of its lignin the sun broke down");
    Dual<2> washed MEANING("Share of its color the rain then took");
    float mildewed MEANING("Share of that washed wood under mildew");
    Grain_split split MEANING("Cracks in it");
    Dual<2> loss MEANING("Meters worn off, parted and split away");
};

struct Grain_face {
    Surface_location chart MEANING("Place across the grain and along it, and on an end of the wood around the pith and out along the rays");
    bool end;

    [[gnu::always_inline]] static auto of(const Surface_state& held) -> Grain_face {
        return by_reference([&]() __attribute__((always_inline)) -> Grain_face {
            constexpr float lengthwise = 0.01F;
            constexpr float apart = 4.0F;
            const Surface_location face = worked_frame(held);
            const auto place = held.stock.coordinates();
            const float2 rise = metric_relief(face, place[0]).slope;
            const float2 shift = apart * unit_draws(held.unit.own.element != 0U ? held.unit.own.element : held.element).xy;
            const auto along = [&] {
                const metal::float3x3 axes = surface_axes(face);
                const float2 run = safe_normalize(rise);
                return (metal::transpose(metal::float3x3(axes[1] * run.x - axes[0] * run.y, axes[0] * run.x + axes[1] * run.y, axes[2])) * face).shifted(float3(shift, 0.0F));
            };
            const auto around = [&] {
                const Dual<2> radius = length(place[1], place[2]);
                const float girth = math_tau * metal::exp2(metal::rint(metal::log2(metal::max(radius.value, finest_relief))));
                return Surface_location::of({{{turn(place[1], place[2]) * girth, radius, place[0]}}}, -held.stock.outward, {{float3(girth, 0.0F, 0.0F), float3(0.0F)}}).shifted(float3(0.0F, shift));
            };
            const bool across = metal::length_squared(rise) <= lengthwise;
            return {across ? around() : along(), across};
        });
    }

    [[gnu::always_inline]] auto split(const material_fractures& set, const Surface_state& held, const float height, const float reach) const -> Grain_split {
        return by_reference([&]() __attribute__((always_inline)) -> Grain_split {
            const auto ground = with<&Fracture_ground::pieces, &Fracture_ground::worn>(Fracture_ground(chart), held.pieces, held.surroundings.worn.value);
            const Fractured crack = fractures(set, ground, 1.0F, -metal::log(least_share) * reach);
            const Fractured::Slot slot = slotted(set, crack, crack.stock.pixel(), 1.0F);
            const Dual<2> opened = crack.presence * crack.within(crack.opening) + crack.unseen * safe_div(set.network.aperture, set.network.spacing);
            const Dual<2> share = metal::isfinite(crack.edge.value) ? saturate(opened) : Dual<2>();
            const Dual<2> whole = 1.0F - share;
            return {share, slot.depth, height * crack.influence(reach) + slot.depth - crack.lift(set.motion, whole) - crack.settled * whole, slot.light};
        });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MACHINING]

[[gnu::always_inline]] inline auto material_tooling::worked(const Surface_state& held, const Dual<2> taken) const -> Tooled_wood {
    return by_reference<true>([&]() __attribute__((always_inline)) -> Tooled_wood {
        const Surface_location face = worked_frame(held);
        const uint field = branch(seed, held.element);
        const Wood_sample wood = Wood_sample::met(held);
        const Worked_relief cut = worked_by(tools, held, Tool_contact(Worked_relief::found(held)).grained(restored(held, taken)), face, field);
        const float3 dive = reciprocal_steps(face) * held.constituent_cleavage.slope;
        const float clean = metal::sin(clean_angle);
        const float lifting = metal::smoothstep(clean, 2.0F * clean + FLT_EPSILON, metal::dot(dive, float3(bearing(heading), 0.0F))) * metal::saturate(1.0F - metal::length_squared(dive));
        const float lifted = tears.active() ? lifting : 0.0F;
        constexpr float fraying = 0.12F;
        constexpr float splintered = 0.3F;
        const auto torn = [&]() __attribute__((always_inline)) -> Lumen_sample {
            const Strand_guide straight = straight_guide(face, heading, held.period);
            const Dual<2> fibers = rough(straight.location(), float3(tears.length, 0.5F * tears.width, 0.5F * tears.width), brownian, branch(field, tears.seed + 1U));
            const Strand_guide frayed = with<&Strand_guide::along>(straight, straight.along + fibers * (fraying * tears.length));
            const Strand_sample tear = with<&material_strands::seed>(tears, branch(field, tears.seed)).sampled(frayed);
            return {tear.area() * lifted, tear.height * max(1.0F + fibers * splintered, 0.0F) * -lifted};
        };
        const Lumen_sample split = lifted > 0.0F ? by_reference<true>(torn) : Lumen_sample{};
        return {wood, cut.marked(cut.height - wood.softness() * proud - split.depth, 0.0F, 0.0F, proud - lifted * tears.depth, tears.width), split};
    });
}

[[gnu::always_inline]] inline auto material_tooling::lost(const Surface_state held) const -> Surface_loss { return -held.recess - worked(held).marks.height; }

[[gnu::always_inline]] inline auto material_tooling::operator()(const Surface_state held, const Dual<2> taken) const -> Surface_state {
    const Tooled_wood own = worked(held, taken);
    const Surface_state cut = own.marks.left(held);
    const float whole = metal::min(1.0F - fuzz, 1.0F - own.split.share.value);
    const auto face = with<&shading_surface_properties::roughness, &shading_surface_properties::anisotropy, &shading_surface_properties::haze>(
        cut.surface, mixed_roughness(cut.surface.roughness, 1.0F, 1.0F - whole * (1.0F - dust)), cut.surface.anisotropy * whole, float4(cut.surface.haze.rgb, cut.surface.haze.a * whole));
    const Surface_state left = cut.with<&Surface_state::surface, &Surface_state::leveled>(face, held.leveled.field() - own.marks.crest);
    return own.split.share.value > 0.0F ? own.wood.split(own.split).in(left) : left;
}

// --- [CHARRING]

[[gnu::always_inline]] inline auto material_charring::cracked(const Surface_state& held) const -> Grain_split {
    return degree * cracks.aperture > 0.0F ? Grain_face::of(held).split({.network = cracks, .motion = motion, .filling = {.open = 1.0F}}, held, crown, crown > 0.0F ? reach : 0.0F) : Grain_split{};
}

[[gnu::always_inline]] inline auto material_charring::lost(const Surface_state held) const -> Surface_loss { return (Wood_sample::met(held).softness() * depth + cracked(held).loss) * degree; }

[[gnu::always_inline]] inline auto material_charring::operator()(const Surface_state held, const Dual<2>) const -> Surface_state {
    constexpr float lightest = 0.2F;
    constexpr float slowing = 0.6F;
    constexpr float border = 0.25F;
    constexpr float browning = 25.0F;
    constexpr float weakening = 0.4F;
    constexpr float finest = 1.0e-6F;
    const auto burnt = [&]() __attribute__((always_inline)) {
        const Wood_sample wood = Wood_sample::met(held);
        const float fading = metal::max(scorch, finest);
        const Dual<2> front = powr(max(wood.solid * (1.0F / lightest), 1.0F), -slowing) * (thickness * degree) + fading * metal::log(degree);
        const Dual<2> left = front - held.surroundings.worn;
        const float coal = positive_share(left, border * fading).value;
        const float heated = metal::exp(metal::min(left.value / fading, 0.0F));
        const float heat = metal::mix(metal::mix(charring_temperatures.x, charring_temperatures.y, heated), charring_temperatures.z, coal);
        const float brown = heated * heated * heated * heated;
        const Band_spectrum black = Pigment::from(float3(color)).absorption;
        const Surface_state toned = redyed(held, [&](const Band_spectrum own) { return mix(own * (1.0F + browning * brown), black, coal); });
        const auto face = with<&shading_surface_properties::roughness, &shading_surface_properties::haze>(
            toned.surface, mixed_roughness(held.surface.roughness, roughness, coal), float4(held.surface.haze.rgb, held.surface.haze.a * (1.0F - coal)));
        const auto weakened = [&](const float share) { return max(held.hardness * (1.0F - weakening * share), wood_hardness.x); };
        const Dual<2> firm = Wood_sample::solid_of(weakened(coal));
        const Surface_rind rind = front.value > 0.0F ? Surface_rind{Differential(weakened(1.0F)), Differential(held.hardness), Differential(held.taken.field() + front)} : held.rind;
        const Lumen_sample dark{wood.pore.share, wood.pore.depth, lit_depth(wood.pore.depth, safe_div(wood.pore.lit.value, wood.pore.depth.value) * (1.0F - coal))};
        return Wood_sample{firm, dark}.in(toned).with<&Surface_state::surface, &Surface_state::heat, &Surface_state::local_visibility, &Surface_state::rind>(
            face, metal::max(held.heat, heat), held.local_visibility * metal::mix(1.0F, cracked(held).light, degree), rind);
    };
    return degree > 0.0F ? burnt() : held;
}

// --- [WEATHERING]

[[gnu::always_inline]] inline auto material_greying::met(const Surface_state& held) const -> Weathered_wood {
    return by_reference([&]() __attribute__((always_inline)) -> Weathered_wood {
        constexpr float standing = 0.8F;
        constexpr float lateness = 4.0F;
        const auto& around = held.surroundings;
        const uint field = branch(seed ^ held.element, 3U);
        const Wood_sample wood = Wood_sample::met(held);
        const Dual<2> soft = wood.softness();
        const Dual<2> cloud = unevenness > 0.0F ? undulation(held.stock, float3(patch_length, 1.0F, 1.0F) * patch, branch(field, 1U)) * unevenness : Dual<2>();
        const Grain_face face = Grain_face::of(held);
        const auto shed = [&] {
            const auto own = with<&material_strands::seed>(splinters, branch(field, splinters.seed));
            const float seen = frequency_clamp(face.chart.footprint() / splinters.width);
            const Strand_sample slab = own.sampled(straight_guide(face.chart, M_PI_2_F, held.period));
            return Splintered{-slab.height, slab.area(), metal::mix(0.5F, unit_draws(slab.element).x, seen)};
        };
        const Splintered slab = splinters.active() && !face.end ? shed() : Splintered{};
        const Dual<2> bared = 1.0F - slab.share * (1.0F - slab.age);
        const Dual<2> outdoors = max(1.0F + cloud + unevenness * (soft - 0.5F), 0.0F) * metal::min(years, held.age);
        const Dual<2> elapsed = outdoors * bared;
        const float light = brightness * metal::saturate(held.sky_visibility().value);
        const Dual<2> sunned = elapsed * light;
        const float rinsed = safe_div(rain * (around.rain + around.splash), washing);
        const float soaked = soaked_share(held, 0.0F).value;
        const float coal = metal::saturate((held.heat - charring_temperatures.y) / (charring_temperatures.z - charring_temperatures.y));
        const Dual<2> spent = -expm1(sunned * safe_div(-1.0F, lifetime)) * (1.0F - coal);
        const float settled = -expm1(-metal::powr(elapsed.value * safe_div(metal::max(wet, soaked), settling), lateness));
        const bool blocked = face.end && blocks.aperture > 0.0F;
        const material_fractures set{.network = blocked ? blocks : checks, .filling = {.open = 1.0F}};
        const float round = blocked ? blocks.rounding * blocks.finest : 0.0F;
        const Grain_split split = set.network.aperture > 0.0F ? face.split(set, held, round, round) : Grain_split{};
        return {
            wood,
            spent,
            spent * -expm1(elapsed * -rinsed),
            settled * metal::mix(mildew_share * (0.5F + soft.value + cloud.value) + wood.pore.share.value, 1.0F, soaked),
            split,
            (1.0F - bared * (1.0F - soft)) * outdoors * (light * erosion * -expm1(-rinsed) * (1.0F - standing * coal)) + split.loss + slab.depth
        };
    });
}

[[gnu::always_inline]] inline auto material_greying::lost(const Surface_state held) const -> Surface_loss { return met(held).loss; }

[[gnu::always_inline]] inline auto material_greying::operator()(const Surface_state held, const Dual<2>) const -> Surface_state {
    constexpr float deeper = 8.0F;
    constexpr float finest = 1.0e-6F;
    const Weathered_wood aged = met(held);
    const float reached = metal::max(held.surroundings.worn.value, 0.0F) / metal::max(depth, finest);
    const float open = aged.split.share.value;
    const float gray = aged.washed.value * metal::exp(-reached);
    const float brown = safe_div(metal::max(aged.browned.value * metal::exp(-reached / deeper) - gray, 0.0F), 1.0F - gray);
    const Band_spectrum sheltered = Pigment::from(float3(browned)).absorption;
    const Band_spectrum silver = mix(Pigment::from(float3(color)), Pigment::from(float3(mildew)), metal::saturate(aged.mildewed + open)).absorption;
    const Surface_state toned = redyed(held, [&](const Band_spectrum own) { return mix(mix(own, sheltered, brown), silver, metal::max(gray, open)); });
    const auto face = with<&shading_surface_properties::roughness, &shading_surface_properties::haze>(
        toned.surface, mixed_roughness(held.surface.roughness, roughness, gray), float4(held.surface.haze.rgb, held.surface.haze.a * (1.0F - gray)));
    return aged.wood.split({aged.split.share, aged.split.depth}).in(toned.with<&Surface_state::surface, &Surface_state::local_visibility>(face, held.local_visibility * aged.split.light));
}

// --- [STAINING]

[[gnu::always_inline]] inline auto material_iron_stain::operator()(const Surface_state held) const -> Surface_state {
    const auto stained = [&]() __attribute__((always_inline)) -> Surface_state {
        const metal::float3x3 into = surface_axes(held.unit.within) * metal::transpose(surface_axes(held.site));
        const float2 fall = safe_normalize((into * run.on(held).down).xy);
        const float carried = washed * metal::saturate(held.surroundings.rain);
        const Dual<2> iron = fixings.uphill(held, fall, carried > 0.0F ? run.farthest() : 0.0F, Dual<2>(), [&](const Dual<2> before, const Fixing& nail) -> Dual<2> {
            const float size = metal::exp2(strength_spread * triangular_quantile(unit_draws(nail.key).x));
            const Dual<2> down = nail.along * fall.x + nail.across * fall.y;
            const Dual<2> aside = nail.across * fall.x - nail.along * fall.y;
            const auto soaked = [&]() __attribute__((always_inline)) { return exp((squared(nail.along) + squared(nail.across * narrowing)) * (-1.0F / (halo * halo))); };
            return before + ((nail.own && halo > 0.0F ? soaked() : Dual<2>()) + (carried > 0.0F ? run.below(down, aside, size) * carried : Dual<2>())) * size;
        });
        const float grown = -expm1(-metal::min(years, held.age) / run.filling);
        const Band_spectrum black = Pigment::from(float3(color)).absorption * (iron * unit_coverage(held.edge)).value;
        return redyed(held, [&](const Band_spectrum own) { return own + black * (strength * grown); });
    };
    return present(float3(held.unit.half_extent).xy) && fixings.stated(held) ? stained() : held;
}

#endif
