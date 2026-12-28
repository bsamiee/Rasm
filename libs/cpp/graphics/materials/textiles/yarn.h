#pragma once

#include "fibers.h"
#include "graphics/materials/slots.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_yarn_plies = 24 };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SPINNING]

typedef struct SUBJECT(color) material_melange {
    packed_float3 color COLOR("Color of these fibers, linear Rec.709");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the yarn spun from them");
    uint32_t plies PARAMETER(parameter_unit_one, 0, material_yarn_plies, "Whole plies spun from them, 0 where they mix through every ply");
} material_melange;

ROWS(material_melange);

typedef struct SUBJECT(variation) material_slub {
    packed_float3 color COLOR("Color of the fibers it is spun from, linear Rec.709");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of those fibers in its middle, 0 for a thick place of the yarn's own color and near 1 for a fleck");
    float frequency PARAMETER(parameter_unit_per_meter, 0.0F, 1000.0F, "Places per meter of yarn") USUAL(0.0F, 30.0F);
    float length PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length of one") USUAL(0.003F, 0.05F);
    float swell PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Thickness it gains over the mean") USUAL(0.3F, 1.5F);
} material_slub;

ROWS(material_slub);

// --- [DYEING]

typedef struct SUBJECT(color) material_dye_stretch {
    packed_float3 color COLOR("Color of the stretch, linear Rec.709");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Strength of that color over the yarn's own, 0 where the yarn was tied off");
    float length PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length of yarn it covers") USUAL(0.005F, 0.5F);
} material_dye_stretch;

ROWS(material_dye_stretch);

typedef struct SUBJECT(color) material_dye_bath {
    packed_float3 color COLOR("Color it alone gives the yarn, linear Rec.709. A later bath lies over the earlier ones, as blue over red turns maroon");
    float strength PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Dye taken up over the amount that gives that color") USUAL(0.1F, 1.5F);
    material_guide open PARAMETER(parameter_unit_meter,
        -1.0F,
        1.0F,
        "Distance from the edge of what the ties leave open to it, below 0 inside, drawn on the finished cloth and read where each bundle will lie. The whole yarn where it follows no field");
} material_dye_bath;

ROWS(material_dye_bath);

typedef struct SUBJECT(color) material_dyeing {
    material_dye_stretch_rows stretches MEANING("Colors along the yarn in order, laid before it is woven or knitted, as space dye and plain ikat are. None leaves one color");
    material_dye_bath_rows baths MEANING("Baths it then went through, first to last, each under ties of its own. In both yarns of a cloth they make a double ikat, in the warp alone a printed warp");
    uint32_t mirrored PARAMETER(parameter_unit_one, 0, 1, "1 where the stretches turn back at their ends");
    uint32_t bundle PARAMETER(parameter_unit_one, 0, 4096, "Yarns tied and dyed as one, each for itself below 2");
    float bleed PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length over which one dye wicks into the next or under a tie, thinning as it goes") USUAL(0.0F, 0.02F);
    float slip PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Standard deviation of where the colors fall on one bundle against the next") USUAL(0.0F, 0.01F);
    float stray PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Standard deviation of where they fall on one yarn of a bundle against the next, which feathers an edge") USUAL(0.0F, 0.005F);
    float step PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Shift of the stretches from each bundle to the next, which draws them into slants") USUAL(-0.01F, 0.01F);
} material_dyeing;

// --- [YARN]

typedef struct SUBJECT(form) material_yarn {
    packed_float3 color COLOR("Color of a mass of the fibers, linear Rec.709");
    material_melange_rows melange MEANING("Fibers of other colors spun among them");
    float streaks PARAMETER(parameter_unit_one, 0.0F, 0.95F, "How far one color keeps together where the fibers were mixed poorly, an even melange at 0") USUAL(0.0F, 0.7F);
    float streak_length PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Length of a streak of one color along the yarn") USUAL(0.01F, 0.2F);
    material_dyeing dyeing;
    packed_float3 core COLOR("Color of the fibers dye never reached");
    float core_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a crest wear laid bare down to them");
    float dye_depth PARAMETER(parameter_unit_meter, 0.0F, 0.025F, "Depth of the dye ring, 0 where fiber color is uniform through its depth");
    float dye_fade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far the dye thins toward the bottom of its ring, an even ring at 0") USUAL(0.0F, 1.0F);
    float abrasion PARAMETER(parameter_unit_meter, 0.0F, 0.025F, "Depth worn from the exposed crest of a yarn") USUAL(0.0F, 0.0001F);
    material_fiber fiber;
    float diameter PARAMETER(parameter_unit_meter, 0.00001F, 0.05F, "Mean diameter of the round, unpressed yarn") USUAL(0.0001F, 0.003F);
    uint32_t plies PARAMETER(parameter_unit_one, 0, material_yarn_plies, "Strands twisted into the yarn, a single one below 2");
    float fullness PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Section of a strand, round up to 2 and flatter on top with squarer shoulders above it, as split reed and tape are") USUAL(2.0F, 8.0F);
    float ply_press PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far plies flatten against each other, round and touching at 0") USUAL(0.1F, 0.5F);
    float ply_twist PARAMETER(parameter_unit_per_meter, -5000.0F, 5000.0F, "Turns of the plies about each other, Z-twist above 0") USUAL(-800.0F, 800.0F);
    float twist PARAMETER(parameter_unit_per_meter, -5000.0F, 5000.0F, "Turns of the fibers about their ply, Z-twist above 0") USUAL(-1200.0F, 1200.0F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of thickness over its mean") USUAL(0.02F, 0.3F);
    float reach PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Length over which thickness changes") USUAL(0.005F, 0.05F);
    float drift PARAMETER(parameter_unit_one, 1.0F, 100.0F, "Length of the slower changes under those, over that length") USUAL(3.0F, 10.0F);
    material_slub_rows slubs MEANING("Thick places and flecks, each kind with its own number, length and color");
    float looseness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the radius that is loose fiber, which frays the outline and hides the plies") USUAL(0.02F, 0.4F);
    float shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of tone between one yarn and the next, and along each") USUAL(0.0F, 0.2F);
    float wander PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of a yarn's place over its diameter") USUAL(0.0F, 0.2F);
#ifdef __METAL_VERSION__
    auto swayed(uint key, float length, float round = 0.0F) const -> Strand_sway;

    auto girth(const Strand_sway sway, const Dual<2> distance) const -> Dual<2> { return Unevenness<Dual<2>>{sway.at(distance, 0U)}(unevenness); }

    auto displacement(const Strand_sway sway, const float pitch, const Dual<2> distance) const -> Dual<2> {
        const Dual<2> shift = wander * diameter * sway.at(distance, 1U);
        return pitch > 0.0F ? shift / sqrt(1.0F + squared(shift * (2.0F / pitch))) : shift;
    }
#endif
} material_yarn;

// --- [ORDER]

typedef struct SUBJECT(color) material_yarn_dye {
    packed_float3 color COLOR("Color it gives a mass of the yarn, linear Rec.709");
} material_yarn_dye;

ROWS(material_yarn_dye);

typedef struct SUBJECT(pattern) material_yarn_run {
    uint32_t count PARAMETER(parameter_unit_one, 0, 65535, "Yarns in the run, 0 for empty dents as wide as the pitch");
    uint32_t yarn ENTRY("creel", "Yarn the run is wound from, 0 the usual one");
    uint32_t dye ENTRY("dyes", "Dye of the run, 0 the yarn's own color");
    uint32_t fade PARAMETER(parameter_unit_one, 0, 65535, "Yarns over which it gives way to the next run thread by thread, 0 for a clean edge");
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance from one yarn of the run to the next, 0 for the usual one of that yarn") USUAL(0.0F, 0.003F);
} material_yarn_run;

ROWS(material_yarn_run);

typedef struct SUBJECT(pattern) material_yarn_order {
    material_yarn_run_rows runs MEANING("Runs of yarn side by side, none for one yarn throughout");
    uint32_t mirrored PARAMETER(parameter_unit_one, 0, 1, "1 where the order turns back at its ends, as a tartan does");
    uint32_t reserved;
} material_yarn_order;

#ifdef __METAL_VERSION__

struct Dye_mixture {
    float3 load MEANING("Absorption of the fibers over their scattering, averaged where dyes meet in the yarn");
    float3 light MEANING("Color, averaged where a pixel spans several places");

    auto seen(const float bleed, const float span) const -> float3 {
        const float crept = bleed * bleed;
        return metal::mix(light, kubelka_munk_reflectance(load, float3(1.0F)), safe_div(crept, crept + span * span));
    }
};

struct Order_extent {
    float yarns;
    float length;
};

struct Wound_yarn {
    float number;
    float center;
    float pitch;
    float place;
    float count;
    float side;
    uint yarn;
    uint dye;
};

struct Yarn_crest {
    Dual<2> x;
    Dual<2> y;
    Dual<2> lift;
    Dual<2> radius;
    Dual<2> dx;
    Dual<2> dy;
    Dual<2> climb;
    Dual<2> widening = 0.0F;

    auto projected(const Dual<2> t) const -> Yarn_crest {
        const auto at = [&](const Dual<2> field) { return t.mapped(field.value, field.slope.x, field.curvature[0].x); };
        return {at(x), at(y), at(lift), at(radius), at(dx), at(dy), at(climb), at(widening)};
    }
};

struct Yarn_path {
    Dual<2> along;
    Dual<2> forward = 0.0F;
    Dual<2> across;
    float2 heading;
    Dual<2> lift;
    Dual<2> flatness;
    Dual<2> radius;
    Dual<2> crest = 1.0F;
    uint key;
    float2 lay = float2(1.0F, 0.0F);
    float cut = 0.0F;
    float pitch = 0.0F;
    Dual<2> projected_width = 0.0F;
    Dual<2> limit MEANING("Height all matter above was rubbed away at") = 0x1p20F;
    float fineness MEANING("Length of a gram over that of the mean yarn, a finer one twisting tighter") = 1.0F;
    float round MEANING("Length after which the yarn comes round to its start, 0 for one that never does") = 0.0F;

    auto end_face() const -> float { return cut * metal::abs(lay.y); }

    auto projected_run(const material_fiber fiber) const -> float {
        const float span = metal::min(fiber.tuft, fiber.run);
        return cut > 0.0F ? metal::sqrt(metal::mix(fiber.run * fiber.run, span * span, cut * lay.y * lay.y)) : fiber.run;
    }
};

struct Yarn_section {
    Dual<2> height;
    float cover;
    float2 edge;
    Fiber_path fibers;
    float2 heading;
    float2 lay;
    float cut;
    float facing;
    float crest;
    float worn;
    float2 wear;
    float slub;
    float3 slub_color;
    float streak;
    float shade;
    float along;
    float lift;
    Dual<2> radius;
    float fiber;
    float projected_run;
    float end_face;
    uint ply;
    uint key;

    auto area() const -> Dual<2> { return {cover, edge}; }

    auto covered(const Dual<2> share) const -> Yarn_section { return with<&Yarn_section::cover, &Yarn_section::edge>(*this, cover * share.value, edge * share.value + cover * share.slope); }

    auto above(const Yarn_section other, const metal::float2x2 footprint) const -> Dual<2> {
        const Dual<2> gap = height - other.height;
        const Dual<2> spread = sqrt(squared(strand_width(gap, footprint)) + 0.5F * (fiber * fiber + other.fiber * other.fiber));
        return smoothstep(-0.5F, 0.5F, gap / max(spread, FLT_EPSILON));
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SEQUENCES]

template <typename Measure>
static inline auto sequence_length(const uint count, const bool mirrored, const Measure measure) -> float {
    return (mirrored ? 2.0F : 1.0F) * fold(Steps<field_rows_limit>(count), 0.0F, [&](const uint index, const float sum) { return sum + measure(index); });
}

template <typename State, typename Measure, typename Step>
static inline auto sequence_fold(const uint count, const bool mirrored, const float2 ends, const State start, const Measure measure, const Step step) -> State {
    struct Passed {
        State state;
        float before;
    };

    const Steps<field_rows_limit> items(count);
    const float sides = mirrored ? 2.0F : 1.0F;
    const float period = sequence_length(count, mirrored, measure);
    const float2 turns = metal::floor(ends / period);
    const float2 inside = ends - period * turns;
    return fold(items, Passed{start, 0.0F}, [&](const uint index, const Passed held) {
        const float breadth = measure(index);
        const auto reached = [&](const float from) { return metal::clamp(inside - from, 0.0F, breadth); };
        const float2 part = reached(held.before) + (sides - 1.0F) * reached(period - held.before - breadth);
        const float amount = sides * breadth * (turns.y - turns.x) + part.y - part.x;
        return Passed{step(held.state, index, amount / (ends.y - ends.x)), held.before + breadth};
    }).state;
}

// --- [ORDERS]

static inline auto order_runs(const material_yarn_order& order) -> uint { return metal::max(order.runs.count, 1U); }

static inline auto order_run(const material_yarn_order& order, const uint index) -> material_yarn_run {
    return order.runs.count > 0U ? material_yarn_run(order.runs.first[index]) : material_yarn_run{1U, 0U, 0U, 0U, 0.0F};
}

static inline auto order_count(const material_yarn_order& order) -> float {
    return metal::max(sequence_length(order_runs(order), order.mirrored != 0U, [&](const uint index) { return float(order_run(order, index).count); }), 1.0F);
}

template <typename Pitch>
static inline auto order_extent(const material_yarn_order& order, const Pitch pitch) -> Order_extent {
    const auto wide = [&](const uint index) {
        const material_yarn_run run = order_run(order, index);
        return float(metal::max(run.count, 1U)) * pitch(run);
    };
    return {order_count(order), sequence_length(order_runs(order), order.mirrored != 0U, wide)};
}

MEANING("Folds the runs between two places of an order, each with the share of those yarns it holds") template <typename State, typename Step>
static inline auto order_fold(const material_yarn_order& order, const float2 ends, const State start, const Step step) -> State {
    return sequence_fold(
        order_runs(order),
        order.mirrored != 0U,
        ends,
        start,
        [&](const uint index) { return float(order_run(order, index).count); },
        [&](const State held, const uint index, const float share) { return step(held, order_run(order, index), share); });
}

template <bool Numbered, typename Pitch>
static inline auto wound_yarn(const material_yarn_order& order, const Order_extent whole, const float at, const uint seed, const Pitch pitch) -> Wound_yarn {
    struct Walk {
        uint run;
        float yarns;
        float length;
    };

    const uint runs = order_runs(order);
    const float period = Numbered ? whole.yarns : whole.length;
    const float turn = metal::floor(at / period);
    const float inside = at - period * turn;
    const bool back = order.mirrored != 0U && inside >= 0.5F * period;
    const float sought = back ? period - inside - float(Numbered) : inside;
    const auto passed = [&](const Walk held) -> Walk {
        const material_yarn_run run = order_run(order, held.run);
        return {held.run + 1U, held.yarns + float(run.count), held.length + float(metal::max(run.count, 1U)) * pitch(run)};
    };
    const Walk found = fold(
        Steps<field_rows_limit>(runs - 1U),
        Walk{0U, 0.0F, 0.0F},
        [&](const uint, const Walk held) { return passed(held); },
        [&](const Walk held) {
            const Walk next = passed(held);
            return sought >= (Numbered ? next.yarns : next.length);
        });
    const material_yarn_run own = order_run(order, found.run);
    const float step = pitch(own);
    const float count = float(own.count);
    const float place = metal::clamp(Numbered ? sought - found.yarns : metal::floor((sought - found.length) / step), 0.0F, metal::max(count - 1.0F, 0.0F));
    const float center = found.length + (place + 0.5F) * step;
    const float index = found.yarns + place;
    const float number = turn * whole.yarns + (back ? whole.yarns - 1.0F - index : index);
    const auto beside = [&](const uint run, const bool open) {
        const uint next = (found.run + run) % runs;
        return open || order.mirrored == 0U ? next : found.run;
    };
    const auto given_way = [&]() -> material_yarn_run {
        const material_yarn_run after = order_run(order, beside(1U, found.run + 1U < runs));
        const material_yarn_run before = order_run(order, beside(runs - 1U, found.run > 0U));
        const float draw = unit_draws(as_type<uint>(int(number)), seed).x;
        const float2 left = 0.5F - (float2(count - place, place + 1.0F) - 0.5F) / metal::max(metal::min(float2(own.fade, before.fade), 2.0F * count), FLT_MIN);
        return draw < left.x ? after : 1.0F - draw < left.y ? before : own;
    };
    const material_yarn_run spun = runs > 1U && count > 0.0F ? given_way() : own;
    return {
        .number = number,
        .center = turn * whole.length + (back ? whole.length - center : center),
        .pitch = step,
        .place = place,
        .count = count,
        .side = back ? -1.0F : 1.0F,
        .yarn = spun.yarn,
        .dye = spun.dye
    };
}

static inline auto dyed_yarn(const material_yarn_dye_rows& dyes, const uint dye, const float3 own) -> float3 { return dye > 0U && dye <= dyes.count ? float3(dyes.first[dye - 1U].color) : own; }

static inline auto order_color(const material_yarn_order& order, const float3 own, const material_yarn_dye_rows& dyes, const float2 ends) -> float3 {
    const auto summed = [&](const float3 sum, const material_yarn_run run, const float share) { return sum + share * dyed_yarn(dyes, run.dye, own); };
    return order.runs.count > 0U ? order_fold(order, ends, float3(0.0F), summed) : own;
}

MEANING("Yarns after which two repeats side by side come round together, the first alone where that is too far off") static inline auto yarn_repeat(const uint first, const uint second) -> uint {
    const ulong common = second > 0U ? ulong(first / shared_step(uint2(first, second))) * second : 0UL;
    return common > 0UL && common <= ulong(1U << 24U) ? uint(common) : first;
}

// --- [IRREGULARITY]

inline auto material_yarn::swayed(const uint key, const float length, const float round) const -> Strand_sway {
    const Lattice_repeat run = Lattice_repeat::fitted(float2(round), reach * float2(1.0F, drift));
    const float2 rate = 1.0F / run.pitch;
    const float2 phase = length * rate + unit_draws(key, 4U).xy;
    const Strand_sway near = Strand_sway::drawn(key, phase.x, int(run.count.x));
    const Strand_sway far = Strand_sway::drawn(branch(key, 1U), phase.y, int(run.count.y));
    return {M_SQRT1_2_F * (near.value + far.value), M_SQRT1_2_F * (rate.x * near.slope + rate.y * far.slope), M_SQRT1_2_F * (rate.x * rate.x * near.bend + rate.y * rate.y * far.bend)};
}

// --- [SECTIONS]

struct Yarn_slub {
    Dual<2> swell;
    float dye;
    float3 color;
};

static inline auto yarn_slub(const material_yarn yarn, const uint key, const Dual<2> along, const float round = 0.0F) -> Yarn_slub {
    return fold(Steps<field_rows_limit>(yarn.slubs.count), Yarn_slub{}, [&](const uint row, const Yarn_slub before) {
        const material_slub slub = yarn.slubs.first[row];
        const Lattice_repeat places = Lattice_repeat::fitted(float2(round, 0.0F), float2(metal::max(safe_div(1.0F, slub.frequency), slub.length)));
        const float cell = places.pitch.x;
        const float first = metal::floor(safe_div(along.value, cell)) - 1.0F;
        return fold(Steps<3U>(slub.frequency * slub.length > 0.0F ? 3U : 0U), before, [&](const uint index, const Yarn_slub held) {
            const float site = first + float(index);
            const float4 draw = unit_draws(key, as_type<uint>(wrapped_index(int(site), int(places.count.x))), row, 2U);
            const float reach = metal::min(0.5F * slub.length * (0.5F + draw.z), cell);
            const Dual<2> t = (along - (site + draw.x) * cell) / reach;
            const Dual<2> s = max(0.0F, 1.0F - squared(t));
            const float dye = slub.share * s.value;
            return Yarn_slub{held.swell + (2.0F * draw.w * slub.swell) * squared(s), held.dye + dye, held.color + dye * float3(slub.color)};
        });
    });
}

static inline auto broadest_slub(const material_yarn yarn) -> float2 {
    return fold(Steps<field_rows_limit>(yarn.slubs.count), float2(0.0F), [&](const uint row, const float2 held) {
        const material_slub slub = yarn.slubs.first[row];
        return slub.frequency > 0.0F ? metal::max(held, float2(2.0F * slub.swell, slub.length)) : held;
    });
}

static inline auto ply_radius(const material_yarn yarn) -> float {
    const float girth = (1.0F + yarn.ply_press) * metal::sin(M_PI_F / float(metal::max(yarn.plies, 2U)));
    return yarn.plies > 1U ? girth / (1.0F + girth) : 1.0F;
}

static inline auto whole_turns(const float twist, const float round) -> float { return round > 0.0F ? metal::rint(twist * round) / round : twist; }

static inline auto yarn_section(const material_yarn yarn, const Yarn_path path, const metal::float2x2 footprint) -> Yarn_section {
    const Dual<2> distance = path.along / path.fineness;
    const float round = path.round / path.fineness;
    const Strand_sway changes = yarn.swayed(path.key, distance.value, round);
    const Yarn_slub slub = yarn_slub(yarn, path.key, distance, round);
    const Dual<2> thickness = yarn.girth(changes, distance) * (1.0F + slub.swell);
    const Dual<2> pressed = sqrt(path.flatness);
    const Dual<2> radius = path.radius * thickness / pressed;
    const Dual<2> across = path.across - yarn.displacement(changes, path.pitch, distance);
    const Dual<2> reached = length(path.forward, across);
    const Dual<2> pixel = path.projected_width.value > 0.0F ? path.projected_width : strand_width(reached.value > 0.0F ? reached : across, footprint);
    const Dual<2> fringe = max(yarn.looseness * radius, max(pixel, 0.5F * yarn.fiber.diameter));

    const auto spun = [&]() -> Yarn_section {
        const float end_face = path.end_face();
        const Dual<2> squash = path.flatness * (1.0F - end_face) / sqrt(thickness);
        const Dual<2> rim = fiber_edge_radius(fringe / radius);
        const Dual<2> scale = reached.value > radius.value * rim.value ? rim / reached : 1.0F / radius;
        const Dual<2> u = path.forward * scale;
        const Dual<2> v = across * scale;
        const Dual<2> facing = sqrt(1.0F - squared(v));
        const Dual<2> spanned = squared(u) + squared(v);
        const bool flat = yarn.fullness > 2.0F;
        const Dual<2> dome = sqrt(1.0F - (flat ? powr(spanned, 0.5F * yarn.fullness) : spanned));
        const auto angle_of = [](const Dual<2> sine) {
            const float value = metal::clamp(sine.value, -1.0F, 1.0F);
            const float rate = metal::abs(value) < 1.0F ? metal::rsqrt(1.0F - value * value) : 0.0F;
            return sine.mapped(metal::asin(value), rate, value * rate * rate * rate);
        };
        struct Ply {
            Dual<2> arc;
            Dual<2> outline;
            Dual<2> coherence;
            float radius;
            uint index;
        };
        const float laid = whole_turns(yarn.ply_twist, round);
        const Dual<2> angle = angle_of(v) - math_tau * laid * distance;
        const Dual<2> offset = across / radius;
        const auto twisted = [&]() -> Ply {
            const float plies = float(metal::min(yarn.plies, uint(material_yarn_plies)));
            const float sector = math_tau / plies;
            const float width = ply_radius(yarn);
            const Dual<2> rotated = angle + math_tau * unit_draws(path.key, 2U).x;
            const float strand = metal::round(rotated.value / sector);
            const Dual<2> turn = rotated - sector * strand;
            const float2 lobe = (1.0F - width) * bearing(turn.value);
            const Dual<2> outward = turn.mapped(lobe.x, -lobe.y, -lobe.x);
            const Dual<2> aside = turn.mapped(lobe.y, lobe.x, -lobe.y);
            const Dual<2> shoulder = min(0.5F * fringe / radius, width);
            const Dual<2> chord = sqrt(max(width * width - squared(aside), squared(shoulder)));
            const Dual<2> opening = 1.0F + outward / chord;
            const Dual<2> outline = mix(outward + chord, 1.0F, yarn.looseness);
            const Dual<2> arc = angle_of(aside / width) + turn + opening * (offset - v) / facing;
            const Dual<2> span = max(strand_width(rotated, footprint), fringe / radius);
            const Dual<2> coherence = smoothstep(0.0F, 1.0F, (sector - 2.0F * abs(turn)) / span);
            return {arc, outline, coherence, width, as_type<uint>(int(strand - plies * metal::floor(strand / plies)))};
        };
        const Ply ply = yarn.plies > 1U ? twisted() : Ply{angle + (offset - v) / facing, 1.0F, 1.0F, 1.0F, 0U};
        const float girth = 0.5F * yarn.diameter * metal::rsqrt(path.fineness) * ply.radius / pressed.value;
        const float leaning = math_tau * yarn.twist * girth / path.fineness;
        const float lay = metal::rsqrt(1.0F + leaning * leaning);
        const Dual<2> elevation = flat ? radius * dome : (radius - u * path.forward - v * across) / dome;
        const Dual<2> azimuth = mix(ply.arc, offset, end_face);
        const uint key = pcg(uint3(path.key, ply.index, 3U)).x;
        const float turned = yarn.twist + (yarn.plies > 1U ? 0.0F : laid);
        const Fiber_path fibers{girth * lay * (azimuth - math_tau * yarn.twist * distance), path.along / lay, key, ply.coherence, float2(-math_tau * girth * lay * turned * round, path.round / lay)};

        const float run = path.projected_run(yarn.fiber);
        const float2 tuft = yarn.fiber.diameter * float2(yarn.fiber.tuft, run);
        const Dual<2> gap = (radius * ply.outline - reached) / fringe;
        const Dual<2> parted = yarn.looseness * tuft.x > 0.0F ? yarn.fiber.clumping * frequency_clamp(pixel / tuft.x) * ply.coherence * smoothstep(-1.0F, -0.5F, gap) : Dual<2>();
        const auto strayed = [&] {
            const Fiber_cells cells = fibers.cells(tuft.x, tuft.y);
            const auto at = placed(float2(0.0F), footprint).moved({{{cells.across, cells.along}}}).tiled(cells.count);
            return (parted * metal::rsqrt(20.0F)) * gradient_noise(key)(at).without_unresolved_variance();
        };
        const Dual<2> stray = parted.value > 0.0F ? strayed() : Dual<2>();
        const Dual<2> coverage = smoothstep(-0.5F, 0.5F, (gap + stray) / sqrt(1.0F - squared(parted)));
        const Dual<2> standing = path.lift + squash * elevation * ply.outline;
        const Dual<2> worn = max(min(yarn.abrasion * path.crest * (1.0F - squared(v)), 0.5F * path.radius), standing - path.limit);
        const Lattice_repeat streaks = Lattice_repeat::fitted(float2(round, 0.0F), float2(yarn.streak_length));
        return {
            .height = standing,
            .cover = coverage.value,
            .edge = coverage.slope,
            .fibers = fibers,
            .heading = path.heading,
            .lay = path.lay,
            .cut = path.cut,
            .facing = facing.value,
            .crest = path.crest.value,
            .worn = worn.value,
            .wear = worn.slope,
            .slub = metal::saturate(slub.dye),
            .slub_color = safe_div(slub.color, float3(slub.dye)),
            .streak = yarn.streaks > 0.0F ? Strand_sway::drawn(branch(path.key, 5U + ply.index), distance.value / streaks.pitch.x, int(streaks.count.x)).value.x : 0.0F,
            .shade = changes.value.z,
            .along = path.along.value,
            .lift = path.lift.value,
            .radius = path.radius,
            .fiber = yarn.fiber.diameter,
            .projected_run = run,
            .end_face = end_face,
            .ply = ply.index,
            .key = path.key
        };
    };
    return radius.value > 0.0F && reached.value < radius.value + fringe.value ? spun() : Yarn_section{};
}

// --- [CRESTS]

template <uint Count, typename Curve>
static inline auto sample_yarn_crest(
    const Curve curve, const Dual<2> x, const Dual<2> y, const float start, const float span, const float length, const float flatness, const metal::float2x2 footprint, const uint key) -> Yarn_path {
    const float step = span / float(Count);
    const float stop = start + span;
    const float pixel = metal::max(metal::length(footprint[0]), metal::length(footprint[1]));
    const auto point = [&](const float t) {
        const Yarn_crest at = curve(Dual<2>(t));
        return float4(at.x.value - x.value, at.y.value - y.value, at.lift.value, at.radius.value);
    };

    struct Closest {
        float4 previous;
        float level;
        float parameter;
    };

    const auto segment = [&](const uint index, const Closest best) -> Closest {
        const float first = start + step * float(index);
        const float4 next = point(first + step);
        const float4 edge = next - best.previous;
        const float run = metal::length_squared(edge.xy);
        const float along = metal::saturate(safe_div(-metal::dot(best.previous.xy, edge.xy), run, float(edge.z > 0.0F)));
        const float4 middle = best.previous + along * edge;
        const float square = middle.w * middle.w / flatness - metal::length_squared(middle.xy);
        const float slant = metal::length(float2(flatness * metal::sqrt(run), edge.z));
        const float incline = safe_div(edge.z, slant);
        const float reach = metal::sqrt(metal::max(square, 0.0F));
        const float crest = metal::saturate(along + incline * safe_div(reach, metal::sqrt(run)));
        const float4 top = best.previous + crest * edge;
        const float radius = top.w * metal::rsqrt(flatness);
        const float gap = radius * radius - metal::length_squared(top.xy);
        const float width = radius * metal::min(radius, pixel);
        const float extent = metal::length(float2(gap, width));
        const float dome = gap < 0.0F ? safe_div(width, metal::sqrt(2.0F * (extent - gap))) : metal::sqrt(0.5F * (extent + gap));
        const float level = top.z + flatness * (2.0F * dome + safe_div(gap, dome, -INFINITY)) / 3.0F;
        return level > best.level ? Closest{next, level, first + step * crest} : Closest{next, best.level, best.parameter};
    };
    const float coarse = fold(Steps<Count>(), Closest{point(start), -INFINITY, start}, segment).parameter;
    const auto balance = [&](const Yarn_crest at, const Dual<2> u, const Dual<2> v) {
        const Dual<2> dx = u - at.x;
        const Dual<2> dy = v - at.y;
        const Dual<2> radius = at.radius * metal::rsqrt(flatness);
        const Dual<2> square = squared(radius) - squared(dx) - squared(dy);
        const Dual<2> width = radius * min(radius, pixel);
        const Dual<2> extent = sqrt(squared(square) + squared(width));
        const Dual<2> dome = square.value < 0.0F ? width / sqrt(2.0F * (extent - square)) : sqrt(0.5F * (extent + square));
        return at.climb * dome + at.radius * at.widening + flatness * (dx * at.dx + dy * at.dy);
    };

    struct Bracket {
        float lower;
        float t;
        float upper;
    };

    const auto refined = [&](const uint, const Bracket search) -> Bracket {
        const Yarn_crest at = curve(Dual<2>::variable(search.t, 0));
        const Dual<2> slope = balance(at, x.value, y.value);
        const float lower = slope.value > 0.0F ? search.t : search.lower;
        const float upper = slope.value < 0.0F ? search.t : search.upper;
        const float next = search.t - safe_div(slope.value, slope.slope.x);
        const float t = slope.slope.x < 0.0F && next >= lower && next <= upper ? next : 0.5F * (lower + upper);
        return t == search.t ? Bracket{t, t, t} : Bracket{lower, t, upper};
    };
    const Bracket initial{metal::max(start, coarse - step), coarse, metal::min(stop, coarse + step)};
    const float peak = fold(Steps<6U>(), initial, refined, [](const Bracket search) { return search.lower < search.upper; }).t;
    const Yarn_crest frame = curve(Dual<2>::variable(peak, 0));
    const float stiffness = -balance(frame, x.value, y.value).slope.x;
    const auto position = [&] {
        const auto shift = [&](const Dual<2> phase) { return balance(frame.projected(phase), x, y) / stiffness; };
        const Dual<2> tangent(peak, shift(peak).slope);
        return Dual<2>(peak, tangent.slope, shift(tangent).curvature);
    };
    const Dual<2> t = peak > start && peak < stop && stiffness > 0.0F ? position() : Dual<2>(peak);
    const Yarn_crest center = frame.projected(t);
    const Dual<2> speed = sqrt(squared(center.dx) + squared(center.dy));
    const Dual<2> cosine = speed.value > 0.0F ? center.dx / speed : Dual<2>(1.0F);
    const Dual<2> sine = speed.value > 0.0F ? center.dy / speed : Dual<2>();
    const Dual<2> dx = x - center.x;
    const Dual<2> dy = y - center.y;
    const auto normal = gradient(y) * cosine - gradient(x) * sine;
    return {
        .along = length * t,
        .forward = dx * cosine + dy * sine,
        .across = dy * cosine - dx * sine,
        .heading = float2(cosine.value, sine.value),
        .lift = center.lift,
        .flatness = flatness,
        .radius = center.radius,
        .key = key,
        .projected_width = sqrt(squared(dot(normal, footprint[0])) + squared(dot(normal, footprint[1])))
    };
}

// --- [APPEARANCE]

static inline auto thinned_dye(const material_yarn yarn, const float3 dyed, const float worn) -> float3 {
    const auto thinned = [&] {
        const float3 load = metal::mix(kubelka_munk_ratio(dyed), kubelka_munk_ratio(float3(yarn.core)), yarn.dye_fade * metal::saturate(worn / yarn.dye_depth));
        return kubelka_munk_reflectance(load, float3(1.0F));
    };
    return yarn.dye_depth * yarn.dye_fade * worn > 0.0F ? thinned() : dyed;
}

static inline auto exposed_core(const material_yarn yarn, const float crest, const float worn) -> float {
    return metal::mix(yarn.core_share * crest, 1.0F, yarn.dye_depth > 0.0F ? metal::smoothstep(yarn.dye_depth, yarn.dye_depth + yarn.fiber.diameter, worn) : 0.0F);
}

struct Slub_mean {
    float swell;
    float share;
    float3 color;
};

static inline auto average_slubs(const material_yarn yarn) -> Slub_mean {
    const Slub_mean mean = fold(Steps<field_rows_limit>(yarn.slubs.count), Slub_mean{}, [&](const uint row, const Slub_mean held) {
        const material_slub slub = yarn.slubs.first[row];
        const float thick = metal::saturate(slub.frequency * slub.length);
        const float share = slub.share * thick * (2.0F / 3.0F + (16.0F / 35.0F) * slub.swell);
        return Slub_mean{held.swell + (8.0F / 15.0F) * thick * slub.swell, held.share + share, held.color + share * float3(slub.color)};
    });
    return {mean.swell, metal::saturate(mean.share / (1.0F + mean.swell)), safe_div(mean.color, float3(mean.share))};
}

static inline auto average_yarn_width(const material_yarn yarn) -> float { return yarn.diameter * (1.0F + average_slubs(yarn).swell); }

template <typename Gathered>
static inline auto spun_color(const material_yarn yarn, const float3 dyed, const uint ply, const Gathered gathered) -> float3 {
    struct Spun {
        float3 color;
        float share;
        float taken;
        uint plies;
    };

    const Spun spun = fold(Steps<field_rows_limit>(yarn.melange.count), Spun{dyed, 0.0F, 0.0F, 0U}, [&](const uint row, const Spun held) {
        const material_melange fiber = yarn.melange.first[row];
        const auto plied = [&]() -> Spun {
            const uint last = held.plies + fiber.plies;
            const float own = metal::select(float(ply >= held.plies && ply < last), metal::min(float(fiber.plies) / float(metal::max(yarn.plies, 1U)), 1.0F), ply == ~0U);
            return {held.color + own * (float3(fiber.color) - dyed), held.share, held.taken, last};
        };
        const auto mixed = [&]() -> Spun {
            const float share = metal::min(held.share + fiber.share, 1.0F);
            const float taken = gathered(share);
            return {held.color + (taken - held.taken) * (float3(fiber.color) - dyed), share, taken, held.plies};
        };
        return fiber.plies > 0U ? plied() : mixed();
    });
    return spun.color;
}

static inline auto average_yarn_color(const material_yarn yarn, const float3 dyed, const float crest = 1.0F) -> float3 {
    const Slub_mean slubs = average_slubs(yarn);
    const float3 spun = metal::mix(spun_color(yarn, dyed, ~0U, [](const float share) { return share; }), slubs.color, slubs.share);
    const float depth = yarn.abrasion * crest;
    const auto left = [&](const float x) { return thinned_dye(yarn, spun, depth * (1.0F - x * x)); };
    const float3 faded = depth * yarn.dye_fade > 0.0F ? (5.0F * (left(0.112701665F) + left(0.887298335F)) + 8.0F * left(0.5F)) / 18.0F : spun;
    const auto worn = [&] {
        const float cut = depth - yarn.dye_depth;
        const float2 edge = metal::sqrt(metal::max(float2(cut - yarn.fiber.diameter, cut), 0.0F) / depth);
        const float middle = 0.5F * (edge.x + edge.y);
        const float radius = 0.5F * (edge.y - edge.x);
        const auto shown = [&](const float x) { return exposed_core(yarn, crest * (1.0F - x * x), depth * (1.0F - x * x)); };
        const auto pair = [&](const float node) { return shown(middle - radius * node) + shown(middle + radius * node); };
        const float transition = 0.568888889F * shown(middle) + 0.478628670F * pair(0.538469310F) + 0.236926885F * pair(0.906179846F);
        const float rim = (1.0F - edge.y) * (1.0F - edge.y) * (2.0F + edge.y) / 3.0F;
        return edge.x + radius * transition + yarn.core_share * crest * rim;
    };
    const float core = yarn.dye_depth > 0.0F && depth > yarn.dye_depth ? worn() : (2.0F / 3.0F) * crest * yarn.core_share;
    return metal::mix(faded, float3(yarn.core), core);
}

static inline auto shade_yarn_section(const material_yarn yarn, const Yarn_section section, const float3 dyed, const metal::float2x2 footprint) -> Cloth_sample {
    const material_fiber fiber = with<&material_fiber::run>(yarn.fiber, section.projected_run);
    const Dual<2> smooth = section.height - Dual<2>(section.worn, section.wear);
    const auto fibered = [&] {
        const Fiber_path fibers = section.fibers;
        const Dual<2> squeezed = strand_width(fibers.across, footprint) / fiber.diameter;
        const Dual<2> finest = frequency_clamp(squeezed);
        const Fiber_bundle fine = finest.value > 0.0F ? sample_resolved_fibers(fiber, fibers, squeezed) : Fiber_bundle{};
        const Fiber_course bundles = sample_fiber_course(fiber, fibers, 2.0F * section.radius, fiber.tuft, squeezed, footprint, section.end_face);
        const float clumping = fiber.clumping * fibers.coherence.value;
        const auto gathered = [&](const float amount) {
            const auto among = [&] {
                const float2 kept(clumping, yarn.streaks * metal::sqrt(1.0F - clumping * clumping));
                const float left = 1.0F - kept.x * kept.x * metal::saturate(bundles.variance) - kept.y * kept.y;
                return normal_survival((normal_quantile(1.0F - metal::min(amount, 1.0F)) - metal::dot(kept, float2(bundles.dye, section.streak))) * metal::rsqrt(left));
            };
            const float parts = amount > 0.0F ? among() : 0.0F;
            return metal::mix(parts, float(fine.rank < parts), finest.value * fibers.coherence.value);
        };
        const float crest = section.crest * section.facing * section.facing;
        const float3 spun = metal::mix(spun_color(yarn, dyed, section.ply, gathered), section.slub_color, gathered(section.slub));
        const float3 mixed = metal::mix(thinned_dye(yarn, spun, section.worn), float3(yarn.core), gathered(exposed_core(yarn, crest, section.worn)));
        const float variances = metal::saturate(bundles.variance) + finest.value * finest.value / 3.0F;
        const float mottle = fiber.mottle * fibers.coherence.value;
        const float tone = yarn.shade * (section.shade - 0.5F * yarn.shade) + mottle * (bundles.tone + finest.value * fine.tone - 0.5F * mottle * variances);
        const float3 color = mixed * metal::exp(tone);

        const Dual<2> height = smooth + fibers.coherence * (bundles.rise + finest * fine.rise);
        const float3 normal = slope_normal(height.slope);
        const float2 side = fibers.across.slope - bundles.drift * fibers.along.slope;
        const float2 along = metal::any(side != 0.0F) ? safe_normalize(float2(side.y, -side.x)) : section.heading;
        const float2 direction = metal::dot(along, section.heading) < 0.0F ? -along : along;
        const float3 laid = metal::normalize(float3(direction, metal::dot(direction, height.slope)));
        const float3 tangent = safe_normalize(metal::mix(laid, float3(section.lay.x * direction, section.lay.y), section.cut));
        const float packing = 0.5F * fiber.roundness * fiber.roundness * metal::max(1.0F - finest.value, fiber.roughness * fiber.roughness);
        return Cloth_sample::lying(fiber, color, tangent, normal, height, packing, section.key);
    };
    return fiber.diameter > 0.0F ? fibered() : Cloth_sample::lying(fiber, 0.0F, float3(section.heading, 0.0F), slope_normal(smooth.slope), smooth, 0.0F, section.key);
}

static inline auto dye_length(const material_dyeing dyeing) -> float {
    return sequence_length(dyeing.stretches.count, dyeing.mirrored != 0U, [&](const uint index) { return metal::max(dyeing.stretches.first[index].length, FLT_MIN); });
}

MEANING("Pattern the dyes draw on yarns laid side by side, x along them or y where they run down") static inline auto dye_steps(
    const material_dyeing dyeing, const float pitch, const bool down = false, const float angle = 0.0F) -> Pattern_steps {
    const float2 along(dye_length(dyeing), 0.0F);
    const float2 beside(-dyeing.step, pitch * float(metal::max(dyeing.bundle, 1U)));
    return {down ? along.yx : along, down ? beside.yx : beside, angle};
}

static inline auto dye_fall(const material_dyeing dyeing, const uint bundle, const uint yarn, const uint seed) -> float {
    return metal::dot(normal_quantile(float2(unit_draws(bundle, seed, 8U).x, unit_draws(yarn, seed, 9U).x)), float2(dyeing.slip, dyeing.stray));
}

MEANING("Color of a yarn where its middle passes a place on the tile, with the lattice its dye_steps repeat on") static inline auto dyed_along(
    const material_dyeing dyeing, const float3 own, const Repeating_lattice laid, const float2 place, const float span, const uint yarn, const uint seed) -> float3 {
    const auto stretched = [&] {
        const float2 turns = laid.inverse * place;
        const float bundle = metal::floor(turns.y);
        const uint home = as_type<uint>(laid.wrapped(int2(0, int(bundle))).y);
        const float middle = dye_length(dyeing) * turns.x - dyeing.step * (turns.y - bundle) + dye_fall(dyeing, home, yarn, seed);
        const float width = metal::max(metal::length(float2(span, dyeing.bleed)), FLT_EPSILON * metal::max(metal::abs(middle), 1.0F));
        const float3 bare = kubelka_munk_ratio(own);
        const auto length = [&](const uint index) { return metal::max(dyeing.stretches.first[index].length, FLT_MIN); };
        const auto dipped = [&](const Dye_mixture sum, const uint index, const float share) -> Dye_mixture {
            const material_dye_stretch stretch = dyeing.stretches.first[index];
            const float3 load = metal::mix(bare, kubelka_munk_ratio(float3(stretch.color)), stretch.share);
            return {sum.load + share * load, sum.light + share * kubelka_munk_reflectance(load, float3(1.0F))};
        };
        return sequence_fold(dyeing.stretches.count, dyeing.mirrored != 0U, middle + 0.5F * width * float2(-1.0F, 1.0F), Dye_mixture{float3(0.0F), float3(0.0F)}, length, dipped)
            .seen(dyeing.bleed, span);
    };
    return dyeing.stretches.count > 0U ? stretched() : own;
}

MEANING("Color of a yarn out of its baths where its middle passes a place of the cloth, with the way the cloth goes in a meter of yarn and from the yarn to the next") static inline auto bathed(
    const material_dyeing dyeing, const float3 own, const thread Surface_location& cloth, const float2 place, const metal::float2x2 steps, const float number, const float span, const uint seed)
    -> float3 {
    const auto dipped = [&] {
        const float tied = float(metal::max(dyeing.bundle, 1U));
        const float bundle = metal::floor(number / tied);
        const float2 moved(dye_fall(dyeing, as_type<uint>(int(bundle)), as_type<uint>(int(number)), seed), (bundle + 0.5F) * tied - number - 0.5F);
        const float width = metal::max(span, FLT_EPSILON);
        const Surface_location at = with<&Surface_location::point, &Surface_location::dx, &Surface_location::dy, &Surface_location::curvature>(
            cloth, float3(place + steps * moved, cloth.point.z), float3(width * steps[0], 0.0F), float3(0.0F), metal::float3x3(0.0F));
        const float3 bare = kubelka_munk_ratio(own);
        const auto taken = [&](const material_guide open) {
            const Dual<2> edge = open(at);
            return shape_coverage(edge.value, metal::sqrt(edge.slope.x * edge.slope.x * (1.0F + dyeing.bleed * dyeing.bleed / (width * width)) + 12.0F * edge.variance));
        };
        return fold(Steps<field_rows_limit>(dyeing.baths.count), Dye_mixture{bare, own}, [&](const uint index, const Dye_mixture held) -> Dye_mixture {
            const material_dye_bath bath = dyeing.baths.first[index];
            const float3 dye = bath.strength * metal::max(kubelka_munk_ratio(float3(bath.color)) - bare, 0.0F);
            const float share = bath.open.stated() ? taken(bath.open) : 1.0F;
            return {held.load + share * dye, metal::mix(held.light, kubelka_munk_reflectance(kubelka_munk_ratio(held.light) + dye, float3(1.0F)), share)};
        }).seen(dyeing.bleed, span);
    };
    return dyeing.baths.count > 0U ? dipped() : own;
}

static inline auto yarn_rounding(const material_yarn yarn, const float flatness, const float exposed) -> float {
    const float edge = metal::min3(fiber_edge_radius(metal::max(yarn.looseness, yarn.fiber.diameter * metal::sqrt(flatness) / yarn.diameter)), exposed, 1.0F - 0x1p-16F);
    const float fringe = (exposed - edge) * edge * edge / (1.0F - edge * edge);
    return flatness * flatness * (metal::atanh(edge) - edge + fringe) / exposed * (2.0F / metal::max(yarn.fullness, 2.0F));
}

static inline auto average_yarn_appearance(const material_yarn yarn, const float3 dyed, const float2 heading, const float climb, const float compression, const float exposed = 1.0F) -> Cloth_sample {
    const float2 aside(-heading.y, heading.x);
    const float lay = 0.25F * M_PI_F * M_PI_F * yarn.diameter * (yarn.ply_twist + yarn.twist * ply_radius(yarn));
    const float rounded = yarn_rounding(yarn, 1.0F - compression, exposed);
    const float3 color = average_yarn_color(yarn, dyed);
    const Cloth_sample level =
        Cloth_sample::lying(yarn.fiber, color, metal::normalize(float3(heading + lay * aside, 0.0F)), float3(0.0F, 0.0F, 1.0F), 0.0F, 0.5F * yarn.fiber.roundness * yarn.fiber.roundness, 0U);
    return with<&Cloth_sample::power>(level, level.power + float3(rounded * aside * aside + climb * climb * heading * heading, rounded * aside.x * aside.y + climb * climb * heading.x * heading.y));
}

// --- [VISIBILITY]

template <size_t Count, typename Shade>
static inline auto composite_yarn_sections(const metal::array<Yarn_section, Count> sections, const Shade shade, const metal::float2x2 footprint, const Dual<2> mask = 1.0F) -> decltype(shade(0U)) {
    struct Stack {
        decltype(shade(0U)) sample;
        Dual<2> weight;
        Dual<2> cover;
    };

    const auto area = [&](const uint index) { return sections[index].area() * mask; };
    const Stack visible = fold(Steps<uint(Count)>(), Stack{}, [&](const uint index, const Stack sum) __attribute__((always_inline)) {
        const Dual<2> own = area(index);
        const Dual<2> light = fold(Steps<uint(Count)>(), own, [&](const uint other, const Dual<2> held) {
            return other != index && sections[other].cover * held.value > 0.0F ? held * (1.0F - area(other) * sections[other].above(sections[index], footprint)) : held;
        });
        return Stack{light.value > 0.0F ? sum.sample + shade(index) * light : sum.sample, sum.weight + light, sum.cover + (1.0F - sum.cover) * own};
    });
    return visible.weight.value > 0.0F ? visible.sample * (visible.cover / visible.weight) : decltype(shade(0U)){};
}

#endif
