#pragma once

#include "finishing.h"
#include "graphics/materials/layouts/joints.h"
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/weathering/abrasion.h"
#include "graphics/shading/parameter.h"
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
    material_abrasion brushing MEANING("Wire run over what fire and weather left, before the oil");
    material_oiling oiling;
    material_grain_filling filling MEANING("Lime or paste rubbed into the pores the oil left open");
    material_abrasion traffic MEANING("Feet and hands on the finished face");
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

[[gnu::always_inline]] inline auto material_timber::operator()(const Surface_state held) const -> Surface_state {
    const bool laid_out = boards.size.x > 0.0F;
    const bool matched = laid_out && sawing.match != material_match_random && sawing.match != material_match_continuous;
    const float2 across_rings = bearing(sawing.angle);
    const float2 lost = drying * float2(wood.wood.radial_shrinkage, wood.wood.tangential_shrinkage);
    const float narrowed = metal::max(metal::dot(lost, across_rings.yx * across_rings.yx), -safe_div(boards.joint.y, boards.size.y));
    const Surface_state laid = boards.laid(held, Unit_distortion{.strain = float2(0.0F, narrowed)});
    const Surface_location within = laid.unit.within * wall_axes;
    const int2 number = matched ? int3(laid.unit.address).xy : int2(0);
    const float along = matched && sawing.match != material_match_box ? laid.stock.point.x : within.point.x;
    const Surface_location face{float3(along, within.point.y, laid.stock.point.z), float3(within.dx.xy, laid.stock.dx.z), float3(within.dy.xy, laid.stock.dy.z)};
    const uint key = laid.element;
    const Dual<2> eased = laid_out && laid.edge.value < 0.0F ? laid.height - held.height : Dual<2>(0.0F);
    const Surface_state board = laid.with<&Surface_state::stock, &Surface_state::element>(held.stock, held.element);
    const Surface_location across = placed_apart({face.point.yxz, face.dx.yxz, face.dy.yxz}, key);
    const Fractured crack = charring.cracked(across);
    const auto shift = (crack.stock.coordinates() - across.coordinates()) * charring.degree;
    const Wood_sample planed = tooling(board, face, key, sawing, wood, eased, {{{shift[1], shift[0], shift[2]}}}, number);

    struct Worked_board {
        Surface_state state;
        Dual<2> weather;
        Dual<2> wire;
        Dual<2> soles;
    };

    const bool aged = greying.years > 0.0F || greying.checks.pitch > 0.0F;
    const bool wired = brushing.passes.count > 0U;
    const bool trodden = traffic.passes.count > 0U;
    const Worked_board made = fold(Steps<2U>(aged || wired || trodden ? 2U : 1U), Worked_board{}, [&](const uint round, const Worked_board later) -> Worked_board {
        const auto below = [&](const Surface_state state, const Dual<2> depth) {
            return state.with<&Surface_state::surroundings>(with<&Surface_surroundings::worn>(held.surroundings, held.surroundings.worn + depth));
        };
        const auto taken = [&](const bool active, const auto event, const Surface_state state, const Dual<2> found) { return !active ? Dual<2>() : round > 0U ? found : event.lost(state); };
        const Surface_state sound = below(planed.state, later.weather + later.wire + later.soles);
        const Surface_state fired = charring.degree > 0.0F ? charring.burnt(lowered(sound, charring.lost(sound, crack)), crack) : sound;
        const Dual<2> weather = taken(aged, greying, fired, later.weather);
        const Surface_state weathered = aged ? finished(greying, below(fired, later.wire + later.soles), weather) : fired;
        const Dual<2> wire = taken(wired, brushing, weathered, later.wire);
        const Surface_state dressed = filling(oiling(below(wired ? finished(brushing, weathered, wire) : weathered, later.soles)));
        const Dual<2> soles = taken(trodden, traffic, dressed, later.soles);
        return {trodden ? finished(traffic, dressed, soles) : dressed, weather, wire, soles};
    });
    const auto warped = [&] {
        const Wood_cut seasoned = sawing.cut(board.with<&Surface_state::stock, &Surface_state::element>(face, key), {}, {}, number);
        return seasoned.dried(plane_axis(within, float2(1.0F, 0.0F)), laid.unit.half_extent[1], lost, wood.wood.spiral);
    };
    const auto rounded = [&] {
        const Dual<2> beyond = planed.grain.growth - wood.stem.radius;
        const Dual<2> outside = beyond - rind_thickness;
        const Surface_state barked = made.state.replaced(dielectric_surface(float3(rind), rind_roughness), coverage(-beyond), material_wood_rind, soaked.state.pores);
        return barked.with<&Surface_state::surface, &Surface_state::edge>(
            with<&metal_surface_properties::opacity>(barked.surface, barked.surface.opacity * coverage(outside).value), max(barked.edge, outside));
    };
    const Surface_state whole =
        (rind_thickness > 0.0F ? rounded() : made.state).with<&Surface_state::element, &Surface_state::surroundings>(key, held.surroundings).raised(laid_out && drying != 0.0F ? warped() : Dual<2>());
    const auto gathered = [&] {
        return pointed(whole,
            profile.bedded(laid).with<&Surface_state::surface, &Surface_state::constituent>(
                with<&metal_surface_properties::opacity>(dielectric_surface(float3(joint), joint_roughness), 1.0F - opening), uint(material_wood_joint)));
    };
    return laid_out ? pierced(gathered()) : whole;
}

#endif
