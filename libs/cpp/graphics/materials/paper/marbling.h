#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_marbling_combs = 3, material_marbling_colors = 6 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_marbling_comb {
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between the teeth, 0 for no comb") USUAL(0.002F, 0.05F);
    float pull PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance a tooth drags the color along its path") USUAL(0.005F, 0.08F);
    float sharpness PARAMETER(parameter_unit_one, 1.0F, 32.0F, "How closely the drag hugs a tooth, a straight fall to the next one at 1") USUAL(1.0F, 6.0F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the comb is drawn in");
    float wave PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Farthest the hand sways to the side") USUAL(0.0F, 0.02F);
    float wavelength PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance from sway to sway") USUAL(0.01F, 0.1F);
    uint32_t alternating PARAMETER(parameter_unit_one, 0, 1, "All teeth drag one way at 0, every other one the opposite way at 1, as a comb drawn back between its own lines");
#ifdef __METAL_VERSION__
    auto undone(const Dual_vector<2, 2> place) const -> Dual_vector<2, 2>;
#endif
} material_marbling_comb;

typedef struct material_marbling_color {
    packed_float3 color COLOR("Color of the paint on white paper, linear Rec.709");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Drops of this color against those of the others, 0 for none");
} material_marbling_color;

typedef struct ROLE(finish, 0.2F) material_marbling {
    material_marbling_color colors MEANING("Paints dropped on the bath")[material_marbling_colors];
    material_marbling_comb combs MEANING("Combs drawn through them in order")[material_marbling_combs];
    float drop PARAMETER(parameter_unit_meter, 0.0005F, 1.0F, "Diameter the widest drop spreads to") USUAL(0.005F, 0.08F);
    float crowding PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Area of all drops over that of the bath, the paper showing where none fell") USUAL(1.0F, 4.0F);
    float strength PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Paint the sheet lifts, 1 for the color as stated") USUAL(0.5F, 1.5F);
    uint32_t seed MEANING("Draw of the drops");
    STAGE
} material_marbling;

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/diffuse.h"
#include "graphics/shading/surfaces/location.h"
#include "optics.h"

struct Floating_paint {
    float3 color = 0.0F;
    float covered = 0.0F;
    float order = 0.0F;

    friend auto operator*(const Floating_paint a, const float share) -> Floating_paint { return {a.color * share, a.covered * share, a.order}; }

    friend auto operator+(const Floating_paint below, const Floating_paint above) -> Floating_paint {
        return {above.color + below.color * (1.0F - above.covered), above.covered + below.covered * (1.0F - above.covered), metal::max(below.order, above.order)};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_marbling_comb::undone(const Dual_vector<2, 2> place) const -> Dual_vector<2, 2> {
    const auto drawn = [&]() -> Dual_vector<2, 2> {
        const float2 heading = bearing(direction);
        const float2 aside(-heading.y, heading.x);
        const Dual<2> run = dot(place, heading);
        const auto swayed = [&](const Dual<2> along) { return wave > 0.0F ? cospi(along * (2.0F / wavelength)) * wave : Dual<2>(); };
        const Dual<2> teeth = (dot(place, aside) - swayed(run)) * (1.0F / spacing);
        const float line = metal::floor(teeth.value);
        const Dual<2> between = teeth - line;
        const auto dragged = [&](const Dual<2> away, const float tooth) {
            const float way = alternating != 0U ? metal::cospi(tooth) : 1.0F;
            return powr(max(1.0F - away, 0.0F), sharpness) * (way * pull);
        };
        const Dual<2> before = run - dragged(between, line) - dragged(1.0F - between, line + 1.0F);
        const Dual<2> across = teeth * spacing + swayed(before);
        return {{{before * heading.x + across * aside.x, before * heading.y + across * aside.y}}};
    };
    return spacing > 0.0F ? drawn() : place;
}

inline auto material_marbling::operator()(const Surface_state held) const -> Surface_state {
    const Surface_location at = held.stock;
    const Dual_vector<2, 2> lifted{{{plane_axis(at, float2(1.0F, 0.0F)), plane_axis(at, float2(0.0F, 1.0F))}}};
    const auto bath = fold(Steps<material_marbling_combs>(), lifted, [&](const uint index, const Dual_vector<2, 2> place) { return combs[material_marbling_combs - 1U - index].undone(place); });
    const Surface_location source{float3(bath.value(), 0.0F), float3(bath[0].slope.x, bath[1].slope.x, 0.0F), float3(bath[0].slope.y, bath[1].slope.y, 0.0F)};

    const Steps<material_marbling_colors> choices;
    const float4 mixed = fold(choices, float4(0.0F), [&](const uint index, const float4 sum) { return sum + float4(float3(colors[index].color), 1.0F) * colors[index].share; });
    const float3 mean = safe_div(mixed.rgb, float3(mixed.a));
    const auto dropped = [&](const Floating_paint paint, const Boolean_element<2> drop) {
        const uint chosen = weighted_index(choices, drop.draw.x, mixed.a, [&](const uint index) { return float(colors[index].share); });
        const float covered = coverage(length(drop.local) - 1.0F).value;
        const Floating_paint own{float3(colors[chosen].color) * covered, covered, drop.draw.w};
        return own.order > paint.order ? paint + own : own + paint;
    };
    const auto settled = [&](const Floating_paint paint, const Floating_paint drops, const Boolean_level level) {
        const float unseen = level.covered().value;
        return paint + Floating_paint{mean * unseen, unseen} + drops * level.seen;
    };
    const Boolean_model law{.share = mixed.a > 0.0F ? crowding : 0.0F, .size = drop, .least = 0.35F, .ratio = 0.45F, .levels = 3U};
    const Floating_paint paint = boolean_fold<2>(law, source, seed, Floating_paint{}, dropped, settled);
    const shading::Sheet bare = sheet_light(held.surface);
    const float3 passed = metal::powr(metal::max(safe_div(paint.color, float3(paint.covered), float3(1.0F)), FLT_MIN), float3(0.5F * strength));
    return held.with<&Surface_state::surface>(lit_through(held.surface, bare * (1.0F - paint.covered) + laid_over({float3(0.0F), passed}, bare) * paint.covered));
}

#endif
