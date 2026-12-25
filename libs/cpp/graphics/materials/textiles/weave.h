#pragma once

#include "../../shading/primitives.h"
#include "../stage.h"
#include "figure.h"
#include "yarn.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_draft_words = 32, material_sett_runs = 16, material_sett_dyes = 6, material_float_yarns = 16 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_draft {
    uint32_t crossings PARAMETER(parameter_unit_one,
        0U,
        4294967295U,
        "Grid of the repeat from the first warp yarn along the first weft, then the next weft, one bit each, set where the warp passes over")[material_draft_words];
    uint32_t ends PARAMETER(parameter_unit_one, 1, 1024, "Warp yarns in the repeat, the grid holding 1024 crossings");
    uint32_t picks PARAMETER(parameter_unit_one, 1, 1024, "Weft yarns in the repeat");
#ifdef __METAL_VERSION__
    auto repeat() const -> uint2 { return metal::max(uint2(ends, picks), 1U); }

    auto lifted(const uint2 place) const -> bool {
        const uint index = metal::min(place.y * repeat().x + place.x, material_draft_words * 32U - 1U);
        return metal::extract_bits(crossings[index / 32U], index % 32U, 1U) != 0U;
    }

    auto operator()(const float2 cell) const -> bool {
        const float2 size = float2(repeat());
        return lifted(uint2(cell - size * metal::floor(cell / size)));
    }

    auto interlacing() const -> float3 {
        constexpr uint most = 128U;
        const uint whole = repeat().x * repeat().y;
        const uint count = metal::min(whole, most);
        const auto counted = [&](const uint index, const float3 sum) {
            const uint place = whole > most ? uint((ulong(index) * whole) / most) : index;
            const uint2 cell(place % repeat().x, place / repeat().x);
            const uint2 next = metal::select(cell + 1U, uint2(0U), cell + 1U >= repeat());
            const bool risen = lifted(cell);
            return sum + float3(risen, risen != lifted(uint2(cell.x, next.y)), risen != lifted(uint2(next.x, cell.y)));
        };
        return fold(Steps<most>(count), float3(0.0F), counted) / float(count);
    }
#endif
} material_draft;

typedef struct material_sett {
    uint8_t dyes PARAMETER(parameter_unit_one, 0, 6, "Dye of each run of yarns, 0 the yarn's own color")[material_sett_runs];
    uint8_t counts PARAMETER(parameter_unit_one, 0, 255, "Yarns in each run")[material_sett_runs];
    uint32_t runs PARAMETER(parameter_unit_one, 0, 16, "Runs in the order, 0 for one color");
    uint32_t mirrored PARAMETER(parameter_unit_one, 0, 1, "1 where the order turns back at its ends, as a tartan does");
} material_sett;

typedef struct material_yarns {
    material_yarn yarn;
    material_sett sett;
    float pitch PARAMETER(parameter_unit_meter, 0.00001F, 0.1F, "Distance from one yarn to the next") USUAL(0.0002F, 0.003F);
    float crimp PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the bending this system takes where yarns cross") USUAL(0.2F, 0.8F);
    float compression PARAMETER(parameter_unit_one, 0.0F, 0.99F, "Thickness a yarn loses to its width, a ribbon near 1") USUAL(0.1F, 0.6F);
    float squeeze PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Width a yarn loses where it dives between its neighbors") USUAL(0.0F, 0.4F);
    float bloom PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Width a yarn gains in the middle of a float") USUAL(0.0F, 0.6F);
} material_yarns;

typedef struct ROLE(substance, 0.02F) material_weave {
    material_yarns warp MEANING("Yarns along y");
    material_yarns weft MEANING("Yarns along x");
    material_draft ground MEANING("Interlacing of the cloth");
    material_draft pattern MEANING("Interlacing inside the figure");
    material_weave_figure figure;
    material_hairs hairs;
    packed_float3 dyes COLOR("Colors the setts name, linear Rec.709")[material_sett_dyes];
    float rise PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Height a long float gains over its cloth, in yarn diameters per yarn it passes") USUAL(0.0F, 0.4F);
    float distortion PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of the grid from straight lines") USUAL(0.0F, 0.001F);
    float distortion_reach PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance over which the grid strays") USUAL(0.01F, 0.2F);
    uint32_t reverse PARAMETER(parameter_unit_one, 0, 1, "1 shows the back");
    uint32_t seed MEANING("Draw of the cloth");
    STAGE
} material_weave;

#ifdef __METAL_VERSION__

struct Weave_bend {
    float level;
    float slope;
    float arch;
    float arch_slope;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COLORS]

static inline auto sett_yarns(const material_sett sett) -> uint {
    return fold(Steps<material_sett_runs>(sett.runs), 0U, [&](const uint run, const uint sum) { return sum + sett.counts[run]; }) * (sett.mirrored != 0U ? 2U : 1U);
}

static inline auto sett_mean(const material_sett sett, const float3 own, const packed_float3* const palette, const float2 ends) -> float3 {
    const auto ordered = [&](const float period) {
        const float2 turns = metal::floor(ends / period);
        const float2 inside = ends - period * turns;
        const float sides = sett.mirrored != 0U ? 2.0F : 1.0F;
        const auto summed = [&](const uint run, const float4 held) {
            const float count = float(sett.counts[run]);
            const auto reached = [&](const float start) { return metal::clamp(inside - start, 0.0F, count); };
            const float2 part = reached(held.w) + (sides - 1.0F) * reached(period - held.w - count);
            const uint dye = metal::min(uint(sett.dyes[run]), uint(material_sett_dyes));
            return float4(held.rgb + (sides * count * (turns.y - turns.x) + part.y - part.x) * (dye == 0U ? own : float3(palette[dye - 1U])), held.w + count);
        };
        return fold(Steps<material_sett_runs>(sett.runs), float4(0.0F), summed).rgb / (ends.y - ends.x);
    };
    const uint yarns = sett_yarns(sett);
    return yarns > 0U ? ordered(float(yarns)) : own;
}

// --- [PATHS]

template <typename Crossing>
static inline auto weave_bend(const float at, const float pitch, const bool floating, const Crossing crossing) -> Weave_bend {
    const float place = at / pitch - 0.5F;
    const float cell = metal::floor(place);
    const float share = place - cell;
    const float2 sides(crossing(cell), crossing(cell + 1.0F));
    const float2 turn = bearing(M_PI_F * share);
    const Weave_bend plain{metal::mix(sides.x, sides.y, 0.5F - 0.5F * turn.x), (sides.y - sides.x) * M_PI_2_F * turn.y / pitch, 0.0F, 0.0F};
    const auto run = [&](const float from, const float way, const float side) {
        return fold(
            Steps<material_float_yarns - 1>(),
            float2(1.0F),
            [&](const uint step, const float2 held) { return float2(held.x, 0.0F) + float(crossing(from + way * float(step + 1U)) == side); },
            [](const float2 held) { return held.y > 0.0F; })
            .x;
    };
    const auto arched = [&]() -> Weave_bend {
        const float2 runs(run(cell, -1.0F, sides.x), run(cell + 1.0F, 1.0F, sides.y));
        const bool whole = sides.x == sides.y;
        const bool near = share < 0.5F;
        const float length = whole ? runs.x + runs.y : near ? runs.x : runs.y;
        const float middle = (whole || near ? runs.x - 0.5F + share : share - 0.5F) / length;
        const float gain = 4.0F * (near ? sides.x : sides.y) * (length - 1.0F);
        return {plain.level, plain.slope, gain * middle * (1.0F - middle), gain * (1.0F - 2.0F * middle) / (length * pitch)};
    };
    return floating ? arched() : plain;
}

inline auto material_weave::operator()(const Surface_state held) const -> Surface_state {
    const bool back = reverse != 0U;
    const bool drawn = figure.drawn();
    const auto unit = [](const uint yarns, const uint repeat) { return float(yarns == 0U ? repeat : yarns % repeat == 0U ? yarns : yarns * repeat); };
    const Lattice_repeat grid =
        Lattice_repeat::fitted(held.period, float2(warp.pitch, weft.pitch), float2(unit(sett_yarns(warp.sett), ground.repeat().x), unit(sett_yarns(weft.sett), ground.repeat().y)));
    const float2 pitch = grid.pitch;
    const material_weave_figure motif = with<&material_weave_figure::extent>(figure, Lattice_repeat::fitted(held.period, figure.extent, float2(1.0F)).pitch);

    const float2 squash = 1.0F - float2(warp.compression, weft.compression);
    const float2 thickness(warp.yarn.diameter, weft.yarn.diameter);
    const float2 pressed = thickness * metal::sqrt(squash);
    const float2 crimps = float2(warp.crimp, weft.crimp) / metal::max(warp.crimp + weft.crimp, FLT_MIN);
    const float2 bending = 0.5F * (pressed.x + pressed.y) * crimps;
    const auto stray = [&](const uint axis) { return distortion / noise_deviation * gradient_noise(branch(seed, axis))(held.stock.point.xy / distortion_reach).value; };
    const float2 strayed = distortion * distortion_reach > 0.0F ? float2(stray(1U), stray(2U)) : float2(0.0F);
    const auto dyed = [&](const uint side, const float2 ends) {
        const material_yarns& system = side == 0U ? warp : weft;
        return sett_mean(system.sett, float3(system.yarn.color), dyes, back && side == 0U ? -ends.yx : ends);
    };

    const auto near = [&](const float2 straight, const float pixel) {
        const float2 point = straight + strayed;
        const float2 first = metal::floor(point / pitch - 0.5F);
        const auto over = [&](const float2 cell) {
            const float2 place = back ? float2(-1.0F - cell.x, cell.y) : cell;
            return (drawn && motif.share((place + 0.5F) * pitch) > 0.5F ? pattern(place) : ground(place)) != back ? 1.0F : -1.0F;
        };
        const auto laid = [&](const uint index) {
            const uint side = index >> 1U;
            const material_yarns& system = side == 0U ? warp : weft;
            const auto turned = [&](const float2 value) { return side == 0U ? value.yx : value; };
            const float2 place = turned(point);
            const float2 step = turned(pitch);
            const float number = turned(first).y + float(index & 1U);
            const float sign = side == 0U ? 1.0F : -1.0F;
            const Weave_bend bend = weave_bend(place.x, step.x, rise > 0.0F || system.bloom > 0.0F, [&](const float cell) { return sign * over(turned(float2(cell, number))); });
            const float above = 0.5F + 0.5F * bend.level;
            const float part = 1.0F / (1.0F + metal::abs(bend.arch));
            const float open = 1.0F + system.bloom * (1.0F - part);
            const float tight = 1.0F - system.squeeze * (1.0F - above);
            const float raise = rise * system.yarn.diameter;
            return yarn_section(system.yarn,
                {.along = place.x,
                    .offset = float2(0.0F, -sign * (place.y - (number + 0.5F) * step.y)),
                    .heading = turned(float2(1.0F, 0.0F)),
                    .lift = bending[side] * bend.level + raise * bend.arch,
                    .climb = bending[side] * bend.slope + raise * bend.arch_slope,
                    .flatness = squash[side],
                    .radius = 0.5F * system.yarn.diameter * open * tight,
                    .crest = above * above,
                    .key = grid.key(turned(float2(0.0F, number)), seed, side).x,
                    .widening = system.bloom * part * part * metal::sign(bend.arch) * bend.arch_slope / open + 0.5F * system.squeeze * bend.slope / tight},
                pixel);
        };
        const metal::array<Yarn_section, 4> sections{{laid(0U), laid(1U), laid(2U), laid(3U)}};
        return yarn_layered(sections, [&](const uint index) {
            const uint side = index >> 1U;
            const float number = first[side] + float(index & 1U);
            const material_yarn& yarn = side == 0U ? warp.yarn : weft.yarn;
            const Cloth_sample lit = yarn_shaded(yarn, sections[index], dyed(side, number + float2(0.0F, 1.0F)), pixel);
            return side == 0U ? Crossed_sample{lit, {}} : Crossed_sample{{}, lit};
        });
    };
    const auto far = [&](const float width) {
        const float2 point = held.stock.point.xy + strayed;
        const auto patterned = [&] {
            return metal::mix(ground.interlacing(), pattern.interlacing(), motif.inside(point, width));
        };
        const float3 laced = drawn ? patterned() : ground.interlacing();
        const float2 tops = back ? float2(1.0F - laced.x, laced.x) : float2(laced.x, 1.0F - laced.x);
        const float2 floats = tops / metal::max(0.5F * laced.yz, 1.0F / float(material_float_yarns));
        const float2 arch = 2.0F / 3.0F * metal::max(floats - 1.0F, 0.0F);
        const float2 plain = thickness * metal::rsqrt(squash) / pitch;
        const float2 upper = plain * (1.0F + float2(warp.bloom, weft.bloom) * arch / (1.0F + arch));
        const float2 lower = metal::min(plain * (1.0F - float2(warp.squeeze, weft.squeeze)), 1.0F);
        const float2 shown = tops * metal::min(upper, 1.0F);
        const float2 hidden = shown * metal::saturate((upper.yx - 1.0F) * crimps.yx);
        const float2 areas = shown - hidden + hidden.yx + tops.yx * (1.0F - metal::min(upper.yx, 1.0F)) * lower;
        const auto mean = [&](const uint side) {
            const material_yarns& system = side == 0U ? warp : weft;
            const float2 step = side == 0U ? pitch.yx : pitch;
            const float2 place = side == 0U ? point.yx : point;
            const float count = width / step.y;
            const float streak = gradient_noise(branch(seed, side + 3U))(float2(place.y / (2.0F * width), place.x / (system.yarn.drift * system.yarn.reach + width))).value / noise_deviation;
            const float3 color = dyed(side, place.y / step.y + 0.5F * count * float2(-1.0F, 1.0F)) * metal::exp(system.yarn.shade * streak * metal::rsqrt(count));
            return yarn_averaged(system.yarn, color, side == 0U ? float2(0.0F, 1.0F) : float2(1.0F, 0.0F), M_PI_F * bending[side] / step.x * metal::sqrt(0.5F * laced[side + 1U]), system.compression)
                   * areas[side];
        };
        return Crossed_sample{mean(0U), mean(1U)};
    };
    return hairs(cloth_sampled<3U>(held.stock, metal::min(pitch.x, pitch.y), near, far).over(held, 0.5F * (pressed.x + pressed.y)));
}

#endif
