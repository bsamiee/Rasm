#pragma once

#include "finishing.h"
#include "graphics/materials/layouts/joints.h"
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"
#include "log.h"
#include "sawing.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 1.0F) material_timber {
    material_units boards MEANING("Layout of the boards, a size of 0 leaving one face");
    material_joint profile MEANING("Section of what gathers between them");
    material_sawing sawing;
    material_log wood;
    material_tooling tooling;
    material_charring charring;
    material_greying greying;
    material_face_wear brushing MEANING("Wire run over what fire and weather left, before the oil");
    material_oiling oiling;
    material_face_wear traffic MEANING("Feet and hands on the finished face");
    float drying PARAMETER(
        parameter_unit_one, -1.0F, 1.0F, "Share of the way from green to ovendry the boards dried since they were laid, which cups, twists and parts them, damp ones swelling below 0")
        USUAL(-0.1F, 0.4F);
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

// --- [SURFACE_SAMPLING]

inline auto material_timber::operator()(const Surface_state held) const -> Surface_state {
    const bool laid_out = boards.size.x > 0.0F;
    const bool matched = laid_out && sawing.match != material_match_random && sawing.match != material_match_continuous;
    const float2 across_rings = bearing(sawing.angle);
    const float2 lost = drying * float2(wood.wood.radial_shrinkage, wood.wood.tangential_shrinkage);
    const float narrowed = 0.5F * boards.size.y * metal::dot(lost, across_rings.yx * across_rings.yx);
    const Laid_unit laid = laid_out ? boards.laid(held, Unit_distortion{float2(0.0F, metal::max(narrowed, -0.5F * boards.joint.y))}) : Laid_unit{.state = held, .within = held.stock};
    const auto numbered = [&] {
        const Unit_module grid = boards.module(held.period);
        return int2(metal::floor(laid.center / (grid.pitch * grid.stretch)));
    };
    const int2 number = matched ? numbered() : int2(0);
    const float along = matched && sawing.match != material_match_box ? laid.state.stock.point.x : laid.within.point.x;
    const Surface_location face{float3(along, laid.within.point.y, laid.state.stock.point.z), float3(laid.within.dx.xy, laid.state.stock.dx.z), float3(laid.within.dy.xy, laid.state.stock.dy.z)};
    const uint key = laid.state.element;
    const Dual<2> eased = laid_out && laid.state.edge.value < 0.0F ? rimmed(laid.state).height - held.height : Dual<2>(0.0F);
    const Surface_state board = laid.state.with<&Surface_state::stock, &Surface_state::element>(held.stock, held.element);
    const Surface_location across{face.point.yxz, face.dx.yxz, face.dy.yxz};
    const float depth = charring.crown > 0.0F ? -metal::log(least_share) * charring.reach : 0.0F;
    const bool cracked = charring.degree * charring.cracks.aperture > 0.0F;
    const Fractured crack = cracked ? fractures(material_fractures{.network = charring.cracks, .motion = charring.motion}, across, 1.0F, depth) : Fractured{.edge = INFINITY, .stock = across};
    const auto shift = (Wood_cut::coordinates(crack.stock, crack.bend) - Wood_cut::coordinates(across)) * charring.degree;
    const Wood_sample planed = tooling(board, face, key, sawing, wood, eased, {{{shift[1], shift[0], shift[2]}}}, number);
    const Wood_sample burnt = charring.degree > 0.0F ? charred(charring, planed, crack) : planed;
    const Wood_sample weathered = metal::max(greying.degree, greying.checks.pitch) > 0.0F ? greyed(greying, burnt, branch(key, 3U)) : burnt;
    const Wood_sample brushed = brushing.erosion + brushing.baring + brushing.burnish + brushing.fuzz > 0.0F ? rubbed(brushing, weathered) : weathered;
    const Wood_sample rubbed_in = oiling.uptake > 0.0F ? oiled(oiling, brushed) : brushed;
    const Wood_sample soaked = traffic.erosion + traffic.baring + traffic.burnish + traffic.fuzz > 0.0F ? rubbed(traffic, rubbed_in) : rubbed_in;
    const auto warped = [&] {
        const Wood_cut seasoned = sawing.cut(board.with<&Surface_state::stock, &Surface_state::element>(face, key), {}, {}, number);
        return seasoned.dried(plane_axis(laid.within, float2(1.0F, 0.0F)), laid.half_extent.y, lost, wood.wood.spiral);
    };
    const auto rounded = [&] {
        const Dual<2> beyond = soaked.grain.growth - wood.stem.radius;
        const Dual<2> outside = beyond - rind_thickness;
        const Surface_state barked = soaked.state.replaced(dielectric_surface(float3(rind), rind_roughness), coverage(-beyond), material_wood_rind);
        return barked.with<&Surface_state::surface, &Surface_state::edge>(
            with<&metal_surface_properties::opacity>(barked.surface, barked.surface.opacity * coverage(outside).value), max(barked.edge, outside));
    };
    const Surface_state finished = (rind_thickness > 0.0F ? rounded() : soaked.state).with<&Surface_state::element>(key).raised(laid_out && drying != 0.0F ? warped() : Dual<2>());
    const auto gathered = [&] {
        return pointed(finished,
            profile.bedded(laid.state)
                .with<&Surface_state::surface, &Surface_state::constituent>(
                    with<&metal_surface_properties::opacity>(dielectric_surface(float3(joint), joint_roughness), 1.0F - opening), uint(material_wood_joint)));
    };
    return laid_out ? laid.clipped(gathered()) : finished;
}

#endif
