#pragma once

#include "cloth.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"
#include "hairs.h"
#include "motif.h"
#include "yarn.h"
#include "yarn_order.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_draft_words = 128, material_draft_crossings = material_draft_words * 32, material_float_yarns = 32 };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [DRAFT]

typedef struct material_draft {
    uint32_t crossings PARAMETER(parameter_unit_one,
        0U,
        4294967295U,
        "Grid of the repeat from the first warp yarn along the first weft, then the next weft, one bit each, set where the warp passes over")[material_draft_words];
    uint32_t ends PARAMETER(parameter_unit_one, 1, material_draft_crossings, "Warp yarns in the repeat");
    uint32_t picks PARAMETER(parameter_unit_one, 1, material_draft_crossings, "Weft yarns in the repeat, constrained by the capacity of the crossing grid");
#ifdef __METAL_VERSION__
    auto repeat() const -> uint2 {
        const uint width = metal::clamp(ends, 1U, uint(material_draft_crossings));
        return uint2(width, metal::clamp(picks, 1U, uint(material_draft_crossings) / width));
    }

    auto word(const uint start) const -> uint {
        const uint index = start / 32U;
        const uint next = index + 1U;
        const ulong lines = (ulong(next < material_draft_words ? crossings[next] : 0U) << 32U) | ulong(crossings[index]);
        return uint(lines >> (start % 32U));
    }

    auto lifted(const uint2 place) const -> bool {
        const uint index = place.y * repeat().x + place.x;
        return metal::extract_bits(crossings[index / 32U], index % 32U, 1U) != 0U;
    }

    auto operator()(const float2 cell) const -> bool {
        const float2 size = float2(repeat());
        return lifted(uint2(cell - size * metal::floor(cell / size)));
    }

    auto interlacing() const -> float3 {
        const uint2 size = repeat();
        const uint whole = size.x * size.y;
        const uint words = (whole + 31U) / 32U;
        const uint row_ends = size.x < 32U ? uint(((1UL << (63U / size.x * size.x)) - 1UL) / ((1UL << size.x) - 1UL)) : 1U;
        const auto counted = [&](const uint index, const uint3 sum) {
            const uint start = index * 32U;
            const uint count = metal::min(whole - start, 32U);
            const uint mask = 0xFFFFFFFFU >> (32U - count);
            const uint rises = crossings[index] & mask;
            const uint next = start + size.x;
            const auto stepped = [&] {
                const uint carried = metal::min(whole - next, 32U);
                const uint read = word(next);
                return carried < 32U ? metal::insert_bits(read, crossings[0], carried, 32U - carried) : read;
            };
            const uint below = next >= whole ? word(next - whole) : stepped();
            const uint end = size.x - 1U - start % size.x;
            const uint boundaries = end < 32U ? row_ends << end : 0U;
            const auto beginning = [&] {
                const uint rewind = size.x - 1U;
                return start >= rewind ? word(start - rewind) : crossings[0] << (rewind - start);
            };
            const uint following = size.x == 1U ? rises : (word(start + 1U) & ~boundaries) | (boundaries != 0U ? beginning() & boundaries : 0U);
            return sum + uint3(metal::popcount(rises), metal::popcount((rises ^ below) & mask), metal::popcount((rises ^ following) & mask));
        };
        return float3(fold(Steps<material_draft_words>(words), uint3(0U), counted)) / float(whole);
    }
#endif
} material_draft;

// --- [YARN_SYSTEMS]

typedef struct material_yarns {
    material_yarn yarn;
    float pitch PARAMETER(parameter_unit_meter, 0.00001F, 0.1F, "Distance from one yarn to the next") USUAL(0.0002F, 0.003F);
    float count_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of log yarn count between threads, measured in length per unit mass") USUAL(0.0F, 0.35F);
    float crimp PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the bending this system takes where yarns cross") USUAL(0.2F, 0.8F);
    float compression PARAMETER(parameter_unit_one, 0.0F, 0.999F, "Thickness a yarn loses to its width, a ribbon near 1") USUAL(0.1F, 0.6F);
    float squeeze PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Width a yarn loses where it dives between its neighbors") USUAL(0.0F, 0.4F);
    float bloom PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Width a yarn gains in the middle of a float") USUAL(0.0F, 0.6F);
} material_yarns;

// --- [WEAVE]

typedef struct ROLE(substance, 0.02F) material_weave {
    material_yarns warp MEANING("Yarns along y");
    material_yarns weft MEANING("Yarns along x");
    material_yarn_order ends MEANING("Order the warp is wound in");
    material_yarn_order picks MEANING("Order the weft is thrown in");
    material_yarn_order figure_ends MEANING("Dyes of the warp inside the figure, none for its usual order");
    material_yarn_order figure_picks MEANING("Dyes of the weft inside the figure, none for its usual order");
    material_draft ground MEANING("Interlacing of the cloth");
    material_draft pattern MEANING("Interlacing inside the figure");
    material_weave_figure figure;
    material_hairs hairs;
    material_yarn_dye_rows dyes MEANING("Dyes the orders name");
    float rise PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Height a long float gains over its cloth, in yarn diameters per yarn it passes") USUAL(0.0F, 0.4F);
    float distortion PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of the grid from straight lines") USUAL(0.0F, 0.001F);
    float distortion_reach PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance over which the grid strays") USUAL(0.01F, 0.2F);
    uint32_t reverse PARAMETER(parameter_unit_one, 0, 1, "1 shows the back");
    uint32_t seed MEANING("Draw of the cloth");
#ifdef __METAL_VERSION__
    template <bool Embedded>
    auto woven(const Surface_state held) const -> Cloth_layer;
#endif
    STAGE
} material_weave;

#ifdef __METAL_VERSION__

// --- [CRIMP_GEOMETRY]

struct Yarn_feed {
    float diameter;
    float fineness;
    uint key;
};

struct Weave_span {
    float first;
    Dual<2> share;
    float2 thickness;
};

struct Yarn_crimp {
    Dual<2> level;
    Dual<2> lift;
    Dual<2> arch = 0.0F;
};

struct Weave_relief {
    Dual<2> warp_top;
    float2 crossings;
    Dual_vector<2, 2> arch;
    float3 warp_color;
    float3 weft_color;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CRIMP]

template <typename Crossing>
static inline auto sample_yarn_crimp(const Weave_span span, const float2 heights, const bool floating, const Crossing crossing, const Dual<2> width = 0.0F) -> Yarn_crimp {
    const float cell = span.first;
    const Dual<2> share = span.share;
    const float2 sides(crossing(cell), crossing(cell + 1.0F));
    const float2 contact = sides * heights;
    const Dual<2> weight = 0.5F - 0.5F * cospi(share);
    const Yarn_crimp plain{mix(sides.x, sides.y, weight), mix(contact.x, contact.y, weight)};
    const auto run = [&](const float from, const float way, const float side) {
        return fold(
            Steps<material_float_yarns - 1>(),
            float2(1.0F),
            [&](const uint step, const float2 held) { return float2(held.x, 0.0F) + float(crossing(from + way * float(step + 1U)) == side); },
            [](const float2 held) { return held.y > 0.0F; })
            .x;
    };
    const auto arched = [&]() -> Yarn_crimp {
        const float2 runs(run(cell, -1.0F, sides.x), run(cell + 1.0F, 1.0F, sides.y));
        const bool whole = sides.x == sides.y;
        const bool near = share.value < 0.5F;
        const float length = whole ? runs.x + runs.y : near ? runs.x : runs.y;
        const Dual<2> middle = (whole || near ? runs.x - 0.5F + share : share - 0.5F) / length;
        const float gain = 16.0F * (near ? sides.x : sides.y) * metal::sqrt(length - 1.0F);
        const Dual<2> arc = middle * (1.0F - middle);
        const Dual<2> squared_span = squared(0.5F * width / length);
        const Dual<2> mean = squared(arc) + squared_span * ((1.0F - 6.0F * arc) / 3.0F + squared_span / 5.0F);
        return with<&Yarn_crimp::arch>(plain, gain * mean);
    };
    return floating ? arched() : plain;
}

// --- [FABRIC]

template <bool Embedded>
inline auto material_weave::woven(const Surface_state held) const -> Cloth_layer {
    constexpr uint neighbors = 3U;
    const bool back = reverse != 0U;
    const bool drawn = figure.drawn();
    const auto periods = [&](const material_yarn_order& usual, const material_yarn_order& inside) { return uint2(float2(order_extent(usual).yarns, drawn ? order_extent(inside).yarns : 0.0F)); };
    const uint2 warp_periods = periods(ends, figure_ends);
    const uint2 weft_periods = periods(picks, figure_picks);
    const auto unit = [&](const uint2 repeats, const uint axis) {
        const uint ground_repeat = yarn_repeat(ground.repeat()[axis], repeats.x);
        return float(drawn ? yarn_repeat(yarn_repeat(ground_repeat, pattern.repeat()[axis]), repeats.y) : ground_repeat);
    };
    const Lattice_repeat grid = Lattice_repeat::fitted(held.period, float2(warp.pitch, weft.pitch), float2(unit(warp_periods, 0U), unit(weft_periods, 1U)));
    const float2 pitch = grid.pitch;
    const material_weave_figure motif = drawn ? with<&material_weave_figure::extent>(figure, Lattice_repeat::fitted(held.period, figure.extent).pitch) : figure;

    const float2 squash = 1.0F - float2(warp.compression, weft.compression);
    const float2 thickness(warp.yarn.diameter, weft.yarn.diameter);
    const float2 spread = 0.5F * float2(warp.count_spread, weft.count_spread);
    const float2 variance = spread * spread;
    const float2 expansion = metal::exp(1.5F * variance);
    const float2 pressed = thickness * metal::sqrt(squash) * expansion;
    const float strain = warp.crimp + weft.crimp;
    const float2 crimps = strain > 0.0F ? float2(warp.crimp, weft.crimp) / strain : float2(0.5F);
    const float2 facing(back ? -1.0F : 1.0F, 1.0F);
    const auto yarn_key = [&](const uint side, const float number) { return grid.key(side == 0U ? float2(number, 0.0F) : float2(0.0F, number), seed, side).x; };
    const auto feed = [&](const uint side, const float number) -> Yarn_feed {
        const material_yarns& system = side == 0U ? warp : weft;
        const uint key = yarn_key(side, number);
        const float fineness = system.count_spread > 0.0F ? lognormal(system.count_spread, normal_quantile(unit_draws(key, 0U, 7U).x)) : 1.0F;
        return {system.yarn.diameter * metal::rsqrt(fineness), fineness, key};
    };
    const auto strained = [&](const float2 point) {
        const auto surface = Dual_vector<2, 2>::variables(point) * facing;
        const auto moved = [&] {
            const auto at = placed(float2(0.0F), metal::float2x2(held.stock.dx.xy, held.stock.dy.xy)).moved(surface);
            return Dual_vector<2, 2>::made([&](const int axis) {
                const auto wave = gradient_noise(branch(seed, uint(axis) + 1U)).repeating(held.period.length, distortion_reach)(at);
                return surface[axis] + wave.without_unresolved_variance() * (distortion / noise_deviation);
            });
        };
        return distortion * distortion_reach > 0.0F ? moved() : surface;
    };
    const auto over = [&](const float2 place) { return (drawn && motif.share((place + 0.5F) * pitch).value > 0.5F ? pattern(place) : ground(place)) != back ? 1.0F : -1.0F; };
    const auto dyed = [&](const uint side, const float2 range, const float pattern_share) {
        const material_yarn_order& inside = side == 0U ? figure_ends : figure_picks;
        const float3 own = float3((side == 0U ? warp : weft).yarn.color);
        const float3 regular = order_color(side == 0U ? ends : picks, own, dyes, range);
        return inside.runs.count > 0U && pattern_share > 0.0F ? metal::mix(regular, order_color(inside, own, dyes, range), pattern_share) : regular;
    };

    const auto near = [&](const float2 straight, const metal::float2x2 footprint) {
        const auto point = strained(straight);
        const float2 first = metal::floor(point.value() / pitch) - 1.0F;
        const auto interval = [&](const uint axis) -> Weave_span {
            struct Crossing {
                Dual<2> center;
                float thickness;
            };
            const float spacing = pitch[axis];
            const auto centerline = [&](const float number) -> Crossing {
                const float at = (number + 0.5F) * spacing;
                const Yarn_feed strand = feed(axis, number);
                const material_yarn& yarn = (axis == 0U ? warp : weft).yarn;
                const auto path = [&] {
                    const Dual<2> distance = point[1 - int(axis)] / strand.fineness;
                    return at + (axis == 0U ? -1.0F : 1.0F) * Yarn_irregularity::along(yarn, strand.key, distance.value).displacement(yarn, spacing, distance);
                };
                return {yarn.wander > 0.0F ? path() : Dual<2>(at), strand.diameter * metal::sqrt(squash[axis])};
            };
            const float middle = first[axis] + 1.0F;
            const Crossing at = centerline(middle);
            const bool after = point[int(axis)].value >= at.center.value;
            const Crossing other = centerline(middle + (after ? 1.0F : -1.0F));
            const Crossing start = after ? at : other;
            const Crossing end = after ? other : at;
            const Dual<2> span = max(end.center - start.center, FLT_EPSILON * spacing);
            const Dual<2> share = (point[int(axis)] - start.center) / span;
            return {after ? middle : middle - 1.0F, share, float2(start.thickness, end.thickness)};
        };
        const Weave_span across_warp = interval(0U);
        const Weave_span across_weft = interval(1U);
        const auto laid = [&](const uint index) {
            const uint side = index / neighbors;
            const material_yarns& system = side == 0U ? warp : weft;
            const auto turned = [&](const float2 value) { return side == 0U ? value.yx : value; };
            const float2 step = turned(pitch);
            const float number = turned(first).y + float(index % neighbors);
            const Yarn_feed strand = feed(side, number);
            const float sign = side == 0U ? 1.0F : -1.0F;
            const Weave_span span = side == 0U ? across_weft : across_warp;
            const float2 heights = 0.5F * crimps[side] * (strand.diameter * metal::sqrt(squash[side]) + span.thickness);
            const Yarn_crimp bend = sample_yarn_crimp(span, heights, rise > 0.0F || system.bloom > 0.0F, [&](const float cell) { return sign * over(turned(float2(cell, number))); });
            const Dual<2> above = 0.5F + 0.5F * bend.level;
            const Dual<2> part = 1.0F / (1.0F + abs(bend.arch));
            const Dual<2> open = 1.0F + system.bloom * (1.0F - part);
            const Dual<2> tight = 1.0F - system.squeeze * (1.0F - above);
            const float raise = rise * strand.diameter;
            const Dual<2> target = 0.5F * strand.diameter * open * tight;
            const Dual<2> crowded = min(target, step.y * metal::sqrt(squash[side]) / (1.0F + system.yarn.looseness));
            return yarn_section(system.yarn,
                {.along = point[1 - int(side)],
                    .across = -sign * (point[int(side)] - (number + 0.5F) * step.y),
                    .heading = turned(float2(1.0F, 0.0F)),
                    .lift = bend.lift + raise * bend.arch,
                    .flatness = squash[side],
                    .radius = crowded,
                    .crest = squared(above),
                    .key = strand.key,
                    .pitch = step.y,
                    .fineness = strand.fineness},
                footprint);
        };
        const auto sections = collected<2U * neighbors>(laid);
        const auto local = metal::transpose(metal::float2x2(point[0].slope, point[1].slope)) * footprint;
        const float in_figure = drawn ? motif.inside(point.value(), metal::max(metal::length(local[0]), metal::length(local[1]))).value : 0.0F;
        return composite_yarn_sections(
            sections,
            [&](const uint index) {
                const uint side = index / neighbors;
                const float number = first[side] + float(index % neighbors);
                const material_yarn& yarn = side == 0U ? warp.yarn : weft.yarn;
                const Yarn_section section = sections[index];
                const float gap = pressed[1U - side] * (1.0F - section.crest) + 0.5F * pressed[side] * (1.0F - section.facing);
                const float open = 1.0F - fiber_horizon(gap, pitch[1U - side]);
                const Cloth_sample lit = with<&Cloth_sample::open>(shade_yarn_section(yarn, section, dyed(side, number + float2(0.0F, 1.0F), in_figure), footprint), open);
                return side == 0U ? Crossed_sample{lit, {}} : Crossed_sample{{}, lit};
            },
            footprint);
    };
    const auto occupied = [&](const int side, const Dual<2> width) {
        const auto assorted = [&] {
            const float limit = (-metal::log(metal::max(width.value, FLT_MIN)) - variance[side]) / spread[side];
            const float moment = expansion[side] * normal_survival(spread[side] - limit);
            return width.mapped(normal_survival(limit) + width.value * moment, moment);
        };
        return saturate(spread[side] > 0.0F ? assorted() : width);
    };
    const float2 bare = thickness * metal::rsqrt(squash) / pitch;
    const auto far = [&](const float width) {
        constexpr uint window = 2U * neighbors - 1U;
        const auto point = strained(held.stock.point.xy);
        const float2 strayed = point.value();
        const auto strain_axes = metal::transpose(metal::float2x2(point[0].slope, point[1].slope));
        const auto span = Dual_vector<2, 2>::made([&](const int axis) {
            const auto rate = gradient(point[axis]);
            return abs(dot(rate, held.stock.dx.xy)) + abs(dot(rate, held.stock.dy.xy));
        });
        const Dual<2> in_figure = drawn ? composed<2>(motif.inside(strayed, width), point) : Dual<2>();
        const auto count = Dual_vector<2, 2>::made([&](const int axis) { return max(span[axis] / pitch[axis], 1.0F); });
        const auto resolved = [&](const uint2 repeat) {
            const float extent = metal::min(0.5F * float(metal::max(repeat.x, repeat.y)), float(window - 1U));
            return frequency_clamp(max(count[0], count[1]) / extent);
        };
        const Dual<2> plain_share = resolved(ground.repeat());
        const Dual<2> visible = in_figure.value > 0.0F ? mix(plain_share, resolved(metal::max(ground.repeat(), pattern.repeat())), in_figure) : plain_share;
        const auto distant = [&]() -> Weave_relief {
            const float3 plain = ground.interlacing();
            const float3 motif_lace = in_figure.value > 0.0F ? pattern.interlacing() : plain;
            const Dual<2> laced = mix(plain.x, motif_lace.x, in_figure);
            const Dual<2> top = back ? 1.0F - laced : laced;
            const auto arch = Dual_vector<2, 2>::made([&](const int side) {
                const Dual<2> changes = mix(plain[side + 1], motif_lace[side + 1], in_figure);
                const Dual<2> run = (side == 0 ? top : 1.0F - top) / max(0.5F * changes, 1.0F / float(material_float_yarns));
                return (8.0F / 15.0F) * sqrt(max(run - 1.0F, 0.0F));
            });
            return {top, metal::mix(plain.yz, motif_lace.yz, in_figure.value), arch, 0.0F, 0.0F};
        };
        const auto local = [&]() -> Weave_relief {
            const auto start = point * (1.0F / pitch) - count * 0.5F;
            const auto end = start + count;
            const float2 first = metal::floor(start.value());
            const uint2 size = uint2(metal::ceil(end.value()) - first);
            const Dual<2> weight = 1.0F / (count[0] * count[1]);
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
                    const Weave_span interval{whole, here - whole, 0.0F};
                    const auto above = [&](const float place) { return sign * over(cell + top.yx * (place - cell[axis])); };
                    return sample_yarn_crimp(interval, float2(0.0F), true, above, extent[axis]).arch;
                };
                const Dual<2> arch = rise > 0.0F || (side == 0U ? warp.bloom : weft.bloom) > 0.0F ? arched() : Dual<2>();
                const float3 color = area.value * dyed(side, cell[side] + float2(0.0F, 1.0F), in_figure.value);
                const Dual_vector<2, 2> exposed{{{area * top.x, area * top.y}}};
                return {sum.warp_top + exposed[0], sum.crossings + area.value * changes, sum.arch + exposed * arch, sum.warp_color + top.x * color, sum.weft_color + top.y * color};
            };
            const Weave_relief sample = fold(Steps<window * window>(size.x * size.y), Weave_relief{}, crossing);
            const Dual<2> warp_top = saturate(sample.warp_top);
            const auto arch = Dual_vector<2, 2>::made([&](const int side) {
                const Dual<2> area = side == 0 ? warp_top : 1.0F - warp_top;
                return area.value > 0.0F ? sample.arch[side] / area : Dual<2>();
            });
            return {warp_top, metal::saturate(sample.crossings), arch, sample.warp_color, sample.weft_color};
        };
        const Weave_relief close = visible.value > 0.0F ? local() : Weave_relief{};
        const Weave_relief whole = visible.value < 1.0F ? distant() : Weave_relief{};
        const float2 changes = metal::mix(whole.crossings, close.crossings, visible.value);
        const Dual<2> warp_top = mix(whole.warp_top, close.warp_top, visible);
        const Dual_vector<2, 2> tops{{{warp_top, 1.0F - warp_top}}};
        const auto arch = Dual_vector<2, 2>::made([&](const int side) { return mix(whole.arch[side], close.arch[side], visible); });
        const auto widths = Dual_vector<2, 2>::made([&](const int side) {
            const float bloom = side == 0 ? warp.bloom : weft.bloom;
            return bare[side] * (1.0F + bloom * arch[side] / (1.0F + arch[side]));
        });
        struct Band {
            Dual<2> upper;
            Dual<2> lower;
            Dual<2> depth;
            float tone;
        };
        const auto band = [&](const int side) -> Band {
            const material_yarns& system = side == 0 ? warp : weft;
            const int axis = 1 - side;
            const float squeezed = bare[side] * (1.0F - system.squeeze);
            const Band average{occupied(side, widths[side]), occupied(side, squeezed), pressed[side], 1.0F};
            const Dual<2> share = frequency_clamp(0.5F * count[side]) / count[side];
            const Dual<2> at = point[side] / pitch[side];
            const float middle = metal::floor(at.value);
            const auto streak = [&](const uint index, const Band sum) -> Band {
                const float number = middle + float(index) - 1.0F;
                const Dual<2> weight = share * saturate(0.5F * (count[side] + 1.0F) - abs(at - (number + 0.5F)));
                const auto laid = [&]() -> Band {
                    const Yarn_feed strand = feed(uint(side), number);
                    const material_yarn& yarn = system.yarn;
                    const Dual<2> distance = point[axis] / strand.fineness;
                    const Yarn_irregularity variation = Yarn_irregularity::along(yarn, strand.key, distance.value);
                    const Dual<2> lengthwise = frequency_clamp(span[axis] / (yarn.drift * yarn.reach));
                    const Dual<2> girth = mix(1.0F, variation.girth(yarn, distance), lengthwise);
                    const float longest = broadest_slub(yarn).y;
                    const auto swollen = [&] { return yarn_slub(yarn, strand.key, distance).swell * frequency_clamp(span[axis] / longest); };
                    const Dual<2> gauge = longest > 0.0F && span[axis].value < longest ? girth * (1.0F + swollen()) : girth;
                    const Dual<2> width_scale = (strand.diameter / thickness[side]) * gauge;
                    const Dual<2> depth = strand.diameter * metal::sqrt(squash[side]) * sqrt(gauge);
                    return {
                        sum.upper + weight * (saturate(widths[side] * width_scale) - average.upper),
                        sum.lower + weight * (saturate(squeezed * width_scale) - average.lower),
                        sum.depth + weight * (depth - average.depth),
                        sum.tone + weight.value * lengthwise.value * (lognormal(yarn.shade, variation.value.z) - 1.0F)
                    };
                };
                return weight.value > 0.0F ? laid() : sum;
            };
            return share.value > 0.0F ? fold(Steps<neighbors>(), average, streak) : average;
        };
        const Band warp_band = band(0);
        const Band weft_band = band(1);
        const Dual<2> contact = 0.5F * (warp_band.depth + weft_band.depth);
        const auto mean = [&](const int side) {
            const material_yarns& system = side == 0 ? warp : weft;
            const Band& own = side == 0 ? warp_band : weft_band;
            const Band& other = side == 0 ? weft_band : warp_band;
            const float at = strayed[side] / pitch[side];
            const float threads = count[side].value;
            const float3 sett = dyed(uint(side), at + 0.5F * threads * float2(-1.0F, 1.0F), in_figure.value);
            const float3 exposed = side == 0 ? close.warp_color : close.weft_color;
            const float local_top = side == 0 ? close.warp_top.value : 1.0F - close.warp_top.value;
            const Dual<2> underneath = tops[1 - side] * (1.0F - other.upper) * own.lower;
            const Dual<2> area = tops[side] * own.upper + underneath;
            const float3 color = (sett + (exposed - local_top * sett) * safe_div(visible.value * own.upper.value, area.value)) * own.tone;
            const Dual<2> below = area.value > 0.0F ? underneath / area : Dual<2>();
            const Dual<2> bending = contact * crimps[side];
            const float open = 1.0F - below.value * fiber_horizon(other.depth.value, pitch[1 - side]);
            const float climb = M_PI_F * bending.value / pitch[1 - side] * metal::sqrt(0.5F * changes[side]);
            const float shown = 1.0F / metal::max(widths[side].value, 1.0F);
            const auto average = average_yarn_appearance(system.yarn, color, side == 0 ? float2(0.0F, 1.0F) : float2(1.0F, 0.0F), climb, system.compression, shown);
            const Dual<2> height = 0.125F * M_PI_F * own.depth + bending * (1.0F - 2.0F * below) + (1.0F - below) * rise * thickness[side] * arch[side];
            return with<&Cloth_sample::open, &Cloth_sample::height>(average.warped(strain_axes, height.slope), open, height.value) * area;
        };
        return Crossed_sample{mean(0), mean(1)};
    };
    const float depth = 0.5F * (pressed.x + pressed.y);
    const float2 opening = pitch * (1.0F - float2(occupied(0, bare.x).value, occupied(1, bare.y).value));
    const float aperture = metal::sqrt(opening.x * opening.y);
    const Crossed_sample sample = sample_filtered_cloth<3U>(held.stock, metal::min(pitch.x, pitch.y), near, far, 0.0F, aperture);
    const auto cloth = sample.over(held, depth, Embedded);
    const Dual<2> opacity = saturate(sample.first.area() + sample.second.area()).pulled_back(metal::float2x2(held.stock.dx.xy, held.stock.dy.xy));
    return hairs.brushed<material_strand_visits / (Embedded ? 2U : 1U)>(cloth, opacity);
}

inline auto material_weave::operator()(const Surface_state held) const -> Surface_state { return woven<false>(held).state; }

#endif
