#pragma once

#include "fibers.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"
#include "hairs.h"
#include "yarn.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_float_yarns = 32, material_draft_tallied = 256 };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [DRAFT]

typedef struct SUBJECT(pattern) material_draft_letter {
    uint32_t raised PARAMETER(parameter_unit_one, 0, 1, "1 where the warp passes over the weft");
} material_draft_letter;

ROWS(material_draft_letter);

typedef struct material_draft_square {
    uint32_t letter ENTRY("letters", "Letter in this square");
} material_draft_square;

ROWS(material_draft_square);

typedef struct SUBJECT(pattern) material_threaded_end {
    uint32_t shaft PARAMETER(parameter_unit_one, 1, 65535, "Shaft the end is drawn through, a column of the squares counted from 1");
} material_threaded_end;

ROWS(material_threaded_end);

typedef struct SUBJECT(pattern) material_trodden_pick {
    uint32_t treadle PARAMETER(parameter_unit_one, 1, 65535, "Treadle pressed for the pick, a row of the squares counted from 1");
} material_trodden_pick;

ROWS(material_trodden_pick);

typedef struct SUBJECT(pattern) material_draft {
    material_draft_letter_rows letters MEANING("What the letters of the squares stand for");
    material_draft_square_rows squares MEANING("Drawing on squared paper, its first row the first pick. With a threading and a treadling it is the tie-up, with a threading alone the lift plan, with "
                                               "neither every crossing of the repeat");
    uint32_t columns PARAMETER(parameter_unit_one, 1, 65535, "Squares in one row: shafts under a threading, ends of the repeat without one");
    uint32_t reserved;
    material_threaded_end_rows threading MEANING("Shaft of each end of the repeat in turn");
    material_trodden_pick_rows treadling MEANING("Treadle of each pick of the repeat in turn");
#ifdef __METAL_VERSION__
    auto extent() const -> uint2 {
        const uint across = metal::max(columns, 1U);
        return uint2(across, metal::max(squares.count / across, 1U));
    }

    auto repeat() const -> uint2 { return metal::select(extent(), uint2(threading.count, treadling.count), uint2(threading.count, treadling.count) > 0U); }

    auto lifted(const uint2 place) const -> bool {
        const uint2 whole = extent();
        const uint shaft = threading.count > 0U ? threading.first[place.x].shaft - 1U : place.x;
        const uint row = treadling.count > 0U ? treadling.first[place.y].treadle - 1U : place.y;
        const uint square = row * whole.x + shaft;
        const auto marked = [&] {
            const uint letter = squares.first[square].letter - 1U;
            return letter < letters.count && letters.first[letter].raised != 0U;
        };
        return shaft < whole.x && square < squares.count && marked();
    }

    auto operator()(const float2 cell) const -> bool {
        const float2 size = float2(repeat());
        return lifted(uint2(cell - size * metal::floor(cell / size)));
    }

    auto interlacing() const -> float3 {
        const uint2 size = repeat();
        const ulong whole = ulong(size.x) * size.y;
        const bool every = whole <= material_draft_tallied;
        const uint count = every ? uint(whole) : uint(material_draft_tallied);
        const uint3 found = fold(Steps<material_draft_tallied>(count), uint3(0U), [&](const uint index, const uint3 sum) {
            const float2 spread(metal::fract(0.61803399F * (float(index) + 0.5F)), (float(index) + 0.5F) / float(count));
            const uint2 place = every ? uint2(index % size.x, index / size.x) : metal::min(uint2(spread * float2(size)), size - 1U);
            const bool here = lifted(place);
            const bool next_pick = lifted(uint2(place.x, place.y + 1U < size.y ? place.y + 1U : 0U));
            const bool next_end = lifted(uint2(place.x + 1U < size.x ? place.x + 1U : 0U, place.y));
            return sum + uint3(uint(here), uint(here != next_pick), uint(here != next_end));
        });
        return float3(found) / float(count);
    }
#endif
} material_draft;

// --- [YARN_SYSTEMS]

typedef struct SUBJECT(pattern) material_yarns {
    material_yarn yarn;
    float pitch PARAMETER(parameter_unit_meter, 0.00001F, 0.1F, "Distance from one yarn to the next") USUAL(0.0002F, 0.003F);
    float count_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of log yarn count between threads, measured in length per unit mass") USUAL(0.0F, 0.35F);
    float crimp PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the bending these yarns take where they cross others") USUAL(0.2F, 0.8F);
    float compression PARAMETER(parameter_unit_one, 0.0F, 0.999F, "Thickness a yarn loses to its width where a crossing presses it hardest, a ribbon near 1") USUAL(0.1F, 0.6F);
    float squeeze PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Width a yarn loses where it dives between its neighbors") USUAL(0.0F, 0.4F);
    float bloom PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Width a yarn gains where its neighbors dive and leave it room") USUAL(0.0F, 0.6F);
    float slack PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Length these warp yarns have over the cloth because their beam ran loose, which puckers a stripe of them as in seersucker")
        USUAL(0.0F, 0.3F);
    float pucker PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Mean distance from one crest of a pucker to the next along them, 0 for none") USUAL(0.002F, 0.01F);
    float raised PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face under fibers a teasel pulled out of these yarns") USUAL(0.0F, 0.6F);
    uint32_t layer PARAMETER(parameter_unit_one, 0, 3, "Cloth they belong to where the draft weaves more than one at once, 0 for the face. Inside the figure the cloths change places");
    uint32_t gauze PARAMETER(parameter_unit_one, 0, 1, "1 where these warp yarns cross in pairs between one pick and the next, as in leno");
#ifdef __METAL_VERSION__
    MEANING("Diameter, width, thickness where pressed and spread of count, then crimp, squeeze, bloom and share raised") auto form() const -> metal::float2x4 {
        const float thin = metal::sqrt(1.0F - compression);
        return {float4(yarn.diameter, yarn.diameter / thin, yarn.diameter * thin, count_spread), float4(crimp, squeeze, bloom, raised)};
    }
#endif
} material_yarns;

ROWS(material_yarns);

typedef struct SUBJECT(form) material_selvage {
    float width PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Width of the cloth from its left edge at the origin to its right one, 0 for cloth without edges") USUAL(0.1F, 3.0F);
    float fringe PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length of weft left standing past the outermost end, 0 where the shuttle turned back into the cloth") USUAL(0.0F, 0.02F);
    material_yarn_order ends MEANING("Order of the ends at each edge from the outermost in. None runs the cloth to its edge unchanged");
    material_draft draft MEANING("Interlacing of those ends, the first of them the outermost. None keeps the weave of the cloth");
} material_selvage;

// --- [WEAVE]

typedef struct ROLE(substance, 0.02F) SUBJECT(pattern) material_weave {
    material_yarns warp MEANING("Yarns along y");
    material_yarns weft MEANING("Yarns along x");
    material_yarns_rows creel MEANING("Further yarns the orders name");
    material_yarn_order ends MEANING("Order the warp is wound in");
    material_yarn_order picks MEANING("Order the weft is thrown in");
    material_yarn_order figure_ends MEANING("Dyes of the warp inside the figure, none for its usual order");
    material_yarn_order figure_picks MEANING("Dyes of the weft inside the figure, none for its usual order");
    material_yarn_dye_rows dyes MEANING("Dyes the orders name");
    material_draft ground MEANING("Interlacing of the cloth");
    material_draft pattern MEANING("Interlacing inside the figure");
    material_guide figure PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Distance from the edge of the figure, below 0 inside. None where it follows no field");
    material_selvage selvage;
    material_hairs hairs;
    float rise PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Height a long float gains over its cloth, in yarn diameters per yarn it passes") USUAL(0.0F, 0.4F);
    float lean PARAMETER(parameter_unit_one, -8.0F, 8.0F, "How far a long float falls aside over the height it gains, right or down above 0, as the outer yarns of a honeycomb bow") USUAL(-2.0F, 2.0F);
    float grain PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Angle the cloth lies at, its warp up and down at 0, across at a quarter turn and on the bias between");
    float raising PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the cloth ran under the teasel");
    float raised_lie PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How flat the raised fibers were laid, upright at 0") USUAL(0.3F, 0.8F);
    float distortion PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of the yarns from straight lines") USUAL(0.0F, 0.001F);
    packed_float2 distortion_reach PARAMETER(
        parameter_unit_meter, 0.0F, 10.0F, "Distance over which they stray, along them and from one to the next, a few yarns where age let them slide over each other") USUAL(0.002F, 0.2F);
    uint32_t reverse PARAMETER(parameter_unit_one, 0, 1, "1 shows the back");
    uint32_t seed SEED("Draw of the cloth");
#ifdef __METAL_VERSION__
    template <bool Embedded>
    auto woven(const Surface_state held) const -> Cloth_layer;

    auto yarns_of(const uint side, const uint yarn) const -> const material_yarns* {
        const material_yarns* const usual = side == 0U ? &warp : &weft;
        const material_yarns* const wound = creel.first + (yarn > 0U ? yarn - 1U : 0U);
        return yarn > 0U && yarn <= creel.count ? wound : usual;
    }

    auto spacings() const -> metal::array<Pattern_steps, 3>;
#endif
    STAGE
} material_weave;

#ifdef __METAL_VERSION__

// --- [LOOM]

struct Loom_yarn {
    Wound_yarn wound;
    const material_yarns* yarns;
    float diameter;
    float fineness;
    float start MEANING("Meters its copy on the home tile has run on");
    float edge MEANING("Place counted from the outermost end of a selvage, below 0 inside the cloth");
    uint key;

    auto thickness() const -> float { return diameter * metal::sqrt(1.0F - yarns->compression); }

    auto partner() const -> float {
        const float odd = wound.place - 2.0F * metal::floor(0.5F * wound.place);
        const float beside = odd > 0.0F ? -1.0F : float(wound.place + 1.0F < wound.count);
        return yarns->gauze != 0U ? beside * wound.side : 0.0F;
    }
};

struct Thread_lap {
    float threads MEANING("Threads after which a tile holds the same ones again, 0 where it never does");
    float shift MEANING("Meters a thread has run on where it meets its copy there");
    float round MEANING("Meters after which it comes round to its start, 0 for one that never does");

    static auto of(const int2 across, const int2 along, const float2 step) -> Thread_lap {
        struct Shared {
            int2 left;
            int2 first;
            int2 second;
        };

        const Shared found = fold(
            Steps<40U>(),
            Shared{across, int2(1, 0), int2(0, 1)},
            [](const uint, const Shared held) {
                const int times = held.left.x / held.left.y;
                return Shared{int2(held.left.y, held.left.x - times * held.left.y), held.second, held.first - times * held.second};
            },
            [](const Shared held) { return held.left.y != 0; });
        const float whole = float(found.left.x);
        const float area = metal::abs(float(across.x) * float(along.y) - float(across.y) * float(along.x));
        return {metal::abs(whole) * step.x, metal::sign(whole) * float(found.first.x * along.x + found.first.y * along.y) * step.y, safe_div(area, metal::abs(whole)) * step.y};
    }

    auto laps(const float number) const -> float { return threads > 0.0F ? metal::floor((number + 0.5F) / threads) : 0.0F; }
};

struct Weave_span {
    uint first;
    Dual<2> share;
};

struct Weave_relief {
    Dual_vector<2, 2> top;
    float2 crossings;
    Dual_vector<2, 2> arch;
    metal::float2x3 color;
};

struct Loom_means {
    float2 diameter;
    float2 width;
    float2 pressed;
    float2 spread;
    float2 crimp;
    float2 squeeze;
    float2 bloom;
    float2 raised;

    static auto of(const metal::float2x4 warp, const metal::float2x4 weft) -> Loom_means {
        const metal::float4x2 form = metal::transpose(metal::float2x4(warp[0], weft[0]));
        const metal::float4x2 laid = metal::transpose(metal::float2x4(warp[1], weft[1]));
        return {form[0], form[1], form[2], form[3], laid[0], laid[1], laid[2], laid[3]};
    }

    MEANING("Share of the bending warp and weft take") auto bending() const -> float2 { return safe_div(crimp, float2(crimp.x + crimp.y), float2(0.5F)); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FLOATS]

template <typename Crossing>
static inline auto float_arch(const float cell, const Dual<2> share, const Crossing crossing, const Dual<2> width = 0.0F) -> Dual<2> {
    const float2 sides(crossing(cell), crossing(cell + 1.0F));
    const auto run = [&](const float from, const float way, const float side) {
        return fold(
            Steps<material_float_yarns - 1>(),
            float2(1.0F),
            [&](const uint step, const float2 held) { return float2(held.x, 0.0F) + float(crossing(from + way * float(step + 1U)) == side); },
            [](const float2 held) { return held.y > 0.0F; })
            .x;
    };
    const float2 runs(run(cell, -1.0F, sides.x), run(cell + 1.0F, 1.0F, sides.y));
    const bool whole = sides.x == sides.y;
    const bool near = share.value < 0.5F;
    const float length = whole ? runs.x + runs.y : near ? runs.x : runs.y;
    const Dual<2> middle = (whole || near ? runs.x - 0.5F + share : share - 0.5F) / length;
    const float gain = 16.0F * (near ? sides.x : sides.y) * metal::sqrt(length - 1.0F);
    const Dual<2> arc = middle * (1.0F - middle);
    const Dual<2> squared_span = squared(0.5F * width / length);
    return gain * (squared(arc) + squared_span * ((1.0F - 6.0F * arc) / 3.0F + squared_span / 5.0F));
}

// --- [FABRIC]

inline auto material_weave::spacings() const -> metal::array<Pattern_steps, 3> {
    const auto length = [&](const uint side, const material_yarn_order& order) {
        const Order_extent extent = order_extent(order, [&](const material_yarn_run run) { return run.pitch > 0.0F ? run.pitch : yarns_of(side, run.yarn)->pitch; });
        return float(yarn_repeat(ground.repeat()[side], uint(extent.yarns))) * extent.length / extent.yarns;
    };
    return {
        {Pattern_steps{float2(length(0U, ends), 0.0F), float2(0.0F, length(1U, picks)), grain},
            dye_steps(warp.yarn.dyeing, warp.pitch, true, grain),
            dye_steps(weft.yarn.dyeing, weft.pitch, false, grain)}
    };
}

template <bool Embedded>
inline auto material_weave::woven(const Surface_state held) const -> Cloth_layer {
    constexpr uint middle = 2U;
    constexpr uint window = 2U * middle + 1U;
    constexpr uint neighbors = 3U;
    const bool back = reverse != 0U;
    const bool drawn = figure.field != 0U;
    const bool edged = selvage.width > 0.0F;

    // --- [LOOM_WIDTH]

    const auto spaced = [this](const uint side) { return [this, side](const material_yarn_run run) { return run.pitch > 0.0F ? run.pitch : yarns_of(side, run.yarn)->pitch; }; };
    const metal::array<Order_extent, 2> orders{{order_extent(ends, spaced(0U)), order_extent(picks, spaced(1U))}};
    const float2 pitch = float2(orders[0].length, orders[1].length) / float2(orders[0].yarns, orders[1].yarns);
    const auto unit = [&](const uint side) {
        const uint plain = yarn_repeat(yarn_repeat(ground.repeat()[side], uint(orders[side].yarns)), side == 1U ? selvage.draft.repeat().y : 1U);
        return float(drawn ? yarn_repeat(yarn_repeat(plain, pattern.repeat()[side]), uint(order_count(side == 0U ? figure_ends : figure_picks))) : plain);
    };
    const float2 units(unit(0U), unit(1U));
    const Pattern_period period(edged ? float2(0.0F, held.period.length.y) : held.period.length, held.period.stretch);
    const Repeating_lattice frame = repeating(metal::float2x2(float2(units.x * pitch.x, 0.0F), float2(0.0F, units.y * pitch.y)), period, grain);
    const auto lapping = [&](const uint side) {
        const uint other = 1U - side;
        return Thread_lap::of(int2(frame.steps[0][side], frame.steps[1][side]), int2(frame.steps[0][other], frame.steps[1][other]), float2(units[side], units[other] * pitch[other]));
    };
    const metal::array<Thread_lap, 2> laps{{lapping(0U), lapping(1U)}};
    const float2 facing(back ? -1.0F : 1.0F, 1.0F);
    const metal::float2x2 taken(frame.stated[0] * facing, frame.stated[1] * facing);
    const metal::float2x2 tile(taken[0] * held.period.length.x, taken[1] * held.period.length.y);
    const Order_extent rim = edged && selvage.ends.runs.count > 0U ? order_extent(selvage.ends, spaced(0U)) : Order_extent{0.0F, 0.0F};
    const float inner_ends = metal::max(metal::round((selvage.width - 2.0F * rim.length) / pitch.x), 1.0F);
    const float every_end = 2.0F * rim.yarns + inner_ends;
    const float wide = 2.0F * rim.length + inner_ends * pitch.x;
    const auto drawing_at = [&](const float2 at, const float width) { return held.stock.shifted(float3(frame.laid * at - held.stock.point.xy, 0.0F)).widened(width / held.stock.footprint()); };
    const auto drawn_share = [&](const float2 at, const float width) {
        const Surface_location there = drawing_at(at, width);
        return plane_field(there, shape_coverage(figure(there))).pulled_back(frame.laid);
    };

    const auto wound = [&](const uint side, const float sought, const auto by) -> Wound_yarn {
        constexpr bool counted = decltype(by)::value;
        const auto across = [&](const float at) {
            const float threads = laps[side].threads;
            const float turns = metal::floor(safe_div(at, counted ? threads : threads * pitch[side]));
            const float2 passed = turns * threads * float2(1.0F, pitch[side]);
            const Wound_yarn own = wound_yarn<counted>(side == 0U ? ends : picks, orders[side], at - (counted ? passed.x : passed.y), branch(seed, 16U + side), spaced(side));
            return with<&Wound_yarn::number, &Wound_yarn::center>(own, own.number + passed.x, own.center + passed.y);
        };
        const auto within = [&]() -> Wound_yarn {
            const float whole = counted ? every_end : wide;
            const float margin = counted ? rim.yarns : rim.length;
            const float place = metal::clamp(sought, counted ? sought : 0.0F, counted ? sought : whole);
            const float opposite = whole - place - float(counted);
            const bool right = opposite < margin;
            const auto bound = [&]() -> Wound_yarn {
                const Wound_yarn own = wound_yarn<counted>(selvage.ends, rim, right ? opposite : place, branch(seed, 18U), spaced(0U));
                return right ? with<&Wound_yarn::number, &Wound_yarn::center, &Wound_yarn::side>(own, every_end - 1.0F - own.number, wide - own.center, -own.side) : own;
            };
            const auto body = [&]() -> Wound_yarn {
                const Wound_yarn own = across(place - margin);
                return with<&Wound_yarn::number, &Wound_yarn::center>(own, own.number + rim.yarns, own.center + rim.length);
            };
            return margin > 0.0F && metal::min(place, opposite) < margin ? bound() : body();
        };
        return edged && side == 0U ? within() : across(sought);
    };
    const auto by_number = metal::integral_constant<bool, true>{};
    const auto by_place = metal::integral_constant<bool, false>{};
    const auto feed = [&](const uint side, const float number) -> Loom_yarn {
        const Wound_yarn own = wound(side, number, by_number);
        const material_yarns* const yarns = yarns_of(side, own.yarn);
        const thread Thread_lap& lap = laps[side];
        const float turns = lap.laps(number);
        const int home = int(number - turns * lap.threads);
        const uint key = pcg(uint4(as_type<uint2>(side == 0U ? int2(home, 0) : int2(0, home)), seed, side)).x;
        const float fineness = yarns->count_spread > 0.0F ? lognormal(yarns->count_spread, normal_quantile(unit_draws(key, 0U, 7U).x)) : 1.0F;
        const float outermost = metal::min(number, every_end - 1.0F - number);
        const bool present = !edged || side == 1U || outermost >= 0.0F;
        return {own, yarns, present ? yarns->yarn.diameter * metal::rsqrt(fineness) : 0.0F, fineness, -turns * lap.shift, edged && side == 0U && outermost < rim.yarns ? outermost : -1.0F, key};
    };

    // --- [INTERLACING]

    const auto lifted = [&](const float2 numbers, const float2 at, const float edge) {
        const bool up = edge >= 0.0F && selvage.draft.squares.count > 0U     ? selvage.draft(float2(edge, numbers.y))
                        : drawn && figure(drawing_at(at, 0.0F)).value < 0.0F ? pattern(numbers)
                                                                             : ground(numbers);
        return up != back;
    };
    const auto kinds = [&](const auto step) {
        return fold(Steps<field_rows_limit>(creel.count), metal::max(step(warp), step(weft)), [&](const uint index, const float most) { return metal::max(most, step(creel.first[index])); });
    };
    const float cloths = kinds([](const auto& yarns) { return float(yarns.layer); });
    const bool puckered = kinds([](const auto& yarns) { return yarns.slack * yarns.pucker; }) > 0.0F;

    // --- [MEAN_YARNS]

    const auto averaged = [&](const uint side) {
        return order_fold(side == 0U ? ends : picks, float2(0.0F, orders[side].yarns), metal::float2x4(0.0F), [&](const metal::float2x4 sum, const material_yarn_run run, const float share) {
            return sum + share * yarns_of(side, run.yarn)->form();
        });
    };
    const Loom_means means = Loom_means::of(averaged(0U), averaged(1U));
    const float2 spread = 0.5F * means.spread;
    const float2 variance = spread * spread;
    const float2 expansion = metal::exp(1.5F * variance);
    const float2 pressed = means.pressed * expansion;
    const float2 crimps = means.bending();
    const float storey = pressed.x + pressed.y;

    const Dual<2> worn = plane_field(held.stock, max(held.surroundings.worn, 0.0F));
    const auto rubbed = [&](const material_yarn yarn, const float2 at) {
        return with<&material_yarn::abrasion>(yarn, yarn.abrasion + metal::max(worn.value + metal::dot(worn.slope, at - held.stock.point.xy), 0.0F));
    };
    const auto round_of = [&](const uint side, const thread Loom_yarn& strand) { return laps[side].round / strand.fineness; };
    const auto dyed_at = [&](const uint side, const material_yarns* const yarns, const float3 own, const float center, const float along, const float span, const float number) {
        const material_dyeing dyeing = yarns->yarn.dyeing;
        const auto laid = [&] {
            const float2 across = side == 0U ? float2(1.0F, 0.0F) : float2(0.0F, 1.0F);
            const float2 place = frame.laid * (across * center + across.yx * along);
            const float home = number - laps[side].laps(number) * laps[side].threads;
            const uint draw = branch(seed, 20U + side);
            const auto stretched = [&] { return dyed_along(dyeing, own, repeating(dye_steps(dyeing, pitch[side], side == 0U, grain), period), place, span, as_type<uint>(int(home)), draw); };
            return bathed(dyeing, dyeing.stretches.count > 0U ? stretched() : own, held.stock, place, frame.laid * metal::float2x2(across.yx, across * pitch[side]), home, span, draw);
        };
        return dyeing.stretches.count + dyeing.baths.count > 0U ? laid() : own;
    };

    const metal::float2x2 pixel(held.stock.dx.xy, held.stock.dy.xy);
    const auto strained = [&](const float2 point) {
        const auto place = taken * Dual_vector<2, 2>::variables(point);
        const auto strayed = [&] {
            const auto at = placed(float2(0.0F), pixel).moved(place);
            return Dual_vector<2, 2>::made([&](const int axis) {
                const float2 reach = axis == 0 ? float2(distortion_reach).yx : float2(distortion_reach);
                const auto wave = gradient_noise(branch(seed, uint(axis) + 1U)).repeating(tile, reach)(at);
                return place[axis] + wave.without_unresolved_variance() * distortion;
            });
        };
        return distortion * distortion_reach.x * distortion_reach.y > 0.0F ? strayed() : place;
    };
    const auto puckers = [&](const Dual_vector<2, 2> point) -> Dual<2> {
        const Wound_yarn own = wound(0U, point[0].value, by_place);
        const material_yarns* const yarns = yarns_of(0U, own.yarn);
        const auto gathered = [&] {
            constexpr float crests = 1.437F;
            const float reach = yarns->pucker / crests;
            const Dual<2> place = (own.place + 0.5F) * own.pitch + own.side * (point[0] - own.center);
            const Dual<2> border = min(place, own.count * own.pitch - place);
            const Dual<2> free = ends.runs.count > 1U ? smoothstep(0.0F, 0.3F * reach, border) : Dual<2>(1.0F);
            const auto at = placed(float2(0.0F), pixel).moved(point);
            const auto wave = gradient_noise(branch(seed, 3U)).repeating(tile, float2(reach))(at);
            return free * wave * (reach * metal::sqrt(0.5F * yarns->slack) / M_PI_F);
        };
        return yarns->slack * yarns->pucker > 0.0F ? gathered() : Dual<2>();
    };
    const auto tinted = [&](const uint side, const uint yarn, const uint dye, const float2 range, const float share) {
        const float3 regular = dyed_yarn(dyes, dye, float3(yarns_of(side, yarn)->yarn.color));
        return share > 0.0F ? metal::mix(regular, order_color(side == 0U ? figure_ends : figure_picks, regular, dyes, range), share) : regular;
    };
    const auto dyed = [&](const uint side, const float2 range, const float pattern_share) {
        return order_fold(side == 0U ? ends : picks, range, float3(0.0F), [&](const float3 sum, const material_yarn_run run, const float share) {
            return sum + share * tinted(side, run.yarn, run.dye, range, pattern_share);
        });
    };

    // --- [NEAR]

    const auto near = [&](const float2 straight, const metal::float2x2 footprint) {
        const auto point = strained(straight);
        const auto beside = [&](const uint side) {
            const float number = wound(side, point[int(side)].value, by_place).number;
            return collected<window>([&](const uint index) { return feed(side, number + float(index) - float(middle)); });
        };
        const metal::array<metal::array<Loom_yarn, window>, 2> loom{{beside(0U), beside(1U)}};
        const uint raised_ends = fold(Steps<window * window>(), 0U, [&](const uint index, const uint bits) {
            const thread Loom_yarn& end = loom[0][index % window];
            const thread Loom_yarn& pick = loom[1][index / window];
            return bits | (uint(lifted(float2(end.wound.number, pick.wound.number), float2(end.wound.center, pick.wound.center), end.edge)) << index);
        });
        const auto stands = [&](const uint side, const uint yarn, const uint cross) {
            const uint place = side == 0U ? cross * window + yarn : yarn * window + cross;
            return (metal::extract_bits(raised_ends, place, 1U) != 0U) == (side == 0U) ? 1.0F : -1.0F;
        };
        const auto level = [&](const uint side, const uint yarn, const uint cross) {
            const uint cloth = loom[side][yarn].yarns->layer;
            const auto met = [&](const uint at) { return at < window && loom[1U - side][at].yarns->layer == cloth; };
            const auto between = [&] {
                const float2 found(met(cross - 1U) ? stands(side, yarn, cross - 1U) : 0.0F, met(cross + 1U) ? stands(side, yarn, cross + 1U) : 0.0F);
                return (found.x + found.y) / metal::max(metal::dot(metal::abs(found), float2(1.0F)), 1.0F);
            };
            return loom[1U - side][cross].diameter <= 0.0F ? 0.0F : cloths <= 0.0F || met(cross) ? stands(side, yarn, cross) : between();
        };
        const auto centerline = [&](const uint side, const uint index) -> Dual<2> {
            const thread Loom_yarn& own = loom[side][index];
            const auto wandered = [&] {
                const Dual<2> distance = (point[1 - int(side)] + own.start) / own.fineness;
                return own.wound.center + (side == 0U ? -1.0F : 1.0F) * own.yarns->yarn.displacement(own.yarns->yarn.swayed(own.key, distance.value, round_of(side, own)), own.wound.pitch, distance);
            };
            return own.yarns->yarn.wander > 0.0F ? wandered() : Dual<2>(own.wound.center);
        };
        const auto interval = [&](const uint side) -> Weave_span {
            const Dual<2> at = centerline(side, middle);
            const bool after = point[int(side)].value >= at.value;
            const Dual<2> other = centerline(side, after ? middle + 1U : middle - 1U);
            const Dual<2> start = after ? at : other;
            const Dual<2> span = max((after ? other : at) - start, FLT_EPSILON * pitch[side]);
            return {after ? middle : middle - 1U, saturate((point[int(side)] - start) / span)};
        };
        const metal::array<Weave_span, 2> spans{{interval(0U), interval(1U)}};
        const Dual<2> gathers = puckered ? puckers(point) : Dual<2>();
        const metal::float2x2 change = metal::transpose(metal::float2x2(point[0].slope, point[1].slope));
        const metal::float2x2 axes = inverted(change);
        const metal::float2x2 local = change * footprint;
        const Dual<2> inside = drawn ? composed<2>(drawn_share(point.value(), metal::max(metal::length(local[0]), metal::length(local[1]))), point) : Dual<2>();

        const auto laid = [&](const uint index) -> Yarn_section {
            const uint side = index / neighbors;
            const uint own = middle - 1U + index % neighbors;
            const thread Loom_yarn& strand = loom[side][own];
            const material_yarns& yarns = *strand.yarns;
            const thread Weave_span& span = spans[1U - side];
            const auto turned = [&](const float2 value) { return side == 0U ? value.yx : value; };
            const float sign = side == 0U ? 1.0F : -1.0F;
            const Dual<2> weight = 0.5F - 0.5F * cospi(span.share);
            const float2 sides(level(side, own, span.first), level(side, own, span.first + 1U));
            const Dual<2> standing = mix(sides.x, sides.y, weight);

            const auto turning = [&](const uint cross) {
                const float here = level(side, own, cross);
                return 0.5F * (float(here != level(side, own, cross - 1U)) + float(here != level(side, own, cross + 1U)));
            };
            const Dual<2> pressure = mix(turning(span.first), turning(span.first + 1U), weight) * (0.825F + 0.175F * cospi(2.0F * span.share));
            const float kept = 1.0F - yarns.compression;
            const Dual<2> flatness = exp(metal::log(kept) * (1.0F - 0.4F * kept * (1.0F - pressure)));

            const Dual<2> t = span.share;
            const Dual<2> rest = 1.0F - t;
            const metal::array<Dual<2>, 4> basis{
                {squared(rest) * rest / 6.0F, (squared(t) * (3.0F * t - 6.0F) + 4.0F) / 6.0F, (squared(rest) * (3.0F * rest - 6.0F) + 4.0F) / 6.0F, squared(t) * t / 6.0F}
            };
            const auto eased = [&](const uint yarn) {
                return fold(Steps<4U>(), Dual<2>(), [&](const uint tap, const Dual<2> sum) { return sum + basis[tap] * level(side, yarn, span.first + tap - 1U); });
            };
            const Dual<2> free = eased(own);
            const auto room = [&](const uint yarn) -> Dual_vector<2, 2> {
                const thread Loom_yarn& next = loom[side][yarn];
                const float gap = metal::abs(next.wound.center - strand.wound.center);
                const Dual<2> dives = 0.5F * max(free - eased(yarn), 0.0F);
                const bool apart = next.yarns->layer != yarns.layer || next.diameter <= 0.0F;
                return {{{dives, apart ? Dual<2>(gap) : 0.5F * gap * (1.0F + dives)}}};
            };
            const auto below = room(own - 1U);
            const auto above = room(own + 1U);
            const Dual<2> thinness = sqrt(flatness);
            const Dual<2> wanted = 0.5F * strand.diameter / thinness * (1.0F + 0.5F * yarns.bloom * (below[0] + above[0])) * (1.0F - 0.5F * yarns.squeeze * (1.0F - standing));
            const Dual<2> half_room = 0.5F * (below[1] + above[1]) / (1.0F + 0.5F * yarns.yarn.looseness);
            const float soft = 0.2F * strand.wound.pitch;
            const float partner = side == 0U ? strand.partner() : 0.0F;
            const auto crowded = [&] { return 0.5F * (wanted + half_room - sqrt(squared(wanted - half_room) + soft * soft)); };
            const Dual<2> half_width = partner == 0.0F ? crowded() : wanted;
            const auto pushed = [&](const Dual<2> room_left) {
                const Dual<2> excess = half_width - room_left;
                return 0.5F * (excess + sqrt(squared(excess) + 0.5F * soft * soft));
            };
            const Dual<2> crowding = partner == 0.0F ? pushed(below[1]) - pushed(above[1]) : Dual<2>();

            const Dual<2> contact = mix(loom[1U - side][span.first].thickness(), loom[1U - side][span.first + 1U].thickness(), weight);
            const Dual<2> bend = 0.5F * crimps[side] * (strand.thickness() + contact);
            const auto arched = [&] {
                const float first = loom[1U - side][span.first].wound.number;
                const auto crossing = [&](const float cell) {
                    const float2 numbers = side == 0U ? float2(strand.wound.number, cell) : float2(cell, strand.wound.number);
                    const float along = loom[1U - side][span.first].wound.center + (cell - first) * pitch[1U - side];
                    const float2 at = side == 0U ? float2(strand.wound.center, along) : float2(along, strand.wound.center);
                    return lifted(numbers, at, side == 0U ? strand.edge : -1.0F) == (side == 0U) ? 1.0F : -1.0F;
                };
                return rise * strand.diameter * float_arch(first, span.share, crossing);
            };
            const Dual<2> storeys = cloths > 0.0F ? storey * mix(float(yarns.layer), cloths - float(yarns.layer), inside) : Dual<2>();
            const Dual<2> plane = gathers - (back ? cloths * storey - storeys : storeys);
            const Dual<2> arch = rise > 0.0F ? arched() : Dual<2>();
            const Dual<2> lift = plane + standing * bend + arch;
            const Dual<2> fallen = lean * arch;
            const Dual<2> shoved = crowding + fallen / sqrt(1.0F + squared(fallen * (1.0F / strand.wound.pitch)));

            const Dual<2> along = point[1 - int(side)] + strand.start;
            const Dual<2> aside = point[int(side)] - strand.wound.center;
            const auto path = [&](const Dual<2> distance, const Dual<2> off, const Dual<2> height, const float2 heading) {
                return yarn_section(rubbed(yarns.yarn, straight),
                    {.along = distance,
                        .across = off,
                        .heading = safe_normalize(axes * heading),
                        .lift = height,
                        .flatness = flatness,
                        .radius = half_width * thinness,
                        .crest = squared(0.5F + 0.5F * standing),
                        .key = strand.key,
                        .pitch = strand.wound.pitch,
                        .fineness = strand.fineness,
                        .round = laps[side].round},
                    footprint);
            };
            const auto straight_on = [&] { return path(along, -sign * (aside - shoved), lift, turned(float2(1.0F, 0.0F))); };
            const auto twined = [&] {
                const float number = loom[1U - side][span.first].wound.number;
                const float turn = number - 2.0F * metal::floor(0.5F * number) > 0.5F ? -1.0F : 1.0F;
                const float way = 0.5F * partner * strand.wound.pitch;
                const Dual<2> swing = way - way * turn * cospi(span.share);
                const float run = loom[1U - side][span.first + 1U].wound.center - loom[1U - side][span.first].wound.center;
                const Dual<2> slant = (M_PI_F * way * turn / run) * cospi(span.share - 0.5F);
                const Dual<2> cosine = 1.0F / sqrt(1.0F + squared(slant));
                const Dual<2> dip = 1.0F - 2.0F * squared(cospi(span.share - 0.5F));
                return path(along, (swing - aside) * cosine, lift - standing * bend * (1.0F - dip), float2(slant.value, 1.0F) * cosine.value);
            };
            const auto returned = [&]() -> Yarn_section {
                const bool left = point[0].value < 0.0F;
                const Dual<2> out = (left ? -point[0] : point[0] - wide) - 0.5F * pitch.x;
                const bool even = strand.wound.number - 2.0F * metal::floor(0.5F * strand.wound.number) < 0.5F;
                const auto loose = [&] {
                    const float cut = selvage.fringe * (0.8F + 0.4F * unit_draws(strand.key, 11U + uint(left)).x);
                    return straight_on().covered(smoothstep(-0.5F, 0.5F, (cut - out) / (2.0F * yarns.yarn.diameter)));
                };
                const auto looped = [&] {
                    const float far_center = loom[1][own + 1U].wound.center;
                    const float radius = 0.5F * (far_center - strand.wound.center);
                    const Dual<2> up = point[1] - 0.5F * (far_center + strand.wound.center);
                    const Dual<2> reached = length(out, up);
                    const float2 tangent = safe_normalize(float2(left ? up.value : -up.value, out.value));
                    return path((math_tau * radius) * turn(out, up), reached - radius, plane, tangent);
                };
                return selvage.fringe > 0.0F ? loose() : even != left ? looped() : Yarn_section{};
            };
            const bool outside = edged && side == 1U && (point[0].value < -0.5F * pitch.x || point[0].value > wide + 0.5F * pitch.x);
            return strand.diameter <= 0.0F ? Yarn_section{} : outside ? returned() : partner != 0.0F ? twined() : straight_on();
        };
        const auto sections = collected<2U * neighbors>(laid);
        return composite_yarn_sections(
            sections,
            [&](const uint index) {
                const uint side = index / neighbors;
                const thread Loom_yarn& strand = loom[side][middle - 1U + index % neighbors];
                const Yarn_section section = sections[index];
                const float number = strand.wound.number;
                const Dual<2> along = point[1 - int(side)];
                const float3 color = tinted(side, strand.wound.yarn, strand.wound.dye, number + float2(0.0F, 1.0F), inside.value);
                const float3 colored = dyed_at(side, strand.yarns, color, strand.wound.center, along.value, metal::length(along.slope * footprint), number);
                const float gap = pressed[1U - side] * (1.0F - section.crest) + 0.5F * pressed[side] * (1.0F - section.facing);
                const float open = 1.0F - fiber_horizon(gap, pitch[1U - side]);
                const Cloth_sample lit = with<&Cloth_sample::open>(shade_yarn_section(rubbed(strand.yarns->yarn, straight), section, colored, footprint), open);
                return side == 0U ? Crossed_sample{lit, {}} : Crossed_sample{{}, lit};
            },
            footprint);
    };

    // --- [FAR]

    const auto occupied = [&](const int side, const Dual<2> width) {
        const auto assorted = [&] {
            const float limit = (-metal::log(metal::max(width.value, FLT_MIN)) - variance[side]) / spread[side];
            const float moment = expansion[side] * normal_survival(spread[side] - limit);
            return width.mapped(normal_survival(limit) + width.value * moment, moment);
        };
        return saturate(spread[side] > 0.0F ? assorted() : width);
    };
    const float2 bare = means.width / pitch;
    const float2 single = 1.0F - metal::min(bare / (cloths + 1.0F), 1.0F);
    const auto shown_cloth = [&](const uint layer, const float turned) {
        const float front = metal::mix(float(layer == 0U), float(float(layer) == cloths), back ? 1.0F - turned : turned);
        return cloths > 0.0F ? metal::mix(single.x * single.y, 1.0F, front) : 1.0F;
    };
    const auto far = [&](const float width) {
        constexpr uint widest = 2U * neighbors - 1U;
        const auto point = strained(held.stock.point.xy);
        const float2 strayed = point.value();
        const auto strain_axes = metal::transpose(metal::float2x2(point[0].slope, point[1].slope));
        const auto span = Dual_vector<2, 2>::made([&](const int axis) {
            const auto rate = gradient(point[axis]);
            return abs(dot(rate, held.stock.dx.xy)) + abs(dot(rate, held.stock.dy.xy));
        });
        const auto numbers = Dual_vector<2, 2>::made([&](const int axis) {
            const Wound_yarn own = wound(uint(axis), strayed[axis], by_place);
            return (point[axis] - own.center) / own.pitch + (own.number + 0.5F);
        });
        const Dual<2> in_figure = drawn ? composed<2>(drawn_share(strayed, width), point) : Dual<2>();
        const auto count = Dual_vector<2, 2>::made([&](const int axis) { return max(span[axis] / pitch[axis], 1.0F); });
        const auto resolved = [&](const uint2 repeat) {
            const float extent = metal::min(0.5F * float(metal::max(repeat.x, repeat.y)), float(widest - 1U));
            return frequency_clamp(max(count[0], count[1]) / extent);
        };
        const Dual<2> plain_share = resolved(ground.repeat());
        const Dual<2> visible = in_figure.value > 0.0F ? mix(plain_share, resolved(metal::max(ground.repeat(), pattern.repeat())), in_figure) : plain_share;
        const auto distant = [&]() -> Weave_relief {
            const float3 plain = ground.interlacing();
            const float3 motif_lace = in_figure.value > 0.0F ? pattern.interlacing() : plain;
            const Dual<2> laced = mix(plain.x, motif_lace.x, in_figure);
            const Dual_vector<2, 2> top{{{back ? 1.0F - laced : laced, back ? laced : 1.0F - laced}}};
            const auto arch = Dual_vector<2, 2>::made([&](const int side) {
                const Dual<2> changes = mix(plain[side + 1], motif_lace[side + 1], in_figure);
                const Dual<2> run = top[side] / max(0.5F * changes, 1.0F / float(material_float_yarns));
                return (8.0F / 15.0F) * sqrt(max(run - 1.0F, 0.0F));
            });
            return {top, metal::mix(plain.yz, motif_lace.yz, in_figure.value), arch, metal::float2x3(0.0F)};
        };
        const auto close = [&]() -> Weave_relief {
            const auto start = numbers - count * 0.5F;
            const auto end = start + count;
            const float2 first = metal::floor(start.value());
            const uint2 size = uint2(metal::ceil(end.value()) - first);
            const Dual<2> weight = 1.0F / (count[0] * count[1]);
            const auto over = [&](const float2 cell) {
                const float2 at = strayed + (cell + 0.5F - numbers.value()) * pitch;
                const float outermost = metal::min(cell.x, every_end - 1.0F - cell.x);
                return lifted(cell, at, edged && outermost < rim.yarns ? outermost : -1.0F) ? 1.0F : -1.0F;
            };
            const auto crossing = [&](const uint index, const Weave_relief sum) -> Weave_relief {
                const float2 cell = first + float2(index % size.x, index / size.x);
                const auto low = Dual_vector<2, 2>::made([&](const int lane) { return max(start[lane], cell[lane]); });
                const auto high = Dual_vector<2, 2>::made([&](const int lane) { return min(end[lane], cell[lane] + 1.0F); });
                const auto extent = high - low;
                const Dual<2> area = weight * extent[0] * extent[1];
                const float sign = over(cell);
                const uint side = sign > 0.0F ? 0U : 1U;
                const int axis = 1 - int(side);
                const float2 top = side == 0U ? float2(1.0F, 0.0F) : float2(0.0F, 1.0F);
                const float2 changes(float(over(cell + float2(0.0F, 1.0F)) != sign), float(over(cell + float2(1.0F, 0.0F)) != sign));
                const auto arched = [&] {
                    const Dual<2> here = 0.5F * (low[axis] + high[axis]) - 0.5F;
                    const float whole = metal::floor(here.value);
                    return float_arch(whole, here - whole, [&](const float place) { return sign * over(cell + top.yx * (place - cell[axis])); }, extent[axis]);
                };
                const Dual<2> arch = rise > 0.0F || means.bloom[side] > 0.0F ? arched() : Dual<2>();
                const float3 color = area.value * dyed(side, cell[side] - (edged && side == 0U ? rim.yarns : 0.0F) + float2(0.0F, 1.0F), in_figure.value);
                const Dual_vector<2, 2> exposed{{{area * top.x, area * top.y}}};
                return {sum.top + exposed, sum.crossings + area.value * changes, sum.arch + exposed * arch, sum.color + metal::float2x3(top.x * color, top.y * color)};
            };
            const Weave_relief sample = fold(Steps<widest * widest>(size.x * size.y), Weave_relief{}, crossing);
            const Dual<2> warp_top = saturate(sample.top[0]);
            const Dual_vector<2, 2> top{{{warp_top, 1.0F - warp_top}}};
            const auto arch = Dual_vector<2, 2>::made([&](const int side) { return top[side].value > 0.0F ? sample.arch[side] / top[side] : Dual<2>(); });
            return {top, metal::saturate(sample.crossings), arch, sample.color};
        };
        const Weave_relief local = visible.value > 0.0F ? close() : Weave_relief{};
        const Weave_relief whole = visible.value < 1.0F ? distant() : Weave_relief{};
        const float2 changes = metal::mix(whole.crossings, local.crossings, visible.value);
        const auto tops = Dual_vector<2, 2>::made([&](const int side) { return mix(whole.top[side], local.top[side], visible); });
        const auto arch = Dual_vector<2, 2>::made([&](const int side) { return mix(whole.arch[side], local.arch[side], visible); });
        const auto widths = Dual_vector<2, 2>::made([&](const int side) { return bare[side] * (1.0F + means.bloom[side] * arch[side] / (1.0F + arch[side])); });

        struct Band {
            Dual<2> upper;
            Dual<2> lower;
            Dual<2> depth;
            float tone;
        };

        const auto band = [&](const int side) -> Band {
            const int axis = 1 - side;
            const float squeezed = bare[side] * (1.0F - means.squeeze[side]);
            const auto left = [&](const material_yarn yarn, const float thickness) { return rubbed(yarn, held.stock.point.xy).left(1.0F, thickness).value; };
            const float standing = order_fold(side == 0 ? ends : picks, float2(0.0F, orders[uint(side)].yarns), 0.0F, [&](const float sum, const material_yarn_run run, const float part) {
                const material_yarns* const yarns = yarns_of(uint(side), run.yarn);
                return part > 0.0F ? sum + part * left(yarns->yarn, yarns->form()[0].z) : sum;
            });
            const Band average{occupied(side, widths[side]) * standing, occupied(side, squeezed), pressed[side], 1.0F};
            const Dual<2> share = frequency_clamp(0.5F * count[side]) / count[side];
            const Dual<2> at = numbers[side];
            const float nearest = metal::floor(at.value);
            const auto streak = [&](const uint index, const Band sum) -> Band {
                const float number = nearest + float(index) - 1.0F;
                const Dual<2> weight = share * saturate(0.5F * (count[side] + 1.0F) - abs(at - (number + 0.5F)));
                const auto laid = [&]() -> Band {
                    const Loom_yarn strand = feed(uint(side), number);
                    const material_yarn& yarn = strand.yarns->yarn;
                    const Dual<2> distance = (point[axis] + strand.start) / strand.fineness;
                    const Strand_sway variation = yarn.swayed(strand.key, distance.value, round_of(uint(side), strand));
                    const Dual<2> lengthwise = frequency_clamp(span[axis] / (yarn.drift * yarn.reach));
                    const Dual<2> girth = mix(1.0F, yarn.girth(variation, distance), lengthwise);
                    const float longest = broadest_slub(yarn).y;
                    const auto swollen = [&] { return yarn_slub(yarn, strand.key, distance, round_of(uint(side), strand)).swell * frequency_clamp(span[axis] / longest); };
                    const Dual<2> gauge = longest > 0.0F && span[axis].value < longest ? girth * (1.0F + swollen()) : girth;
                    const Dual<2> width_scale = (strand.diameter / means.diameter[side]) * gauge;
                    const Dual<2> depth = strand.thickness() * sqrt(gauge);
                    return {
                        sum.upper + weight * (saturate(widths[side] * width_scale) * left(yarn, strand.thickness()) - average.upper),
                        sum.lower + weight * (saturate(squeezed * width_scale) - average.lower),
                        sum.depth + weight * (depth - average.depth),
                        sum.tone + weight.value * lengthwise.value * (lognormal(yarn.shade, variation.value.z) - 1.0F)
                    };
                };
                return weight.value > 0.0F ? laid() : sum;
            };
            return share.value > 0.0F ? fold(Steps<neighbors>(), average, streak) : average;
        };
        const metal::array<Band, 2> bands{{band(0), band(1)}};
        const Dual<2> contact = 0.5F * (bands[0].depth + bands[1].depth);
        const Dual<2> gathers = puckered ? puckers(point) : Dual<2>();
        const auto mean = [&](const int side) {
            const uint lane = uint(side);
            const thread Band& own = bands[lane];
            const thread Band& other = bands[1U - lane];
            const float threads = count[side].value;
            const float distance = metal::min(strayed.x, wide - strayed.x);
            const bool bound = edged && side == 0 && distance < rim.length;
            const material_yarn_order& order = bound ? selvage.ends : side == 0 ? ends : picks;
            const float number = bound ? metal::min(numbers[0].value, every_end - numbers[0].value) : numbers[side].value - (edged && side == 0 ? rim.yarns : 0.0F);
            const float2 range = number + 0.5F * threads * float2(-1.0F, 1.0F);
            const float3 sett = dyed(lane, range, in_figure.value);
            const Dual<2> underneath = tops[1 - side] * (1.0F - other.upper) * own.lower;
            const Dual<2> area = tops[side] * own.upper + underneath;
            const Dual<2> below = area.value > 0.0F ? underneath / area : Dual<2>();
            const Dual<2> bending = contact * crimps[side];
            const float open = 1.0F - below.value * fiber_horizon(other.depth.value, pitch[1 - side]);
            const float climb = M_PI_F * bending.value / pitch[1 - side] * metal::sqrt(0.5F * changes[side]);
            const float shown = 1.0F / metal::max(widths[side].value, 1.0F);
            const float2 heading = side == 0 ? float2(0.0F, 1.0F) : float2(1.0F, 0.0F);
            const auto spun = [&](const Cloth_sample sum, const material_yarn_run run, const float share) {
                const material_yarns* const yarns = yarns_of(lane, run.yarn);
                const float3 own_color = tinted(lane, run.yarn, run.dye, range, bound ? 0.0F : in_figure.value);
                const uint taps = yarns->yarn.dyeing.stretches.count + yarns->yarn.dyeing.baths.count > 0U ? 4U : 1U;
                const float3 along = fold(Steps<4U>(taps), float3(0.0F), [&](const uint tap, const float3 colors) {
                    const float end = metal::floor(numbers[side].value + threads * ((float(tap) + 0.5F) / float(taps) - 0.5F));
                    const float center = strayed[side] + (end + 0.5F - numbers[side].value) * pitch[side];
                    return colors + dyed_at(lane, yarns, own_color, center, strayed[1 - side], span[1 - side].value, end) / float(taps);
                });
                const auto seen = [&] {
                    const float breadth = shown_cloth(yarns->layer, in_figure.value) * yarns->form()[0].y / means.width[side];
                    return average_yarn_appearance(rubbed(yarns->yarn, held.stock.point.xy), along, heading, climb, yarns->compression, shown) * (share * breadth);
                };
                return share > 0.0F ? sum + seen() : sum;
            };
            const Cloth_sample average = order_fold(order, range, Cloth_sample{}, spun).resolved();
            const float3 traded = bound || cloths > 0.0F ? float3(0.0F) : (local.color[side] - local.top[side].value * sett) * safe_div(visible.value * own.upper.value, area.value);
            const float3 color = metal::max(average.color + traded, 0.0F) * own.tone;
            const Dual<2> height = 0.125F * M_PI_F * own.depth + bending * (1.0F - 2.0F * below) + (1.0F - below) * rise * means.diameter[side] * arch[side] + gathers;
            const Dual<2> edge = edged ? saturate(0.5F + min(point[0], wide - point[0]) / span[0]) : Dual<2>(1.0F);
            const Cloth_sample level = with<&Cloth_sample::color, &Cloth_sample::open, &Cloth_sample::height, &Cloth_sample::relief>(
                average.warped(strain_axes, height.slope), color, open, height.value, height.value * height.value + 0.5F * bending.value * bending.value + height.variance);
            return level * (area * edge);
        };
        return Crossed_sample{mean(0), mean(1)};
    };

    // --- [FACE]

    const float depth = 0.5F * storey + cloths * storey;
    const float2 opening = pitch * (1.0F - float2(occupied(0, bare.x).value, occupied(1, bare.y).value));
    const float aperture = metal::sqrt(opening.x * opening.y);
    const Crossed_sample sample = sample_filtered_cloth<3U>(held.stock, metal::min(pitch.x, pitch.y), near, far, 0.0F, aperture);
    const Surface_state cloth = sample.over(held, depth, Embedded ? 0.0F : storey * (1.0F + cloths));
    const Dual<2> opacity = saturate(sample.first.area() + sample.second.area()).pulled_back(pixel);
    const float2 drawn_out = means.raised * float2(sample.first.cover, sample.second.cover);
    const auto teaseled = [&] {
        const float3 color = (drawn_out.x * sample.first.resolved().color + drawn_out.y * sample.second.resolved().color) / (drawn_out.x + drawn_out.y);
        const auto surface = with<&metal_surface_properties::fuzz, &metal_surface_properties::fuzz_roughness, &metal_surface_properties::fuzz_lean>(cloth.surface,
            float4(metal::saturate(color), metal::saturate(safe_div(drawn_out.x + drawn_out.y, sample.first.cover + sample.second.cover))),
            raised_lie,
            raised_lie * safe_normalize(inverted(taken) * bearing(raising)));
        return cloth.with<&Surface_state::surface>(surface);
    };
    return hairs.brushed<material_strand_visits / (Embedded ? 2U : 1U)>(drawn_out.x + drawn_out.y > 0.0F ? teaseled() : cloth, opacity);
}

inline auto material_weave::operator()(const Surface_state held) const -> Surface_state { return woven<false>(held).state; }

#endif
