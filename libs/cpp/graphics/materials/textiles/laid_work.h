#pragma once

#include "cordage.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/rows.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_laid_layers = 6 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_cord_run {
    uint32_t cord ENTRY("cords", "Cord of the run, none for a gap as wide as its rows");
    uint32_t count PARAMETER(parameter_unit_one, 0, 65535, "Rows of it side by side");
} material_cord_run;

ROWS(material_cord_run);

typedef struct ROLE(finish, 0.05F) material_laid_work {
    material_cord_rows cords MEANING("Threads, cords, ropes or wires laid side by side, and those that mend them. The first is the one laid where no order names another");
    material_cord_run_rows turns MEANING("Order the cords are laid in, row beside row, none for the first cord throughout");
    material_strand_stretch_rows stretches MEANING("Stretches of single cords cut out, or mended with another cord");
    material_guide figure PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Distance from the edge of the area covered, below 0 inside. The whole face where it follows no field");
    material_strand_wear wear;
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the cords run in");
    float pitch PARAMETER(parameter_unit_meter, 0.00005F, 0.2F, "Distance from one cord to the next") USUAL(0.0002F, 0.03F);
    uint32_t layers PARAMETER(parameter_unit_one, 0, material_laid_layers, "Layers in sight over the ground, at least 1");
    float crossing PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Angle between the cords of one layer and those of the next, 0 where every layer lies in the grooves of the one below")
        USUAL(0.0F, 0.7F);
    float sinking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far tension draws a layer into the one below, 0 where round cords only touch") USUAL(0.0F, 0.4F);
    float stitch PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Length of a stitch, which dives at both ends, 0 for a cord laid from edge to edge") USUAL(0.003F, 0.004F);
    float stagger PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift of each row of stitches over the one before, in stitches") USUAL(0.2F, 0.5F);
    float loft PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height of the padding under the middle of the area") USUAL(0.0002F, 0.002F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of where a cord ends, in pitches") USUAL(0.1F, 0.5F);
    uint32_t seed SEED("Draw of the cords");
    STAGE
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<Pattern_steps, 2>;

private:
    auto step() const -> float;
    auto cycle() const -> float;
#endif
} material_laid_work;

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_laid_work::step() const -> float {
    const device material_cord& cord = cords.first[0];
    const auto turning = [&] { return cord.formed().radius > 0.0F ? metal::abs(cord.turn) : safe_div(1.0F, metal::abs(cord.strand.ply_twist), cord.strand.reach); };
    return stitch > 0.0F ? stitch : turning();
}

inline auto material_laid_work::cycle() const -> float {
    return fold(Steps<field_rows_limit>(turns.count), 0.0F, [&](const uint index, const float sum) { return sum + float(turns.first[index].count); });
}

inline auto material_laid_work::spacings() const -> metal::array<Pattern_steps, 2> {
    const auto rowed = [&](const float side) { return Pattern_steps{float2(step(), 0.0F), float2(stagger * stitch, pitch) * metal::max(cycle(), 1.0F), direction + 0.5F * side * crossing}; };
    return cords.count > 0U ? metal::array<Pattern_steps, 2>{{rowed(1.0F), rowed(-1.0F)}} : metal::array<Pattern_steps, 2>{};
}

inline auto material_laid_work::operator()(const Surface_state held) const -> Surface_state {
    constexpr uint beside = 6U;
    constexpr float loosest = 1.3F;
    constexpr float diving = 1.5F;
    constexpr float shoulder = 3.0F;

    const auto worked = [&] {
        const Steps<field_rows_limit> stock(cords.count);
        const Steps<field_rows_limit> runs(turns.count);
        const material_yarn strand = cords.first[0].strand;
        const Cord_form form = cords.first[0].formed();
        const float breadth = fold(stock, 0.0F, [&](const uint index, const float widest) { return metal::max(widest, cords.first[index].formed().breadth); });
        const float thickness = 2.0F * form.rise;
        const float grooved = metal::sqrt(metal::max(thickness * thickness - 0.25F * pitch * pitch, 0.0F));
        const float below = (crossing > 0.0F ? thickness : grooved) * (1.0F - sinking);
        const float length = step();
        const float round = cycle();
        const Steps<material_laid_layers> stack(metal::max(layers, 1U));
        const auto rowed = [&](const float side) { return Laid_rows::fitted(direction + 0.5F * side * crossing, length, pitch, held.period, stagger * stitch, metal::max(round, 1.0F)); };
        const metal::array<Laid_rows, 2> laid{{rowed(1.0F), rowed(-1.0F)}};
        const auto offset = [&](const uint layer) { return 0.5F + (crossing > 0.0F ? unit_draws(pcg(uint3(layer, seed, 1U))).x : 0.5F * float(layer & 1U)); };
        const auto counted = [&](const uint index) { return float(turns.first[index].count); };
        const auto cord_of = [&](const float number) { return round > 0.0F ? turns.first[weighted_index(runs, (number + 0.5F) / round, round, counted)].cord : 1U; };
        const bool drawn = figure.field != 0U;
        const Rubbed_crowns rubbed = wear.rubbed(held, float2(form.rise + loft, 1.5F * strand.unevenness * thickness));

        const auto near = [&](const float2 point, const metal::float2x2 footprint) {
            const float pixel = metal::max(metal::length(footprint[0]), metal::length(footprint[1]));
            const auto covered = [&](const uint layer, const Cloth_sample above) {
                const Laid_rows& rows = laid[layer & 1U];
                const float2 heading = rows.axes[0];
                const float shift = offset(layer);
                const float place = metal::dot(point, rows.axes[1]) / rows.pitch - shift;
                const float reach = (loosest * breadth + pixel) / rows.pitch;
                const float first = metal::ceil(place - reach);
                const auto wound = [&](const uint index, const Cloth_sample held_stack) {
                    const float number = first + float(index);
                    const uint field = branch(seed, layer);
                    const Laid_row row = rows.row(point, number, shift, field);
                    const float4 draw = unit_draws(row.draw);
                    const float start = stitch > 0.0F ? 0.0F : draw.x * length;
                    const float scale = length / rows.step;
                    const Dual<2> along = row.along * scale + start;
                    const float cell = metal::floor(along.value / length);
                    const float middle = (cell + 0.5F) * length;
                    const uint stand = pcg(uint3(as_type<uint2>(rows.repeat.wrapped(int2(int(cell), int(metal::floor(row.number / rows.cycle))))), row.draw.z)).x;

                    const auto bordered = [&]() -> Dual<2> {
                        const auto there = with<&Surface_location::point>(held.stock, float3(point - rows.axes[1] * row.across.value, held.stock.point.z));
                        const Dual<2> edge = plane_field(there, figure(there));
                        return {unevenness * pitch * normal_quantile(draw.w) - edge.value, -heading * metal::dot(edge.slope, heading)};
                    };
                    const Dual<2> inside = drawn ? bordered() : Dual<2>(0x1p20F);
                    const Dual<2> left = stitch > 0.0F ? min(inside, 0.5F * length - abs(along - middle)) : inside;
                    const Dual<2> hollow = 1.0F - saturate(inside / metal::max(shoulder * loft, FLT_EPSILON));
                    const Dual<2> dive = saturate(1.0F - left / (diving * thickness));
                    const Dual<2> lift = loft * sqrt(1.0F - squared(hollow)) - thickness * squared(dive) - below * float(layer);
                    const Cut_stretch cut = layer == 0U ? cut_stretch(stretches,
                                                              point,
                                                              held.period.length,
                                                              along,
                                                              0.5F * rows.pitch,
                                                              [&](const float2 at) {
                                                                  const Laid_row other = rows.row(at, number, shift, field);
                                                                  return float2(other.along.value * scale + start, other.across.value);
                                                              })
                                                        : Cut_stretch{};
                    const auto seen = [&] {
                        return strung(cords,
                                   cord_of(row.number),
                                   cut,
                                   wear,
                                   rubbed,
                                   {.along = along,
                                       .across = row.across,
                                       .heading = heading,
                                       .lift = lift,
                                       .key = row.draw.y,
                                       .pitch = rows.pitch,
                                       .crown = {middle + (stitch > 0.0F ? 0.0F : 0.5F * length * (draw.z - 0.5F)), loft - below * float(layer) + form.rise, length, stand},
                                       .round = rows.round * scale},
                                   {.point = point, .heading = heading, .pixel = pixel},
                                   footprint)
                               * smoothstep(-0.5F * pixel, 0.5F * pixel, left);
                    };
                    return left.value > -0.5F * pixel ? stacked(held_stack, seen(), footprint) : held_stack;
                };
                const Cloth_sample seen = fold(Steps<beside>(metal::floor(place + reach) - first + 1.0F), Cloth_sample{}, wound);
                return above + with<&Cloth_sample::open>(seen, seen.open * (1.0F - fiber_horizon(below * float(layer), pitch))) * (1.0F - above.area());
            };
            return fold(stack, Cloth_sample{}, covered, [](const Cloth_sample above) { return above.cover < 1.0F; });
        };
        const auto far = [&](const float) {
            const auto mean = [&](const uint entry, const float2 heading) {
                const device material_cord& cord = cords.first[entry - 1U];
                const Cord_form own = cord.formed();
                const float cover = metal::saturate(2.0F * own.breadth * average_yarn_width(cord.strand) / (cord.strand.diameter * pitch));
                return cord.averaged(own, heading, rubbed.depth.value) * (cover * (1.0F - wear.missing(rubbed, cord.breaking, 2.0F * own.rise, length)));
            };
            const auto shared = [&](const float2 heading) {
                return fold(runs, Cloth_sample{}, [&](const uint index, const Cloth_sample sum) {
                    const material_cord_run run = turns.first[index];
                    return run.cord > 0U && run.count > 0U ? sum + mean(run.cord, heading) * (float(run.count) / round) : sum;
                });
            };
            const Dual<2> area = drawn ? plane_field(held.stock, shape_coverage(figure(held.stock))) : Dual<2>(1.0F);
            return fold(stack, Cloth_sample{}, [&](const uint layer, const Cloth_sample above) {
                const float2 heading = laid[layer & 1U].axes[0];
                const float depth = below * float(layer);
                const Cloth_sample level = round > 0.0F ? shared(heading) : mean(1U, heading);
                const auto shown = with<&Cloth_sample::height, &Cloth_sample::open>(level, level.height + (loft - depth) * level.cover, level.open * (1.0F - fiber_horizon(depth, pitch)));
                return above + shown * (1.0F - above.cover);
            }) * area;
        };
        const Cloth_sample sample = sample_filtered_cloth<3U>(held.stock, metal::min(pitch, strand.diameter), near, far);
        return rubbed.marked(sample.bedded(held), sample, 0.1F * thickness);
    };
    return cords.count > 0U ? worked() : held;
}

#endif
