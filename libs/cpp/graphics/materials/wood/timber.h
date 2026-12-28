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
    packed_float3 joint COLOR("Color of what gathers between the boards");
    float joint_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of what gathers there");
    float opening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the space between the boards that opens to what lies behind them");
    STAGE
} material_timber;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SURFACE_SAMPLING]

[[gnu::always_inline]] inline auto material_timber::operator()(const Surface_state held) const -> Surface_state {
    const bool laid_out = boards.size.x > 0.0F;
    const Surface_state laid = boards.laid(held);
    const Surface_location face = laid.unit.within;
    const Dual<2> eased = laid_out && laid.edge.value < 0.0F ? laid.height - held.height : Dual<2>(0.0F);
    const Surface_location across = placed_apart({face.point.yxz, face.dx.yxz, face.dy.yxz}, laid.element);
    const Fractured crack = charring.cracked(across);
    const auto shift = (crack.stock.coordinates() - across.coordinates()) * charring.degree;
    const Wood_sample planed = tooling(laid, sawing, wood, eased, {{{shift[1], shift[0], shift[2]}}});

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
    const Surface_state whole = made.state.with<&Surface_state::surroundings>(held.surroundings);
    const auto gathered = [&] {
        const Surface_state parted = laid.with<&Surface_state::edge, &Surface_state::gap, &Surface_state::unit>(whole.edge, whole.gap, whole.unit);
        return pointed(whole,
            profile.bedded(parted).with<&Surface_state::surface, &Surface_state::constituent>(
                with<&metal_surface_properties::opacity>(dielectric_surface(float3(joint), joint_roughness), 1.0F - opening), uint(material_wood_joint)));
    };
    return laid_out ? pierced(gathered()) : whole;
}

#endif
