#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/fractures.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/primitives.h"
#include "log.h"
#include "sawing.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_gouging {
    float length PARAMETER(parameter_unit_meter, 0.0001F, 100.0F, "Distance along a cut before the blade meets the next") USUAL(0.02F, 10.0F);
    float width PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance between cuts beside each other") USUAL(0.0008F, 0.05F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Depth of a cut under the ridge it leaves, 0 for none") USUAL(0.0F, 0.002F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Departure of places and depths of the cuts from even ones");
    float angle PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of a cut from the length of the board");
    float arc PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Radius a round blade swings its cuts on, 0 for straight ones");
} material_gouging;

typedef struct material_tooling {
    material_gouging blade MEANING("Hollows the blade left, neighbors meeting in a sharp ridge");
    material_gouging feed MEANING("Finer marks of teeth or knives as the board moved past them");
    material_strands scratches MEANING("Scratches of grit or wire along the board");
    float erosion PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Depth a brush tears out of the softest wood") USUAL(0.0F, 0.001F);
    float fuzz PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the way to a matte face that torn fibers take it") USUAL(0.0F, 0.4F);
#ifdef __METAL_VERSION__

#include "graphics/materials/layouts/matching.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"

    auto operator()(const Surface_state blank,
        const Surface_location face,
        const uint key,
        const material_sawing sawing,
        const material_log wood,
        const Dual<2> eased = {},
        const Dual_vector<3, 2> motion = {},
        const int2 number = int2(0)) const -> Wood_sample;
#endif
} material_tooling;

typedef struct ROLE(finish, 0.5F) material_charring {
    packed_float3 color COLOR("Color of charcoal, linear Rec.709");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of charcoal") USUAL(0.4F, 0.8F);
    material_fracture_network cracks MEANING("Cracks that open as the skin burns and shrinks");
    material_fracture_motion motion MEANING("Movement of the charcoal scales and lift of their edges");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height burnt from the softest wood") USUAL(0.0002F, 0.003F);
    float degree PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the wood burnt to charcoal, the dense wood burning last");
    float crown PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height a scale of charcoal rises above the cracks around it") USUAL(0.0F, 0.002F);
    float reach PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Distance from a crack over which it rises") USUAL(0.001F, 0.01F);
#ifdef __METAL_VERSION__
    auto cracked(const Surface_location along) const -> Fractured;
#endif
    STAGE
} material_charring;

typedef struct ROLE(wear, 0.5F) material_greying {
    packed_float3 color COLOR("Color of cellulose that sun and rain leave behind");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of its loose fibers") USUAL(0.6F, 1.0F);
    packed_float3 mildew COLOR("Color of the mildew in open wood");
    float mildew_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the wood mildew takes");
    material_rays checks MEANING("Cracks that open along the rays as the face dries, on fresh wood too");
    float degree PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the color sun and rain took, soft wood giving it up first");
    float erosion PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Depth washed out of the softest wood, the grain standing up as ridges") USUAL(0.0F, 0.002F);
    float opening PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Depth of a check over its width") USUAL(1.0F, 10.0F);
    float patch PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Width of a place the weather reached more or less") USUAL(0.02F, 1.0F);
    float patch_length PARAMETER(parameter_unit_one, 0.1F, 100.0F, "Length of such a place along the stem over its width") USUAL(1.0F, 10.0F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of the weather between those places, soft wood taking more of it");
    STAGE
} material_greying;

typedef struct ROLE(finish, 0.3F) material_oiling {
    packed_float3 tint COLOR("Color light keeps on one pass through the oil in wood of half its volume, linear Rec.709");
    packed_float3 filler COLOR("Color of the lime, wax or stain rubbed into the pores");
    float filling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the depth of the pores it fills");
    float veil PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of hollow wood the same pigment covers, dense wood staying bare") USUAL(0.0F, 0.7F);
    float uptake PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the hollow volume the oil fills, the walls of an open pore drinking first");
    float deepening PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Extra absorption of hollow wood once oil stops it from scattering") USUAL(0.3F, 1.5F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the skin rubbed oil leaves") USUAL(0.2F, 0.5F);
    float haze PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light it reflects in a second, wider lobe") USUAL(0.4F, 0.9F);
    float haze_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of that lobe, from the first at 0 to matte at 1");
    STAGE
} material_oiling;

typedef struct material_face_wear {
    float erosion PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Depth it takes out of the softest wood") USUAL(0.0F, 0.001F);
    float baring PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the last charcoal, gray fiber or oil it takes off, pores keeping theirs");
    float proud PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Wood that loses it: the soft wood a wire digs out at 0, the dense wood standing under a sole at 1");
    float burnish PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its roughness dense wood loses") USUAL(0.0F, 0.6F);
    float fuzz PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the way to a matte face that torn soft fibers take it") USUAL(0.0F, 0.4F);
} material_face_wear;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MACHINING]

static inline auto gouged(const material_gouging cuts, const Dual_vector<2, 2> point, const uint field) -> Dual<2> {
    const Surface_location at{float3(point.value(), 0.0F), float3(1.0F, 0.0F, 0.0F), float3(0.0F, 1.0F, 0.0F)};
    const Strand_guide guide = cuts.arc > 0.0F ? swept_guide(at, cuts.angle, cuts.arc) : straight_guide(at, cuts.angle);
    const Dual<2> along = composed<2>(guide.along, point) / cuts.length;
    const Dual<2> across = composed<2>(guide.across, point) / cuts.width;
    const float2 first = metal::floor(float2(along.value, across.value)) - 1.0F;
    const Dual<2> seen = noise_visibility(max(length(gradient(along)), length(gradient(across))));
    const Dual<2> lowest = fold(Steps<9U>(seen.value > 0.0F ? 9U : 0U), Dual<2>(), [&](const uint index, const Dual<2> held) {
        const float2 cell = first + float2(index % 3U, index / 3U) + 0.5F;
        const float4 draw = cuts.spread * (unit_draws(int4(int2(metal::floor(cell)), 0, 0), field) - 0.5F);
        const Dual<2> u = along - (cell.x + draw.x);
        const Dual<2> v = across - (cell.y + draw.y);
        return min(held, (4.0F * (squared(u) + squared(v)) - 1.0F) * (1.0F + draw.z));
    });
    const float power = M_PI_F * (1.0F + cuts.spread * cuts.spread / 12.0F);
    return (mix(-0.5F * M_PI_4_F, lowest, seen) + hidden(along, power, seen.value) + hidden(across, power, seen.value)) * cuts.depth;
}

inline auto material_tooling::operator()(const Surface_state blank,
    const Surface_location face,
    const uint key,
    const material_sawing sawing,
    const material_log wood,
    const Dual<2> eased,
    const Dual_vector<3, 2> motion,
    const int2 number) const -> Wood_sample {
    const auto point = Wood_cut::coordinates(face) + motion;
    const Dual_vector<2, 2> plane{{{point[0], point[1]}}};
    const auto cut = [&](const material_gouging tool, const uint lane) { return tool.depth * tool.width * tool.length > 0.0F ? gouged(tool, plane, branch(key, lane)) : Dual<2>(); };
    const Tooled_relief marks = scratches.drawn<material_strand_candidates, Tooled_relief>({point[0], point[1], false});
    const Dual<2> shape = cut(blade, 1U) + cut(feed, 2U) + marks.height;
    const Dual<2> level = shape + eased;
    const bool whole = sawing.match == material_match_continuous;
    const auto stock = whole ? blank : blank.with<&Surface_state::stock, &Surface_state::element>(face, key);
    const auto travel = whole ? surface_axes(blank.stock) * metal::transpose(surface_axes(face)) * motion : motion;
    const Wood_sample sawn = wood.grown(blank.raised(shape), sawing.cut(stock, level, travel, number));
    const auto scored = roughened(sawn.state.surface, marks.spread, face);
    const auto torn = with<&metal_surface_properties::roughness, &metal_surface_properties::anisotropy>(scored, fourth_mean(scored.roughness, 1.0F, fuzz), scored.anisotropy * (1.0F - fuzz));
    return sawn.resurfaced(sawn.state.with<&Surface_state::surface>(torn).raised(-sawn.softness() * erosion));
}

// --- [FINISHING]

static inline auto recolored(const Wood_sample wood, const Band_spectrum absorbed, const Band_spectrum beneath, const float roughness, const Dual<2> loss, const float left_open = 1.0F) -> Wood_sample {
    const auto surface =
        with<&metal_surface_properties::base, &metal_surface_properties::roughness>(wood.state.surface, float4(Pigment{absorbed, 1.0F}.opaque().color(), 1.0F), metal::saturate(roughness));
    const Lumen_sample pore = wood.pore * left_open;
    const auto state = wood.state.with<&Surface_state::surface, &Surface_state::pores, &Surface_state::pore_depth>(surface, mix(1.0F - wood.solid, 1.0F, pore.share), pore.depth);
    return with<&Wood_sample::state, &Wood_sample::pore, &Wood_sample::beneath>(wood, state.raised(-loss), pore, beneath);
}

static inline auto charred(const material_charring burn, const Wood_sample wood, const Fractured& crack) -> Wood_sample {
    const Dual<2> open = metal::isfinite(crack.edge.value) ? crack.within(crack.opening) : Dual<2>();
    const Dual<2> lift = crack.lift(burn.motion, 1.0F - open);
    const Dual<2> fall = burn.crown * crack.influence(burn.reach) + open * crack.opening - lift;
    const Dual<2> soft = wood.softness();
    const auto held = wood.state.surface;
    const float burnt = metal::max(metal::saturate(2.0F * burn.degree - 1.0F + soft.value), burn.degree * open.value);
    const Band_spectrum scorched = Pigment::from(held.base.rgb).absorption * (1.0F + burn.degree);
    return recolored(wood, mix(scorched, Pigment::from(float3(burn.color)).absorption, burnt), scorched, fourth_mean(held.roughness, burn.roughness, burnt), (soft * burn.depth + fall) * burn.degree);
}

static inline auto greyed(const material_greying weather, const Wood_sample wood, const uint field) -> Wood_sample {
    const Grain_point at = wood.grain;
    const Dual<2> soft = wood.softness();
    const Surface_location grain = at.location();
    const Dual<2> cloud = along(gradient_noise(branch(field, 1U)).scaled(float3(1.0F / weather.patch_length, 1.0F, 1.0F) / weather.patch)(grain.point), grain) * (weather.unevenness / noise_deviation);
    const Dual<2> reached = saturate(weather.degree * (1.0F + cloud + weather.unevenness * (soft - 0.5F)));
    const Lumen_sample check = rays_cut(weather.checks, at, branch(field, 2U));
    const float open = metal::saturate(check.share.value);
    const float mildewed = metal::saturate(weather.mildew_share * (2.0F * soft.value + cloud.value) + wood.pore.share.value + open);
    const Band_spectrum silver = mix(Pigment::from(float3(weather.color)), Pigment::from(float3(weather.mildew)), mildewed).absorption;
    const auto held = wood.state.surface;
    const Band_spectrum sound = Pigment::from(held.base.rgb).absorption;
    return recolored(wood,
        mix(sound, silver, metal::max(reached.value, open)),
        sound,
        fourth_mean(held.roughness, weather.roughness, reached.value),
        soft * (weather.erosion * reached) + check.depth * weather.opening);
}

static inline auto oiled(const material_oiling oil, const Wood_sample wood) -> Wood_sample {
    const float soaked = oil.uptake * metal::mix(1.0F - wood.solid.value, 1.0F, wood.pore.share.value);
    const float skinned = oil.uptake * (1.0F - wood.pore.share.value);
    const auto held = wood.state.surface;
    const float3 deepened = reflectance_scaled(held.base.rgb, float3(1.0F + oil.deepening * soaked)) * metal::powr(float3(oil.tint), 2.0F * soaked);
    const Wood_sample wiped = recolored(wood,
        Pigment::from(metal::mix(deepened, float3(oil.filler), metal::max(wood.pore.share.value * oil.filling, oil.veil * metal::saturate(wood.softness().value)))).absorption,
        Pigment::from(held.base.rgb).absorption,
        fourth_mean(held.roughness, oil.roughness, skinned),
        -(wood.pore.depth * oil.filling),
        1.0F - oil.filling);
    const auto oiled = hazed(wiped.state.surface, oil.haze, oil.haze_spread);
    const auto scattering = Mixture::of(skinned, {held.haze.a, oil.haze});
    const auto shown = with<&metal_surface_properties::haze, &metal_surface_properties::haze_roughness, &metal_surface_properties::haze_anisotropy>(oiled,
        float4(scattering.mean(held.haze.rgb, oiled.haze.rgb), metal::mix(held.haze.a, oil.haze, skinned)),
        scattering.mean(held.haze_roughness, oiled.haze_roughness),
        scattering.mean(held.haze_anisotropy, oiled.haze_anisotropy));
    return wiped.resurfaced(wiped.state.with<&Surface_state::surface>(shown));
}

static inline auto rubbed(const material_face_wear rub, const Wood_sample wood) -> Wood_sample {
    const Dual<2> soft = saturate(wood.softness());
    const auto held = wood.state.surface;
    const float bared = rub.baring * metal::mix(soft.value, 1.0F - soft.value, rub.proud) * (1.0F - wood.pore.share.value);
    const float polished = held.roughness * (1.0F - rub.burnish * (1.0F - soft.value));
    return recolored(wood, mix(Pigment::from(held.base.rgb).absorption, wood.beneath, bared), wood.beneath, fourth_mean(polished, 1.0F, rub.fuzz * soft.value), soft * rub.erosion);
}

// --- [SURFACE_SAMPLING]

inline auto material_charring::cracked(const Surface_location along) const -> Fractured {
    const float farthest = crown > 0.0F ? -metal::log(least_share) * reach : 0.0F;
    return degree * cracks.aperture > 0.0F ? fractures(material_fractures{.network = cracks, .motion = motion}, along, 1.0F, farthest) : Fractured{.edge = INFINITY, .stock = along};
}

inline auto material_charring::operator()(const Surface_state held) const -> Surface_state {
    const Surface_location face = held.unit.own.element != 0U ? held.unit.within : held.site;
    return degree > 0.0F ? charred(*this, Wood_sample::met(held), cracked({face.point.yxz, face.dx.yxz, face.dy.yxz})).state : held;
}

inline auto material_greying::operator()(const Surface_state held) const -> Surface_state {
    return metal::max(degree, checks.pitch) > 0.0F ? greyed(*this, Wood_sample::met(held), branch(held.element, 3U)).state : held;
}

inline auto material_oiling::operator()(const Surface_state held) const -> Surface_state { return uptake > 0.0F ? oiled(*this, Wood_sample::met(held)).state : held; }

#endif
