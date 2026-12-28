#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/primitives.h"
#include "hairs.h"
#include "yarn.h"
#include "yarn_order.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_chart_block = 32, material_chart_wales = 4096, material_stitch_held = 3 };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [CHART_AND_LOOP]

typedef struct material_stitches {
    uint32_t purled MEANING("Stitches drawn to the back, one bit per wale. A slipped one of these carries its float in front");
    uint32_t slipped MEANING("Stitches left on the needle, so the loop below is drawn up and the yarn floats past");
    uint32_t tucked MEANING("Stitches whose yarn is laid into the loop below in place of being drawn through it");
    uint32_t opened MEANING("Yarn overs, which open a hole");
    uint32_t dropped MEANING("Stitches let go, which leave the rungs of a ladder");
    uint32_t left MEANING("Loops drawn into the stitch to their left in the next course, as a decrease does");
    uint32_t right MEANING("Loops drawn into the stitch to their right");
    uint32_t dyes MEANING("Lowest bit of the number of the dye each stitch is knitted in, 0 for the yarn's own color");
    uint32_t dyes_second MEANING("Second bit of that number");
    uint32_t dyes_third MEANING("Third bit of that number");
} material_stitches;

ROWS(material_stitches);

typedef struct SUBJECT(pattern) material_chart {
    material_stitches_rows stitches MEANING("Courses from the first one up, each as many entries as its wales fill at 32 to an entry. None is stockinette");
    uint32_t wales PARAMETER(parameter_unit_one, 1, material_chart_wales, "Stitches across the repeat") USUAL(1, 64);
#ifdef __METAL_VERSION__
    auto blocks() const -> uint { return (wales + uint(material_chart_block) - 1U) / uint(material_chart_block); }

    auto courses() const -> uint { return metal::max(stitches.count / blocks(), 1U); }
#endif
} material_chart;

typedef struct SUBJECT(pattern) material_loop {
    simd_float2 gauge PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Distance between wales and between courses") USUAL(0.0005F, 0.01F);
    float bulge PARAMETER(parameter_unit_one, 0.0F, 0.3F, "How far a loop widens over its foot, in wales") USUAL(0.06F, 0.24F);
    float height PARAMETER(parameter_unit_one, 0.5F, 1.4F, "Half the height of a loop, in courses") USUAL(0.8F, 1.0F);
    float depth PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Half the thickness of the fabric, in yarn diameters") USUAL(0.3F, 0.6F);
    float compression PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Thickness the yarn loses in the fabric") USUAL(0.1F, 0.4F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Standard deviation of a stitch's place and size, in stitches") USUAL(0.01F, 0.08F);
    float skew PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Lean of the wales from yarn that wants to untwist") USUAL(-0.1F, 0.1F);
    float tension PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the slack removed where the legs bear on their neighbors") USUAL(0.15F, 0.65F);
} material_loop;

typedef struct SUBJECT(form) material_cable {
    uint32_t wales PARAMETER(parameter_unit_one, 0, 16, "Stitches in each of the 2 strands, 0 for none");
    uint32_t first PARAMETER(parameter_unit_one, 0, 4095, "Wale the cable starts at in the chart");
    float courses PARAMETER(parameter_unit_one, 2.0F, 200.0F, "Courses from one crossing to the next of the same strand") USUAL(8.0F, 32.0F);
    float lift PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Height the upper strand rises, in yarn diameters") USUAL(0.8F, 2.0F);
} material_cable;

// --- [KNIT]

typedef struct SUBJECT(pattern) material_floats {
    uint32_t carried PARAMETER(parameter_unit_one, 0, 1, "1 where the yarn a course is not knitting runs on behind its stitches, as in Fair Isle");
    float slack PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Courses a carried yarn sags between the stitches that hold it, tight at 0") USUAL(0.0F, 0.6F);
} material_floats;

typedef struct ROLE(substance, 0.05F) SUBJECT(pattern) material_knit {
    material_yarn yarn;
    material_yarn_dye_rows dyes MEANING("Colors the chart and the stripes name");
    material_yarn_order stripes MEANING("Dye of course after course, none for one color");
    uint32_t seed SEED("Draw of the fabric");
    material_loop loop;
    material_chart chart;
    material_floats floats;
    material_cable cable;
    material_hairs hairs;
    float ribbing PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Height knitted wales stand over purled ones, in yarn diameters") USUAL(0.0F, 1.5F);
    float drawn_in PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Share of its width a purled wale folds away as a rib draws in, stretched flat at 0") USUAL(0.0F, 0.6F);
    float opening PARAMETER(parameter_unit_one, 0.0F, 0.8F, "How far blocking pulls a hole open, as knitted at 0") USUAL(0.1F, 0.6F);
    float easing PARAMETER(parameter_unit_one, 0.5F, 4.0F, "Distance around a hole over which its stitches make room, in wales") USUAL(0.8F, 2.0F);
    uint32_t reverse PARAMETER(parameter_unit_one, 0, 1, "1 shows the back");
#ifdef __METAL_VERSION__
    auto chart_repeat() const -> float2 { return float2(metal::max(chart.wales, 1U), yarn_repeat(chart.courses(), stripes.runs.count > 0U ? uint(order_extent(stripes).yarns) : 1U)); }

    auto loop_length() const -> float { return metal::length(float2(loop.gauge.x, 4.0F * loop.gauge.y * loop.height)); }

    auto spacings() const -> metal::array<Pattern_steps, 3>;
#endif
    STAGE
} material_knit;

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"

// --- [STITCH_LATTICE]

struct Knit_coordinates {
    Dual_vector<2, 2> at;
    Dual<2> lift = 0.0F;
    float2 wales MEANING("Stitches it may show, all of them where the bounds are infinite") = float2(-INFINITY, INFINITY);
};

struct Knit_stitch {
    float face = 1.0F;
    float raise MEANING("Courses its head is drawn above its own") = 0.0F;
    float shift MEANING("Wales its head is drawn aside") = 0.0F;
    float width MEANING("Share of its bulge it keeps") = 1.0F;
    float level MEANING("Height its yarn runs at where it forms no loop, in yarn diameters") = 0.0F;
    float loose MEANING("How far it runs there") = 0.0F;
    uint dye = 0U;
};

struct Knit_course {
    static constexpr constant uint window = 7U;
    float number;
    int home MEANING("Course that stands for it on a tile");
    int start MEANING("Wale of that course where this one starts");
    float first MEANING("Wale of the first stitch held");
    float highest MEANING("Courses the longest of them is drawn up");
    float widest MEANING("Wales the farthest is drawn aside");
    metal::array<Knit_stitch, window> stitches;

    auto operator[](const float wale) const -> Knit_stitch { return stitches[uint(metal::clamp(wale - first, 0.0F, float(window - 1U)))]; }
};

struct Knit_lattice {
    material_knit knit;
    Repeating_lattice tile;
    float2 repeat;
    float crossing MEANING("Courses from one crossing of the cable to the next, as the tile closes a whole turn of its strands");

    [[gnu::always_inline]] static auto of(const material_knit knit, const Pattern_period period) -> Knit_lattice {
        const float2 repeat = knit.chart_repeat();
        const Repeating_lattice tile = repeating(knit.spacings()[0], period);
        const float courses = repeat.y * float(metal::abs(tile.steps[1].y));
        const Lattice_repeat turns = Lattice_repeat::fitted(Pattern_period(float2(0.0F, courses), period.stretch), float2(1.0F, 2.0F * knit.cable.courses));
        return {knit, tile, repeat, 0.5F * turns.pitch.y};
    }

    auto wales() const -> int { return tile.steps[0].y == 0 ? metal::abs(tile.steps[0].x) * int(repeat.x) : 0; }

    auto place(const float2 stitch) const -> float2 { return tile.cell * (stitch / repeat); }

    // --- [CHART]

    struct Charted {
        material_stitches row;
        uint bit;

        auto operator()(const uint word) const -> bool { return metal::extract_bits(word, bit, 1U) != 0U; }

        auto held() const -> bool { return (*this)(row.slipped | row.tucked); }

        auto dye() const -> uint { return uint((*this)(row.dyes)) | uint((*this)(row.dyes_second)) << 1U | uint((*this)(row.dyes_third)) << 2U; }
    };

    [[gnu::always_inline]] auto charted(const float wale, const float course) const -> Charted {
        const float courses = float(knit.chart.courses());
        const uint across = uint(wale - repeat.x * metal::floor(wale / repeat.x));
        const uint up = uint(course - courses * metal::floor(course / courses));
        const uint block = across / uint(material_chart_block);
        return {knit.chart.stitches.count > 0U ? material_stitches(knit.chart.stitches.first[up * knit.chart.blocks() + block]) : material_stitches{}, across % uint(material_chart_block)};
    }

    [[gnu::always_inline]] auto stitch(const float wale, const float course) const -> Knit_stitch {
        constexpr float under = 0.6F;
        const Charted own = charted(wale, course);
        const float face = own(own.row.purled) != (knit.reverse != 0U) ? -1.0F : 1.0F;
        const float behind = -knit.loop.depth - under;
        const uint above =
            fold(Steps<material_stitch_held>(), 0U, [&](const uint step, const uint held) { return held == step && charted(wale, course + float(step + 1U)).held() ? step + 1U : held; });
        const float raised = float(above);
        const float drawn = float(own(own.row.right)) - float(own(own.row.left));
        const uint dye = own.dye();
        return own(own.row.dropped)   ? Knit_stitch{face, -2.0F * knit.loop.height, 0.0F, 0.0F, 0.0F, 1.0F, dye}
               : own(own.row.slipped) ? Knit_stitch{face, -2.0F * knit.loop.height, 0.0F, 0.0F, behind, 1.0F, dye}
               : own(own.row.tucked)  ? Knit_stitch{face, raised, drawn, 0.35F, behind, 0.6F, dye}
                                      : Knit_stitch{face, raised, drawn, 1.0F / (1.0F + 0.5F * raised), 0.0F, 0.0F, dye};
    }

    [[gnu::always_inline]] auto course(const float number, const float wale) const -> Knit_course {
        const float cell = metal::floor((number + 0.5F) / repeat.y);
        const int2 home = tile.wrapped(int2(0, int(cell)));
        const float first = metal::floor(wale) - float(Knit_course::window / 2U);
        const auto stitches = collected<Knit_course::window>([&](const uint index) { return stitch(first + float(index), number); });
        const float2 most =
            fold(Steps<Knit_course::window>(), float2(0.0F), [&](const uint index, const float2 held) { return metal::max(held, float2(stitches[index].raise, metal::abs(stitches[index].shift))); });
        return {number, home.y * int(repeat.y) + int(number - cell * repeat.y), home.x * int(repeat.x), first, most.x, most.y, stitches};
    }

    template <typename Value, typename Read, typename Whole>
    [[gnu::always_inline]] auto averaged(const float2 at, const float width, const Read read, const Whole whole) const {
        struct Average {
            Value value;
            Value across;
            Value along;
        };

        const auto local = [&]() -> Average {
            const float2 cell = metal::floor(at - 0.5F);
            const float span = metal::clamp(width, FLT_EPSILON, 1.0F);
            const float2 t = metal::saturate(0.5F + (at - cell - 1.0F) / span);
            const float2 part = t * t * (3.0F - 2.0F * t);
            const float2 rate = 6.0F * t * (1.0F - t) / span;
            const Value low = read(cell.x, cell.y);
            const Value beside = read(cell.x + 1.0F, cell.y) - low;
            const Value over = read(cell.x, cell.y + 1.0F) - low;
            const Value both = read(cell.x + 1.0F, cell.y + 1.0F) - low - beside - over;
            return {low + part.x * beside + part.y * (over + part.x * both), rate.x * (beside + part.y * both), rate.y * (over + part.x * both)};
        };
        const float2 lost = metal::smoothstep(0.25F * repeat, repeat, float2(width));
        const float far = metal::max(lost.x, lost.y);
        const auto distant = [&] {
            const Average near = far < 1.0F ? local() : Average{};
            return Average{metal::mix(near.value, whole(), far), near.across * (1.0F - far), near.along * (1.0F - far)};
        };
        return far > 0.0F ? distant() : local();
    }

    template <typename Word, typename Value, typename Step>
    [[gnu::always_inline]] auto surveyed(const Word word, const Value start, const Step step) const -> Value {
        constexpr uint most = 128U;
        const uint count = metal::max(knit.chart.stitches.count, 1U);
        const uint stride = (count + most - 1U) / most;
        return fold(Steps<most>((count + stride - 1U) / stride), start, [&](const uint index, const Value sum) {
            const uint entry = index * stride;
            const uint block = entry % knit.chart.blocks();
            const uint bits = metal::min(uint(repeat.x) - block * uint(material_chart_block), uint(material_chart_block));
            const material_stitches row = knit.chart.stitches.count > 0U ? material_stitches(knit.chart.stitches.first[entry]) : material_stitches{};
            return step(sum, float(metal::popcount(metal::extract_bits(word(row), 0U, bits))), float(bits));
        });
    }

    template <auto Word>
    auto share(const float2 at, const float width) const -> Dual<2> {
        const auto read = [&](const float wale, const float course) {
            const Charted own = charted(wale, course);
            return float(own(own.row.*Word));
        };
        const auto whole = [&] {
            const float2 counted =
                surveyed([](const material_stitches row) { return row.*Word; }, float2(0.0F), [](const float2 sum, const float set, const float all) { return sum + float2(set, all); });
            return counted.x / counted.y;
        };
        const auto mean = averaged<float>(at, width, read, whole);
        return {mean.value, float2(mean.across, mean.along)};
    }

    auto color(const float2 at, const float width, const float3 own) const -> float3 {
        const auto worked = [&](const float wale, const float course, const float3 plain) { return dyed_yarn(knit.dyes, charted(wale, course).dye(), plain); };
        const auto read = [&](const float wale, const float course) { return worked(wale, course, order_color(knit.stripes, own, knit.dyes, course + float2(0.0F, 1.0F))); };
        const auto whole = [&] {
            const float courses = float(knit.chart.courses());
            const float3 plain = order_color(knit.stripes, own, knit.dyes, at.y + 0.5F * metal::max(width, 1.0F) * float2(-1.0F, 1.0F));
            constexpr uint sampled = 64U;
            constexpr float2 golden(0.7548776662F, 0.5698402910F);
            return fold(Steps<sampled>(), float3(0.0F), [&](const uint index, const float3 sum) {
                const float2 stitch = metal::floor(metal::fract(0.5F + float(index) * golden) * float2(repeat.x, courses));
                return sum + worked(stitch.x, stitch.y, plain) / float(sampled);
            });
        };
        return averaged<float3>(at, width, read, whole).value;
    }

    // --- [LOOPS]

    [[gnu::always_inline]] auto loop(const Dual<2> at, const thread Knit_course& course) const -> Yarn_crest {
        constexpr float deviation = 3.4641F;
        constexpr float crossing_width = 0.5F - 0.32F;
        const float whole = metal::floor(at.value);
        const Knit_stitch own = course[whole];
        const Dual<2> turn = at - whole - 0.5F;
        const auto swing = bearing(math_tau * turn);
        const Dual<2> cosine = swing[0];
        const Dual<2> sine = swing[1];
        const float change = 0.5F * (course[whole + (turn.value < 0.0F ? -1.0F : 1.0F)].face - own.face);
        const Dual<2> passed = saturate((abs(turn) - 0.32F) / crossing_width);
        const Dual<2> side = own.face + change * smoothstep(0.0F, 1.0F, passed);
        const Dual<2> turning = (6.0F * change * metal::sign(turn.value) / crossing_width) * passed * (1.0F - passed);
        const uint2 stitch = as_type<uint2>(int2(wrapped_index(int(whole) + course.start, wales()), course.home));
        const float3 stray = deviation * knit.loop.unevenness * (unit_draws(stitch.x, stitch.y, knit.seed, 3U).xyz - 0.5F);
        const Dual<2> weight = 0.5F + 0.5F * cosine;
        const Dual<2> weighing = -M_PI_F * sine;
        const float tension = knit.loop.tension * metal::saturate(knit.yarn.diameter / knit.loop.gauge.x);
        const Dual<2> contact = tension * squared(sine);
        const Dual<2> rate = 2.0F * math_tau * tension * sine * cosine;
        const float bulge = knit.loop.bulge * own.width;
        const Dual<2> width = (2.0F - contact) * bulge;
        const float aside = stray.x + own.shift;
        const float height = knit.loop.height * stray.z + stray.y + own.raise;
        const Dual<2> x = at + width * cosine * sine + weight * aside;
        const Dual<2> y = course.number + 0.5F + knit.loop.height * cosine + weight * height;
        const Dual<2> dx = 1.0F + math_tau * (width * (squared(cosine) - squared(sine)) - 2.0F * bulge * contact * squared(cosine)) + weighing * aside;
        const Dual<2> dy = -math_tau * knit.loop.height * sine + weighing * height;
        const Dual<2> looped = knit.loop.depth * (1.0F - 2.0F * squared(cosine)) + 0.25F * contact;
        const Dual<2> climbing = 4.0F * math_tau * knit.loop.depth * sine * cosine + 0.25F * rate;
        const Dual<2> apart = (own.level - looped) * own.loose;
        const Dual<2> relief = looped + weight * apart + 0.5F * knit.ribbing;
        const Dual<2> rise = climbing * (1.0F - own.loose * weight) + weighing * apart;
        const float thinned = metal::rsqrt(1.0F + 0.15F * metal::max(own.raise, 0.0F));
        return {
            x * knit.loop.gauge.x,
            y * knit.loop.gauge.y,
            knit.yarn.diameter * side * relief,
            0.5F * knit.yarn.diameter * thinned * (1.0F - 0.25F * contact),
            dx * knit.loop.gauge.x,
            dy * knit.loop.gauge.y,
            knit.yarn.diameter * (turning * relief + side * rise),
            -0.125F * knit.yarn.diameter * thinned * rate
        };
    }

    // --- [FABRIC]

    auto drawn_in(const Dual<2> across) const -> Dual<2> {
        const float cell = metal::floor(across.value / repeat.x);
        const float inside = across.value - cell * repeat.x;
        const uint wales = uint(repeat.x);
        const uint purled = knit.chart.stitches.count > 0U ? metal::extract_bits(material_stitches(knit.chart.stitches.first[0]).purled, 0U, metal::min(wales, uint(material_chart_block))) : 0U;
        const float folded = float(metal::popcount(purled));
        const float narrow = 1.0F - knit.drawn_in;
        const float broad = (repeat.x - folded * narrow) / metal::max(repeat.x - folded, 1.0F);

        struct Walk {
            float from;
            float width;
            float wale;
        };

        const auto breadth = [&](const uint wale) { return metal::extract_bits(purled, wale, 1U) != 0U ? narrow : broad; };
        const Walk found = fold(Steps<material_chart_block>(wales - 1U), Walk{0.0F, breadth(0U), 0.0F}, [&](const uint index, const Walk held) {
            const float next = held.from + held.width;
            return inside >= next ? Walk{next, breadth(index + 1U), float(index + 1U)} : held;
        });
        const bool folds = knit.drawn_in > 0.0F && wales <= uint(material_chart_block) && folded > 0.0F && folded < repeat.x;
        return folds ? across.mapped(cell * repeat.x + found.wale + (inside - found.from) / found.width, 1.0F / found.width) : across;
    }

    [[gnu::always_inline]] auto opened(const Dual_vector<2, 2> at) const -> Dual_vector<2, 2> {
        constexpr float2 middle(0.5F, 0.25F);
        const float2 first = metal::floor(at.value() - middle);
        const float3 hole = fold(Steps<4U>(), float3(0.0F, 0.0F, INFINITY), [&](const uint index, const float3 held) {
            const float2 cell = first + float2(float(index & 1U), float(index >> 1U));
            const float reach = metal::distance(at.value(), cell + middle);
            const Charted own = charted(cell.x, cell.y);
            return own(own.row.opened) && reach < held.z ? float3(cell, reach) : held;
        });
        const auto pulled = [&]() -> Dual_vector<2, 2> {
            const auto offset = at - (hole.xy + middle);
            const Dual<2> fall = 1.0F - length(offset) / knit.easing;
            return at - offset * (knit.opening * squared(fall));
        };
        return hole.z > 0.0F && hole.z < knit.easing ? pulled() : at;
    }

    [[gnu::always_inline]] auto crossed(const Dual_vector<2, 2> at, const float strand) const -> Knit_coordinates {
        const float width = float(knit.cable.wales);
        const Dual<2> inside = at[0] - float(knit.cable.first);
        const float base = repeat.x * metal::floor((inside.value + 0.5F * repeat.x - width) / repeat.x);
        const Dual<2> local = inside - base;
        const auto phase = bearing((M_PI_F / crossing) * at[1] + M_PI_F * strand);
        const Dual<2> across = local - width * (1.0F + 0.5F * phase[0]);
        const Dual<2> bank = min(max(2.0F * across / width, -1.0F), 1.0F);
        const float raised = knit.reverse != 0U ? -knit.cable.lift : knit.cable.lift;
        const Dual<2> lift = knit.yarn.diameter * (raised * phase[1] + 1.0F - squared(squared(bank)));
        const float edge = float(knit.cable.first) + base + width * (1.0F - strand);
        const Dual_vector<2, 2> moved{{{edge + 0.5F * width + across, at[1]}}};
        return {moved, lift, float2(edge, edge + width)};
    }

    [[gnu::always_inline]] auto beneath(const Dual_vector<2, 2> at) const -> Knit_coordinates {
        const float width = float(knit.cable.wales);
        const float inside = at[0].value - float(knit.cable.first);
        const float local = inside - repeat.x * metal::floor(inside / repeat.x);
        return {at, local < 2.0F * width ? -knit.yarn.diameter : 0.0F};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_knit::spacings() const -> metal::array<Pattern_steps, 3> {
    const auto stood = [&](const float height) { return height * float2(-loop.skew, 1.0F); };
    const float2 repeat = chart_repeat();
    const float2 across(repeat.x * loop.gauge.x, 0.0F);
    const Pattern_steps dyes = dye_steps(yarn.dyeing, loop.gauge.y);
    const float drawn = loop.gauge.x / loop_length();
    const float twisted = cable.wales > 0U ? 1.0F : 0.0F;
    return {{
        {across, stood(repeat.y * loop.gauge.y), 0.0F},
        {twisted * across, twisted * stood(2.0F * cable.courses * loop.gauge.y), 0.0F},
        {drawn * float2(dyes.along), stood(dyes.up.y) + float2(drawn * dyes.up.x, 0.0F), 0.0F},
    }};
}

inline auto material_knit::operator()(const Surface_state held) const -> Surface_state {
    constexpr uint loops = 7U;
    constexpr uint carried = 3U;
    const Knit_lattice fabric = Knit_lattice::of(*this, held.period);
    const Repeating_lattice stretches = repeating(spacings()[2], held.period);
    const float2 gauge = loop.gauge;
    const float flatness = 1.0F - loop.compression;
    const float loop_length = this->loop_length();
    const float around = loop_length * float(fabric.wales());
    const float radius = 0.5F * yarn.diameter * (1.0F + yarn.looseness) * metal::rsqrt(flatness);
    const float packing = 0.5F * yarn.fiber.roundness * yarn.fiber.roundness;
    const metal::float2x2 lattice = Dual<2>::diagonal(fabric.repeat) * fabric.tile.inverse;
    const metal::float2x2 skewed = Dual<2>::diagonal(gauge) * lattice;
    const auto dyed = [&](const float2 stitch, const int home, const float width) {
        return dyed_along(yarn.dyeing, yarn.color, stretches, fabric.place(stitch), width * loop_length / gauge.x, as_type<uint>(home), seed);
    };

    const auto near = [&](const float2 point, const metal::float2x2 footprint) {
        const float pixel = metal::max(metal::length(footprint[0]), metal::length(footprint[1]));
        const auto looped = [&](const Knit_coordinates place) {
            const float2 middle = place.at.value();
            const float start = metal::floor(middle.y) - float(material_stitch_held + 1);
            const auto local = place.at * gauge;
            const auto courses = collected<loops>([&](const uint index) { return fabric.course(start + float(index), middle.x); });
            const auto thread_key = [&](const thread Knit_course& course, const uint stream) { return pcg(uint4(0U, as_type<uint>(course.home), seed, stream)).x; };
            const auto traced = [&](const uint index) {
                const Knit_course course = courses[index];
                const float search = metal::max(1.0F, 0.5F + loop.bulge + radius / gauge.x) + course.widest;
                const float column = metal::round(middle.x * 8.0F / search) * (0.125F * search);
                const float2 ends(metal::max(column - search, place.wales.x), metal::min(column + search, place.wales.y));
                const auto found = [&] {
                    const Yarn_path path = sample_yarn_crest<24U>(
                        [&](const Dual<2> t) { return fabric.loop(t, course); }, local[0], local[1], ends.x, ends.y - ends.x, loop_length, flatness, footprint, thread_key(course, 0U));
                    return yarn_section(
                        yarn, with<&Yarn_path::along, &Yarn_path::lift, &Yarn_path::round>(path, path.along + loop_length * float(course.start), path.lift + place.lift, around), footprint);
                };
                const float margin = 2.0F * loop.height * loop.unevenness + (radius + pixel) / gauge.y;
                const float offset = middle.y - course.number - 0.5F;
                const bool reached = offset >= -loop.height - margin && offset <= loop.height + course.highest + margin;
                return reached && ends.x < ends.y ? found() : Yarn_section{};
            };
            const auto floating_dye = [&](const thread Knit_course& course) {
                const float wale = metal::floor(middle.x);
                const uint own = course[wale].dye;
                return fold(Steps<8U>(), own, [&](const uint step, const uint other) { return other == own ? fabric.charted(wale + float(step + 1U), course.number).dye() : other; });
            };
            const auto floated = [&](const uint index) {
                const Knit_course course = courses[index + uint(material_stitch_held)];
                const float wale = metal::floor(middle.x);
                const float swing = metal::fract(middle.x) - 0.5F;
                const auto laid = [&] {
                    const float side = reverse != 0U ? 1.0F : -1.0F;
                    const float sag = floats.slack * (0.25F - swing * swing);
                    const Dual<2> across = (place.at[1] - (course.number + 0.5F - 0.35F * loop.height) + sag) * gauge.y;
                    const Yarn_path path{
                        .along = (place.at[0] + float(course.start)) * gauge.x,
                        .across = across,
                        .heading = float2(1.0F, 0.0F),
                        .lift = place.lift + side * yarn.diameter * (loop.depth + 0.8F),
                        .flatness = flatness,
                        .radius = 0.5F * yarn.diameter,
                        .key = thread_key(course, 1U)
                    };
                    return yarn_section(yarn, path, footprint);
                };
                const float offset = metal::abs(middle.y - course.number - 0.5F + 0.35F * loop.height) * gauge.y;
                const bool reached = offset < radius + pixel + floats.slack * gauge.y;
                return floats.carried != 0U && reached && wale >= place.wales.x && wale < place.wales.y && floating_dye(course) != course[wale].dye ? laid() : Yarn_section{};
            };
            const auto sections = collected<loops + carried>([&](const uint index) { return index < loops ? traced(index) : floated(index - loops); });
            return composite_yarn_sections(
                sections,
                [&](const uint index) {
                    const Yarn_section section = sections[index];
                    const bool loose = index >= loops;
                    const Knit_course course = courses[loose ? index - loops + uint(material_stitch_held) : index];
                    const float wale = loose ? middle.x : section.along / loop_length - float(course.start);
                    const uint dye = loose ? floating_dye(course) : course[metal::floor(wale)].dye;
                    const float3 own = order_color(stripes, dyed(float2(wale, course.number + 0.5F), course.home, pixel), dyes, course.number + float2(0.0F, 1.0F));
                    const float depth = metal::max(loop.depth * yarn.diameter + place.lift.value - section.height.value, 0.0F);
                    return with<&Cloth_sample::open>(shade_yarn_section(yarn, section, dyed_yarn(dyes, dye, own), footprint), 1.0F - fiber_horizon(depth, gauge.y));
                },
                footprint);
        };
        const auto flat = lattice * Dual_vector<2, 2>::variables(point);
        const auto at = Dual_vector<2, 2>{{{fabric.drawn_in(flat[0]), flat[1]}}};
        const auto spread = [&] { return opening > 0.0F ? fabric.opened(at) : at; };
        const auto cabled = [&] {
            const auto strand = [&](const float side) {
                const Knit_coordinates place = fabric.crossed(at, side);
                const float reach = 0.5F + loop.bulge + (radius + pixel) / gauge.x;
                const float across = place.at[0].value;
                return across > place.wales.x - reach && across < place.wales.y + reach ? looped(place) : Cloth_sample{};
            };
            const Cloth_sample first = strand(0.0F);
            const Cloth_sample second = strand(1.0F);
            const Cloth_sample over = first.height * second.cover >= second.height * first.cover ? first + second * (1.0F - first.area()) : second + first * (1.0F - second.area());
            return over.cover < 1.0F ? over + looped(fabric.beneath(spread())) * (1.0F - over.area()) : over;
        };
        return cable.wales > 0U ? cabled() : looped(Knit_coordinates{spread()});
    };
    const auto far = [&](const float width) {
        const float2 flat = lattice * held.stock.point.xy;
        const Dual<2> across = fabric.drawn_in(Dual<2>::variable(flat.x, 0));
        const float2 at(across.value, flat.y);
        const float reach = width / metal::min(gauge.x, gauge.y);
        const float wale = metal::floor(at.x);
        const Knit_course course = fabric.course(metal::floor(at.y), wale);
        const float3 color = fabric.color(at, reach, dyed(float2(at.x, course.number + 0.5F), course.home, width));
        const Dual<2> hole = (0.3F + 0.5F * opening) * fabric.share<&material_stitches::opened>(at, reach);
        const Dual<2> purl = ribbing > 0.0F ? fabric.share<&material_stitches::purled>(at, reach) : Dual<2>();
        const Dual<2> rib = 0.5F * ribbing * yarn.diameter * (1.0F - 2.0F * (reverse != 0U ? 1.0F - purl : purl));
        const auto cable_raised = [&] {
            const auto local = Dual_vector<2, 2>::variables(at);
            const auto strand = [&](const float side) {
                const Knit_coordinates place = fabric.crossed(local, side);
                return place.at[0].value >= place.wales.x && place.at[0].value < place.wales.y ? place.lift : Dual<2>();
            };
            return max(strand(0.0F), strand(1.0F));
        };
        const float seen = frequency_clamp(reach / fabric.repeat.x);
        const Dual<2> rise = (rib + (cable.wales > 0U ? cable_raised() * seen : Dual<2>())).pulled_back(lattice);
        const Cloth_sample average = average_yarn_appearance(yarn, color, float2(1.0F, 0.0F), 0.0F, loop.compression);
        const float projected = average_yarn_width(yarn) * metal::rsqrt(flatness) / (gauge.x * gauge.y);
        constexpr uint segments = 8U;
        const auto curve = [&](const uint index) {
            const Yarn_crest center = fabric.loop(wale + float(index) / float(segments), course);
            return float3(center.x.value, center.y.value, center.lift.value);
        };

        struct Loop {
            Cloth_sample cloth;
            float3 point;
        };

        const Cloth_sample mean = fold(Steps<segments>(), Loop{{}, curve(0U)}, [&](const uint index, const Loop sum) {
            const float3 point = curve(index + 1U);
            const float3 way = point - sum.point;
            const float run = metal::max(metal::length(way.xy), FLT_MIN);
            const float climb = way.z / run;
            const auto level = with<&Cloth_sample::height, &Cloth_sample::power>(average, rise.value, average.power + float3(climb * climb, 0.0F, 0.0F));
            return Loop{sum.cloth + level.warped(metal::transpose(rotation(way.xy / run)) * skewed, rise.slope) * (run * projected), point};
        }).cloth;
        const float contact = yarn.diameter / metal::min(gauge.x, gauge.y);
        const float filled = metal::min(mean.cover, 1.0F);
        const float area = filled / (1.0F + 0.25F * metal::saturate(contact) * filled);
        return mean.resolved() * (area * (1.0F - hole.pulled_back(lattice)));
    };
    const float thickness = yarn.diameter * (loop.depth + 0.5F * ribbing + 0.5F);
    const Surface_state knitted = sample_filtered_cloth<3U>(held.stock, metal::min(metal::min(gauge.x, gauge.y), yarn.diameter), near, far).over(held, thickness);
    return hairs(knitted.with<&Surface_state::pores, &Surface_state::pore_depth>(max(knitted.pores, 1.0F - packing), max(knitted.pore_depth, 2.0F * thickness)));
}

#endif
