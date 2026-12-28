#pragma once

#include "data/parameters/vectors.h"
#include "fibers.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"
#include "hairs.h"
#include "yarn.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/fibers/interlacing.h"
#include "graphics/materials/fibers/strands.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/textures.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_float_yarns = 32 };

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

    auto operator()(const float2 cell) const -> bool {
        const uint2 place = uint2(wrapped_cell<true>(int2(cell), int2(repeat())));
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
    float singed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the loose hairs of the cloth these yarns do without, 1 for a smooth yarn beside a looped or a brushed one");
    uint32_t layer PARAMETER(parameter_unit_one, 0, 3, "Cloth they belong to where the draft weaves more than one at once, 0 for the face. Inside the figure the cloths change places");
    uint32_t gauze PARAMETER(parameter_unit_one, 0, 1, "1 where these warp yarns cross in pairs between one pick and the next, as in leno");
#ifdef __METAL_VERSION__
    MEANING("Mean width, thickness where pressed, crimp and share raised") auto form() const -> float4 {
        const float squash = metal::sqrt(1.0F - compression);
        const float mean = yarn.diameter * metal::exp(0.375F * count_spread * count_spread);
        return float4(mean / squash, mean * squash, crimp, raised);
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

typedef struct SUBJECT(form) material_thread_ends {
    material_guide edge PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Distance past the line the threads end at, below 0 where the cloth lies. None for a cloth that runs on");
    packed_float2 length PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Mean length the warp and the weft stand past that line") USUAL(0.0F, 0.02F);
    packed_float2 crossing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the warp and of the weft that never parted there, as wefts across a torn knee") USUAL(0.0F, 0.2F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of that length from one thread to the next, over the mean") USUAL(0.1F, 0.5F);
    uint32_t looped PARAMETER(parameter_unit_one, 0, 1, "1 where each thread turns back into the one beside it, as the needle turns in a darn, 0 where they hang loose");
} material_thread_ends;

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
    material_thread_ends raw_edge MEANING("Where the cloth ends in the middle of its field: the rim of a hole or a slit, or the turns of a darn");
    material_hairs hairs;
    packed_float2 shrinkage PARAMETER(parameter_unit_one,
        0.0F,
        0.9F,
        "Share of its length along the warp and along the weft the cloth lost off the loom and in the wash, which draws the yarns closer than the pitches they were set at") USUAL(0.0F, 0.15F);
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
    STAGE
#ifdef __METAL_VERSION__
    template <bool Embedded>
    auto woven(const Surface_state& held) const -> Cloth_layer;

    auto spacings() const -> metal::array<shading_pattern_steps, 3>;

private:
    auto order(const uint side) const -> const material_yarn_order& { return side == 0U ? ends : picks; }

    auto yarns_of(const uint side, const uint yarn) const -> const material_yarns* {
        const material_yarns* const usual = side == 0U ? &warp : &weft;
        const material_yarns* const first = creel.first;
        return yarn - 1U < creel.count ? first + (yarn - 1U) : usual;
    }

    MEANING("Meters from a yarn of a run to the next in the finished cloth") auto spaced(const uint side) const {
        return [this, side](const material_yarn_run run) { return (run.pitch > 0.0F ? run.pitch : yarns_of(side, run.yarn)->pitch) * (1.0F - float2(shrinkage)[1U - side]); };
    }

    auto repeat(const uint side, const Order_extent extent) const -> float {
        const uint plain = yarn_repeat(yarn_repeat(ground.repeat()[side], uint(extent.yarns)), side == 1U && selvage.width > 0.0F ? selvage.draft.repeat().y : 1U);
        return float(figure.stated() ? yarn_repeat(yarn_repeat(plain, pattern.repeat()[side]), uint(order_count(side == 0U ? figure_ends : figure_picks))) : plain);
    }
#endif
} material_weave;

#ifdef __METAL_VERSION__

// --- [LOOM]

struct Loom_yarn {
    Wound_yarn wound;
    const material_yarns* yarns;
    float diameter;
    float fineness;
    float start MEANING("Meters its copy on the home tile has run on");
    uint key;

    auto thickness() const -> float { return diameter * metal::sqrt(1.0F - yarns->compression); }

    auto partner() const -> float {
        const float odd = wound.place - 2.0F * metal::floor(0.5F * wound.place);
        const float beside = odd > 0.0F ? -1.0F : float(wound.place + 1.0F < wound.count);
        return yarns->gauze != 0U ? beside * wound.side : 0.0F;
    }
};

struct Weave_span {
    uint first;
    Dual<2> share;
};

MEANING("What a thread does from one crossing of a kind to the last beside it") struct Thread_float {
    Dual<2> middle MEANING("Place along it, 0.5 halfway") = 0.5F;
    float length MEANING("Crossings it passes") = 1.0F;
    float side MEANING("1 over them and -1 under") = 0.0F;
    float start MEANING("Number of the first") = 0.0F;

    MEANING("Rise of a long one over the cloth, 1 for each yarn it passes beyond the first at most") auto arch() const -> Dual<2> {
        return (16.0F * side * metal::sqrt(length - 1.0F)) * squared(middle * (1.0F - middle));
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FLOATS]

template <typename Crossing>
static inline auto thread_float(const float cell, const Dual<2> share, const Crossing crossing) -> Thread_float {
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
    const bool near = whole || share.value < 0.5F;
    const float length = whole ? runs.x + runs.y : near ? runs.x : runs.y;
    return {(near ? runs.x - 0.5F + share : share - 0.5F) / length, length, near ? sides.x : sides.y, near ? cell - runs.x + 1.0F : cell + 1.0F};
}

MEANING("Share of the bending two systems of so much crimp take") static inline auto thread_bending(const float2 crimp) -> float2 { return safe_div(crimp, float2(crimp.x + crimp.y), float2(0.5F)); }

// --- [FABRIC]

inline auto material_weave::spacings() const -> metal::array<shading_pattern_steps, 3> {
    const auto apart = [&](const uint side) {
        const Order_extent extent = order_extent(order(side), spaced(side));
        return float2(1.0F, repeat(side, extent)) * (extent.length / extent.yarns);
    };
    const float2 warps = apart(0U);
    const float2 wefts = apart(1U);
    return {{grid_steps(float2(warps.y, wefts.y), grain), warp.yarn.dyeing.steps(warps.x, true, grain), weft.yarn.dyeing.steps(wefts.x, false, grain)}};
}

template <bool Embedded>
[[gnu::always_inline]] inline auto material_weave::woven(const Surface_state& held) const -> Cloth_layer {
    return by_reference([&]() __attribute__((always_inline)) -> Cloth_layer {
        constexpr uint middle = 2U;
        constexpr uint window = 2U * middle + 1U;
        constexpr uint neighbors = 3U;
        const bool back = reverse != 0U;
        const bool drawn = figure.stated();
        const bool edged = selvage.width > 0.0F;

        // --- [LOOM_WIDTH]

        const metal::array<Order_extent, 2> orders{{order_extent(order(0U), spaced(0U)), order_extent(order(1U), spaced(1U))}};
        const float2 pitch = float2(orders[0].length, orders[1].length) / float2(orders[0].yarns, orders[1].yarns);
        const float2 units(repeat(0U, orders[0]), repeat(1U, orders[1]));
        const Pattern_period edges = held.period.on(held.stock);
        const Pattern_period period(edged ? float2(0.0F, edges.length.y) : edges.length, edges.stretch);
        const Repeating_lattice frame = repeating(metal::float2x2(float2(units.x * pitch.x, 0.0F), float2(0.0F, units.y * pitch.y)), period, grain);
        const auto lapping = [&](const uint side) {
            const auto taken = [&](const int2 step) { return float2(side == 0U ? step.yx : step); };
            return Strand_lap::of(metal::float2x2(taken(frame.steps[0]), taken(frame.steps[1])), units[1U - side] * pitch[1U - side], units[side]);
        };
        const metal::array<Strand_lap, 2> laps{{lapping(0U), lapping(1U)}};
        const float2 facing(back ? -1.0F : 1.0F, 1.0F);
        const metal::float2x2 taken(frame.stated[0] * facing, frame.stated[1] * facing);
        const metal::float2x2 tile(taken[0] * edges.length.x, taken[1] * edges.length.y);
        const Order_extent rim = edged && selvage.ends.runs.count > 0U ? order_extent(selvage.ends, spaced(0U)) : Order_extent{0.0F, 0.0F};
        const float inner_ends = metal::max(metal::round((selvage.width - 2.0F * rim.length) / pitch.x), 1.0F);
        const float every_end = 2.0F * rim.yarns + inner_ends;
        const float wide = 2.0F * rim.length + inner_ends * pitch.x;
        const auto inward = [&](const float end) { return metal::min(end, every_end - 1.0F - end); };
        const auto figured = [&](const float2 at, const float width) -> Dual_vector<2, 2> {
            const Surface_location there = held.stock.shifted(float3(frame.laid * at - held.stock.point.xy, 0.0F)).widened(safe_div(width, held.stock.footprint(), 1.0F));
            const Dual<2> edge = figure.edge(there);
            return Dual_vector<2, 2>::made([&](const int lane) __attribute__((always_inline)) { return plane_field(there, lane == 0 ? edge : shape_coverage(edge)).pulled_back(frame.laid); });
        };

        const auto wound = [&](const uint side, const float sought, const bool numbered) -> Wound_yarn {
            const auto across = [&](const float at) { return wound_yarn(order(side), orders[side], at, numbered, laps[side].strands, branch(seed, 16U + side), spaced(side)); };
            const auto within = [&]() -> Wound_yarn {
                const float2 whole = numbered ? float2(every_end, rim.yarns) : float2(wide, rim.length);
                const float place = numbered ? sought : metal::clamp(sought, 0.0F, wide);
                const float opposite = whole.x - place - float(numbered);
                const bool right = opposite < whole.y;
                const auto bound = [&]() -> Wound_yarn {
                    const Wound_yarn own = wound_yarn(selvage.ends, rim, right ? opposite : place, numbered, 0.0F, branch(seed, 18U), spaced(0U));
                    return right ? with<&Wound_yarn::number, &Wound_yarn::center, &Wound_yarn::side>(own, every_end - 1.0F - own.number, wide - own.center, -own.side) : own;
                };
                const auto body = [&]() -> Wound_yarn {
                    const Wound_yarn own = across(place - whole.y);
                    return with<&Wound_yarn::number, &Wound_yarn::center>(own, own.number + rim.yarns, own.center + rim.length);
                };
                return whole.y > 0.0F && metal::min(place, opposite) < whole.y ? bound() : body();
            };
            return edged && side == 0U ? within() : across(sought);
        };
        const auto feed = [&](const uint side, const float number) -> Loom_yarn {
            const Wound_yarn own = wound(side, number, true);
            const material_yarns* const yarns = yarns_of(side, own.yarn);
            const float2 home = laps[side].homed(number);
            const uint key = pcg(uint4(as_type<uint2>(side == 0U ? int2(int(home.x), 0) : int2(0, int(home.x))), seed, side)).x;
            const float fineness = yarns->count_spread > 0.0F ? lognormal(yarns->count_spread, normal_quantile(unit_draws(key, 0U, 7U).x)) : 1.0F;
            const bool present = own.count > 0.0F && (!edged || side == 1U || inward(number) >= 0.0F);
            return {own, yarns, present ? yarns->yarn.diameter * metal::rsqrt(fineness) : 0.0F, fineness, home.y, key};
        };

        // --- [INTERLACING]

        const auto lifted = [&](const float2 numbers, const bool inside) {
            const float outermost = inward(numbers.x);
            const bool bound = selvage.draft.squares.count > 0U && outermost >= 0.0F && outermost < rim.yarns;
            return (bound ? selvage.draft(float2(outermost, numbers.y)) : inside ? pattern(numbers) : ground(numbers)) != back;
        };
        const auto extent = [](const material_yarns& yarns) { return float3(float(yarns.layer), yarns.slack * yarns.pucker, yarns.singed); };
        const float3 limits =
            fold(Steps<field_rows_limit>(creel.count), metal::max(extent(warp), extent(weft)), [&](const uint index, const float3 most) { return metal::max(most, extent(creel.first[index])); });
        const float cloths = limits.x;
        const bool puckered = limits.y > 0.0F;

        // --- [MEAN_YARNS]

        const auto averaged = [&](const uint side) {
            return order_fold(order(side), float2(0.0F, orders[side].yarns), float4(0.0F), [&](const float4 sum, const material_yarn_run run, const float share) {
                return sum + share * yarns_of(side, run.yarn)->form();
            });
        };
        const metal::float4x2 means = metal::transpose(metal::float2x4(averaged(0U), averaged(1U)));
        const float2 pressed = means[1];
        const float2 crimps = thread_bending(means[2]);
        const float storey = pressed.x + pressed.y;
        const float2 steepness = M_PI_2_F * storey * crimps / pitch.yx;
        const float2 rest = 1.0F - metal::min(pressed / pitch.yx * steepness * metal::rsqrt(1.0F + steepness * steepness), 0.7F);

        const bool bounded = raw_edge.edge.stated();
        const Dual<2> bound = bounded ? plane_field(held.stock, raw_edge.edge(held.stock)) : Dual<2>(-0x1p20F);
        const Dual<2> leaned = held.fold.leaned(1.0F);
        const Dual<2> crease = leaned.value != 0.0F ? plane_field(held.stock, held.fold.away.field()) : Dual<2>();
        const float2 off_fold = metal::copysign(1.0F, crease.value) * safe_normalize(crease.slope);

        const Dual<2> worn = plane_field(held.stock, max(held.surroundings.worn, 0.0F));
        const auto rubbed = [&](const material_yarn& yarn, const float2 at) __attribute__((always_inline)) {
            return with<&material_yarn::abrasion>(yarn, yarn.abrasion + metal::max(worn.value + metal::dot(worn.slope, at - held.stock.point.xy), 0.0F));
        };
        const auto dyed_at = [&](const uint side, const Loom_yarn& strand, const float along, const float span, const float inside) {
            const auto& own = strand.wound;
            const material_dyeing dyeing = strand.yarns->yarn.dyeing;
            const float3 regular = dyed_yarn(dyes, own.dye, float3(strand.yarns->yarn.color));
            const float3 plain = inside > 0.0F ? metal::mix(regular, order_color(side == 0U ? figure_ends : figure_picks, regular, dyes, own.number + float2(0.0F, 1.0F)), inside) : regular;
            const auto laid = [&] {
                const float2 across = side == 0U ? float2(1.0F, 0.0F) : float2(0.0F, 1.0F);
                const float home = laps[side].homed(own.number).x;
                const float2 place = frame.laid * (across * own.center + across.yx * along);
                const float2 turns = repeating(dyeing.steps(pitch[side], side == 0U, grain), period).inverse * place;
                return dyeing(plain, turns.x, held.stock, place, frame.laid * metal::float2x2(across.yx, across * pitch[side]), home, span, branch(seed, 20U + side));
            };
            return dyeing.stretches.count + dyeing.baths.count > 0U ? laid() : plain;
        };

        const metal::float2x2 pixel(held.stock.dx.xy, held.stock.dy.xy);
        const auto strained = [&](const float2 point) {
            const auto place = taken * Dual_vector<2, 2>::variables(point);
            const auto strayed = [&] {
                const auto at = placed(place, pixel);
                return Dual_vector<2, 2>::made([&](const int axis) __attribute__((always_inline)) {
                    const float2 reach = axis == 0 ? float2(distortion_reach).yx : float2(distortion_reach);
                    const auto wave = gradient_noise(branch(seed, uint(axis) + 1U)).repeating(tile, reach)(at);
                    return place[axis] + wave.without_unresolved_variance() * distortion;
                });
            };
            return distortion * distortion_reach.x * distortion_reach.y > 0.0F ? strayed() : place;
        };
        const auto puckers = [&](const Dual_vector<2, 2> point) -> Dual<2> {
            const Wound_yarn own = wound(0U, point[0].value, false);
            const material_yarns* const yarns = yarns_of(0U, own.yarn);
            const auto gathered = [&] {
                constexpr float crests = 1.437F;
                const float reach = yarns->pucker / crests;
                const Dual<2> place = (own.place + 0.5F) * own.pitch + own.side * (point[0] - own.center);
                const Dual<2> border = min(place, own.count * own.pitch - place);
                const Dual<2> free = ends.runs.count > 1U ? smoothstep(0.0F, 0.3F * reach, border) : Dual<2>(1.0F);
                const auto at = placed(point, pixel);
                const auto wave = gradient_noise(branch(seed, 3U)).repeating(tile, float2(reach))(at);
                return free * wave * (reach * metal::sqrt(0.5F * yarns->slack) / M_PI_F);
            };
            return yarns->slack * yarns->pucker > 0.0F ? gathered() : Dual<2>();
        };

        // --- [THREADS]

        const auto tapped = [&](const float2 straight, const metal::float2x2 footprint, const bool afar) __attribute__((always_inline)) -> Crossed_sample {
            return by_reference([&]() __attribute__((always_inline)) -> Crossed_sample {
                const auto point = strained(straight);
                const float2 place = point.value();
                const float width = footprint_width(footprint);
                const auto traced = drawn ? figured(place, width) : Dual_vector<2, 2>{{{1.0F, 0.0F}}};
                const auto inside = [&](const float2 at) { return traced[0].value + metal::dot(traced[0].slope, at - place) < 0.0F; };
                const auto beside = [&](const uint side) __attribute__((always_inline)) {
                    const float number = wound(side, place[side], false).number;
                    return collected<window>([&](const uint index) { return feed(side, number + float(index) - float(middle)); });
                };
                const metal::array<metal::array<Loom_yarn, window>, 2> loom{{beside(0U), beside(1U)}};
                const uint raised_ends = fold(Steps<window * window>(), 0U, [&](const uint index, const uint bits) {
                    const thread Wound_yarn& end = loom[0][index % window].wound;
                    const thread Wound_yarn& pick = loom[1][index / window].wound;
                    return bits | (uint(lifted(float2(end.number, pick.number), inside(float2(end.center, pick.center)))) << index);
                });
                const auto stands = [&](const uint side, const uint yarn, const uint cross) {
                    const uint square = side == 0U ? cross * window + yarn : yarn * window + cross;
                    return (metal::extract_bits(raised_ends, square, 1U) != 0U) == (side == 0U) ? 1.0F : -1.0F;
                };
                const auto level = [&](const uint side, const uint yarn, const uint cross) {
                    const uint cloth = loom[side][yarn].yarns->layer;
                    const auto met = [&](const uint at) { return at < window && loom[1U - side][at].yarns->layer == cloth; };
                    const auto between = [&]() __attribute__((always_inline)) {
                        const float2 found(met(cross - 1U) ? stands(side, yarn, cross - 1U) : 0.0F, met(cross + 1U) ? stands(side, yarn, cross + 1U) : 0.0F);
                        return (found.x + found.y) / metal::max(metal::dot(metal::abs(found), float2(1.0F)), 1.0F);
                    };
                    return loom[1U - side][cross].diameter <= 0.0F ? 0.0F : cloths <= 0.0F || met(cross) ? stands(side, yarn, cross) : between();
                };
                const auto centerline = [&](const uint side, const uint index) -> Dual<2> {
                    const thread Loom_yarn& own = loom[side][index];
                    const auto wandered = [&] {
                        const Dual<2> distance = (point[1 - int(side)] + own.start) / own.fineness;
                        const auto sway = own.yarns->yarn.swayed(own.key, distance.value, laps[side].round / own.fineness);
                        return own.wound.center + (side == 0U ? -1.0F : 1.0F) * own.yarns->yarn.displacement(sway, own.wound.pitch, distance, own.diameter);
                    };
                    return own.yarns->yarn.wander > 0.0F ? wandered() : Dual<2>(own.wound.center);
                };
                const auto interval = [&](const uint side) -> Weave_span {
                    const Dual<2> at = centerline(side, middle);
                    const bool after = place[side] >= at.value;
                    const Dual<2> other = centerline(side, after ? middle + 1U : middle - 1U);
                    const Dual<2> start = after ? at : other;
                    const Dual<2> span = max((after ? other : at) - start, FLT_EPSILON * pitch[side]);
                    return {after ? middle : middle - 1U, saturate((point[int(side)] - start) / span)};
                };
                const metal::array<Weave_span, 2> spans{{interval(0U), interval(1U)}};
                const Dual<2> gathers = puckered ? puckers(point) : Dual<2>();
                const Dual<2> past(bound.value + metal::dot(bound.slope, straight - held.stock.point.xy), bound.slope);
                const Dual<2> laid_there = bounded ? smoothstep(-0.5F, 0.5F, past * (-1.0F / metal::max(pitch.x, pitch.y))) : Dual<2>(1.0F);
                const metal::float2x2 axes = inverted(metal::transpose(metal::float2x2(point[0].slope, point[1].slope)));

                const auto laid = [&](const uint index) __attribute__((always_inline)) -> Yarn_section {
                    const uint side = index / neighbors;
                    const uint own = middle - 1U + index % neighbors;
                    const thread Loom_yarn& strand = loom[side][own];
                    const material_yarns& yarns = *strand.yarns;
                    const material_yarn yarn = rubbed(yarns.yarn, straight);
                    const thread Weave_span& span = spans[1U - side];
                    const thread Loom_yarn& before = loom[1U - side][span.first];
                    const thread Loom_yarn& after = loom[1U - side][span.first + 1U];
                    const auto turned = [&](const float2 value) { return side == 0U ? value.yx : value; };

                    const float2 sides(level(side, own, span.first), level(side, own, span.first + 1U));
                    const Dual<2> weight = 0.5F - 0.5F * cospi(span.share);
                    const Dual<2> climbed = sides.y > sides.x ? saturate(span.share / rest[side]) : 1.0F - saturate((1.0F - span.share) / rest[side]);
                    const Dual<2> standing = mix(sides.x, sides.y, 0.5F - 0.5F * cospi(climbed));

                    const auto turning = [&](const uint cross) {
                        const float here = level(side, own, cross);
                        return 0.5F * (float(here != level(side, own, cross - 1U)) + float(here != level(side, own, cross + 1U)));
                    };
                    const Dual<2> pressure = mix(turning(span.first), turning(span.first + 1U), weight) * (0.825F + 0.175F * cospi(2.0F * span.share));
                    const float kept = 1.0F - yarns.compression;
                    const Dual<2> flatness = exp(metal::log(kept) * (1.0F - 0.4F * kept * (1.0F - pressure)));
                    const Dual<2> thinness = sqrt(flatness);

                    const auto eased = [&](const uint thread_beside) {
                        const float3 at = lanes_of<4, float>([&](const int tap) __attribute__((always_inline)) { return level(side, thread_beside, span.first + uint(tap) - 1U); })
                                          * Cubic_bspline{}(span.share.value);
                        return span.share.mapped(at.x, at.y, at.z);
                    };
                    const Dual<2> free = eased(own);
                    const auto room = [&](const uint thread_beside) -> Dual_vector<2, 2> {
                        const thread Loom_yarn& next = loom[side][thread_beside];
                        const float gap = metal::abs(next.wound.center - strand.wound.center);
                        const Dual<2> dives = 1.0F - squared(1.0F - 0.5F * max(free - eased(thread_beside), 0.0F));
                        const bool apart = next.yarns->layer != yarns.layer || next.diameter <= 0.0F;
                        return {{{dives, apart ? Dual<2>(gap) : 0.5F * gap * (1.0F + dives)}}};
                    };
                    const auto below = room(own - 1U);
                    const auto above = room(own + 1U);
                    const Dual<2> wanted = 0.5F * strand.diameter / thinness * (1.0F + 0.5F * yarns.bloom * (below[0] + above[0])) * (1.0F - 0.5F * yarns.squeeze * (1.0F - standing));
                    const Dual<2> half_room = 0.5F * (below[1] + above[1]);
                    const float soft = metal::min(0.1F * strand.wound.pitch, metal::min(wanted.value, half_room.value));
                    const float partner = side == 0U ? strand.partner() : 0.0F;
                    const auto crowded = [&] { return 0.5F * (wanted + half_room - sqrt(squared(wanted - half_room) + soft * soft)); };
                    const Dual<2> half_width = partner == 0.0F ? max(crowded(), 0.0F) : wanted;
                    const auto pushed = [&](const Dual<2> room_left) {
                        const Dual<2> excess = half_width - room_left;
                        return 0.5F * (excess + sqrt(squared(excess) + 0.5F * soft * soft));
                    };
                    const Dual<2> crowding = partner == 0.0F ? pushed(below[1]) - pushed(above[1]) : Dual<2>();

                    const auto crossing = [&](const float cell) {
                        const float2 numbers = side == 0U ? float2(strand.wound.number, cell) : float2(cell, strand.wound.number);
                        const float along = before.wound.center + (cell - before.wound.number) * pitch[1U - side];
                        return lifted(numbers, inside(side == 0U ? float2(strand.wound.center, along) : float2(along, strand.wound.center))) == (side == 0U) ? 1.0F : -1.0F;
                    };
                    const bool rubbing = yarn.abrasion * yarn.breaking.strength * strand.diameter > 0.0F;
                    const Thread_float run = rise > 0.0F || rubbing ? thread_float(before.wound.number, span.share, crossing) : Thread_float{};
                    const float outward = back && yarn.abrasion > 0.0F ? -1.0F : 1.0F;
                    const Dual<2> aside = point[int(side)] - strand.wound.center;
                    const auto parted = [&]() __attribute__((always_inline)) -> Strand_state {
                        const float reach = run.length * pitch[1U - side];
                        const uint key = pcg(uint3(strand.key, as_type<uint>(int(laps[1U - side].homed(run.start).x)), 12U)).x;
                        const float4 draw = unit_draws(key, 0U);
                        const float gone = yarn.abrasion / (yarn.breaking.strength * strand.thickness() * lognormal(yarn.unevenness, normal_quantile(draw.x)));
                        const Dual<2> beyond = (run.middle - 0.5F) * reach;
                        const Dual<2> apart = abs(beyond) - yarn.breaking.recoil * (0.5F + draw.y) - 0.5F * reach * metal::smoothstep(1.0F, 2.0F, gone);
                        return gone > 1.0F ? yarn.breaking.ended(apart, safe_div(aside.value, half_width.value), key, metal::sign(beyond.value), width) : Strand_state{};
                    };

                    const float2 forward = safe_normalize(axes * turned(float2(1.0F, 0.0F)));
                    const float2 sideways = axes * turned(float2(0.0F, 1.0F));
                    const float climbing = metal::dot(past.slope, forward);
                    const bool outside = edged && side == 1U && (place.x < -0.5F * pitch.x || place.x > wide + 0.5F * pitch.x);
                    const float onward = metal::copysign(1.0F, outside ? place.x : climbing);
                    const bool leads = (strand.wound.number - 2.0F * metal::floor(0.5F * strand.wound.number) < 0.5F) == (onward > 0.0F);
                    const thread Loom_yarn& mate = loom[side][leads ? own + 1U : own - 1U];
                    const bool paired = mate.diameter > 0.0F && (outside ? selvage.fringe <= 0.0F : raw_edge.looped != 0U);
                    const float2 ends_draw = unit_draws(paired && !leads ? mate.key : strand.key, 14U).xy;
                    const bool ending = bounded && !outside && ends_draw.x >= raw_edge.crossing[side];
                    const bool turning_back = paired && (outside || ending);
                    const float axis = turning_back ? 0.5F * (strand.wound.center + mate.wound.center) : strand.wound.center;
                    const float stands_out = ending ? raw_edge.length[side] * metal::max(1.0F + raw_edge.spread * normal_quantile(ends_draw.y), 0.0F) : 0.0F;
                    const Dual<2> beyond_end = outside ? (onward < 0.0F ? -point[0] : point[0] - wide) - 0.5F * pitch.x
                                                       : (past + metal::dot(past.slope, sideways) * (axis - point[int(side)].value)) * (1.0F / metal::max(metal::abs(climbing), 0.2F)) - stands_out;
                    const bool loosened = ending && !turning_back && beyond_end.value > -(yarn.breaking.fray + width);
                    const Strand_state state = loosened                         ? yarn.breaking.ended(-beyond_end, safe_div(aside.value, half_width.value), strand.key, -onward, width)
                                               : rubbing && run.side == outward ? parted()
                                                                                : Strand_state{};
                    const Dual<2> blown = leaned * (squared(state.loose) * (yarn.breaking.fray * metal::dot(off_fold, float2(-forward.y, forward.x))));

                    const Dual<2> contact = mix(before.thickness(), after.thickness(), weight);
                    const auto firm = [&](const Loom_yarn& crossed) { return rubbed(crossed.yarns->yarn, straight).left(0.0F, crossed.thickness()).value; };
                    const Dual<2> bend = 0.5F * crimps[side] * (strand.thickness() + contact) * mix(firm(before), firm(after), weight) * mix(raw_edge.crossing[1U - side], 1.0F, laid_there);
                    const Dual<2> storeys = cloths > 0.0F ? storey * mix(float(yarns.layer), cloths - float(yarns.layer), composed<2>(traced[1], point)) : Dual<2>();
                    const Dual<2> plane = gathers - (back ? cloths * storey - storeys : storeys);
                    const Dual<2> arch = rise * strand.diameter * run.arch();
                    const Dual<2> lift = plane + standing * bend + arch;
                    const Dual<2> fallen = lean * arch;
                    const Dual<2> shoved = crowding + fallen / sqrt(1.0F + squared(fallen * (1.0F / strand.wound.pitch)));

                    const auto section = [&](const Dual<2> distance, const Dual<2> off, const Dual<2> height, const float2 heading) __attribute__((always_inline)) {
                        const Yarn_path path{
                            .along = distance,
                            .across = off - blown,
                            .heading = safe_normalize(axes * heading),
                            .lift = height,
                            .flatness = flatness,
                            .radius = half_width * thinness,
                            .crest = squared(0.5F + (0.5F * outward) * standing),
                            .key = strand.key,
                            .pitch = strand.wound.pitch,
                            .fineness = strand.fineness,
                            .round = laps[side].round
                        };
                        return state.section(yarn, path, strand.thickness(), footprint, afar ? pitch[side] : 0.0F);
                    };
                    const Dual<2> along = point[1 - int(side)] + strand.start;
                    const auto straight_on = [&]() __attribute__((always_inline)) { return section(along, (side == 0U ? -1.0F : 1.0F) * (aside - shoved), lift, turned(float2(1.0F, 0.0F))); };
                    const auto twined = [&]() __attribute__((always_inline)) {
                        const float turn = before.wound.number - 2.0F * metal::floor(0.5F * before.wound.number) > 0.5F ? -1.0F : 1.0F;
                        const float way = 0.5F * partner * strand.wound.pitch;
                        const Dual<2> swing = way - way * turn * cospi(span.share);
                        const Dual<2> slant = (M_PI_F * way * turn / (after.wound.center - before.wound.center)) * cospi(span.share - 0.5F);
                        const Dual<2> cosine = 1.0F / sqrt(1.0F + squared(slant));
                        const Dual<2> dip = 1.0F - 2.0F * squared(cospi(span.share - 0.5F));
                        return section(along, (swing - aside) * cosine, lift - standing * bend * (1.0F - dip), float2(slant.value, 1.0F) * cosine.value);
                    };
                    const auto returned = [&]() __attribute__((always_inline)) {
                        const float radius = 0.5F * metal::abs(mate.wound.center - strand.wound.center);
                        const Dual<2> up = point[int(side)] - axis;
                        return section((math_tau * radius) * turn(beyond_end, up), length(beyond_end, up) - radius, plane, safe_normalize(turned(float2(-onward * up.value, beyond_end.value))));
                    };
                    const auto hung = [&] {
                        const float cut = selvage.fringe * (0.8F + 0.4F * unit_draws(strand.key, 11U + uint(onward < 0.0F)).x);
                        return smoothstep(-0.5F, 0.5F, (cut - beyond_end) / (2.0F * yarn.diameter));
                    };
                    const bool rounding = turning_back && beyond_end.value > 0.0F;
                    return strand.diameter <= 0.0F || (rounding && !leads) ? Yarn_section{}
                           : rounding                                      ? returned()
                           : partner != 0.0F                               ? twined()
                                                                           : straight_on().covered(outside && !turning_back ? hung() : Dual<2>(1.0F));
                };
                const auto sections = collected<2U * neighbors>(laid);
                return composite_yarn_sections<neighbors>(
                    sections,
                    [&](const uint index) __attribute__((always_inline)) {
                        const uint side = index / neighbors;
                        const thread Loom_yarn& strand = loom[side][middle - 1U + index % neighbors];
                        const Yarn_section own = sections[index];
                        const Dual<2> along = point[1 - int(side)];
                        const float3 colored = dyed_at(side, strand, along.value, metal::length(along.slope * footprint), traced[1].value);
                        const float gap = pressed[1U - side] * (1.0F - own.crest) + 0.5F * pressed[side] * (1.0F - own.facing);
                        const Cloth_sample lit = shade_yarn_section(rubbed(strand.yarns->yarn, straight), own, colored, footprint, fiber_horizon(gap, pitch[1U - side]));
                        return side == 0U ? Crossed_sample{lit, {}} : Crossed_sample{{}, lit};
                    },
                    footprint);
            });
        };

        // --- [DISTANCE]

        const auto near = [&](const float2 straight, const metal::float2x2 footprint) __attribute__((always_inline)) { return tapped(straight, footprint, false); };
        const auto far = [&](const float) __attribute__((always_inline)) {
            const auto repeated = [&](const uint side) {
                constexpr float fewest = 8.0F;
                const uint drafted = drawn ? yarn_repeat(ground.repeat()[side], pattern.repeat()[side]) : ground.repeat()[side];
                return float(orders[side].yarns <= fewest ? yarn_repeat(drafted, uint(orders[side].yarns)) : drafted) * pitch[side];
            };
            const auto cloth = sample_repeating_cloth<24U>(strained(held.stock.point.xy), float2(repeated(0U), repeated(1U)), pixel, [&](const float2 step) __attribute__((always_inline)) {
                return tapped(held.stock.point.xy + step, pixel * 0.25F, true);
            });
            const auto crossings = held.stock.mapped([&](const float3 step) { return float3((taken * step.xy) / pitch, step.z); }, metal::determinant(taken));
            const float share = 1.0F / grain_population(crossings, 1.0F);
            const Dual<2> draw = plane_field(held.stock, grain_deviation(crossings, 1.0F, 0.0F, 0.0F, seed));
            const auto averaged = [&](const Cloth_sample yarn) {
                const float variance = metal::fdim(yarn.cover * yarn.relief, yarn.height * yarn.height);
                const Dual<2> delta = draw * metal::sqrt(variance);
                const float remaining = yarn.relief + safe_div(delta.value * (2.0F * yarn.height + delta.value) - share * variance, yarn.cover);
                return with<&Cloth_sample::height, &Cloth_sample::grade, &Cloth_sample::relief>(yarn, yarn.height + delta.value, yarn.grade + delta.slope, remaining);
            };
            return Crossed_sample{averaged(cloth.first), averaged(cloth.second)};
        };

        // --- [FACE]

        const float depth = 0.5F * storey + cloths * storey;
        const float2 opening = metal::max(pitch - means[0], 0.0F);
        const float aperture = metal::sqrt(opening.x * opening.y);
        const Crossed_sample sample = sample_filtered_cloth<3U>(held.stock, metal::min(pitch.x, pitch.y), near, far, 0.0F, aperture);
        const Surface_state cloth = sample.over(held, depth, Embedded ? 0.0F : storey * (1.0F + cloths));
        const Dual<2> opacity = saturate(sample.first.area() + sample.second.area()).pulled_back(pixel);
        const float2 drawn_out = means[3] * float2(sample.first.cover, sample.second.cover);
        const auto teaseled = [&]() __attribute__((always_inline)) {
            const float3 color = (drawn_out.x * sample.first.resolved().color + drawn_out.y * sample.second.resolved().color) / (drawn_out.x + drawn_out.y);
            const auto surface = with<&shading_surface_properties::fuzz, &shading_surface_properties::fuzz_roughness, &shading_surface_properties::fuzz_lean>(cloth.surface,
                float4(metal::saturate(color), metal::saturate(safe_div(drawn_out.x + drawn_out.y, sample.first.cover + sample.second.cover))),
                raised_lie,
                raised_lie * (safe_normalize(inverted(taken) * bearing(raising)) * raster_plane(held.stock)));
            return cloth.with<&Surface_state::surface>(surface);
        };
        const float told_apart = limits.z > 0.0F ? frequency_clamp(held.stock.footprint() / metal::min(pitch.x, pitch.y)) : 0.0F;
        const auto hairy = [&](const uint side) {
            return order_fold(order(side), float2(0.0F, orders[side].yarns), 0.0F, [&](const float sum, const material_yarn_run run, const float share) {
                return sum + share * (1.0F - yarns_of(side, run.yarn)->singed);
            });
        };
        const float share = limits.z > 0.0F ? 0.5F * (hairy(0U) + hairy(1U)) : 1.0F;
        const auto rooted = [&](const float2 at) -> float {
            const auto found = [&] {
                const float2 place = strained(at).value();
                const Wound_yarn end = wound(0U, place.x, false);
                const Wound_yarn pick = wound(1U, place.y, false);
                const bool inside = drawn && figured(place, held.stock.footprint())[0].value < 0.0F;
                const uint side = lifted(float2(end.number, pick.number), inside) ? 0U : 1U;
                return metal::mix(share, 1.0F - yarns_of(side, side == 0U ? end.yarn : pick.yarn)->singed, told_apart);
            };
            return told_apart > 0.0F ? found() : share;
        };
        return hairs.brushed<material_strand_visits / (Embedded ? 2U : 1U)>(drawn_out.x + drawn_out.y > 0.0F ? by_reference(teaseled) : cloth, opacity, rooted);
    });
}

[[gnu::always_inline]] inline auto material_weave::operator()(const Surface_state held) const -> Surface_state { return woven<false>(held).state; }

#endif
