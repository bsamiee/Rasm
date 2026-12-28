#pragma once

#include "data/parameters/parameter.h"
#include "embossing.h"
#include "graphics/materials/breakage/chipping.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"
#include "tool_marks.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.05F) SUBJECT(relief) material_engraving {
    material_tool_marks_rows tools
        MEANING("Tools in the order they cut, pointed, round or flat, each with its burr and the deepest it goes. The feed steps the passes that clear what is wider than the edge, "
                "and a tool that stays straight across the line counts its depth from the ground, so a later one finishes what an earlier one cleared");
    material_lay lay MEANING("Way all of them follow, the line that was drawn");
    material_shapes figure MEANING("What is cleared whole in place of a line, from the front of the plane it lies on: a figure drawn as the distance from its edge, shapes in rows, or both");
    material_chipping chips MEANING("Chips the edges of the cut lose in a body that breaks before it bends, as stone, concrete and glass do. Metal and wax turn up the burr of a tool in their place");
    float breakout PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance the edge of a line breaks back where a later one runs out into it, in the bodies that chip") USUAL(0.0F, 0.01F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the face the edge leaves, a bright cut in metal lying below that of the ground") USUAL(0.05F, 0.7F);
    float bruising PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Light the crushed skin scatters over that of the sound matter, in the bodies that chip") USUAL(0.0F, 3.0F);
    uint32_t seed SEED("Draw of the runout, the ripples and the chips");
#ifdef __METAL_VERSION__

private:
    struct Engraved {
        Abraded made MEANING("What the tools and the chips leave, its loss below 0 where a burr stands"){};
        Dual<2> edge MEANING("Meters past the edge of the cut, below 0 inside it") = INFINITY;
    };

    auto cut(const Surface_state held) const -> Engraved;

    MEANING("How far one line leaves another it meets, from 0 beside it to 1 where it runs out into it") auto running_out(
        const struct Drawn_stroke& way, const Surface_location& at, const float reach) const -> Dual<2>;

public:
#endif
    MARKS
} material_engraving;

#ifdef __METAL_VERSION__

#include "graphics/materials/aggregates/marks.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/surfaces/location.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CROSSINGS]

inline auto material_engraving::running_out(const Drawn_stroke& way, const Surface_location& at, const float reach) const -> Dual<2> {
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

[[gnu::always_inline]] inline auto material_engraving::cut(const Surface_state held) const -> Engraved {
    return by_reference([&]() __attribute__((always_inline)) -> Engraved {
        constexpr float2 yielding(0.15F, 0.3F);
        const Steps<field_rows_limit> passes(tools.count);
        const Surface_location at = held.site;
        const bool figured = figure.stated(held);
        const bool drawn = !figured && lay.path.waypoints.count > 0U;
        const float body = held.body_hardness > 0.0F ? held.body_hardness : held.hardness.value;
        const float brittle = (1.0F - held.surface.conductor.a) * metal::smoothstep(yielding.x, yielding.y, body);
        const bool chipping = brittle > 0.0F && chips.active();
        const auto led = [&](const uint index) __attribute__((always_inline)) -> material_tool_marks {
            const material_tool_marks stated = tools.first[index];
            return with<&material_tool_marks::lay, &material_tool_marks::cut>(stated, lay, with<&material_cut::burr>(stated.cut, stated.cut.burr * (1.0F - brittle)));
        };
        const float lip = fold(passes, 0.0F, [&](const uint index, const float widest) { return metal::max(widest, 2.0F * tools.first[index].cut.burr_width); });
        const float beside = metal::max(chipping ? chips.reach() + breakout : 0.0F, lip) + at.footprint();
        const auto cutting = [&]() __attribute__((always_inline)) -> Engraved {
            const float front = drawn ? 0.0F : metal::saturate(figure.located(held).normal().z);
            const Drawn_stroke way = drawn ? led(0U).drawn(at, beside) : front > 0.0F ? Drawn_stroke{.edge = figure.nearest(held).outside, .upright = front} : Drawn_stroke{};
            const auto engraved = [&]() __attribute__((always_inline)) -> Engraved {
                const Abraded made = fold(passes, Abraded{.relief = Worked_relief::found(held), .roughness = roughness}, [&](const uint index, const Abraded& before) __attribute__((always_inline)) {
                    const material_tool_marks tool = led(index);
                    const auto passed = [&]() __attribute__((always_inline)) {
                        const Worked_face worked = tool.over(Tool_contact(before.relief).whole(held), tool.along(way, at, branch(seed, index)), at);
                        return with<&Abraded::relief, &Abraded::renewed>(before, worked.relief, metal::max(before.renewed, worked.area));
                    };
                    return tool.share > 0.0F ? passed() : before;
                });
                const Dual<2> met = -held.recess.without_unresolved_variance();
                const Dual<2> taken = met - made.relief.height;
                const Dual<2> gone = chipping && drawn && breakout > 0.0F ? running_out(way, at, 2.0F * breakout) * breakout : Dual<2>();
                const Chipped broken = chipping ? chips.lost(gone - way.edge, shape_coverage(-way.edge), at, seed) : Chipped{};
                const Dual<2> depth = chipping ? max(taken, broken.loss * (brittle * way.upright)) : taken;
                const float renewed = metal::max(made.renewed, broken.share.value * brittle);
                return {
                    with<&Abraded::relief, &Abraded::loss, &Abraded::renewed, &Abraded::scattered, &Abraded::crushed>(
                        made, with<&Worked_relief::height>(made.relief, met - depth), depth, renewed, renewed * brittle, renewed * brittle * bruising),
                    way.edge
                };
            };
            return way.edge.value < beside ? engraved() : Engraved{};
        };
        return tools.count > 0U && (drawn || figured) ? cutting() : Engraved{};
    });
}

[[gnu::always_inline]] inline auto material_engraving::lost(const Surface_state held) const -> Surface_loss {
    const Abraded made = cut(held).made;
    const Dual<2> depth = max(made.loss, 0.0F);
    return {held.surface.thickness > 0.0F ? min(depth, held.surface.thickness) : depth, made.renewed};
}

[[gnu::always_inline]] inline auto material_engraving::operator()(const Surface_state held, const Shown_loss taken) const -> Surface_state {
    const float thickness = held.surface.thickness;
    const Engraved own = cut(held);
    const auto engraved = [&] {
        const Dual<2> depth = thickness > 0.0F ? min(own.made.loss, thickness) : own.made.loss;
        return own.made.relief.left(held)
            .with<&Surface_state::surface, &Surface_state::edge>(own.made.seen(taken).finished(held.surface), max(held.edge, -abs(own.edge)))
            .raised(taken.depth.without_unresolved_variance() - (depth.value > 0.0F ? depth.without_unresolved_variance() : depth));
    };
    const Surface_state face = metal::isfinite(own.edge.value) ? engraved() : held;
    const auto opened = [&](const Surface_state left, const Abraded made) __attribute__((always_inline)) { return pierced(left, Impression{.rise = -made.loss, .pressed = made.renewed}); };
    const auto through = [&] {
        const auto behind = [&](const Surface_location at) { return with<&Surface_location::outward>(at.moved(-at.normal(), thickness), -at.outward); };
        const auto parted = [&](const Surface_state whole) __attribute__((always_inline)) {
            const float gone = 1.0F - safe_div(whole.surface.opacity, face.surface.opacity, 1.0F);
            return whole.with<&Surface_state::surface>(with<&shading_surface_properties::opacity>(whole.surface, face.surface.opacity * (1.0F - taken.over(gone))));
        };
        const Surface_state first = opened(face, own.made);
        return opened(taken.struck < 1.0F ? parted(first) : first, cut(held.with<&Surface_state::site, &Surface_state::stock>(behind(held.site), behind(held.stock))).made);
    };
    return thickness > 0.0F ? through() : face;
}

#endif
