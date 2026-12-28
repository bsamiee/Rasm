#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(color) material_marbling_drop {
    packed_float3 color COLOR("Color of a full coat of the paint on white paper, linear Rec.709. White without hiding is gall or clear water, which leaves the paper bare");
    float hiding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the paper's own color that coat covers, 0 for a dye or thin ink and 1 for body color");
    float size PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Diameter the widest one spreads to on a clear bath") USUAL(0.002F, 0.05F);
} material_marbling_drop;

ROWS(material_marbling_drop);

typedef struct SUBJECT(pattern) material_marbling_throw {
    material_marbling_drop_rows drops MEANING("Drops let fall one into the other in each place, every one pushing those before it out to a ring");
    uint32_t repeats PARAMETER(parameter_unit_one, 0, 62, "Further times they fall there in turn, as ink and clear water do for suminagashi");
    uint32_t combed PARAMETER(parameter_unit_one, 0, 65535, "Combs drawn before they fall, 0 for paint thrown on a still bath");
    float least PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Diameter in the smallest place over that in the widest, near 0 for paint shaken off a whisk") USUAL(0.2F, 1.0F);
    float cover PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Share of the bath they take when thrown anywhere, 0 for places in rows. They push the paint thrown before aside, down to veins")
        USUAL(0.1F, 0.6F);
    packed_float2 pitch PARAMETER(
        parameter_unit_meter, 0.0F, 10.0F, "Distance from place to place to the right and down, 0 for one alone along that side. Rows of a color lie across the rake that draws them out to bands")
        USUAL(0.01F, 0.1F);
    packed_float2 place PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Where the first of those places lies");
    float stray PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Standard deviation of the hand from them") USUAL(0.0F, 0.003F);
#ifdef __METAL_VERSION__
    auto fallen(const struct Floating_paint above, const uint field) const -> Floating_paint;
#endif
} material_marbling_throw;

ROWS(material_marbling_throw);

typedef struct SUBJECT(pattern) material_marbling_gap {
    float width PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance from one tooth to the next") USUAL(0.002F, 0.06F);
} material_marbling_gap;

ROWS(material_marbling_gap);

typedef struct SUBJECT(pattern) material_marbling_comb {
    material_marbling_gap_rows gaps MEANING("Distances between its teeth in order, over and over across the bath, one for an even comb and none for a stylus");
    field_stroke path MEANING("Line a stylus is drawn along from its first place to its last. A period stands a pin in every tile, as in a frame");
    float place PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Distance of the first tooth to the side of the middle");
    float stray PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of a tooth from its place") USUAL(0.0F, 0.001F);
    float pull PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance a tooth drags the paint it touches along its way") USUAL(0.003F, 0.2F);
    float reach PARAMETER(parameter_unit_meter, 0.00005F, 1.0F, "Distance from a tooth or stylus over which that drag falls to 37%, longer for a thick one or thick size") USUAL(0.0005F, 0.015F);
    float trail PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width of the thread of the paint thrown first that runs on behind it") USUAL(0.0F, 0.0003F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the comb is drawn in");
    float wave PARAMETER(parameter_unit_meter, -0.5F, 0.5F, "Farthest the hand sways to the side, below 0 for a comb that starts to the other one") USUAL(0.0F, 0.02F);
    float wavelength PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance from sway to sway") USUAL(0.01F, 0.1F);
#ifdef __METAL_VERSION__
    auto undone(const struct Floating_paint above, const float4 ground, const uint field) const -> Floating_paint;
#endif
} material_marbling_comb;

ROWS(material_marbling_comb);

typedef struct ROLE(finish, 0.2F) SUBJECT(pattern) material_marbling {
    material_marbling_throw_rows throws MEANING("Paints in the order they are thrown on the bath");
    material_marbling_comb_rows combs MEANING("Combs and styluses in the order they are drawn through them");
    float drift PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Standard deviation of the distance currents carry the paint before the first comb meets it") USUAL(0.0F, 0.02F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between two such currents") USUAL(0.02F, 0.3F);
    float strength PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Paint the sheet lifts, in full coats") USUAL(0.5F, 1.5F);
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.0002F, "Thickness of one full coat, which a rub or a scratch goes through before it meets the sheet, 0 for ink that sank in")
        USUAL(0.0F, 0.00001F);
    float rocking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that paint which gathers in bands, where the sheet was rocked as it was laid down") USUAL(0.0F, 0.6F);
    float band PARAMETER(parameter_unit_meter, 0.001F, 1.0F, "Distance from band to band") USUAL(0.005F, 0.04F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the bands run in");
    uint32_t seed SEED("Draw of the drops, the teeth and the currents");
    STAGE
} material_marbling;

#ifdef __METAL_VERSION__

#include "graphics/shading/color/pigment.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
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

    auto over(const float4 paint, const float share) const -> Floating_paint { return {place, color + paint * (open * share), painted + open * share, open * (1.0F - share)}; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_marbling_throw::fallen(const Floating_paint above, const uint field) const -> Floating_paint {
    constexpr float tightest = 1.06F;
    constexpr float roomiest = 0.35F;
    constexpr float loosened = 0.8F;
    constexpr float alone = 0x1p20F;
    constexpr float rounding = 0x1p-12F;
    const Steps<field_rows_limit> count(drops.count);
    const float turns = float(1U + repeats);
    const float whole = fold(count, 0.0F, [&](const uint index, const float held) { return held + drops.first[index].size * drops.first[index].size; });
    const float full = 0.5F * metal::sqrt(whole * turns);
    const float area = M_PI_F * (1.0F + least + least * least) / 3.0F;
    const bool anywhere = cover > 0.0F;
    const float left = metal::log(1.0F - cover);
    const Steps<32U> passes(anywhere ? metal::ceil(left / metal::log(1.0F - loosened * area / (4.0F * tightest * tightest))) : 1.0F);
    const float2 side = anywhere ? float2(full * metal::sqrt(area / -expm1(left / float(passes.count)))) : metal::select(float2(alone), float2(pitch), float2(pitch) > 0.0F);
    const float nearest = metal::min(side.x, side.y);
    const float widest = metal::min(full, 0.5F * nearest / tightest);
    const float reach = metal::max(tightest * widest, roomiest * nearest);
    const float2 slack = 0.5F * side - reach;
    const float taken = area * widest * widest / (side.x * side.y);

    return fold(passes, above, [&](const uint pass, const Floating_paint held) -> Floating_paint {
        const uint stream = branch(field, pass);
        const float2 heading = anywhere ? bearing(math_golden_angle * unit_draws(stream).x) : float2(1.0F, 0.0F);
        const Dual_vector<2, 2> turned = held.place.turned<2>(heading);
        const float2 cell = metal::rint((turned.value() - float2(place)) / side);
        const float4 draw = unit_draws(int2(cell), stream);
        const float2 strayed = anywhere ? (2.0F * draw.xy - 1.0F) * slack : metal::clamp(stray * normal_draws(int2(cell), stream).xy, -slack, slack);
        const float2 middle = float2(place) + cell * side + strayed;
        const Dual_vector<2, 2> offset = turned - middle;
        const Dual<2> away = length(offset);
        const float radius = widest * metal::mix(least, 1.0F, draw.z);
        const float seen = frequency_clamp(0.5F * metal::length(away.slope) / widest);
        const auto ringed = [&] {
            struct Rings {
                float passed;
                float4 color;
            };

            const Dual<2> order = squared(away * (1.0F / radius)) * turns;
            const float resolved = frequency_clamp(metal::length(order.slope));
            const auto within = [&](const float border) { return border <= 0.0F ? 0.0F : border >= turns - rounding ? 1.0F : shape_coverage(order - border).value; };
            return fold(count, Rings{0.0F, float4(0.0F)}, [&](const uint index, const Rings inner) -> Rings {
                const material_marbling_drop drop = drops.first[drops.count - 1U - index];
                const float share = drop.size * drop.size / whole;
                const float turn = metal::clamp(metal::rint(order.value - inner.passed - 0.5F * share), 0.0F, float(repeats));
                const float drawn = within(turn + inner.passed + share) - within(turn + inner.passed);
                return {inner.passed + share, inner.color + float4(float3(drop.color), drop.hiding) * metal::mix(share, drawn, resolved)};
            }).color;
        };
        const auto pushed = [&] {
            const float room = reach * reach - radius * radius;
            const Dual<2> spread = sqrt(max(squared(away) - radius * radius, FLT_MIN) * (reach * reach / room)) / away;
            return (offset * mix(Dual<2>(1.0F), spread, Dual<2>(seen)) + middle).turned<2>(float2(heading.x, -heading.y));
        };
        const float covered = metal::mix(taken, shape_coverage(away - radius).value, seen);
        const Floating_paint painted = covered > 0.0F ? held.over(ringed(), covered) : held;
        return away.value > radius && away.value < reach ? with<&Floating_paint::place>(painted, pushed()) : painted;
    });
}

[[gnu::always_inline]] inline auto material_marbling_comb::undone(const Floating_paint above, const float4 ground, const uint field) const -> Floating_paint {
    const auto combed = [&]() -> Floating_paint {
        struct Drawn_teeth {
            float passed;
            Dual<2> drag;
            float threads;
        };

        const Steps<field_rows_limit> count(gaps.count);
        const float set = fold(count, 0.0F, [&](const uint index, const float held) { return held + gaps.first[index].width; });
        const float2 heading = bearing(direction);
        const Dual_vector<2, 2> run = above.place.turned<2>(float2(heading.x, -heading.y));
        const auto swayed = [&](const Dual<2> along) { return wave != 0.0F ? cospi(along * (2.0F / wavelength)) * wave : Dual<2>(); };
        const Dual<2> across = run[1] - swayed(run[0]);
        const Drawn_teeth teeth = fold(count, Drawn_teeth{0.0F, 0.0F, 0.0F}, [&](const uint index, const Drawn_teeth held) -> Drawn_teeth {
            const Dual<2> from = across - (place + held.passed);
            const float before = metal::floor(from.value / set);
            const auto dragged = [&](const Drawn_teeth beside, const float number) -> Drawn_teeth {
                const float strayed = stray * normal_draws(int2(int(number), int(index)), field).x;
                const Dual<2> away = abs(from - (number * set + strayed));
                return {beside.passed, beside.drag + exp(away * (-1.0F / reach)), metal::max(beside.threads, outline_coverage(away, trail).value)};
            };
            const Drawn_teeth both = dragged(dragged(held, before), before + 1.0F);
            return {held.passed + gaps.first[index].width, both.drag, both.threads};
        });
        const Dual<2> start = run[0] + teeth.drag * (pull / expm1(-set / reach));
        return with<&Floating_paint::place>(above.over(ground, teeth.threads), Dual_vector<2, 2>{{{start, across + swayed(start)}}}.turned<2>(heading));
    };
    const auto traced = [&] {
        constexpr float farthest = 12.0F;
        const Path_tree tree = path.tree();
        const uint last = tree.held->waypoint_count;
        const float2 tile(path.period);
        const auto beside = [&](const Dual_vector<2, 2> point, const float2 tip) {
            const float2 copies = metal::rint(safe_div(point.value() - tip, tile));
            return point - (tip + copies * tile);
        };
        return fold(Steps<field_rows_limit>(last), above, [&](const uint index, const Floating_paint held) -> Floating_paint {
            const field_waypoint to = tree.waypoints()[last - 1U - index];
            const auto drawn = [&]() -> Floating_paint {
                const float2 end = float3(to.position).xy;
                const float2 start = float3(tree.waypoints()[to.from].position).xy;
                const float span = metal::distance(start, end);
                const float2 heading = safe_normalize(end - start);
                const float2 back(heading.x, -heading.y);
                const Dual_vector<2, 2> line = beside(held.place, 0.5F * (start + end)).turned<2>(back);
                const float2 beyond(metal::abs(line[0].value) - 0.5F * span, line[1].value);
                const auto swept = [&]() -> Floating_paint {
                    const Steps<1024U> steps(metal::ceil(2.0F * span / reach));
                    const float stride = span / float(steps.count);
                    const auto left = fold(steps, held.place, [&](const uint step, const Dual_vector<2, 2> point) {
                        const Dual_vector<2, 2> offset = beside(point, end - heading * ((float(step) + 0.5F) * stride)).turned<2>(back);
                        const Dual<2> away = length(offset);
                        const Dual<2> fade = exp(away * (-1.0F / reach));
                        const Dual<2> swirl = safe_div(fade, away * reach);
                        return point - Dual_vector<2, 2>{{{fade - squared(offset[1]) * swirl, offset[0] * offset[1] * swirl}}}.turned<2>(heading) * stride;
                    });
                    return with<&Floating_paint::place>(held.over(ground, beyond.x < 0.0F ? outline_coverage(line[1], trail).value : 0.0F), left);
                };
                return span > 0.0F && metal::length(float2(metal::max(beyond.x, 0.0F), beyond.y)) < farthest * reach ? swept() : held;
            };
            return to.from != field_none ? drawn() : held;
        });
    };
    return gaps.count > 0U ? combed() : path.waypoints.count > 1U ? traced() : above;
}

inline auto material_marbling::operator()(const Surface_state held) const -> Surface_state {
    constexpr float covering = 4.0F;
    constexpr float spent = 1.0F / 256.0F;

    struct Worked_bath {
        Floating_paint paint;
        uint left;
    };

    const Surface_location at = held.stock;
    const auto ground = [&] {
        const material_marbling_drop_rows first = throws.first[0].drops;
        const auto own = [&] { return float4(float3(first.first[first.count - 1U].color), first.first[first.count - 1U].hiding); };
        return first.count > 0U ? own() : float4(float3(1.0F), 0.0F);
    };
    const auto carried = [&](const Floating_paint paint) {
        const Surface_location bath = Surface_location::of({{{paint.place[0], paint.place[1], Dual<2>()}}});
        const auto current = [&](const uint stream) { return undulation(bath, float3(reach), branch(seed, stream)) * drift; };
        return with<&Floating_paint::place>(paint, paint.place + Dual_vector<2, 2>{{{current(0U), current(1U)}}});
    };
    const auto stilled = [&](const Worked_bath bath, const uint until) {
        return fold(Steps<field_rows_limit>(bath.left - until), bath.paint, [&](const uint index, const Floating_paint paint) {
            const uint order = bath.left - 1U - index;
            const auto uncombed = [&] {
                const material_marbling_comb comb = combs.first[order - 1U];
                return comb.undone(paint, ground(), branch(seed, ~order));
            };
            return order > 0U ? uncombed() : drift > 0.0F ? carried(paint) : paint;
        });
    };
    const Dual_vector<2, 2> laid{{{plane_axis(at, float2(1.0F, 0.0F)), plane_axis(at, float2(0.0F, 1.0F))}}};
    const Floating_paint paint = fold(
        Steps<field_rows_limit>(throws.count),
        Worked_bath{{.place = laid}, combs.count + 1U},
        [&](const uint index, const Worked_bath bath) -> Worked_bath {
            const uint order = throws.count - 1U - index;
            const material_marbling_throw thrown = throws.first[order];
            const uint until = metal::min(thrown.combed + uint(thrown.combed > 0U), bath.left);
            return {thrown.fallen(stilled(bath, until), branch(seed, 2U + order)), until};
        },
        [](const Worked_bath bath) {
            return bath.paint.open > spent;
        }).paint;

    const auto lifted = [&]() -> Surface_state {
        const float4 mean = paint.color / paint.painted;
        const Dual<2> rocked =
            rocking > 0.0F ? cospi((plane_axis(at, float2(-metal::sin(direction), metal::cos(direction))) + undulation(at, float3(2.0F * band), branch(seed, 1U)) * (0.2F * band)) * (2.0F / band))
                           : Dual<2>();
        const Band_spectrum seen = Band_spectrum::reflecting(mean.rgb);
        const auto absorbed = [&](const float4 band_color) {
            const float4 shown = metal::max(band_color, 0x1p-10F);
            return metal::mix(-0.5F * metal::log(shown), kubelka_munk_ratio(shown) * covering, mean.a);
        };
        const float coats = strength * (1.0F + rocking * rocked.value);
        const Dual<2> left = max(thickness * coats - held.surroundings.worn, 0.0F);
        const Pigment coat = Pigment{seen.mapped(absorbed), covering * mean.a} * (thickness > 0.0F ? left.value / thickness : coats);
        const shading::Sheet bare = shading::sheet_light(held.surface);
        const auto marbled = shading::lit_through(held.surface, bare * (1.0F - paint.painted) + laid_over(shading::layer_light(coat), bare) * paint.painted);
        return held.with<&Surface_state::surface>(marbled).raised(left * paint.painted);
    };
    return paint.painted > 0.0F ? lifted() : held;
}

#endif
