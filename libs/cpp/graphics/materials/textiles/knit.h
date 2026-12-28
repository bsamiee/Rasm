#pragma once

#include "cordage.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/primitives.h"
#include "hairs.h"
#include "yarn.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_chart_wales = 4096, material_stitch_held = 3 };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [CHART_AND_LOOP]

typedef enum __attribute__((enum_extensibility(closed))) material_stitch_kind : uint32_t {
    material_stitch_kind_drawn MEANING("Drawn through the loop below"),
    material_stitch_kind_slipped MEANING("Left on the needle, so the loop below is drawn up and the yarn floats past"),
    material_stitch_kind_tucked MEANING("Its yarn laid into the loop below in place of being drawn through it"),
    material_stitch_kind_dropped MEANING("Let go, which leaves the rungs of a ladder")
} material_stitch_kind;

typedef struct SUBJECT(pattern) material_stitch {
    material_stitch_kind kind;
    uint32_t purled PARAMETER(parameter_unit_one, 0, 1, "1 where it is drawn to the back. A slipped one carries its float in front");
    uint32_t opened PARAMETER(parameter_unit_one, 0, 1, "1 for a yarn over, which opens a hole");
    int32_t leaning PARAMETER(parameter_unit_one, -1, 1, "Stitch it is drawn into in the next course, as a decrease does: that to its left at -1, that to its right at 1 and its own at 0");
    uint32_t dye ENTRY("dyes", "Dye it is knitted in, 0 the yarn's own color");
#ifdef __METAL_VERSION__
    MEANING("The loop below is drawn up past it") auto held() const -> bool { return kind == material_stitch_kind_slipped || kind == material_stitch_kind_tucked; }
#endif
} material_stitch;

ROWS(material_stitch);

typedef struct material_chart_square {
    uint32_t stitch ENTRY("stitches", "Stitch in this square");
} material_chart_square;

ROWS(material_chart_square);

typedef struct SUBJECT(pattern) material_chart {
    material_stitch_rows stitches MEANING("What the letters of the squares stand for");
    material_chart_square_rows squares MEANING("Drawing on squared paper, its first row the first course and its first square the wale at the left. None is stockinette");
    uint32_t wales PARAMETER(parameter_unit_one, 1, material_chart_wales, "Stitches across the repeat") USUAL(1, 64);
#ifdef __METAL_VERSION__
    auto extent() const -> uint2 {
        const uint across = metal::max(wales, 1U);
        return uint2(across, metal::max(squares.count / across, 1U));
    }

    auto operator[](const uint square) const -> material_stitch {
        const uint letter = square < squares.count ? squares.first[square].stitch : 0U;
        return letter > 0U && letter <= stitches.count ? material_stitch(stitches.first[letter - 1U]) : material_stitch{};
    }

    auto purled(const uint wale) const -> bool {
        const uint2 size = extent();
        return fold(Steps<field_rows_limit>(size.y), true, [&](const uint row, const bool) { return (*this)[row * size.x + wale].purled != 0U; }, [](const bool rib) { return rib; });
    }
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
    uint32_t wales PARAMETER(parameter_unit_one, 1, 16, "Stitches in each of its 2 strands");
    uint32_t first PARAMETER(parameter_unit_one, 0, 4095, "Wale it starts at in the chart");
    uint32_t courses PARAMETER(parameter_unit_one, 2, 200, "Courses from one crossing to the next") USUAL(6, 24);
    float start PARAMETER(parameter_unit_one, 0.0F, 200.0F, "Courses its strands lie side by side above the first one of the chart") USUAL(0.0F, 12.0F);
    float lift PARAMETER(parameter_unit_one, -6.0F, 6.0F, "Height the upper strand rises, in yarn diameters, below 0 for a cable that turns the other way") USUAL(-2.0F, 2.0F);
    float wander PARAMETER(parameter_unit_one, -64.0F, 64.0F, "Stitches it strays from its place over the ground, to the right first, as in a lattice or a tree, below 0 to the left first")
        USUAL(-8.0F, 8.0F);
    uint32_t returning PARAMETER(parameter_unit_one, 0, 400, "Courses after which it is back, 0 for a cable that stays in its place") USUAL(12, 60);
} material_cable;

ROWS(material_cable);

typedef struct SUBJECT(form) material_shaping {
    uint32_t first PARAMETER(parameter_unit_one, 0, 4095, "Wale of the chart its stitches start at, which stand between their neighbors only once they are gained");
    uint32_t left PARAMETER(parameter_unit_one, 0, 16, "Stitches gained at every increase beside those to its left");
    uint32_t right PARAMETER(parameter_unit_one, 0, 16, "Stitches gained beside those to its right. One to either side widens a sleeve along its seam");
    uint32_t times PARAMETER(parameter_unit_one, 0, 2048, "Increases worked one above another, after which the cloth runs on as wide") USUAL(4, 40);
    float courses PARAMETER(parameter_unit_one, 1.0F, 400.0F, "Courses from one increase to the next") USUAL(2.0F, 12.0F);
    float start PARAMETER(parameter_unit_one, -4096.0F, 4096.0F, "Courses knitted before the first of them, below 0 where some lie under the first course of the chart");
    uint32_t returning PARAMETER(parameter_unit_one, 0, 4096, "Courses from one narrowest place to the next, the stitches worked off as they were gained, 0 where they stay") USUAL(0, 200);
} material_shaping;

ROWS(material_shaping);

// --- [KNIT]

typedef struct ROLE(substance, 0.05F) SUBJECT(pattern) material_knit {
    material_yarn yarn;
    material_yarn_dye_rows dyes MEANING("Colors the chart and the stripes name");
    material_yarn_order stripes MEANING("Dye of course after course, none for one color");
    uint32_t seed SEED("Draw of the fabric");
    material_loop loop;
    material_chart chart;
    material_cable_rows cables MEANING("Pairs of strands that cross over each other and draw the cloth beside them in, none for a plain chart");
    material_shaping_rows shaping MEANING("Places where the cloth gains stitches as it grows and works them off again, none for one of even width");
    material_hairs hairs;
    uint32_t carried PARAMETER(parameter_unit_one, 0, 1, "1 where the yarn a course is not knitting runs on behind its stitches, as in Fair Isle");
    float slack PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Courses a carried yarn sags between the stitches that hold it, tight at 0") USUAL(0.0F, 0.6F);
    float ribbing PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Height knitted wales stand over purled ones, in yarn diameters") USUAL(0.0F, 1.5F);
    float drawn_in PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Share of the width of a knitted wale that a wale purled all the way up folds away as a rib draws in, stretched flat at 0")
        USUAL(0.0F, 0.75F);
    float opening PARAMETER(parameter_unit_one, 0.0F, 0.8F, "How far blocking pulls a hole open, as knitted at 0") USUAL(0.1F, 0.6F);
    float fanned PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the stitches gained that widens the cloth, its wales fanning out as in a shawl. At 0 it is as wide everywhere, as round a sleeve");
    float easing PARAMETER(parameter_unit_one, 0.5F, 4.0F, "Distance around a hole over which its stitches make room, in wales") USUAL(0.8F, 2.0F);
    uint32_t reverse PARAMETER(parameter_unit_one, 0, 1, "1 shows the back");
#ifdef __METAL_VERSION__
    auto chart_repeat() const -> float2 { return float2(chart.extent().x, yarn_repeat(chart.extent().y, uint(order_count(stripes)))); }

    auto loop_length() const -> float { return metal::length(float2(loop.gauge.x, 4.0F * loop.gauge.y * loop.height)); }

    MEANING("Courses after which its cables and its shaping come round again") auto returning() const -> uint {
        const uint shaped = fold(Steps<field_rows_limit>(shaping.count), 1U, [&](const uint index, const uint held) { return yarn_repeat(held, shaping.first[index].returning); });
        return fold(Steps<field_rows_limit>(cables.count), shaped, [&](const uint index, const uint held) {
            return yarn_repeat(yarn_repeat(held, 2U * cables.first[index].courses), cables.first[index].returning);
        });
    }

    auto spacings() const -> metal::array<shading_pattern_steps, 3> {
        const auto stood = [&](const float height) { return height * float2(-loop.skew, 1.0F); };
        const float2 repeat = chart_repeat();
        const float2 across(repeat.x * loop.gauge.x, 0.0F);
        const shading_pattern_steps dyed = yarn.dyeing.steps(loop.gauge.y);
        const float drawn = loop.gauge.x / loop_length();
        const float courses = float(returning());
        const float cabled = float(courses > 1.0F);
        return {{
            {across, stood(repeat.y * loop.gauge.y), 0.0F},
            {cabled * across, cabled * stood(courses * loop.gauge.y), 0.0F},
            {drawn * float2(dyed.along), stood(dyed.up.y) + float2(drawn * dyed.up.x, 0.0F), 0.0F},
        }};
    }
#endif
    STAGE
} material_knit;

#ifdef __METAL_VERSION__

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
    metal::float2x2 dyeing;
    float2 repeat;
    Pattern_period turns MEANING("Courses from edge to edge of the tile, on which each cable closes whole turns");
    uint4 folding MEANING("First four words of wales purled on every course");
    static constexpr constant uint cached = sizeof(uint4) * CHAR_BIT;

    [[gnu::always_inline]] static auto of(const material_knit& knit, const Pattern_period period) -> Knit_lattice {
        const auto steps = knit.spacings();
        const float2 chart_size = knit.chart_repeat();
        const Repeating_lattice lattice = repeating(steps[0], period);
        const Steps<cached> columns(knit.drawn_in > 0.0F && knit.chart.squares.count > 0U ? knit.chart.extent().x : 0U);
        const uint4 purled = fold(columns, uint4(0U), [&](const uint wale, const uint4 held) {
            const uint bit = uint(knit.chart.purled(wale)) << (wale % 32U);
            return metal::select(held, held | bit, uint4(wale / 32U) == uint4(0U, 1U, 2U, 3U));
        });
        const Pattern_period turns(float2(0.0F, chart_size.y * float(metal::abs(lattice.steps[1].y))), period.stretch);
        return {knit, lattice, repeating(steps[2], period).inverse, chart_size, turns, purled};
    }

    auto wales() const -> int { return tile.steps[0].y == 0 ? metal::abs(tile.steps[0].x) * int(repeat.x) : 0; }

    auto place(const float2 stitch) const -> float2 { return tile.cell * (stitch / repeat); }

    // --- [CHART]

    auto charted(const float wale, const float course) const -> material_stitch {
        const uint2 size = knit.chart.extent();
        const uint2 at = uint2(wrapped_cell<true>(int2(int(wale), int(course)), int2(size)));
        return knit.chart[at.y * size.x + at.x];
    }

    auto stitch(const float wale, const float course) const -> Knit_stitch {
        constexpr float under = 0.6F;
        const material_stitch own = charted(wale, course);
        const float face = (own.purled != 0U) != (knit.reverse != 0U) ? -1.0F : 1.0F;
        const float behind = -knit.loop.depth - under;
        const float raised =
            float(fold(Steps<material_stitch_held>(), 0U, [&](const uint step, const uint held) { return held == step && charted(wale, course + float(step + 1U)).held() ? step + 1U : held; }));
        const bool dropped = own.kind == material_stitch_kind_dropped;
        return dropped || own.kind == material_stitch_kind_slipped ? Knit_stitch{face, -2.0F * knit.loop.height, 0.0F, 0.0F, dropped ? 0.0F : behind, 1.0F, own.dye}
               : own.kind == material_stitch_kind_tucked           ? Knit_stitch{face, raised, float(own.leaning), 0.35F, behind, 0.6F, own.dye}
                                                                   : Knit_stitch{face, raised, float(own.leaning), 1.0F / (1.0F + 0.5F * raised), 0.0F, 0.0F, own.dye};
    }

    [[gnu::always_inline]] auto course(const float number, const float wale, const bool beneath = false) const -> Knit_course {
        const float cell = metal::floor((number + 0.5F) / repeat.y);
        const int2 home = tile.wrapped(int2(0, int(cell)));
        const float first = metal::floor(wale) - float(Knit_course::window / 2U);
        const auto stitches = collected<Knit_course::window>([&](const uint index) { return stitch(beneath ? grounded(first + float(index)) : first + float(index), number); });
        const float2 most =
            fold(Steps<Knit_course::window>(), float2(0.0F), [&](const uint index, const float2 held) { return metal::max(held, float2(stitches[index].raise, metal::abs(stitches[index].shift))); });
        return {number, home.y * int(repeat.y) + int(number - cell * repeat.y), home.x * int(repeat.x), first, most.x, most.y, stitches};
    }

    // --- [LOOPS]

    [[gnu::always_inline]] auto loop(const Dual<2> at, const Knit_course& course) const -> Yarn_crest {
        return by_reference([&]() __attribute__((always_inline)) -> Yarn_crest {
            constexpr float deviation = 3.4641F;
            constexpr float passing = 0.32F;
            const float whole = metal::floor(at.value);
            const Knit_stitch own = course[whole];
            const Dual<2> turn = at - whole - 0.5F;
            const float change = 0.5F * (course[whole + (turn.value < 0.0F ? -1.0F : 1.0F)].face - own.face);
            const Dual<2> passed = saturate((abs(turn) - passing) / (0.5F - passing));
            const Dual<2> side = own.face + change * smoothstep(0.0F, 1.0F, passed);

            const auto swing = bearing(math_tau * turn);
            const Dual<2> doubled = squared(swing[0]) - squared(swing[1]);
            const Dual<2> crossed = 2.0F * swing[0] * swing[1];
            const Dual<2> weight = 0.5F + 0.5F * swing[0];
            const float eased = 0.125F * knit.loop.tension * metal::saturate(knit.yarn.diameter / knit.loop.gauge.x);
            const Dual<2> pressed = eased * (1.0F - doubled);
            const Dual<2> slack = 1.0F - 2.0F * pressed;

            const uint2 stitch = as_type<uint2>(int2(wrapped_index(int(whole) + course.start, wales()), course.home));
            const float3 stray = deviation * knit.loop.unevenness * (unit_draws(stitch.x, stitch.y, knit.seed, 3U).xyz - 0.5F);
            const float bulge = knit.loop.bulge * own.width;
            const float aside = stray.x + own.shift;
            const float height = knit.loop.height * stray.z + stray.y + own.raise;
            const Dual<2> looped = pressed - knit.loop.depth * doubled;
            const Dual<2> x = (at + bulge * crossed * slack + weight * aside) * knit.loop.gauge.x;
            const Dual<2> y = (course.number + 0.5F + knit.loop.height * swing[0] + weight * height) * knit.loop.gauge.y;
            const Dual<2> lift = knit.yarn.diameter * side * (looped + weight * (own.level - looped) * own.loose + 0.5F * knit.ribbing);
            const Dual<2> radius = (0.5F * knit.yarn.diameter * metal::rsqrt(1.0F + 0.15F * metal::max(own.raise, 0.0F))) * (1.0F - pressed);
            const auto rate = [](const Dual<2> along) { return Dual<2>(along.slope.x, float2(along.curvature[0].x, 0.0F)); };
            return {x, y, lift, radius, rate(x), rate(y), rate(lift), rate(radius)};
        });
    }

    // --- [FABRIC]

    auto cycle(const uint courses) const -> float { return Lattice_repeat::fitted(turns, float2(1.0F, float(courses))).pitch.y; }

    auto turned(const material_cable cable, const Dual<2> course) const -> Dual_vector<2, 2> { return bearing((math_tau / cycle(2U * cable.courses)) * (course - cable.start)); }

    auto strayed(const material_cable cable, const Dual<2> course) const -> Dual<2> {
        const auto traveled = [&] {
            const Dual<2> phase = course / cycle(cable.returning) + 0.25F;
            return cable.wander * (1.0F - 4.0F * abs(phase - metal::floor(phase.value) - 0.5F));
        };
        return cable.returning > 0U ? traveled() : Dual<2>();
    }

    MEANING("Increases of a shaping worked by a course, each new stitch opening fast and settling before the next") auto increased(const material_shaping own, const Dual<2> course) const -> Dual<2> {
        const float period = own.returning > 0U ? cycle(own.returning) : 0.0F;
        const Dual<2> passed = course - own.start;
        const Dual<2> grown = period > 0.0F ? 0.5F * period - abs(passed - period * (metal::floor(passed.value / period) + 0.5F)) : max(passed, 0.0F);
        const Dual<2> steps = grown * (1.0F / own.courses);
        const float whole = metal::floor(steps.value);
        const Dual<2> part = steps - whole;
        return min(whole + part * (2.0F - part), float(own.times));
    }

    MEANING("Width of a cable over that of its strands side by side, half as wide where they lie on each other") static auto gathering(const Dual<2> apart) -> Dual<2> {
        constexpr float rounded = 0.04F;
        return (1.0F + sqrt(squared(apart) + rounded)) / (1.0F + metal::sqrt(1.0F + rounded));
    }

    MEANING("Room the wales below one take, each as wide as its cable, its rib or its shaping leaves it") auto drawn(const float wale, const Dual<2> course) const -> Dual<2> {
        const int4 below = int(wale) - int4(0, 32, 64, 96);
        const uint4 folded = metal::select(uint4(0U), metal::popcount(folding << uint4(metal::clamp(32 - below, int4(0), int4(31)))), below > 0);
        const uint ribs = fold(Steps<material_chart_wales>(knit.drawn_in > 0.0F ? metal::subsat(uint(wale), cached) : 0U),
            folded.x + folded.y + folded.z + folded.w,
            [&](const uint index, const uint count) { return count + uint(knit.chart.purled(cached + index)); });
        const Dual<2> gained = fold(Steps<field_rows_limit>(knit.shaping.count), Dual<2>(wale - knit.drawn_in * float(ribs)), [&](const uint index, const Dual<2> held) {
            const material_shaping own = knit.shaping.first[index];
            const float whole = float(own.times * (own.left + own.right));
            const float within = metal::clamp(wale - float(own.first), 0.0F, whole);
            const Dual<2> made = increased(own, course);
            return held - within + min(made * float(own.left), within) + max(within - whole + made * float(own.right), 0.0F);
        });
        return fold(Steps<field_rows_limit>(knit.cables.count), gained, [&](const uint index, const Dual<2> held) {
            const material_cable cable = knit.cables.first[index];
            const Dual<2> first = float(cable.first) + strayed(cable, course);
            const auto under = [&](const Dual<2> along) {
                const float laps = metal::floor(along.value / repeat.x);
                return min(along - laps * repeat.x, 2.0F * float(cable.wales)) + 2.0F * float(cable.wales) * laps;
            };
            return held - (under(wale - first) - under(-first)) * (1.0F - gathering(turned(cable, course)[0]));
        });
    }

    auto gathered(const Dual_vector<2, 2> flat) const -> Dual_vector<2, 2> {
        const auto found = [&]() -> Dual_vector<2, 2> {
            const Dual<2> room = drawn(repeat.x, flat[1]);
            const Dual<2> laid = mix(Dual<2>(repeat.x), room, knit.fanned);
            const float cell = metal::floor(safe_div(flat[0].value, laid.value));
            const Dual<2> sought = (flat[0] - cell * laid) * safe_div(room, laid);
            const float wale = float(partition_point(1U, uint(repeat.x), [&](const uint next) { return drawn(float(next), flat[1].value).value <= sought.value; }) - 1U);
            const Dual<2> from = drawn(wale, flat[1]);
            return {{{cell * repeat.x + wale + safe_div(sought - from, drawn(wale + 1.0F, flat[1]) - from), flat[1]}}};
        };
        return knit.cables.count + knit.shaping.count > 0U || metal::any(folding != 0U) || (knit.drawn_in > 0.0F && repeat.x > float(cached)) ? found() : flat;
    }

    auto opened(const Dual_vector<2, 2> at) const -> Dual_vector<2, 2> {
        constexpr float2 middle(0.5F, 0.25F);
        const float2 first = metal::floor(at.value() - middle);
        const float3 hole = fold(Steps<4U>(), float3(0.0F, 0.0F, INFINITY), [&](const uint index, const float3 held) {
            const float2 cell = first + float2(float(index & 1U), float(index >> 1U));
            const float reach = metal::distance(at.value(), cell + middle);
            return charted(cell.x, cell.y).opened != 0U && reach < held.z ? float3(cell, reach) : held;
        });
        const auto pulled = [&]() -> Dual_vector<2, 2> {
            const auto offset = at - (hole.xy + middle);
            const Dual<2> fall = 1.0F - length(offset) / knit.easing;
            return at - offset * (knit.opening * squared(fall));
        };
        return hole.z > 0.0F && hole.z < knit.easing ? pulled() : at;
    }

    MEANING("Middle of the home of a cable, in the copy that passes nearest a wale") auto home(const material_cable cable, const float wale) const -> float {
        const float own = float(cable.first + cable.wales);
        return own + repeat.x * metal::floor((wale - own) / repeat.x + 0.5F);
    }

    MEANING("Wale whose stitches the ground shows at one, that beside the home of a cable where it wandered off") auto grounded(const float wale) const -> float {
        return fold(Steps<field_rows_limit>(knit.cables.count), wale, [&](const uint index, const float held) {
            const material_cable cable = knit.cables.first[index];
            const float away = wale + 0.5F - home(cable, wale);
            return cable.returning > 0U && metal::abs(away) < float(cable.wales) ? home(cable, wale) - float(cable.wales) - 1.0F : held;
        });
    }

    [[gnu::always_inline]] auto ground(const Dual_vector<2, 2> at) const -> Knit_coordinates {
        const float2 wales = fold(Steps<field_rows_limit>(knit.cables.count), float2(-INFINITY, INFINITY), [&](const uint index, const float2 held) {
            const material_cable cable = knit.cables.first[index];
            const float strays = strayed(cable, at[1].value).value;
            const float center = strays + home(cable, at[0].value - strays);
            const float2 beside = center + repeat.x * (at[0].value < center ? float2(-1.0F, 0.0F) : float2(0.0F, 1.0F)) + float(cable.wales) * float2(1.0F, -1.0F);
            return float2(metal::max(held.x, beside.x), metal::min(held.y, beside.y));
        });
        return {knit.opening > 0.0F ? opened(at) : at, 0.0F, wales};
    }

    [[gnu::always_inline]] auto strand(const Dual_vector<2, 2> at, const uint number) const -> Knit_coordinates {
        const material_cable cable = knit.cables.first[number / 2U];
        const float width = float(cable.wales);
        const float side = number % 2U == 0U ? 1.0F : -1.0F;
        const Dual<2> along = at[0] - strayed(cable, at[1]);
        const float center = home(cable, along.value);
        const auto turn = turned(cable, at[1]);
        const Dual<2> across = gathering(turn[0]) * (along - center) - (0.5F * width * side) * turn[0];
        const Dual<2> bank = min(max(2.0F * across / width, -1.0F), 1.0F);
        const float raised = knit.reverse != 0U ? -side * cable.lift : side * cable.lift;
        const float own = center + 0.5F * width * side;
        return {{{{own + across, at[1]}}}, knit.yarn.diameter * (raised * turn[1] + metal::saturate(metal::abs(raised)) * (1.0F - squared(squared(bank)))), own + 0.5F * width * float2(-1.0F, 1.0F)};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_knit::operator()(const Surface_state held) const -> Surface_state {
    constexpr uint loops = 7U;
    constexpr uint pieces = 8U;
    constexpr uint row = 4U;
    constexpr uint middle_course = uint(material_stitch_held) + 1U;
    const Knit_lattice fabric = Knit_lattice::of(*this, held.period.on(held.stock));
    const float2 gauge = loop.gauge;
    const float flatness = 1.0F - loop.compression;
    const float loop_length = this->loop_length();
    const float around = loop_length * float(fabric.wales());
    const float radius = 0.5F * yarn.diameter * (1.0F + yarn.looseness) * metal::rsqrt(flatness);
    const float packing = 0.5F * yarn.fiber.roundness * yarn.fiber.roundness;
    const metal::float2x2 lattice = Dual<2>::diagonal(fabric.repeat) * fabric.tile.inverse;
    const auto dyed = [&](const float2 stitch, const int home, const float width) {
        const metal::float2x2 way(fabric.place(float2(1.0F / loop_length, 0.0F)), fabric.place(float2(0.0F, 1.0F)));
        const float2 place = fabric.place(stitch);
        return yarn.dyeing(yarn.color, (fabric.dyeing * place).x, held.stock, place, way, float(home), width * loop_length / gauge.x, seed);
    };

    const auto tapped = [&](const float2 point, const metal::float2x2 footprint, const bool afar) {
        const float pixel = footprint_width(footprint);
        const auto looped = [&](const Knit_coordinates& place, const bool beneath) {
            const float2 middle = place.at.value();
            const float start = metal::floor(middle.y) - float(middle_course);
            const auto local = place.at * gauge;
            const auto courses = collected<loops>(
                [&](const uint index) __attribute__((always_inline)) { return afar && index != middle_course ? Knit_course{} : fabric.course(start + float(index), middle.x, beneath); });
            const auto thread_key = [&](const Knit_course& course, const uint stream) { return pcg(uint4(0U, as_type<uint>(course.home), seed, stream)).x; };
            const auto spun = [&](const Knit_course& course, const float wale) {
                return order_color(stripes, dyed(float2(wale, course.number + 0.5F), course.home, pixel), dyes, course.number + float2(0.0F, 1.0F));
            };
            const auto counted = [&]() -> float4 {
                constexpr uint stitches = 8U;
                const auto& course = courses[middle_course];
                const float3 own = spun(course, middle.x);
                const float wide = beneath && held.stock.footprint() >= fabric.repeat.x * gauge.x ? fabric.repeat.x : 0.0F;
                return fold(Steps<stitches>(), float4(0.0F), [&](const uint index, const float4 sum) {
                    const material_stitch stitch = fabric.charted(metal::floor(middle.x + wide * ((float(index) + 0.5F) / float(stitches) - 0.5F)), course.number);
                    return sum + float4(dyed_yarn(dyes, stitch.dye, own), float(stitch.opened)) / float(stitches);
                });
            };
            const float4 mean = afar ? counted() : float4(0.0F);
            const auto traced = [&](const uint index) __attribute__((always_inline)) {
                const auto& course = courses[index];
                const float search = metal::max(1.0F, 0.5F + loop.bulge + radius / gauge.x) + course.widest;
                const float column = metal::round(middle.x * 8.0F / search) * (0.125F * search);
                const float2 ends(metal::max(column - search, place.wales.x), metal::min(column + search, place.wales.y));
                const auto found = [&]() __attribute__((always_inline)) {
                    const Yarn_path path = sample_yarn_crest<24U>([&](const Dual<2> t) __attribute__((always_inline)) { return fabric.loop(t, course); },
                        local[0],
                        local[1],
                        ends.x,
                        ends.y - ends.x,
                        loop_length,
                        flatness,
                        footprint,
                        thread_key(course, 0U));
                    return yarn_section(
                        yarn, with<&Yarn_path::along, &Yarn_path::lift, &Yarn_path::round>(path, path.along + loop_length * float(course.start), path.lift + place.lift, around), footprint);
                };
                const float margin = 2.0F * loop.height * loop.unevenness + (radius + pixel) / gauge.y;
                const float offset = middle.y - course.number - 0.5F;
                const bool reached = offset >= -loop.height - margin && offset <= loop.height + course.highest + margin;
                return reached && ends.x < ends.y ? found() : Yarn_section{};
            };
            const auto pieced = [&](const uint index) __attribute__((always_inline)) {
                const auto& course = courses[middle_course];
                const float turn = metal::floor(middle.x) + (float((index + pieces - row / 2U) % pieces) + 0.5F) / float(pieces);
                const Yarn_crest at = fabric.loop(Dual<2>::variable(turn, 0), course);
                const float2 run(at.dx.value, at.dy.value);
                const float2 way = inverted(metal::transpose(metal::float2x2(local[0].slope, local[1].slope))) * run;
                const Yarn_path path{
                    .along = loop_length * (turn + float(course.start)),
                    .across = 0.0F,
                    .heading = safe_normalize(way),
                    .lift = Dual<2>(at.lift.value + place.lift.value, way * safe_div(at.climb.value, metal::length_squared(way))),
                    .flatness = flatness,
                    .radius = at.radius.value,
                    .key = thread_key(course, 0U),
                    .round = around
                };
                return yarn_section(yarn, path, footprint, float(pieces) * gauge.x * gauge.y / metal::length(run)).covered(1.0F - (0.3F + 0.3F * opening) * mean.w);
            };
            const auto floating_dye = [&](const Knit_course& course) {
                const float wale = metal::floor(middle.x);
                const uint own = course[wale].dye;
                return fold(Steps<8U>(), own, [&](const uint step, const uint other) { return other == own ? fabric.charted(wale + float(step + 1U), course.number).dye : other; });
            };
            const auto floated = [&](const uint index) __attribute__((always_inline)) {
                const auto& course = courses[index];
                const float wale = metal::floor(middle.x);
                const float along = middle.x - wale;
                const Yarn_path path{
                    .along = (place.at[0] + float(course.start)) * gauge.x,
                    .across = afar ? Dual<2>() : (place.at[1] - (course.number + 0.5F - 0.35F * loop.height) + slack * along * (1.0F - along)) * gauge.y,
                    .heading = float2(1.0F, 0.0F),
                    .lift = place.lift + (reverse != 0U ? 1.0F : -1.0F) * yarn.diameter * (loop.depth + 0.8F),
                    .flatness = flatness,
                    .radius = 0.5F * yarn.diameter,
                    .key = thread_key(course, 1U)
                };
                const bool reached = metal::abs(path.across.value) < radius + pixel && wale >= place.wales.x && wale < place.wales.y;
                return reached && floating_dye(course) != course[wale].dye ? yarn_section(yarn, path, footprint, afar ? gauge.y : 0.0F) : Yarn_section{};
            };
            const auto numbered = [&](const uint index) { return index >= pieces ? index - pieces + uint(material_stitch_held) : afar ? middle_course : 2U * index - loops * (index / row); };
            const auto sections = collected<pieces + row>([&](const uint index) __attribute__((always_inline)) {
                const uint own = numbered(index);
                const bool present = index < pieces ? afar || own < loops : carried != 0U && index < pieces + 3U && (!afar || own == middle_course);
                return !present ? Yarn_section{} : index >= pieces ? floated(own) : afar ? pieced(index) : traced(own);
            });
            return composite_yarn_sections<row>(
                sections,
                [&](const uint index) {
                    const auto& section = sections[index];
                    const bool loose = index >= pieces;
                    const auto& course = courses[numbered(index)];
                    const float wale = loose || afar ? middle.x : section.along / loop_length - float(course.start);
                    const float3 color = afar && !loose ? mean.rgb : dyed_yarn(dyes, loose ? floating_dye(course) : course[metal::floor(wale)].dye, spun(course, wale));
                    const float depth = metal::max(loop.depth * yarn.diameter + place.lift.value - section.height.value, 0.0F);
                    return shade_yarn_section(yarn, section, color, footprint, fiber_horizon(depth, gauge.y));
                },
                footprint);
        };
        const auto at = fabric.gathered(lattice * Dual_vector<2, 2>::variables(point));
        const float beside = afar ? 0.0F : 0.5F + loop.bulge + (radius + pixel) / gauge.x;
        return fold(Steps<1U + 2U * field_rows_limit>(1U + 2U * cables.count), Cloth_sample{}, [&](const uint layer, const Cloth_sample below) {
            const Knit_coordinates place = layer == 0U ? fabric.ground(at) : fabric.strand(at, layer - 1U);
            const float across = place.at[0].value;
            return across > place.wales.x - beside && across < place.wales.y + beside ? stacked(below, looped(place, layer == 0U), footprint) : below;
        });
    };
    const float2 center = held.stock.point.xy;
    const metal::float2x2 texel(held.stock.dx.xy, held.stock.dy.xy);
    const float2 repeats(fabric.repeat.x, float(yarn_repeat(uint(fabric.repeat.y), returning())));
    const auto near = [&](const float2 point, const metal::float2x2 footprint) { return tapped(point, footprint, false); };
    const auto far = [&](const float) {
        const auto stitched = lattice * Dual_vector<2, 2>::variables(center);
        return sample_repeating_cloth<32U>(Dual_vector<2, 2>{{{stitched[1], stitched[0]}}}, repeats.yx, texel, [&](const float2 step) { return tapped(center + step, texel * 0.25F, true); });
    };
    const float thickness = yarn.diameter * (loop.depth + 0.5F * ribbing + 0.5F);
    const Surface_state knitted = sample_filtered_cloth<3U>(held.stock, metal::min(metal::min(gauge.x, gauge.y), yarn.diameter), seed, near, far).over(held, thickness);
    return hairs(knitted.with<&Surface_state::pores, &Surface_state::pore_depth>(max(knitted.pores, 1.0F - packing), max(knitted.pore_depth, 2.0F * thickness)));
}

#endif
