#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/fractures.h"
#include "graphics/materials/structure/tool_marks.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "log.h"
#include "sawing.h"
#ifdef __METAL_VERSION__
#include "graphics/materials/coatings/dye.h"
#include "graphics/materials/layouts/matching.h"
#include "graphics/materials/loss.h"
#include "graphics/materials/weathering/fading.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/gaussian_field.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __METAL_VERSION__
constexpr constant float room_temperature = 293.0F;
constexpr constant float2 charring_temperatures(573.0F, 873.0F);
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.3F) material_tooling {
    material_tool_marks_rows tools MEANING("Saws, planes, gouges, scrapers and wires in the order they met the board, their directions turned from its length");
    float proud PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height the densest wood stands over the softest where an edge tore it, a wire dug it out or damp raised the grain") USUAL(0.0F, 0.001F);
    float fuzz PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the way to a matte face that torn fibers take it") USUAL(0.0F, 0.4F);
    uint32_t seed SEED("Draw of the marks");
    uint32_t reserved;
#ifdef __METAL_VERSION__
    auto marked(const Surface_location board, const uint key) const -> Dual<2>;

    auto torn(const Surface_state cut) const -> Surface_state;

    auto operator()(const Surface_state blank,
        const Surface_location face,
        const uint key,
        const material_sawing sawing,
        const material_log wood,
        const Dual<2> eased = {},
        const Dual_vector<3, 2> motion = {},
        const int2 number = int2(0)) const -> Wood_sample;
#endif
    WEAR
} material_tooling;

typedef struct ROLE(finish, 0.5F) material_charring {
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

    auto cracked(const Fracture_ground across) const -> Fractured;

    auto lost(const Surface_state held, const Fractured crack) const -> Dual<2>;

    auto burnt(const Surface_state held, const Fractured crack) const -> Surface_state;
#endif
    WEAR
} material_charring;

typedef struct ROLE(wear, 1.0F) material_greying {
    packed_float3 color COLOR("Color of the cellulose sun and rain leave behind");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of its loose fibers") USUAL(0.6F, 1.0F);
    packed_float3 browned COLOR("Color of wood the sun reached and no rain washed, as under an eave");
    packed_float3 mildew COLOR("Color of the mildew in open wood");
    float mildew_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the wood mildew takes");
    material_rays checks MEANING("Cracks that open along the rays as the face dries, on fresh wood too");
    float opening PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Depth of a check over its width") USUAL(1.0F, 10.0F);
    float years PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Time outdoors, no longer than since the face was laid") USUAL(0.0F, 50.0F);
    float lifetime PARAMETER(parameter_unit_year, 0.01F, 1000.0F, "Time in which wood open to the whole sky and turned to the sun keeps 1/e of its lignin") USUAL(0.2F, 3.0F);
    float washing PARAMETER(parameter_unit_year, 0.01F, 1000.0F, "Time in which open rain leaves 1/e of what the sun browned") USUAL(0.2F, 3.0F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth of the gray fibers, the brown under them reaching some 8 times deeper") USUAL(0.0001F, 0.0003F);
    float erosion PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth one year of sun and rain takes off the softest wood, the grain standing up as ridges") USUAL(0.0F, 0.00015F);
    float sun PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light that comes straight from the sun, the rest from open sky") USUAL(0.0F, 0.8F);
    float lean PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Angle between straight up and the middle of the sun's path") USUAL(0.3F, 1.2F);
    float heading PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Way that middle leans, turned around up from the right of the picture, a quarter turn straight out of a wall");
    float patch PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Width of a place the weather reached more or less") USUAL(0.02F, 1.0F);
    float patch_length PARAMETER(parameter_unit_one, 0.1F, 100.0F, "Length of such a place along the stem over its width") USUAL(1.0F, 10.0F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of the weather between those places, soft wood taking more of it");
#ifdef __METAL_VERSION__
    auto met(const Surface_state held) const -> struct Weathered_wood;
#endif
    WEAR
} material_greying;

typedef struct ROLE(finish, 0.3F) material_grain_filling {
    material_constituent filler MEANING("Lime, paste, wax or putty rubbed across the grain");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the depth of a pore it fills");
    float least PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Shallowest hole it was pressed into, 0 for every pore, past their depth for splits, checks and tunnels alone") USUAL(0.0F, 0.004F);
    float veil PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of hollow wood it clouds, dense wood wiped clean") USUAL(0.0F, 0.7F);
    STAGE
} material_grain_filling;

typedef struct ROLE(finish, 0.3F) material_oiling {
    packed_float3 tint COLOR("Color light keeps on one pass through the oil in wood of half its volume, linear Rec.709");
    float uptake PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the hollow volume the oil fills, the walls of an open pore drinking first");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth it reached in the softest wood, a face worn past it showing dry wood again") USUAL(0.0001F, 0.003F);
    float deepening PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Extra absorption of hollow wood once oil stops it from scattering") USUAL(0.3F, 1.5F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the skin rubbed oil leaves") USUAL(0.2F, 0.5F);
    float haze PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light it reflects in a second, wider lobe") USUAL(0.4F, 0.9F);
    float haze_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of that lobe, from the first at 0 to matte at 1");
    STAGE
} material_oiling;

#ifdef __METAL_VERSION__

struct Weathered_wood {
    Wood_sample wood;
    Dual<2> cloud MEANING("How much more of the weather this place took than its board");
    Dual<2> browned MEANING("Share of its lignin the sun broke down");
    Dual<2> washed MEANING("Share of its color the rain then took");
    Dual<2> eroded MEANING("Meters worn off");
    Lumen_sample check MEANING("Cracks along the rays");
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] static inline auto celled(const Surface_state held, const Dual<2> solid, const Lumen_sample pore) -> Surface_state {
    return held.with<&Surface_state::pores, &Surface_state::pore_depth, &Surface_state::hardness>(mix(1.0F - solid, 1.0F, pore.share), pore.depth, wood_hardness.x + solid * wood_hardness.y);
}

// --- [MACHINING]

[[gnu::always_inline]] inline auto material_tooling::marked(const Surface_location board, const uint key) const -> Dual<2> {
    return fold(Steps<material_rows_limit>(tools.count), Worked_relief{}, [&](const uint index, const Worked_relief met) -> Worked_relief {
        const material_tool_marks tool = tools.first[index];
        return tool.share > 0.0F ? tool.over(met, board, branch(branch(seed, key), index)).relief : met;
    }).height;
}

[[gnu::always_inline]] inline auto material_tooling::torn(const Surface_state cut) const -> Surface_state {
    const auto face = cut.surface;
    return cut.with<&Surface_state::surface>(
        with<&metal_surface_properties::roughness, &metal_surface_properties::anisotropy>(face, fourth_mean(face.roughness, 1.0F, fuzz), face.anisotropy * (1.0F - fuzz)));
}

[[gnu::always_inline]] inline auto material_tooling::operator()(const Surface_state blank,
    const Surface_location face,
    const uint key,
    const material_sawing sawing,
    const material_log wood,
    const Dual<2> eased,
    const Dual_vector<3, 2> motion,
    const int2 number) const -> Wood_sample {
    const Dual<2> shape = marked(Wood_cut{face.coordinates() + motion, key}.location(), key);
    const bool whole = sawing.match == material_match_continuous;
    const auto stock = whole ? blank : blank.with<&Surface_state::stock, &Surface_state::element>(face, key);
    const auto travel = whole ? surface_axes(blank.stock) * metal::transpose(surface_axes(face)) * motion : motion;
    const Wood_sample sawn = wood.grown(blank.raised(shape), sawing.cut(stock, shape + eased, travel, number));
    return sawn.resurfaced(torn(sawn.state).raised(sawn.softness() * -proud));
}

[[gnu::always_inline]] inline auto material_tooling::lost(const Surface_state held) const -> Dual<2> {
    const bool laid = held.unit.own.element != 0U;
    return Wood_sample::met(held).softness() * proud - marked(laid ? held.unit.within : held.site, laid ? held.unit.own.element : held.element);
}

[[gnu::always_inline]] inline auto material_tooling::operator()(const Surface_state held, const Dual<2>) const -> Surface_state { return torn(held); }

// --- [CHARRING]

static inline auto placed_apart(const Surface_location at, const uint key) -> Surface_location {
    constexpr float apart = 4.0F;
    return with<&Surface_location::point>(at, at.point + apart * float3(unit_draws(key).xy, 0.0F));
}

[[gnu::always_inline]] static inline auto across_grain(const Surface_state held) -> Fracture_ground {
    constexpr float lengthwise = 0.01F;
    const bool laid = held.unit.own.element != 0U;
    const Surface_location face = laid ? held.unit.within : held.site;
    const metal::float3x3 axes = surface_axes(face);
    const float2 rise = metric_relief(face, held.stock.along(float3(1.0F, 0.0F, 0.0F))).slope;
    const float2 run = metal::length_squared(rise) > lengthwise ? safe_normalize(rise) : float2(1.0F, 0.0F);
    const metal::float3x3 turn = metal::transpose(metal::float3x3(axes[1] * run.x - axes[0] * run.y, axes[0] * run.x + axes[1] * run.y, axes[2]));
    const Fracture_ground ground(placed_apart(turn * face, laid ? held.unit.own.element : held.element));
    return with<&Fracture_ground::pieces, &Fracture_ground::worn>(ground, held.pieces, held.surroundings.worn.value);
}

static inline auto charcoal(const float heat) -> float { return metal::saturate((heat - charring_temperatures.x) / (charring_temperatures.y - charring_temperatures.x)); }

[[gnu::always_inline]] inline auto material_charring::cracked(const Fracture_ground across) const -> Fractured {
    const float farthest = crown > 0.0F ? -metal::log(least_share) * reach : 0.0F;
    return degree * cracks.aperture > 0.0F ? fractures(split(), across, 1.0F, farthest) : Fractured{.edge = INFINITY, .stock = across.stock};
}

[[gnu::always_inline]] inline auto material_charring::lost(const Surface_state held, const Fractured crack) const -> Dual<2> {
    const auto opened = [&] {
        const Dual<2> closed = metal::isfinite(crack.edge.value) ? 1.0F - crack.within(crack.opening) : Dual<2>(1.0F);
        return crown * crack.influence(reach) + slotted(split(), crack, crack.stock.footprint(crack.bend), 1.0F).depth - crack.lift(motion, closed) - crack.settled * closed;
    };
    const Dual<2> fallen = crack.presence.value + crack.unseen.value > 0.0F ? opened() : Dual<2>();
    return (Wood_sample::met(held).softness() * depth + fallen) * degree;
}

[[gnu::always_inline]] inline auto material_charring::burnt(const Surface_state held, const Fractured crack) const -> Surface_state {
    constexpr float lightest = 0.2F;
    constexpr float slowing = 0.6F;
    constexpr float border = 0.75F;
    constexpr float browning = 12.0F;
    constexpr float weakening = 0.4F;
    constexpr float finest = 1.0e-6F;
    const Wood_sample wood = Wood_sample::met(held);
    const auto fired = [&] {
        const float fading = metal::max(scorch, finest);
        const Dual<2> front = powr(max(wood.solid * (1.0F / lightest), 1.0F), -slowing) * (thickness * degree) + fading * metal::log(degree);
        const Dual<2> left = front - held.surroundings.worn;
        const float coal = positive_share(left, border * fading).value;
        const float heated = metal::exp(metal::min(left.value / fading, 0.0F));
        const float heat = metal::mix(metal::mix(room_temperature, charring_temperatures.x, heated), charring_temperatures.y, coal);
        const Band_spectrum black = Pigment::from(float3(color)).absorption;
        const Surface_state toned = redyed(held, [&](const Band_spectrum own) { return mix(own * (1.0F + browning * heated), black, coal); });
        const auto face = with<&metal_surface_properties::roughness, &metal_surface_properties::haze>(
            toned.surface, fourth_mean(held.surface.roughness, roughness, coal), float4(held.surface.haze.rgb, held.surface.haze.a * (1.0F - coal)));
        const float light = crack.presence.value + crack.unseen.value > 0.0F ? slotted(split(), crack, crack.stock.footprint(crack.bend), 1.0F).light : 1.0F;
        const Dual<2> firm = saturate((held.hardness * (1.0F - weakening * coal) - wood_hardness.x) * (1.0F / wood_hardness.y));
        return celled(toned, firm, wood.pore)
            .with<&Surface_state::surface, &Surface_state::heat, &Surface_state::local_visibility>(face, metal::max(held.heat, heat), held.local_visibility * metal::mix(1.0F, light, degree));
    };
    return degree > 0.0F ? fired() : held;
}

[[gnu::always_inline]] inline auto material_charring::lost(const Surface_state held) const -> Dual<2> { return degree > 0.0F ? lost(held, cracked(across_grain(held))) : Dual<2>(); }

[[gnu::always_inline]] inline auto material_charring::operator()(const Surface_state held, const Dual<2>) const -> Surface_state {
    return degree > 0.0F ? burnt(held, cracked(across_grain(held))) : held;
}

// --- [WEATHERING]

[[gnu::always_inline]] inline auto material_greying::met(const Surface_state held) const -> Weathered_wood {
    constexpr float standing = 0.8F;
    const Wood_sample wood = Wood_sample::met(held);
    const Surface_location grain = wood.grain.location();
    const uint field = branch(held.element, 3U);
    const Dual<2> soft = wood.softness();
    const Dual<2> cloud = unevenness > 0.0F ? undulation(grain, float3(patch_length, 1.0F, 1.0F) * patch, branch(field, 1U)) * unevenness : Dual<2>();
    const Dual<2> elapsed = max(1.0F + cloud + unevenness * (soft - 0.5F), 0.0F) * metal::min(years, held.age);
    const Dual<2> sunned = elapsed * daylight(held, sun, lean, heading);
    const float rain = held.surroundings.rain;
    const float coal = charcoal(held.heat);
    const Dual<2> spent = -expm1(sunned * safe_div(-1.0F, lifetime)) * (1.0F - coal);
    return {wood, cloud, spent, spent * -expm1(elapsed * safe_div(-rain, washing)), soft * sunned * (erosion * rain * (1.0F - standing * coal)), rays_cut(checks, wood.grain, branch(field, 2U))};
}

[[gnu::always_inline]] inline auto material_greying::lost(const Surface_state held) const -> Dual<2> {
    const Weathered_wood aged = met(held);
    return aged.eroded + aged.check.depth * opening;
}

[[gnu::always_inline]] inline auto material_greying::operator()(const Surface_state held, const Dual<2>) const -> Surface_state {
    constexpr float deeper = 8.0F;
    constexpr float finest = 1.0e-6F;
    const Weathered_wood aged = met(held);
    const float reached = metal::max(held.surroundings.worn.value, 0.0F) / metal::max(depth, finest);
    const float open = metal::saturate(aged.check.share.value);
    const float brown = aged.browned.value * metal::exp(-reached / deeper);
    const float gray = aged.washed.value * metal::exp(-reached);
    const float damp = metal::saturate(mildew_share * (2.0F * aged.wood.softness().value + aged.cloud.value) + aged.wood.pore.share.value + open);
    const Band_spectrum sheltered = Pigment::from(float3(browned)).absorption;
    const Band_spectrum silver = mix(Pigment::from(float3(color)), Pigment::from(float3(mildew)), damp).absorption;
    const Surface_state toned = redyed(held, [&](const Band_spectrum own) { return mix(mix(own, sheltered, brown), silver, metal::max(gray, open)); });
    const auto face = with<&metal_surface_properties::roughness, &metal_surface_properties::haze>(
        toned.surface, fourth_mean(held.surface.roughness, roughness, gray), float4(held.surface.haze.rgb, held.surface.haze.a * (1.0F - gray)));
    const Dual<2> cracked = saturate(aged.check.share);
    return celled(toned.with<&Surface_state::surface>(face), aged.wood.solid, {aged.wood.pore.share + cracked * (1.0F - aged.wood.pore.share), aged.wood.pore.depth + aged.check.depth * opening});
}

// --- [FILLING]

[[gnu::always_inline]] inline auto material_grain_filling::operator()(const Surface_state held) const -> Surface_state {
    constexpr float clinging = 5.0e-5F;
    const Wood_sample wood = Wood_sample::met(held);
    const float worn = metal::max(held.surroundings.worn.value, 0.0F);
    const float deep = safe_div(wood.pore.depth.value, wood.pore.share.value);
    const float entered = least > 0.0F ? metal::smoothstep(0.5F * least, least, deep) : 1.0F;
    const float filled = share * entered * (1.0F - metal::saturate(safe_div(worn, deep)));
    const float clouded = veil * wood.softness().value * metal::exp(-worn / clinging);
    const float covered = metal::max(wood.pore.share.value * filled, clouded);
    return covered > 0.0F
               ? celled(held.with<&Surface_state::surface>(phase_mixed(held.surface, filler.surface(held.surface), covered)), wood.solid, wood.pore * (1.0F - filled)).raised(wood.pore.depth * filled)
               : held;
}

// --- [OILING]

[[gnu::always_inline]] inline auto material_oiling::operator()(const Surface_state held) const -> Surface_state {
    constexpr float skin = 1.0e-5F;
    constexpr float finest = 1.0e-6F;
    const Wood_sample wood = Wood_sample::met(held);
    const float worn = metal::max(held.surroundings.worn.value, 0.0F);
    const float left = uptake * metal::exp(-worn / metal::max(depth * wood.softness().value, finest));
    const float soaked = left * metal::mix(1.0F - wood.solid.value, 1.0F, wood.pore.share.value);
    const float skinned = left * (1.0F - wood.pore.share.value) * metal::exp(-worn / skin);
    const float3 deepened = reflectance_scaled(held.surface.base.rgb, float3(1.0F + deepening * soaked)) * metal::powr(float3(tint), 2.0F * soaked);
    const auto drunk = with<&metal_surface_properties::base>(held.surface, float4(deepened, held.surface.base.a));
    const auto rubbed = hazed(with<&metal_surface_properties::roughness>(drunk, roughness), haze, haze_spread);
    return uptake > 0.0F ? held.with<&Surface_state::surface>(phase_mixed(drunk, rubbed, skinned)) : held;
}

#endif
