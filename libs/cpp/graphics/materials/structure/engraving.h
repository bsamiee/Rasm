#pragma once

#include "chipping.h"
#include "graphics/materials/slots.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "tool_marks.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.05F) SUBJECT(relief) material_engraving {
    material_tool_marks_rows tools
        MEANING("Tools in the order they cut, pointed, round or flat, each with its burr and the deepest it goes. The feed steps the passes that clear what is wider than the edge, "
                "and a tool that stays straight across the line counts its depth from the ground, so a later one finishes what an earlier one cleared");
    material_lay lay MEANING("Way all of them follow, the line that was drawn");
    material_guide figure PARAMETER(
        parameter_unit_meter, -1.0F, 1.0F, "Distance from the edge of a figure cleared whole, below 0 inside, as a shape or a picture gives it, in place of a line. None where it follows no field");
    material_chipping chips MEANING("Chips the edges of the cut lose in a body that breaks before it bends, as stone, concrete and glass do. Metal and wax turn up the burr of a tool in their place");
    float breakout PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance the edge of a line breaks back where a later one runs out into it, in the bodies that chip") USUAL(0.0F, 0.01F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the face the edge leaves, a bright cut in metal lying below that of the ground") USUAL(0.05F, 0.7F);
    float bruising PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Light the crushed skin scatters over that of the sound matter, in the bodies that chip") USUAL(0.0F, 3.0F);
    uint32_t seed SEED("Draw of the runout, the ripples and the chips");
#ifdef __METAL_VERSION__
    auto cut(const Surface_state held) const -> struct Engraved_face;
#endif
    WEAR
} material_engraving;

#ifdef __METAL_VERSION__

#include "graphics/materials/weathering/abrasion.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/surfaces/location.h"

struct Engraved_face {
    Worked_relief relief{};
    Dual<2> depth MEANING("Meters the tool and the chips took, below 0 where a burr stands") = 0.0F;
    Dual<2> edge MEANING("Meters past the edge of the cut, below 0 inside it") = INFINITY;
    float area MEANING("Share of the face that is new") = 0.0F;
    float brittle MEANING("1 for a body that chips, 0 for one that turns up a burr") = 0.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CROSSINGS]

[[gnu::always_inline]] static inline auto running_out(const material_lay lay, const Drawn_way way, const Surface_location at, const float reach) -> Dual<2> {
    const Path_tree tree = lay.path.tree();
    const field_nearest own = way.line;
    const float3 point = way.seen.point;
    const Path_search search{reach, lay.path.width, at.normal()};
    const float beside = 2.0F * (lay.path.width * own.width + reach);
    const Path_place other = tree.walked(
        Path_place::beyond(reach),
        [&](const device field_tree_node& node) { return tree.apart(node, point, search.body); },
        [&](const Path_place best) { return best.distance; },
        [&](const field_tree_leaf leaf, const uint index, const Path_place best) {
            const bool same = leaf.contour == own.contour && leaf.end_along > own.along - beside && leaf.start_along < own.along + beside;
            return same ? best : tree.nearer(point, search, leaf, index, best);
        });
    const auto met = [&] {
        const field_nearest next = tree.answer(point, other);
        const auto away = [](const field_nearest line) { return (line.distance < 0.0F ? -1.0F : 1.0F) * float3(line.direction); };
        const bool later = own.source > next.source;
        const float leaving = metal::max(metal::dot(float3(later ? own.heading : next.heading), -away(later ? next : own)), 0.0F);
        const Dual<2> gap(metal::abs(next.distance) - lay.path.width * next.width, at.differential(away(next)));
        return (1.0F - smoothstep(0.0F, reach, gap)) * leaving;
    };
    return other.found() ? met() : Dual<2>();
}

// --- [ENGRAVING]

[[gnu::always_inline]] inline auto material_engraving::cut(const Surface_state held) const -> Engraved_face {
    constexpr float2 yielding(0.15F, 0.3F);
    const Steps<field_rows_limit> passes(tools.count);
    const Surface_location at = held.site;
    const bool drawn = !figure.stated() && lay.path.waypoints.count > 0U;
    const float body = held.body_hardness > 0.0F ? held.body_hardness : held.hardness.value;
    const float brittle = (1.0F - held.surface.conductor.a) * metal::smoothstep(yielding.x, yielding.y, body);
    const bool chipping = brittle > 0.0F && chips.active();
    const auto led = [&](const uint index) -> material_tool_marks {
        const material_tool_marks stated = tools.first[index];
        return with<&material_tool_marks::lay, &material_tool_marks::cut>(stated, lay, with<&material_cut::burr>(stated.cut, stated.cut.burr * (1.0F - brittle)));
    };
    const float lip = fold(passes, 0.0F, [&](const uint index, const float widest) { return metal::max(widest, 2.0F * tools.first[index].cut.burr_width); });
    const float beside = metal::max(chipping ? chips.reach() + breakout : 0.0F, lip) + at.footprint();
    const auto cutting = [&]() -> Engraved_face {
        const Drawn_way way = drawn ? drawn_way(lay, tools.first[0U].cut, led(0U).depth(), at, beside) : Drawn_way{.edge = figure(at)};
        const auto engraved = [&]() -> Engraved_face {
            const Engraved_face made = fold(passes, Engraved_face{.relief = Worked_relief::found(held)}, [&](const uint index, const Engraved_face before) -> Engraved_face {
                const material_tool_marks tool = led(index);
                const auto passed = [&]() -> Engraved_face {
                    const Worked_face worked = tool.over(Tool_contact(before.relief).whole(held), drawn_path(way, tool.cut, tool.depth(), at, branch(seed, index)), at);
                    return {.relief = worked.relief, .area = metal::max(before.area, worked.area)};
                };
                return tool.share > 0.0F ? passed() : before;
            });
            const Dual<2> met = -held.recess.without_unresolved_variance();
            const Dual<2> taken = met - made.relief.height;
            const Dual<2> gone = chipping && drawn && breakout > 0.0F ? running_out(lay, way, at, 2.0F * breakout) * breakout : Dual<2>();
            const Chipped broken = chipping ? chips.lost(gone - way.edge, shape_coverage(-way.edge), at, seed) : Chipped{};
            const Dual<2> depth = chipping ? max(taken, broken.loss * brittle) : taken;
            return {
                .relief = with<&Worked_relief::height>(made.relief, met - depth), .depth = depth, .edge = way.edge, .area = metal::max(made.area, broken.share.value * brittle), .brittle = brittle
            };
        };
        return way.edge.value < beside ? engraved() : Engraved_face{};
    };
    return tools.count > 0U && (drawn || figure.stated()) ? cutting() : Engraved_face{};
}

[[gnu::always_inline]] inline auto material_engraving::lost(const Surface_state held) const -> Dual<2> { return max(cut(held).depth, 0.0F); }

[[gnu::always_inline]] inline auto material_engraving::operator()(const Surface_state held, const Dual<2> taken) const -> Surface_state {
    const Engraved_face own = cut(held);
    const auto engraved = [&] {
        const float broken = own.area * own.brittle;
        const Dual<2> depth = own.depth.value > 0.0F ? own.depth.without_unresolved_variance() : own.depth;
        const Abraded face{.renewed = own.area, .scattered = broken, .crushed = bruising * broken, .roughness = roughness};
        return own.relief.left(held)
            .with<&Surface_state::surface, &Surface_state::edge>(face.finished(held.surface), max(held.edge, -abs(own.edge)))
            .raised(taken.without_unresolved_variance() - depth);
    };
    return metal::isfinite(own.edge.value) ? engraved() : held;
}

#endif
