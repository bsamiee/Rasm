#pragma once

#include "graphics/materials/layouts/joints.h"
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/fractures.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/primitives.h"
#include "log.h"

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
    auto operator()(
        const Surface_state blank, const Surface_location face, const uint key, const material_sawing sawing, const material_log wood, const Dual<2> eased = {}, const Dual_vector<3, 2> motion = {})
        const -> Wood_sample;
#endif
} material_tooling;

typedef struct material_charring {
    packed_float3 color COLOR("Color of charcoal, linear Rec.709");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of charcoal") USUAL(0.4F, 0.8F);
    material_fracture_network cracks MEANING("Cracks that open as the skin burns and shrinks");
    material_fracture_motion motion MEANING("Movement of the charcoal scales and lift of their edges");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height burnt from the softest wood") USUAL(0.0002F, 0.003F);
    float degree PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the wood burnt to charcoal, the dense wood burning last");
    float crown PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height a scale of charcoal rises above the cracks around it") USUAL(0.0F, 0.002F);
    float reach PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Distance from a crack over which it rises") USUAL(0.001F, 0.01F);
} material_charring;

typedef struct material_greying {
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
} material_greying;

typedef struct material_oiling {
    packed_float3 tint COLOR("Color light keeps on one pass through the oil in wood of half its volume, linear Rec.709");
    packed_float3 filler COLOR("Color of the lime, wax or stain rubbed into the pores");
    float filling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the depth of the pores it fills");
    float veil PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of hollow wood the same pigment covers, dense wood staying bare") USUAL(0.0F, 0.7F);
    float uptake PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the hollow volume the oil fills, the walls of an open pore drinking first");
    float deepening PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Extra absorption of hollow wood once oil stops it from scattering") USUAL(0.3F, 1.5F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the skin rubbed oil leaves") USUAL(0.2F, 0.5F);
    float haze PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light it reflects in a second, wider lobe") USUAL(0.4F, 0.9F);
    float haze_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of that lobe, from the first at 0 to matte at 1");
} material_oiling;

typedef struct ROLE(substance, 1.0F) material_timber {
    material_units boards MEANING("Layout of the boards, a size of 0 leaving one face");
    material_joint profile MEANING("Section of what gathers between them");
    material_sawing sawing;
    material_log wood;
    material_tooling tooling;
    material_charring charring;
    material_greying greying;
    material_oiling oiling;
    packed_float3 joint COLOR("Color of what gathers between the boards");
    float joint_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of what gathers there");
    float opening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the space between the boards that opens to what lies behind them");
    float rind_thickness PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Bark left on the stem, the board ending past it where the stem does, 0 for boards cut square") USUAL(0.0F, 0.03F);
    packed_float3 rind COLOR("Color of that bark, linear Rec.709");
    float rind_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of that bark");
    STAGE
} material_timber;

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

inline auto material_tooling::operator()(
    const Surface_state blank, const Surface_location face, const uint key, const material_sawing sawing, const material_log wood, const Dual<2> eased, const Dual_vector<3, 2> motion) const
    -> Wood_sample {
    const auto point = Wood_cut::coordinates(face) + motion;
    const Dual_vector<2, 2> plane{{{point[0], point[1]}}};
    const auto cut = [&](const material_gouging tool, const uint lane) { return tool.depth * tool.width * tool.length > 0.0F ? gouged(tool, plane, branch(key, lane)) : Dual<2>(); };
    const Tooled_relief marks = scratches.drawn<material_strand_candidates, Tooled_relief>({point[0], point[1], false});
    const Dual<2> shape = cut(blade, 1U) + cut(feed, 2U) + marks.height;
    const Dual<2> level = shape + eased;
    const bool whole = sawing.match == material_match_continuous;
    const auto stock = whole ? blank : blank.with<&Surface_state::stock, &Surface_state::element>(face, key);
    const auto travel = whole ? surface_axes(blank.stock) * metal::transpose(surface_axes(face)) * motion : motion;
    const Wood_sample sawn = wood.grown(blank.raised(shape), sawing.cut(stock, level, travel));
    const auto scored = roughened(sawn.state.surface, marks.spread, face);
    const auto torn = with<&metal_surface_properties::roughness, &metal_surface_properties::anisotropy>(scored, fourth_mean(scored.roughness, 1.0F, fuzz), scored.anisotropy * (1.0F - fuzz));
    return sawn.resurfaced(sawn.state.with<&Surface_state::surface>(torn).raised(-sawn.softness() * erosion));
}

// --- [FINISHING]

static inline auto recolored(const Wood_sample wood, const float3 absorbed, const float roughness, const Dual<2> loss) -> Wood_sample {
    const auto surface =
        with<&metal_surface_properties::base, &metal_surface_properties::roughness>(wood.state.surface, float4(deep_reflectance(absorbed, float3(1.0F)), 1.0F), metal::saturate(roughness));
    return wood.resurfaced(wood.state.with<&Surface_state::surface>(surface).raised(-loss));
}

static inline auto charred(const material_charring burn, const Wood_sample wood, const Fractured& crack) -> Wood_sample {
    const Dual<2> open = metal::isfinite(crack.edge.value) ? crack.within(crack.opening) : Dual<2>();
    const Dual<2> lift = crack.lift(burn.motion, 1.0F - open);
    const Dual<2> fall = burn.crown * crack.influence(burn.reach) + open * crack.opening - lift;
    const Dual<2> soft = wood.softness();
    const auto held = wood.state.surface;
    const float burnt = metal::max(metal::saturate(2.0F * burn.degree - 1.0F + soft.value), burn.degree * open.value);
    const float3 scorched = absorption_ratio(held.base.rgb) * (1.0F + burn.degree);
    return recolored(wood, metal::mix(scorched, absorption_ratio(float3(burn.color)), burnt), fourth_mean(held.roughness, burn.roughness, burnt), (soft * burn.depth + fall) * burn.degree);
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
    const float3 silver = metal::mix(absorption_ratio(float3(weather.color)), absorption_ratio(float3(weather.mildew)), mildewed);
    const auto held = wood.state.surface;
    return recolored(wood,
        metal::mix(absorption_ratio(held.base.rgb), silver, metal::max(reached.value, open)),
        fourth_mean(held.roughness, weather.roughness, reached.value),
        soft * (weather.erosion * reached) + check.depth * weather.opening);
}

static inline auto oiled(const material_oiling oil, const Wood_sample wood) -> Wood_sample {
    const float soaked = oil.uptake * metal::mix(1.0F - wood.solid, 1.0F, wood.pore.share.value);
    const float skinned = oil.uptake * (1.0F - wood.pore.share.value);
    const auto held = wood.state.surface;
    const float3 deepened = deep_reflectance(absorption_ratio(held.base.rgb) * (1.0F + oil.deepening * soaked), float3(1.0F)) * metal::powr(float3(oil.tint), 2.0F * soaked);
    const Wood_sample rubbed = recolored(wood,
        absorption_ratio(metal::mix(deepened, float3(oil.filler), metal::max(wood.pore.share.value * oil.filling, oil.veil * metal::saturate(wood.softness().value)))),
        fourth_mean(held.roughness, oil.roughness, skinned),
        -(wood.pore.depth * oil.filling));
    const auto shown = with<&metal_surface_properties::haze, &metal_surface_properties::haze_spread>(
        rubbed.state.surface, metal::mix(held.haze, oil.haze, skinned), metal::mix(held.haze_spread, oil.haze_spread, skinned));
    return rubbed.resurfaced(rubbed.state.with<&Surface_state::surface>(shown));
}

// --- [SURFACE_SAMPLING]

inline auto material_timber::operator()(const Surface_state held) const -> Surface_state {
    const bool laid_out = boards.size.x > 0.0F;
    const Laid_unit laid = laid_out ? boards.laid(held) : Laid_unit{.state = held, .within = held.stock};
    const Surface_location face{float3(laid.within.point.xy, laid.state.stock.point.z), float3(laid.within.dx.xy, laid.state.stock.dx.z), float3(laid.within.dy.xy, laid.state.stock.dy.z)};
    const uint key = laid.state.element;
    const Dual<2> eased = laid_out && laid.state.edge.value < 0.0F ? rimmed(laid.state).height - held.height : Dual<2>(0.0F);
    const Surface_state board = laid.state.with<&Surface_state::stock, &Surface_state::element>(held.stock, held.element);
    const Surface_location across{face.point.yxz, face.dx.yxz, face.dy.yxz};
    const float depth = charring.crown > 0.0F ? -metal::log(least_share) * charring.reach : 0.0F;
    const bool cracked = charring.degree * charring.cracks.aperture > 0.0F;
    const Fractured crack = cracked ? fractures(material_fractures{.network = charring.cracks, .motion = charring.motion}, across, 1.0F, depth) : Fractured{.edge = INFINITY, .stock = across};
    const auto shift = (Wood_cut::coordinates(crack.stock, crack.bend) - Wood_cut::coordinates(across)) * charring.degree;
    const Wood_sample planed = tooling(board, face, key, sawing, wood, eased, {{{shift[1], shift[0], shift[2]}}});
    const Wood_sample burnt = charring.degree > 0.0F ? charred(charring, planed, crack) : planed;
    const Wood_sample weathered = metal::max(greying.degree, greying.checks.pitch) > 0.0F ? greyed(greying, burnt, branch(key, 3U)) : burnt;
    const Wood_sample soaked = oiling.uptake > 0.0F ? oiled(oiling, weathered) : weathered;
    const auto rounded = [&] {
        const Dual<2> beyond = soaked.grain.growth - wood.stem.radius;
        const Dual<2> outside = beyond - rind_thickness;
        const Surface_state barked = soaked.state.replaced(dielectric_surface(float3(rind), rind_roughness), coverage(-beyond), material_wood_rind);
        return barked.with<&Surface_state::surface, &Surface_state::edge>(
            with<&metal_surface_properties::opacity>(barked.surface, barked.surface.opacity * coverage(outside).value), max(barked.edge, outside));
    };
    const Surface_state finished = (rind_thickness > 0.0F ? rounded() : soaked.state).with<&Surface_state::element>(key);
    const auto gathered = [&] {
        return pointed(finished,
            profile.bedded(laid.state)
                .with<&Surface_state::surface, &Surface_state::constituent>(
                    with<&metal_surface_properties::opacity>(dielectric_surface(float3(joint), joint_roughness), 1.0F - opening), uint(material_wood_joint)));
    };
    return laid_out ? laid.clipped(gathered()) : finished;
}

#endif
