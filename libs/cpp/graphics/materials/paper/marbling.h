#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_marbling_throw {
    packed_float3 color COLOR("Color of a full coat of the paint on white paper, linear Rec.709");
    float hiding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the paper's own color that coat covers, 0 for a dye or thin ink and 1 for body color");
    float drop PARAMETER(parameter_unit_meter, 0.0005F, 1.0F, "Diameter the widest drop spreads to") USUAL(0.005F, 0.08F);
    float least PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Diameter of the smallest drop over that, near 0 for paint shaken off a whisk") USUAL(0.2F, 0.8F);
    float cover PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Share of the bath its drops take. They push the colors thrown before aside, down to veins") USUAL(0.1F, 0.6F);
    uint32_t rings PARAMETER(parameter_unit_one, 1, 63, "Drops let fall one after another in each place, every other one clear, which leaves rings");
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/coverage.h"
    auto lifted(const struct Floating_paint above, const uint field) const -> Floating_paint;
#endif
} material_marbling_throw;

ROWS(material_marbling_throw);

typedef struct material_marbling_comb {
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance from one tooth to the next, 0 for no comb") USUAL(0.002F, 0.05F);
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

ROWS(material_marbling_comb);

typedef struct ROLE(finish, 0.2F) material_marbling {
    material_marbling_throw_rows colors MEANING("Paints in the order they are thrown on the bath");
    material_marbling_comb_rows combs MEANING("Combs in the order they are drawn through them");
    float drift PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Standard deviation of the distance currents carry the colors before a comb meets them") USUAL(0.0F, 0.02F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between two such currents") USUAL(0.02F, 0.3F);
    float strength PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Paint the sheet lifts, in full coats") USUAL(0.5F, 1.5F);
    float rocking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that paint which gathers in bands, where the sheet was rocked as it was laid down") USUAL(0.0F, 0.6F);
    float band PARAMETER(parameter_unit_meter, 0.001F, 1.0F, "Distance from band to band") USUAL(0.005F, 0.04F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the bands run in");
    uint32_t seed MEANING("Draw of the drops and currents");
    STAGE
} material_marbling;

#ifdef __METAL_VERSION__

#include "graphics/shading/color/pigment.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/sheets.h"

struct Floating_paint {
    Dual_vector<2, 2> place;
    float4 color = 0.0F;
    float painted = 0.0F;
    float open = 1.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_marbling_throw::lifted(const Floating_paint above, const uint field) const -> Floating_paint {
    constexpr float tightest = 1.06F;
    constexpr float roomiest = 0.35F;
    constexpr float loosened = 0.8F;
    const float widest = 0.5F * drop;
    const float area = M_PI_F * (1.0F + least + least * least) / 3.0F;
    const float densest = loosened * area / (4.0F * tightest * tightest);
    const float left = metal::log(1.0F - cover);
    const Steps<32U> passes(metal::ceil(left / metal::log(1.0F - densest)));
    const float taken = -expm1(left / float(metal::max(passes.count, 1U)));
    const float side = widest * metal::sqrt(area / metal::max(taken, FLT_EPSILON));
    const float reach = metal::max(tightest * widest, roomiest * side);

    return fold(passes, above, [&](const uint pass, const Floating_paint held) -> Floating_paint {
        const uint stream = branch(field, pass);
        const float2 heading = bearing(math_golden_angle * unit_draws(stream).x);
        const Dual_vector<2, 2> turned = held.place.turned<2>(heading);
        const float2 cell = metal::floor(turned.value() / side);
        const float4 draw = unit_draws(int2(cell), stream);
        const float2 middle = (cell + 0.5F) * side + (draw.xy - 0.5F) * (side - 2.0F * reach);
        const Dual_vector<2, 2> offset = turned - middle;
        const Dual<2> away = length(offset);
        const float radius = widest * metal::mix(least, 1.0F, draw.z);
        const float seen = frequency_clamp(metal::length(away.slope) / drop);
        const auto ringed = [&] {
            const Dual<2> order = squared(away * (1.0F / radius)) * float(rings);
            const float border = metal::clamp(metal::rint(order.value), 0.0F, float(rings - 1U));
            const Dual<2> beyond = order - border;
            const bool outward = metal::fract(0.5F * border) == 0.0F;
            return metal::mix(0.5F, shape_coverage(outward ? -beyond : beyond).value, frequency_clamp(metal::length(order.slope)));
        };
        const auto pushed = [&] {
            const float room = reach * reach - radius * radius;
            const Dual<2> spread = sqrt(max(squared(away) - radius * radius, FLT_MIN) * (reach * reach / room)) / away;
            return (offset * mix(Dual<2>(1.0F), spread, Dual<2>(seen)) + middle).turned<2>(float2(heading.x, -heading.y));
        };
        const float covered = metal::mix(taken, shape_coverage(away - radius).value, seen);
        const float share = held.open * covered * (rings > 1U ? ringed() : 1.0F);
        const bool beside = away.value > radius && away.value < reach;
        return {beside ? pushed() : held.place, held.color + float4(float3(color), hiding) * share, held.painted + share, held.open * (1.0F - covered)};
    });
}

[[gnu::always_inline]] inline auto material_marbling_comb::undone(const Dual_vector<2, 2> place) const -> Dual_vector<2, 2> {
    const auto drawn = [&]() -> Dual_vector<2, 2> {
        const float2 heading = bearing(direction);
        const float2 aside(-heading.y, heading.x);
        const Dual<2> run = dot(place, heading);
        const auto swayed = [&](const Dual<2> along) { return wave > 0.0F ? cospi(along * (2.0F / wavelength)) * wave : Dual<2>(); };
        const Dual<2> teeth = (dot(place, aside) - swayed(run)) * (1.0F / pitch);
        const float line = metal::floor(teeth.value);
        const Dual<2> between = teeth - line;
        const auto dragged = [&](const Dual<2> away, const float tooth) {
            const float way = alternating != 0U ? metal::cospi(tooth) : 1.0F;
            return powr(max(1.0F - away, 0.0F), sharpness) * (way * pull);
        };
        const Dual<2> before = run - dragged(between, line) - dragged(1.0F - between, line + 1.0F);
        const Dual<2> across = teeth * pitch + swayed(before);
        return {{{before * heading.x + across * aside.x, before * heading.y + across * aside.y}}};
    };
    return pitch > 0.0F ? drawn() : place;
}

inline auto material_marbling::operator()(const Surface_state held) const -> Surface_state {
    constexpr float covering = 4.0F;
    constexpr float spent = 1.0F / 256.0F;
    const Surface_location at = held.stock;
    const Dual_vector<2, 2> laid{{{plane_axis(at, float2(1.0F, 0.0F)), plane_axis(at, float2(0.0F, 1.0F))}}};
    const auto combed = fold(Steps<field_rows_limit>(combs.count), laid, [&](const uint index, const Dual_vector<2, 2> place) {
        const material_marbling_comb comb = combs.first[combs.count - 1U - index];
        return comb.undone(place);
    });
    const auto carried = [&]() -> Dual_vector<2, 2> {
        const Surface_location bath{float3(combed.value(), 0.0F), float3(combed[0].slope.x, combed[1].slope.x, 0.0F), float3(combed[0].slope.y, combed[1].slope.y, 0.0F)};
        const auto current = [&](const uint stream) { return undulation(bath, float3(reach), branch(seed, stream)) * drift; };
        return {{{combed[0] + current(0U), combed[1] + current(1U)}}};
    };
    const Floating_paint paint = fold(
        Steps<field_rows_limit>(colors.count),
        Floating_paint{.place = drift > 0.0F ? carried() : combed},
        [&](const uint index, const Floating_paint above) {
            const uint order = colors.count - 1U - index;
            const material_marbling_throw thrown = colors.first[order];
            return thrown.lifted(above, branch(seed, 2U + order));
        },
        [](const Floating_paint above) { return above.open > spent; });

    const auto lifted = [&] {
        const float4 mean = paint.color / paint.painted;
        const Dual<2> rocked =
            rocking > 0.0F ? cospi((plane_axis(at, float2(-metal::sin(direction), metal::cos(direction))) + undulation(at, float3(2.0F * band), branch(seed, 1U)) * (0.2F * band)) * (2.0F / band))
                           : Dual<2>();
        const Band_spectrum seen = Band_spectrum::reflecting(mean.rgb);
        const auto absorbed = [&](const float4 band_color) {
            const float4 shown = metal::max(band_color, 0x1p-10F);
            return metal::mix(-0.5F * metal::log(shown), kubelka_munk_ratio(shown) * covering, mean.a);
        };
        const Pigment coat = Pigment{seen.mapped(absorbed), covering * mean.a} * (strength * (1.0F + rocking * rocked.value));
        const shading::Sheet bare = shading::sheet_light(held.surface);
        return shading::lit_through(held.surface, bare * (1.0F - paint.painted) + laid_over(shading::layer_light(coat), bare) * paint.painted);
    };
    return paint.painted > 0.0F ? held.with<&Surface_state::surface>(lifted()) : held;
}

#endif
