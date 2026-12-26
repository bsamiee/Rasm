#pragma once

#include "../../shading/primitives.h"
#include "../stage.h"
#include "motif.h"
#include "yarn.h"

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
    material_sett sett;
    material_sett figure_sett MEANING("Dye sequence inside the figure, 0 runs for the yarn's usual sequence");
    float pitch PARAMETER(parameter_unit_meter, 0.00001F, 0.1F, "Distance from one yarn to the next") USUAL(0.0002F, 0.003F);
    float count_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of log yarn count between threads, measured in length per unit mass") USUAL(0.0F, 0.35F);
    float crimp PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the bending this system takes where yarns cross") USUAL(0.2F, 0.8F);
    float compression PARAMETER(parameter_unit_one, 0.0F, 0.99F, "Thickness a yarn loses to its width, a ribbon near 1") USUAL(0.1F, 0.6F);
    float squeeze PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Width a yarn loses where it dives between its neighbors") USUAL(0.0F, 0.4F);
    float bloom PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Width a yarn gains in the middle of a float") USUAL(0.0F, 0.6F);
} material_yarns;

// --- [WEAVE]

typedef struct ROLE(substance, 0.02F) material_weave {
    material_yarns warp MEANING("Yarns along y");
    material_yarns weft MEANING("Yarns along x");
    material_draft ground MEANING("Interlacing of the cloth");
    material_draft pattern MEANING("Interlacing inside the figure");
    material_weave_figure figure;
    material_hairs hairs;
    float backing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Opacity of a lining behind the cloth, 0 for open gaps");
    packed_float3 lining COLOR("Color of the lining, linear Rec.709");
    float lining_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the lining");
    packed_float3 dyes COLOR("Colors the setts name, linear Rec.709")[material_sett_dyes];
    float rise PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Height a long float gains over its cloth, in yarn diameters per yarn it passes") USUAL(0.0F, 0.4F);
    float distortion PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of the grid from straight lines") USUAL(0.0F, 0.001F);
    float distortion_reach PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance over which the grid strays") USUAL(0.01F, 0.2F);
    uint32_t reverse PARAMETER(parameter_unit_one, 0, 1, "1 shows the back");
    uint32_t seed MEANING("Draw of the cloth");
    STAGE
} material_weave;

#ifdef __METAL_VERSION__

// --- [CRIMP_GEOMETRY]

struct Yarn_feed {
    material_yarn yarn;
    float along;
    uint key;
};

struct Weave_span {
    float first;
    float share;
    float length;
    float slope;
    float2 thickness;
};

struct Yarn_crimp {
    float level;
    float slope;
    float lift;
    float climb;
    float arch = 0.0F;
    float arch_slope = 0.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CRIMP]

template <typename Crossing>
static inline auto sample_yarn_crimp(const Weave_span span, const float2 heights, const bool floating, const Crossing crossing) -> Yarn_crimp {
    const float cell = span.first;
    const float share = span.share;
    const float pitch = span.length;
    const float2 sides(crossing(cell), crossing(cell + 1.0F));
    const float2 turn = bearing(M_PI_F * share);
    const float2 contact = sides * heights;
    const float weight = 0.5F - 0.5F * turn.x;
    const float rate = M_PI_2_F * turn.y / pitch;
    const Yarn_crimp plain{metal::mix(sides.x, sides.y, weight), (sides.y - sides.x) * rate, metal::mix(contact.x, contact.y, weight), (contact.y - contact.x) * rate};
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
        const bool near = share < 0.5F;
        const float length = whole ? runs.x + runs.y : near ? runs.x : runs.y;
        const float middle = (whole || near ? runs.x - 0.5F + share : share - 0.5F) / length;
        const float gain = 16.0F * (near ? sides.x : sides.y) * metal::sqrt(length - 1.0F);
        const float arc = middle * (1.0F - middle);
        return with<&Yarn_crimp::arch, &Yarn_crimp::arch_slope>(plain, gain * arc * arc, 2.0F * gain * arc * (1.0F - 2.0F * middle) / (length * pitch));
    };
    return floating ? arched() : plain;
}

// --- [FABRIC]

inline auto material_weave::operator()(const Surface_state held) const -> Surface_state {
    constexpr uint neighbors = 3U;
    const bool back = reverse != 0U;
    const bool drawn = figure.drawn();
    const auto unit = [&](const material_yarns system, const uint axis) {
        const uint ground_repeat = yarn_repeat(ground.repeat()[axis], sett_yarns(system.sett));
        return float(drawn ? yarn_repeat(yarn_repeat(ground_repeat, pattern.repeat()[axis]), sett_yarns(system.figure_sett)) : ground_repeat);
    };
    const Lattice_repeat grid = Lattice_repeat::fitted(held.period, float2(warp.pitch, weft.pitch), float2(unit(warp, 0U), unit(weft, 1U)));
    const float2 pitch = grid.pitch;
    const material_weave_figure motif = drawn ? with<&material_weave_figure::extent>(figure, Lattice_repeat::fitted(held.period, figure.extent, float2(1.0F)).pitch) : figure;

    const float2 squash = 1.0F - float2(warp.compression, weft.compression);
    const float2 thickness(warp.yarn.diameter, weft.yarn.diameter);
    const float2 spread = 0.5F * float2(warp.count_spread, weft.count_spread);
    const float2 variance = spread * spread;
    const float2 expansion = metal::exp(1.5F * variance);
    const float2 pressed = thickness * metal::sqrt(squash) * expansion;
    const float strain = warp.crimp + weft.crimp;
    const float2 crimps = strain > 0.0F ? float2(warp.crimp, weft.crimp) / strain : float2(0.5F);
    const float2 bending = 0.5F * (pressed.x + pressed.y) * crimps;
    const float2 facing(back ? -1.0F : 1.0F, 1.0F);
    const float2 center = facing * held.stock.point.xy;
    const auto yarn_key = [&](const uint side, const float number) { return grid.key(side == 0U ? float2(number, 0.0F) : float2(0.0F, number), seed, side).x; };
    const auto feed = [&](const uint side, const float number, const float along) -> Yarn_feed {
        const material_yarns& system = side == 0U ? warp : weft;
        const material_yarn& yarn = system.yarn;
        const uint key = yarn_key(side, number);
        const auto spun = [&]() -> Yarn_feed {
            const float2 draw = unit_draws(pcg(uint3(key, 0U, 7U)).xy);
            const float length = lognormal(system.count_spread, normal_quantile(draw.x));
            const float reach = length * yarn.reach;
            const auto strand = with<&material_yarn::diameter, &material_yarn::reach, &material_yarn::twist, &material_yarn::ply_twist, &material_yarn::slubs, &material_yarn::slub_length>(
                yarn, yarn.diameter * metal::rsqrt(length), reach, yarn.twist / length, yarn.ply_twist / length, yarn.slubs / length, yarn.slub_length * length);
            return {strand, along + draw.y * (reach - yarn.reach) * yarn.drift, key};
        };
        return system.count_spread > 0.0F ? spun() : Yarn_feed{yarn, along, key};
    };
    const auto strained = [&](const uint axis) -> Dual<2> {
        const float2 repeats = metal::select(float2(0.0F), metal::clamp(metal::round(held.period / distortion_reach), 1.0F, 0x1p24F), held.period > 0.0F);
        const float2 frequency = metal::select(float2(1.0F / distortion_reach), repeats / metal::max(held.period, FLT_MIN), repeats > 0.0F);
        const metal::float2x2 footprint(held.stock.dx.xy * facing * frequency, held.stock.dy.xy * facing * frequency);
        const auto field = gradient_noise(branch(seed, axis));
        const auto wave = metal::any(repeats > 0.0F) ? field.tiled(int2(repeats))(center * frequency, footprint) : field(center * frequency, footprint);
        return wave.pulled_back(Dual<2>::diagonal(frequency)) * (distortion / noise_deviation);
    };
    const auto stray = [&](const uint axis) { return distortion * distortion_reach > 0.0F ? strained(axis) : Dual<2>(); };
    const Dual<2> first_axis = stray(1U);
    const Dual<2> second_axis = stray(2U);
    const float2 strayed = center + float2(first_axis.value, second_axis.value);
    const metal::float2x2 strain_axes = (metal::float2x2(1.0F) + metal::transpose(metal::float2x2(first_axis.slope, second_axis.slope))) * Dual<2>::diagonal(facing);
    const auto dyed = [&](const uint side, const float2 range, const float pattern_share) {
        const material_yarns& system = side == 0U ? warp : weft;
        const float3 own = float3(system.yarn.color);
        const float3 regular = sett_mean(system.sett, own, dyes, range);
        return system.figure_sett.runs > 0U && pattern_share > 0.0F ? metal::mix(regular, sett_mean(system.figure_sett, own, dyes, range), pattern_share) : regular;
    };

    const auto near = [&](const float2 straight, const metal::float2x2 footprint) {
        const metal::float2x2 local = strain_axes * footprint;
        const float2 point = strayed + strain_axes * (straight - held.stock.point.xy);
        const float2 first = metal::floor(point / pitch) - 1.0F;
        const auto interval = [&](const uint axis) -> Weave_span {
            const float spacing = pitch[axis];
            const auto centerline = [&](const float number) {
                const float2 at((number + 0.5F) * spacing, 0.0F);
                const Yarn_feed strand = feed(axis, number, point[1U - axis]);
                const auto path = [&] {
                    const Yarn_irregularity variation = Yarn_irregularity::along(strand.yarn, strand.key, strand.along);
                    return at + (axis == 0U ? -1.0F : 1.0F) * variation.displacement(strand.yarn, spacing);
                };
                return float3(strand.yarn.wander > 0.0F ? path() : at, strand.yarn.diameter * metal::sqrt(squash[axis]));
            };
            const float middle = first[axis] + 1.0F;
            const float3 at = centerline(middle);
            const bool after = point[axis] >= at.x;
            const float3 other = centerline(middle + (after ? 1.0F : -1.0F));
            const float3 start = after ? at : other;
            const float3 end = after ? other : at;
            const float length = metal::max(end.x - start.x, FLT_EPSILON * spacing);
            const float share = (point[axis] - start.x) / length;
            return {after ? middle : middle - 1.0F, share, length, metal::mix(start.y, end.y, share), float2(start.z, end.z)};
        };
        const Weave_span ends = interval(0U);
        const Weave_span picks = interval(1U);
        const auto over = [&](const float2 place) {
            return (drawn && motif.share((place + 0.5F) * pitch) > 0.5F ? pattern(place) : ground(place)) != back ? 1.0F : -1.0F;
        };
        const auto laid = [&](const uint index) {
            const uint side = index / neighbors;
            const material_yarns& system = side == 0U ? warp : weft;
            const auto turned = [&](const float2 value) { return side == 0U ? value.yx : value; };
            const float2 place = turned(point);
            const float2 step = turned(pitch);
            const float number = turned(first).y + float(index % neighbors);
            const Yarn_feed strand = feed(side, number, place.x);
            const float sign = side == 0U ? 1.0F : -1.0F;
            const Weave_span span = side == 0U ? picks : ends;
            const float2 heights = 0.5F * crimps[side] * (strand.yarn.diameter * metal::sqrt(squash[side]) + span.thickness);
            const Yarn_crimp bend = sample_yarn_crimp(span, heights, rise > 0.0F || system.bloom > 0.0F, [&](const float cell) { return sign * over(turned(float2(cell, number))); });
            const float above = 0.5F + 0.5F * bend.level;
            const float part = 1.0F / (1.0F + metal::abs(bend.arch));
            const float open = 1.0F + system.bloom * (1.0F - part);
            const float tight = 1.0F - system.squeeze * (1.0F - above);
            const float raise = rise * strand.yarn.diameter;
            const float climb = bend.climb + raise * bend.arch_slope;
            const float target = 0.5F * strand.yarn.diameter * open * tight;
            const float crowded = metal::min(target, step.y * metal::sqrt(squash[side]) / (1.0F + strand.yarn.looseness));
            return yarn_section(strand.yarn,
                {.along = strand.along,
                    .offset = float2(0.0F, -sign * (place.y - (number + 0.5F) * step.y)),
                    .heading = turned(float2(1.0F, 0.0F)),
                    .lift = bend.lift + raise * bend.arch,
                    .climb = climb,
                    .flatness = squash[side],
                    .radius = crowded,
                    .crest = above * above,
                    .key = strand.key,
                    .widening = crowded < target ? 0.0F : system.bloom * part * part * metal::sign(bend.arch) * bend.arch_slope / open + 0.5F * system.squeeze * bend.slope / tight,
                    .pitch = step.y,
                    .bank = sign * span.slope * climb},
                local);
        };
        const auto sections = collected(laid, metal::make_integer_sequence<uint, 2U * neighbors>{});
        const float in_figure = drawn ? motif.inside(point, metal::max(metal::length(local[0]), metal::length(local[1]))) : 0.0F;
        return composite_yarn_sections(sections, [&](const uint index) {
            const uint side = index / neighbors;
            const float number = first[side] + float(index % neighbors);
            const material_yarn& yarn = side == 0U ? warp.yarn : weft.yarn;
            const Yarn_section section = sections[index];
            const float gap = pressed[1U - side] * (1.0F - section.path.crest) + 0.5F * pressed[side] * (1.0F - section.facing);
            const float open = 1.0F - fiber_horizon(gap, pitch[1U - side]);
            const Cloth_sample lit = with<&Cloth_sample::open>(shade_yarn_section(yarn, section, dyed(side, number + float2(0.0F, 1.0F), in_figure), local).warped(strain_axes), open);
            return side == 0U ? Crossed_sample{lit, {}} : Crossed_sample{{}, lit};
        });
    };
    const auto occupied = [&](const float2 widths) {
        const auto assorted = [&] {
            const float2 limit = safe_div(-metal::log(metal::max(widths, FLT_MIN)) - variance, spread);
            const float2 cover = normal_survival(limit) + widths * expansion * normal_survival(spread - limit);
            return metal::select(widths, cover, spread > 0.0F);
        };
        return metal::saturate(metal::any(spread > 0.0F) ? assorted() : widths);
    };
    const float2 bare = thickness * metal::rsqrt(squash) / pitch;
    const auto far = [&](const float width) {
        const float2 span = metal::abs(strain_axes * held.stock.dx.xy) + metal::abs(strain_axes * held.stock.dy.xy);
        const float in_figure = drawn ? motif.inside(strayed, width) : 0.0F;
        const float3 plain = ground.interlacing();
        const float3 laced = in_figure > 0.0F ? metal::mix(plain, pattern.interlacing(), in_figure) : plain;
        const float2 tops = back ? float2(1.0F - laced.x, laced.x) : float2(laced.x, 1.0F - laced.x);
        const float2 floats = tops / metal::max(0.5F * laced.yz, 1.0F / float(material_float_yarns));
        const float2 arch = 2.0F / 3.0F * metal::max(floats - 1.0F, 0.0F);
        const float2 upper = occupied(bare * (1.0F + float2(warp.bloom, weft.bloom) * arch / (1.0F + arch)));
        const float2 lower = occupied(bare * (1.0F - float2(warp.squeeze, weft.squeeze)));
        const float2 areas = tops * upper + tops.yx * (1.0F - upper.yx) * lower;
        const auto mean = [&](const uint side) {
            const material_yarns& system = side == 0U ? warp : weft;
            const float2 step = side == 0U ? pitch.yx : pitch;
            const float2 place = side == 0U ? strayed.yx : strayed;
            const float at = place.y / step.y;
            const float count = metal::max(span[side] / step.y, 1.0F);
            const float seen = noise_visibility(0.5F * count) * noise_visibility(span[1U - side] / (system.yarn.drift * system.yarn.reach));
            const auto streaks = [&] {
                return fold(Steps<neighbors>(), 0.0F, [&](const uint index, const float sum) {
                    const float number = metal::floor(at) + float(index) - 1.0F;
                    const float overlap = metal::saturate(0.5F * (count + 1.0F) - metal::abs(at - number - 0.5F));
                    const Yarn_feed strand = feed(side, number, place.x);
                    const float shade = Yarn_irregularity::along(strand.yarn, strand.key, strand.along).value.z;
                    return sum + overlap * (lognormal(system.yarn.shade, shade) - 1.0F);
                }) / count;
            };
            const float tone = seen * system.yarn.shade > 0.0F ? 1.0F + seen * streaks() : 1.0F;
            const float3 color = dyed(side, at + 0.5F * count * float2(-1.0F, 1.0F), in_figure) * tone;
            const float below = safe_div(tops[1U - side] * (1.0F - upper[1U - side]) * lower[side], areas[side]);
            const float open = 1.0F - below * fiber_horizon(pressed[1U - side], pitch[1U - side]);
            const auto average =
                average_yarn_appearance(system.yarn, color, side == 0U ? float2(0.0F, 1.0F) : float2(1.0F, 0.0F), M_PI_F * bending[side] / step.x * metal::sqrt(0.5F * laced[side + 1U]), system.compression);
            return with<&Cloth_sample::open>(average.warped(strain_axes), open) * areas[side];
        };
        return Crossed_sample{mean(0U), mean(1U)};
    };
    const float depth = 0.5F * (pressed.x + pressed.y);
    const float2 opening = pitch * (1.0F - occupied(bare));
    const float aperture = metal::sqrt(opening.x * opening.y);
    const auto cloth = sample_filtered_cloth<3U>(held.stock, metal::min(pitch.x, pitch.y), near, far, 0.0F, aperture).over(held, depth);
    const auto lined = [&] {
        const auto sheet = with<&metal_surface_properties::opacity>(dielectric_surface(float3(lining), lining_roughness), backing);
        const float visible = held.local_visibility * (1.0F - fiber_horizon(depth, metal::min(opening.x, opening.y)));
        const auto ground_layer = held.raised(Dual<2>(-depth)).with<&Surface_state::surface, &Surface_state::local_visibility>(sheet, visible);
        return laid_in(ground_layer, cloth);
    };
    return hairs(backing > 0.0F ? lined() : cloth);
}

#endif
