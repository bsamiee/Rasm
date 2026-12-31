#pragma once

#include "data/parameters/vectors.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/sheets.h"
#endif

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
    float cover PARAMETER(parameter_unit_one,
        0.0F,
        0.95F,
        "Share of the bath they take when thrown anywhere, 0 for places in rows. They press each other flat and the paint thrown before into a net, thin between two and wide where more meet")
        USUAL(0.1F, 0.9F);
    float paling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its paint a drop draws in from its edge to its middle, which darkens, as in a tiger's eye") USUAL(0.0F, 0.8F);
    packed_float2 pitch PARAMETER(
        parameter_unit_meter, 0.0F, 10.0F, "Distance from place to place to the right and down, 0 for one alone along that side. Rows of a color lie across the rake that draws them out to bands")
        USUAL(0.01F, 0.1F);
    packed_float2 place PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Where the first of those places lies");
    float stray PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Standard deviation of the hand from them") USUAL(0.0F, 0.003F);
#ifdef __METAL_VERSION__
    auto fallen(const struct Floating_paint& above, const uint field) const -> Floating_paint;
#endif
} material_marbling_throw;

ROWS(material_marbling_throw);

typedef struct SUBJECT(pattern) material_marbling_gap {
    float width PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance from one tooth to the next") USUAL(0.002F, 0.06F);
} material_marbling_gap;

ROWS(material_marbling_gap);

typedef struct SUBJECT(pattern) material_marbling_comb {
    material_marbling_gap_rows gaps MEANING("Distances between its teeth in order, over and over across the bath, one for an even comb and none for a stylus or a breath");
    field_stroke path MEANING("Line a stylus is drawn along from its first place to its last, none for a breath or a current. A period stands a pin in every tile, as in a frame");
    float place PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Distance of the first tooth to the side of the middle");
    float stray PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of a tooth from its place") USUAL(0.0F, 0.001F);
    float pull PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance a tooth drags the paint it touches along its way, or standard deviation of the way a breath carries it") USUAL(0.003F, 0.2F);
    float reach PARAMETER(
        parameter_unit_meter, 0.00005F, 10.0F, "Distance from a tooth or stylus over which that drag falls to 37%, longer for a thick one or thick size, or from one current of a breath to the next")
        USUAL(0.0005F, 0.3F);
    float trail PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width of the thread of the paint thrown first that runs on behind it") USUAL(0.0F, 0.0003F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the comb is drawn in");
    float wave PARAMETER(parameter_unit_meter, -0.5F, 0.5F, "Farthest the hand sways to the side, below 0 for a comb that starts to the other one") USUAL(0.0F, 0.02F);
    float wavelength PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance from sway to sway") USUAL(0.01F, 0.1F);
#ifdef __METAL_VERSION__
    auto undone(const struct Floating_paint& above, const float4 ground, const uint field) const -> Floating_paint;
#endif
} material_marbling_comb;

ROWS(material_marbling_comb);

typedef struct ROLE(finish, 0.2F) SUBJECT(pattern) material_marbling {
    material_marbling_throw_rows throws MEANING("Paints in the order they are thrown on the bath");
    material_marbling_comb_rows combs MEANING("Combs, styluses and breaths in the order they are drawn through them");
    float strength PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Paint the sheet lifts, in full coats. A sheet rocked as it is laid down takes it in waves") USUAL(0.5F, 1.5F);
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.0002F, "Thickness of one full coat, which a rub or a scratch goes through before it meets the sheet, 0 for ink that sank in")
        USUAL(0.0F, 0.00001F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Depth of a hollow between the fibers the paint still reaches, missing deeper ones as specks, 0 for every hollow") USUAL(0.0F, 0.00005F);
    uint32_t seed SEED("Draw of the drops, the teeth and the breaths");
    STAGE
} material_marbling;

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Floating_drop {
    Dual_vector<2, 2> offset MEANING("Way here from its middle");
    Dual<2> inside MEANING("Meters to its edge, below 0 past it");
    Dual<2> pushing MEANING("Meters to where it pushes no more, 0 beyond");
    float share MEANING("Share of the bath drops like it take");
};

struct Floating_paint {
    Dual_vector<2, 2> place;
    float4 color = 0.0F;
    float painted = 0.0F;
    float coats MEANING("Paint over a full coat, times the area it lies on") = 0.0F;
    float open = 1.0F;

    auto over(const float4 paint, const float share, const float thick = 1.0F) const -> Floating_paint {
        return {place, color + paint * (open * share), painted + open * share, coats + open * share * thick, open * (1.0F - share)};
    }

    [[gnu::always_inline]] auto bath(const float size, const uint field) const -> Place<2, 2, true> { return placed(place, field).scaled(1.0F / size); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_marbling_throw::fallen(const Floating_paint& above, const uint field) const -> Floating_paint {
    const Steps<field_rows_limit> count(drops.count);
    const float turns = float(1U + repeats);
    const float whole = fold(count, 0.0F, [&](const uint index, const float held) { return held + drops.first[index].size * drops.first[index].size; });
    const float widest = 0.5F * metal::sqrt(whole * turns);
    const auto pressed = [&]() __attribute__((always_inline)) -> Floating_drop {
        constexpr float unevenness = 0.8F;
        constexpr float rounding = 0.35F;
        const float unlike = 1.0F - least * least;
        const float spacing = widest * metal::sqrt(M_PI_F * (1.0F + least + least * least) / (3.0F * cover));
        const auto at = above.bath(spacing, field);
        const auto found = Cells<Euclidean_norm, 1U>{{}, 1.0F, unlike}(at);
        const Dual<2> inside = found.face(Cell_walls{0.0F, unevenness * cover, rounding}.covering(1.0F - cover, unlike));
        const Dual<2> pushing = inside.value < 0.0F ? max(found.lifted(found.nearest_wall().gap), 0.0F) : Dual<2>();
        return {(at.at - (at.at.value() + found.first.from)) * spacing, inside * spacing, pushing * spacing, cover};
    };
    const auto placed = [&]() __attribute__((always_inline)) -> Floating_drop {
        constexpr float tightest = 1.06F;
        constexpr float roomiest = 0.35F;
        constexpr float alone = 0x1p20F;
        const float2 side = metal::select(float2(alone), float2(pitch), float2(pitch) > 0.0F);
        const float nearest = metal::min(side.x, side.y);
        const float full = metal::min(widest, 0.5F * nearest / tightest);
        const float reach = metal::max(tightest * full, roomiest * nearest);
        const float2 slack = 0.5F * side - reach;
        const float2 cell = metal::rint((above.place.value() - float2(place)) / side);
        const Dual_vector<2, 2> offset = above.place - (float2(place) + cell * side + metal::clamp(stray * normal_draws(int2(cell), field).xy, -slack, slack));
        const Dual<2> away = length(offset);
        const float radius = full * metal::mix(least, 1.0F, unit_draws(int2(cell), field).z);
        return {offset, radius - away, max(reach - away, 0.0F), M_PI_F * radius * radius / (side.x * side.y)};
    };
    const Floating_drop drop = cover > 0.0F ? by_reference(pressed) : by_reference(placed);
    const Dual<2> away = length(drop.offset);
    const Dual<2> edge = max(away + drop.inside, away * 0x1p-8F);
    const float seen = frequency_clamp(0.5F * metal::length(away.slope) / widest);
    const float covered = metal::mix(drop.share, shape_coverage(-drop.inside).value, seen);

    const auto ringed = [&] {
        struct Rings {
            float passed = 0.0F;
            float4 color = 0.0F;
        };

        constexpr float rounding = 0x1p-12F;
        const Dual<2> order = squared(away / edge) * turns;
        const float resolved = frequency_clamp(metal::length(order.slope));
        const auto within = [&](const float border) { return border <= 0.0F ? 0.0F : border >= turns - rounding ? 1.0F : shape_coverage(order - border).value; };
        const Rings rings = fold(count, Rings{}, [&](const uint index, const Rings inner) -> Rings {
            const material_marbling_drop own = drops.first[drops.count - 1U - index];
            const float share = own.size * own.size / whole;
            const float turn = metal::clamp(metal::rint(order.value - inner.passed - 0.5F * share), 0.0F, float(repeats));
            const float drawn = within(turn + inner.passed + share) - within(turn + inner.passed);
            return {inner.passed + share, inner.color + float4(float3(own.color), own.hiding) * metal::mix(share, drawn, resolved)};
        });
        return above.over(rings.color, covered, 1.0F + paling * seen * (1.0F - 2.0F * metal::saturate(order.value / turns)));
    };
    const Floating_paint painted = covered > 0.0F ? ringed() : above;
    const auto pushed = [&] {
        const Dual<2> border = squared(away + drop.pushing);
        const Dual<2> squeezed = max(squared(away) - squared(edge), FLT_MIN) * border / max(border - squared(edge), FLT_MIN);
        return with<&Floating_paint::place>(painted, above.place + drop.offset * ((sqrt(squeezed) / away - 1.0F) * seen));
    };
    return drop.inside.value < 0.0F && drop.pushing.value > 0.0F ? pushed() : painted;
}

inline auto material_marbling_comb::undone(const Floating_paint& above, const float4 ground, const uint field) const -> Floating_paint {
    const auto combed = [&]() -> Floating_paint {
        struct Drawn_teeth {
            float passed = 0.0F;
            Dual<2> drag = 0.0F;
            float threads = 0.0F;
        };

        const float set = fold(Steps<field_rows_limit>(gaps.count), 0.0F, [&](const uint index, const float held) { return held + gaps.first[index].width; });
        const float2 heading = bearing(direction);
        const Dual_vector<2, 2> run = above.place.turned<2>(float2(heading.x, -heading.y));
        const auto swayed = [&](const Dual<2> along) __attribute__((always_inline)) { return wave != 0.0F ? cospi(along * (2.0F / wavelength)) * wave : Dual<2>(); };
        const Dual<2> across = run[1] - swayed(run[0]);
        const Drawn_teeth teeth = fold(Steps<2U * field_rows_limit>(2U * gaps.count), Drawn_teeth{}, [&](const uint index, const Drawn_teeth held) -> Drawn_teeth {
            const uint gap = index / 2U;
            const float beyond = float(index % 2U);
            const Dual<2> from = across - (place + held.passed);
            const float number = metal::floor(from.value / set) + beyond;
            const Dual<2> away = abs(from - (number * set + stray * normal_draws(int2(int(number), int(gap)), field).x));
            return {held.passed + beyond * gaps.first[gap].width, held.drag + exp(away * (-1.0F / reach)), metal::max(held.threads, outline_coverage(away, trail).value)};
        });
        const Dual<2> start = run[0] + teeth.drag * (pull / expm1(-set / reach));
        return with<&Floating_paint::place>(above.over(ground, teeth.threads), Dual_vector<2, 2>{{{start, across + swayed(start)}}}.turned<2>(heading));
    };
    const auto traced = [&] {
        constexpr float farthest = 12.0F;
        const Path_tree tree = path.tree();
        const uint last = tree.held->waypoint_count;
        return fold(Steps<field_rows_limit>(last), above, [&](const uint index, const Floating_paint& held) -> Floating_paint {
            const field_waypoint to = tree.waypoints()[last - 1U - index];
            const float2 end = float3(to.position).xy;
            const float2 start = to.from != field_none ? float3(tree.waypoints()[to.from].position).xy : end;
            const float span = metal::distance(start, end);
            const float2 heading = safe_normalize(end - start);
            const float2 back(heading.x, -heading.y);
            const Dual_vector<2, 2> line = from_nearest(held.place - 0.5F * (start + end), path.period).turned<2>(back);
            const float beyond = metal::abs(line[0].value) - 0.5F * span;
            const auto swept = [&]() -> Floating_paint {
                const Steps<1024U> steps(metal::ceil(2.0F * span / reach));
                const float stride = span / float(steps.count);
                const auto left = fold(steps, held.place, [&](const uint step, const Dual_vector<2, 2> point) {
                    const Dual_vector<2, 2> offset = from_nearest(point - (end - heading * ((float(step) + 0.5F) * stride)), path.period).turned<2>(back);
                    const Dual<2> away = length(offset);
                    const Dual<2> fade = exp(away * (-1.0F / reach));
                    const Dual<2> swirl = safe_div(fade, away * reach);
                    return point - Dual_vector<2, 2>{{{fade - squared(offset[1]) * swirl, offset[0] * offset[1] * swirl}}}.turned<2>(heading) * stride;
                });
                return with<&Floating_paint::place>(held.over(ground, beyond < 0.0F ? outline_coverage(line[1], trail).value : 0.0F), left);
            };
            return span > 0.0F && metal::length(float2(metal::max(beyond, 0.0F), line[1].value)) < farthest * reach ? swept() : held;
        });
    };
    const auto breathed = [&] {
        const auto current = [&](const uint stream) { return gradient_noise(stream)(above.bath(reach, field)) * pull; };
        return with<&Floating_paint::place>(above, above.place + Dual_vector<2, 2>{{{current(0U), current(1U)}}});
    };
    return gaps.count > 0U ? combed() : path.waypoints.count > 1U ? traced() : pull > 0.0F ? breathed() : above;
}

[[gnu::always_inline]] inline auto material_marbling::operator()(const Surface_state held) const -> Surface_state {
    constexpr float covering = 4.0F;
    constexpr float spent = 1.0F / 256.0F;

    struct Worked_bath {
        Floating_paint paint;
        uint left;
    };

    const auto thrown = [&](const uint index, const Worked_bath bath) __attribute__((always_inline)) -> Worked_bath {
        const uint order = throws.count - 1U - index;
        const material_marbling_throw last = throws.first[order];
        const uint until = metal::min(last.combed, bath.left);
        const Floating_paint stilled = fold(Steps<field_rows_limit>(bath.left - until), bath.paint, [&](const uint drawn, const Floating_paint& paint) {
            const material_marbling_drop_rows first = throws.first[0].drops;
            const material_marbling_drop ground = first.first[first.count - 1U];
            const uint number = bath.left - 1U - drawn;
            const material_marbling_comb comb = combs.first[number];
            return comb.undone(paint, float4(float3(ground.color), ground.hiding), branch(seed, ~number));
        });
        return {last.drops.count > 0U ? last.fallen(stilled, branch(seed, order)) : stilled, until};
    };
    const Worked_bath still{{.place = in_plane(held.stock)}, throws.count > 0U && throws.first[0].drops.count > 0U ? combs.count : 0U};
    const Floating_paint paint = fold(Steps<field_rows_limit>(throws.count), still, thrown, [](const Worked_bath& bath) { return bath.paint.open > spent; }).paint;

    const auto lifted = [&]() __attribute__((always_inline)) -> Surface_state {
        const float4 mean = paint.color / paint.painted;
        const float coats = strength * paint.coats / paint.painted;
        const float left = coats * (1.0F - held.surroundings.bared(thickness * coats));
        const auto absorbed = [&](const float4 band_color) __attribute__((always_inline)) {
            const float4 shown = metal::clamp(band_color, 0x1p-10F, 1.0F);
            return metal::mix(-0.5F * metal::log(shown), kubelka_munk_ratio(shown) * covering, mean.a);
        };
        const Pigment coat = Pigment{Band_spectrum::reflecting(mean.rgb).mapped(absorbed), covering * mean.a} * left;
        const Dual<2> taken = reached(held.height, reach) * paint.painted;
        const graphics::shading::Sheet bare = graphics::shading::sheet_light(held.surface);
        const auto marbled = graphics::shading::lit_through(held.surface, bare * (1.0F - taken.value) + laid_over(graphics::shading::layer_light(coat), bare) * taken.value);
        return held.with<&Surface_state::surface>(marbled).raised(taken * (thickness * left));
    };
    return paint.painted > 0.0F ? lifted() : held;
}

#endif
