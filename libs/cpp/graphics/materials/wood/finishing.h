#pragma once

#include "graphics/materials/layouts/fixings.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/fractures.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/materials/structure/tool_marks.h"
#include "graphics/materials/weathering/leaks.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "log.h"
#ifdef __METAL_VERSION__
#include "graphics/materials/coatings/dye.h"
#include "graphics/materials/layouts/units.h"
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
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.3F) SUBJECT(relief) material_tooling {
    material_tool_marks_rows tools MEANING("Saws, planes, gouges, scrapers and wires in the order they met the board, their directions turned from its length");
    material_strands tears MEANING("Splits a knife levers open where the fibers dive ahead of its edge, the chip breaking off at their far end, none at a density of 0");
    float heading PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Way that knife went, turned from the length of the board. Half a turn planes it from its other end");
    float clean_angle PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Dive it still cuts clean, wider behind a cap iron. At twice that splits are as deep as stated") USUAL(0.05F, 0.4F);
    float proud PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height the densest wood stands over the softest where damp or an edge raised it, until a tool levels it") USUAL(0.0F, 0.001F);
    float fuzz PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the way to a matte face without its flash that loose fibers take it, all of the way in a split") USUAL(0.0F, 0.4F);
    uint32_t seed SEED("Draw of the marks");
    uint32_t reserved;
#ifdef __METAL_VERSION__
    auto worked(const Surface_state held) const -> struct Tooled_wood;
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
    auto split() const -> material_fractures { return {.network = cracks, .motion = motion, .filling = {.open = 1.0F}}; }

    auto cracked(const Surface_state held) const -> Fractured;
#endif
    WEAR
} material_charring;

typedef struct ROLE(wear, 1.0F) SUBJECT(age) material_greying {
    packed_float3 color COLOR("Color of the pale cellulose sun and rain leave, before any mildew");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of its loose fibers") USUAL(0.6F, 1.0F);
    packed_float3 browned COLOR("Color of wood the sun reached and no rain washed, as under an eave");
    packed_float3 mildew COLOR("Color of the mildew in open wood");
    float mildew_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the washed wood it darkens: 0.1 where a face dries fast, 0.4 to the north, all of it where water stays") USUAL(0.0F, 0.4F);
    material_rays checks MEANING("Cracks that open along the rays as the face dries, on fresh wood too");
    float opening PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Depth of a check over its width") USUAL(1.0F, 10.0F);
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
#ifdef __METAL_VERSION__
    auto met(const Surface_state held) const -> struct Weathered_wood;
#endif
    WEAR
} material_greying;

typedef struct ROLE(finish, 1.0F) SUBJECT(pattern) material_nailing {
    material_constituent head MEANING("Metal or rust of a head");
    material_fixings fixings MEANING("Where they were driven, over the studs, battens or joists behind the boards");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Radius of a head") USUAL(0.001F, 0.006F);
    float rise PARAMETER(parameter_unit_meter, -0.02F, 0.02F, "Height a head stands above the board, below 0 where it was punched in") USUAL(-0.003F, 0.002F);
    packed_float3 stain COLOR("Color of wood full of its iron: blue-black where tannin holds it, rust brown in wood without");
    float strength PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Iron the wood beside a head holds once the stain is full, 1 for as much as that color shows, 0 for a head that never rusts")
        USUAL(0.0F, 2.0F);
    float strength_spread PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Halvings and doublings a stain reaches from one head to the next");
    float halo PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance iron soaks along the grain from a head") USUAL(0.0F, 0.03F);
    float narrowing PARAMETER(parameter_unit_one, 1.0F, 20.0F, "Times farther it soaks along the grain than across") USUAL(1.0F, 5.0F);
    float washed PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Iron open rain carries down the face below a head, over that the wood beside it holds, 0 on a floor");
    material_run run MEANING("Shape of that streak and the years it takes to fill");
    float years PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Time the heads were wet, no longer than since the face was laid") USUAL(0.0F, 50.0F);
    STAGE
} material_nailing;

#ifdef __METAL_VERSION__

struct Tooled_wood {
    Wood_sample wood;
    Worked_relief marks MEANING("Face left, its dense wood proud and its splits open");
    Lumen_sample split;
};

struct Weathered_wood {
    Wood_sample wood;
    Dual<2> browned MEANING("Share of its lignin the sun broke down");
    Dual<2> washed MEANING("Share of its color the rain then took");
    float mildewed MEANING("Share of that washed wood under mildew");
    Lumen_sample check MEANING("Cracks along the rays");
    Dual<2> loss MEANING("Meters worn off and parted");
};

struct Nail_marks {
    Dual<2> cover MEANING("Share of the texel under a head");
    Dual<2> iron MEANING("Iron in the wood, 1 beside a head of the mean strength");
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MACHINING]

[[gnu::always_inline]] inline auto material_tooling::worked(const Surface_state held) const -> Tooled_wood {
    const Surface_location face = worked_frame(held);
    const uint field = branch(seed, held.element);
    const Wood_sample wood = Wood_sample::met(held);
    const Worked_relief cut = worked_by(tools, held, Tool_contact(Worked_relief::found(held)).grained(held), face, field);
    const float3 dive = reciprocal_steps(face) * held.constituent_cleavage.slope;
    const float clean = metal::sin(clean_angle);
    const float lifting = metal::smoothstep(clean, 2.0F * clean + FLT_EPSILON, metal::dot(dive, float3(bearing(heading), 0.0F))) * metal::saturate(1.0F - metal::length_squared(dive));
    const float lifted = tears.active() ? lifting : 0.0F;
    const auto torn = [&] { return with<&material_strands::seed>(tears, branch(field, tears.seed)).sampled(straight_guide(face, heading, worked_period(held))); };
    const Strand_sample tear = lifted > 0.0F ? torn() : Strand_sample{};
    const Lumen_sample split{tear.area() * lifted, tear.height * -lifted};
    return {wood, cut.marked(cut.height - wood.softness() * proud - split.depth, 0.0F, 0.0F, proud - lifted * tears.depth, tears.width), split};
}

[[gnu::always_inline]] inline auto material_tooling::lost(const Surface_state held) const -> Dual<2> { return -held.recess - worked(held).marks.height; }

[[gnu::always_inline]] inline auto material_tooling::operator()(const Surface_state held, const Dual<2>) const -> Surface_state {
    const Tooled_wood own = worked(held);
    const Surface_state cut = own.marks.left(held);
    const float loose = metal::max(fuzz, own.split.share.value);
    const float whole = 1.0F - loose;
    const auto face = with<&metal_surface_properties::roughness, &metal_surface_properties::anisotropy, &metal_surface_properties::haze>(
        cut.surface, mixed_roughness(cut.surface.roughness, 1.0F, loose), cut.surface.anisotropy * whole, float4(cut.surface.haze.rgb, cut.surface.haze.a * whole));
    const Surface_state left = cut.with<&Surface_state::surface, &Surface_state::leveled>(face, held.leveled.field() - own.marks.crest);
    return own.split.share.value > 0.0F ? Wood_sample::celled(left, own.wood.solid, own.wood.pore.crossed(own.split)) : left;
}

// --- [CHARRING]

constexpr constant float3 charring_temperatures(293.0F, 573.0F, 873.0F);

static inline auto charcoal(const float heat) -> float { return metal::saturate((heat - charring_temperatures.y) / (charring_temperatures.z - charring_temperatures.y)); }

[[gnu::always_inline]] inline auto material_charring::cracked(const Surface_state held) const -> Fractured {
    constexpr float lengthwise = 0.01F;
    constexpr float apart = 4.0F;
    const Surface_location face = worked_frame(held);
    const metal::float3x3 axes = surface_axes(face);
    const float2 rise = metric_relief(face, held.stock.along(float3(1.0F, 0.0F, 0.0F))).slope;
    const float2 run = metal::length_squared(rise) > lengthwise ? safe_normalize(rise) : float2(1.0F, 0.0F);
    const metal::float3x3 turn = metal::transpose(metal::float3x3(axes[1] * run.x - axes[0] * run.y, axes[0] * run.x + axes[1] * run.y, axes[2]));
    const float2 place = apart * unit_draws(held.unit.own.element != 0U ? held.unit.own.element : held.element).xy;
    const auto ground = with<&Fracture_ground::pieces, &Fracture_ground::worn>(Fracture_ground((turn * face).shifted(float3(place, 0.0F))), held.pieces, held.surroundings.worn.value);
    return degree * cracks.aperture > 0.0F ? fractures(split(), ground, 1.0F, crown > 0.0F ? -metal::log(least_share) * reach : 0.0F) : Fractured{.edge = INFINITY, .stock = ground.stock};
}

[[gnu::always_inline]] inline auto material_charring::lost(const Surface_state held) const -> Dual<2> {
    const Fractured crack = cracked(held);
    const auto opened = [&] {
        const Dual<2> closed = metal::isfinite(crack.edge.value) ? 1.0F - crack.within(crack.opening) : Dual<2>(1.0F);
        return crown * crack.influence(reach) + slotted(split(), crack, crack.stock.pixel(), 1.0F).depth - crack.lift(motion, closed) - crack.settled * closed;
    };
    const Dual<2> fallen = crack.presence.value + crack.unseen.value > 0.0F ? opened() : Dual<2>();
    return (Wood_sample::met(held).softness() * depth + fallen) * degree;
}

[[gnu::always_inline]] inline auto material_charring::operator()(const Surface_state held, const Dual<2>) const -> Surface_state {
    constexpr float lightest = 0.2F;
    constexpr float slowing = 0.6F;
    constexpr float border = 0.25F;
    constexpr float browning = 25.0F;
    constexpr float weakening = 0.4F;
    constexpr float finest = 1.0e-6F;
    const auto burnt = [&] {
        const Fractured crack = cracked(held);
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
        const auto face = with<&metal_surface_properties::roughness, &metal_surface_properties::haze>(
            toned.surface, mixed_roughness(held.surface.roughness, roughness, coal), float4(held.surface.haze.rgb, held.surface.haze.a * (1.0F - coal)));
        const float light = crack.presence.value + crack.unseen.value > 0.0F ? slotted(split(), crack, crack.stock.pixel(), 1.0F).light : 1.0F;
        const Dual<2> firm = saturate((held.hardness * (1.0F - weakening * coal) - wood_hardness.x) * (1.0F / wood_hardness.y));
        return Wood_sample::celled(toned, firm, wood.pore)
            .with<&Surface_state::surface, &Surface_state::heat, &Surface_state::local_visibility>(face, metal::max(held.heat, heat), held.local_visibility * metal::mix(1.0F, light, degree));
    };
    return degree > 0.0F ? burnt() : held;
}

// --- [WEATHERING]

[[gnu::always_inline]] inline auto material_greying::met(const Surface_state held) const -> Weathered_wood {
    constexpr float standing = 0.8F;
    constexpr float lateness = 4.0F;
    const auto& around = held.surroundings;
    const uint field = branch(held.element, 3U);
    const Wood_sample wood = Wood_sample::met(held);
    const Dual<2> soft = wood.softness();
    const Dual<2> cloud = unevenness > 0.0F ? undulation(held.stock, float3(patch_length, 1.0F, 1.0F) * patch, branch(field, 1U)) * unevenness : Dual<2>();
    const Dual<2> elapsed = max(1.0F + cloud + unevenness * (soft - 0.5F), 0.0F) * metal::min(years, held.age);
    const Dual<2> sunned = elapsed * (brightness * metal::saturate(around.visibility.value * held.local_visibility));
    const float rinsed = safe_div(rain * (around.rain + around.splash), washing);
    const float soaked = soaked_share(held, 0.0F).value;
    const float coal = charcoal(held.heat);
    const Dual<2> spent = -expm1(sunned * safe_div(-1.0F, lifetime)) * (1.0F - coal);
    const float settled = -expm1(-metal::powr(elapsed.value * safe_div(metal::max(wet, soaked), settling), lateness));
    const Lumen_sample ray = rays_cut(checks, wood.grain, branch(field, 2U));
    const Lumen_sample check{saturate(ray.share), ray.depth * opening};
    return {
        wood,
        spent,
        spent * -expm1(elapsed * -rinsed),
        settled * metal::mix(mildew_share * (0.5F + soft.value + cloud.value) + wood.pore.share.value, 1.0F, soaked),
        check,
        soft * sunned * (erosion * -expm1(-rinsed) * (1.0F - standing * coal)) + check.depth
    };
}

[[gnu::always_inline]] inline auto material_greying::lost(const Surface_state held) const -> Dual<2> { return met(held).loss; }

[[gnu::always_inline]] inline auto material_greying::operator()(const Surface_state held, const Dual<2>) const -> Surface_state {
    constexpr float deeper = 8.0F;
    constexpr float finest = 1.0e-6F;
    const Weathered_wood aged = met(held);
    const float reached = metal::max(held.surroundings.worn.value, 0.0F) / metal::max(depth, finest);
    const float open = aged.check.share.value;
    const float gray = aged.washed.value * metal::exp(-reached);
    const float brown = safe_div(metal::max(aged.browned.value * metal::exp(-reached / deeper) - gray, 0.0F), 1.0F - gray);
    const Band_spectrum sheltered = Pigment::from(float3(browned)).absorption;
    const Band_spectrum silver = mix(Pigment::from(float3(color)), Pigment::from(float3(mildew)), metal::saturate(aged.mildewed + open)).absorption;
    const Surface_state toned = redyed(held, [&](const Band_spectrum own) { return mix(mix(own, sheltered, brown), silver, metal::max(gray, open)); });
    const auto face = with<&metal_surface_properties::roughness, &metal_surface_properties::haze>(
        toned.surface, mixed_roughness(held.surface.roughness, roughness, gray), float4(held.surface.haze.rgb, held.surface.haze.a * (1.0F - gray)));
    return Wood_sample::celled(toned.with<&Surface_state::surface>(face), aged.wood.solid, aged.wood.pore.crossed(aged.check));
}

// --- [NAILING]

[[gnu::always_inline]] inline auto material_nailing::operator()(const Surface_state held) const -> Surface_state {
    const auto driven = [&]() -> Surface_state {
        const metal::float3x3 into = surface_axes(held.unit.within) * metal::transpose(surface_axes(held.site));
        const float2 fall = safe_normalize((into * float3(bearing(run.fall), 0.0F)).xy);
        const float carried = washed * metal::saturate(held.surroundings.rain);
        const Nail_marks marks = fixings.uphill(held, fall, carried > 0.0F ? run.farthest() : 0.0F, Nail_marks{}, [&](const Nail_marks before, const Fixing nail) -> Nail_marks {
            const float size = metal::exp2(strength_spread * triangular_quantile(unit_draws(nail.key).x));
            const Dual<2> down = nail.along * fall.x + nail.across * fall.y;
            const Dual<2> aside = nail.across * fall.x - nail.along * fall.y;
            const auto soaked = [&] { return exp((squared(nail.along) + squared(nail.across * narrowing)) * (-1.0F / (halo * halo))); };
            const Dual<2> iron = (nail.own && halo > 0.0F ? soaked() : Dual<2>()) + (carried > 0.0F ? run.below(down, aside, size) * carried : Dual<2>());
            return {nail.own ? max(before.cover, nail.covered(radius)) : before.cover, before.iron + iron * size};
        });

        const float grown = -expm1(-metal::min(years, held.age) / run.filling);
        const Dual<2> iron = marks.iron * (strength * grown) * unit_coverage(held.edge);
        const Band_spectrum black = Pigment::from(float3(stain)).absorption;
        const Surface_state stained = redyed(held, [&](const Band_spectrum own) { return own + black * iron.value; });
        return stained.replaced(head.surface(stained.surface), marks.cover, held.constituent + 1U)
            .with<&Surface_state::hardness>(mix(held.hardness, head.hardness, marks.cover))
            .raised(marks.cover * rise);
    };
    return present(float3(held.unit.half_extent).xy) && fixings.stated(held) ? driven() : held;
}

#endif
