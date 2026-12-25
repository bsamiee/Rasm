#pragma once

#include "yarn.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_draft_words = 32, material_weave_figure_side = 32, material_sett_runs = 16, material_sett_dyes = 6, material_float_yarns = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_draft {
    uint32_t crossings MEANING("Grid of the repeat from the first warp yarn along the first weft, then the next weft, one bit each, set where the warp passes over")[material_draft_words];
    uint32_t ends PARAMETER(parameter_unit_one, 1, 1024, "Warp yarns in the repeat, the grid holding 1024 crossings");
    uint32_t picks PARAMETER(parameter_unit_one, 1, 1024, "Weft yarns in the repeat");
} material_draft;

typedef struct material_weave_figure {
    uint32_t rows MEANING("Quarter of the drawing, one bit per place, mirrored across both axes")[material_weave_figure_side];
    simd_float2 extent PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Size of the whole mirrored drawing, 0 for none") USUAL(0.02F, 0.6F);
} material_weave_figure;

typedef struct material_sett {
    uint8_t dyes MEANING("Dye of each run of yarns, 0 the yarn's own color")[material_sett_runs];
    uint8_t counts MEANING("Yarns in each run")[material_sett_runs];
    uint32_t runs PARAMETER(parameter_unit_one, 0, 16, "Runs in the order, 0 for one color");
    uint32_t mirrored MEANING("1 where the order turns back at its ends, as a tartan does");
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
    simd_float4 dyes COLOR("Colors the setts name, linear Rec.709")[material_sett_dyes];
    float rise PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Height a long float gains over its cloth, in yarn diameters per yarn it passes") USUAL(0.0F, 0.4F);
    float distortion PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of the grid from straight lines") USUAL(0.0F, 0.001F);
    float distortion_reach PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance over which the grid strays") USUAL(0.01F, 0.2F);
    uint32_t reverse MEANING("1 shows the back");
    uint32_t seed MEANING("Draw of the cloth");
    STAGE
} material_weave;

#ifdef __METAL_VERSION__

struct Weave_bend {
    float level;
    float slope;
    float arch;
    float arch_slope;
    float contact;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DRAWINGS]

static inline auto figure_share(const material_weave_figure figure, const float2 at) -> float {
    const float2 place = (1.0F - metal::abs(2.0F * metal::fract(at / figure.extent) - 1.0F)) * float(material_weave_figure_side);
    const float2 whole = metal::floor(place);
    const float2 local = place - whole - 0.5F;
    const metal::float3x2 weights(0.5F * (0.5F - local) * (0.5F - local), 0.75F - local * local, 0.5F * (0.5F + local) * (0.5F + local));
    return fold(Steps<9U>(), 0.0F, [&](const uint index, const float sum) {
        const uint2 tap(index % 3U, index / 3U);
        const uint2 cell = uint2(metal::clamp(whole + float2(tap) - 1.0F, 0.0F, float(material_weave_figure_side - 1)));
        return sum + weights[int(tap.x)].x * weights[int(tap.y)].y * float(metal::extract_bits(figure.rows[cell.y], cell.x, 1U));
    });
}

static inline auto draft_lifts(const material_draft draft, const float2 cell) -> bool {
    constexpr uint width = uint(sizeof(uint) * CHAR_BIT);
    const float2 repeat(draft.ends, draft.picks);
    const uint2 place = uint2(cell - repeat * metal::floor(cell / repeat));
    const uint index = metal::min(place.y * draft.ends + place.x, material_draft_words * width - 1U);
    return metal::extract_bits(draft.crossings[index / width], index % width, 1U) != 0U;
}

static inline auto draft_share(const material_draft draft) -> float {
    constexpr uint width = uint(sizeof(uint) * CHAR_BIT);
    const uint total = draft.ends * draft.picks;
    const uint lifted = fold(Steps<material_draft_words>((total + width - 1U) / width), 0U, [&](const uint word, const uint sum) {
        return sum + metal::popcount(metal::extract_bits(draft.crossings[word], 0U, metal::min(total - word * width, width)));
    });
    return float(lifted) / float(total);
}

// --- [COLORS]

static inline auto sett_yarns(const material_sett sett) -> uint {
    return fold(Steps<material_sett_runs>(sett.runs), 0U, [&](const uint run, const uint sum) { return sum + sett.counts[run]; }) * (sett.mirrored != 0U ? 2U : 1U);
}

static inline auto sett_mean(const material_yarns system, const metal::array<float3, material_sett_dyes> dyes, const float first, const float last) -> float3 {
    const material_sett sett = system.sett;
    const float3 own = system.yarn.color.rgb;
    const auto ordered = [&] {
        const float period = float(sett_yarns(sett));
        const float2 ends(first, last);
        const float2 turns = metal::floor(ends / period);
        const float2 inside = ends - period * turns;
        const auto summed = [&](const uint run, const float4 held) {
            const float count = float(sett.counts[run]);
            const auto reached = [&](const float start) { return metal::clamp(inside - start, 0.0F, count); };
            const float2 forward = reached(held.w);
            const float2 backward = sett.mirrored != 0U ? reached(period - held.w - count) : float2(0.0F);
            const float whole = (sett.mirrored != 0U ? 2.0F : 1.0F) * count * (turns.y - turns.x);
            const float covered = whole + forward.y - forward.x + backward.y - backward.x;
            const uint dye = sett.dyes[run];
            return float4(held.rgb + covered * (dye == 0U ? own : dyes[dye - 1U]), held.w + count);
        };
        return fold(Steps<material_sett_runs>(sett.runs), float4(0.0F), summed).rgb / (last - first);
    };
    return sett.runs > 0U ? ordered() : own;
}

// --- [PATHS]

template <typename Crossing>
static inline auto weave_bend(const float at, const float pitch, const bool floating, const Crossing crossing) -> Weave_bend {
    const float place = at / pitch - 0.5F;
    const float cell = metal::floor(place);
    const float share = place - cell;
    const float2 sides(crossing(cell), crossing(cell + 1.0F));
    const float level = metal::mix(sides.x, sides.y, 0.5F - 0.5F * metal::cos(M_PI_F * share));
    const float slope = (sides.y - sides.x) * M_PI_2_F * metal::sin(M_PI_F * share) / pitch;
    const float contact = 0.5F + 0.5F * metal::cos(math_tau * share);
    const auto run = [&](const float from, const float way, const float side) {
        return fold(Steps<material_float_yarns - 1>(), float2(1.0F, 1.0F), [&](const uint step, const float2 held) {
            const float same = held.y * float(crossing(from + way * float(step + 1U)) == side);
            return float2(held.x + same, same); }, [](const float2 held) { return held.y > 0.0F; }).x;
    };
    const auto arched = [&]() -> Weave_bend {
        const float2 runs(run(cell, -1.0F, sides.x), run(cell + 1.0F, 1.0F, sides.y));
        const bool whole = sides.x == sides.y;
        const bool near = share < 0.5F;
        const float length = whole ? runs.x + runs.y : near ? runs.x : runs.y;
        const float middle = (whole || near ? runs.x - 0.5F + share : share - 0.5F) / length;
        const float side = near ? sides.x : sides.y;
        const float gain = side * (length - 1.0F);
        return {level, slope, gain * 4.0F * middle * (1.0F - middle), gain * 4.0F * (1.0F - 2.0F * middle) / (length * pitch), contact};
    };
    return floating ? arched() : Weave_bend{level, slope, 0.0F, 0.0F, contact};
}

inline auto material_weave::operator()(const Surface_state held) const -> Surface_state {
    constexpr float settled = 0.6F;
    constexpr float arch_mean = 2.0F / 3.0F;
    const metal::array<material_yarns, 2> systems{{warp, weft}};
    const metal::array<float3, material_sett_dyes> palette{{dyes[0].rgb, dyes[1].rgb, dyes[2].rgb, dyes[3].rgb, dyes[4].rgb, dyes[5].rgb}};
    const auto unit = [](const uint yarns, const uint ends) { return float(yarns == 0U ? ends : yarns % ends == 0U ? yarns : yarns * ends); };
    const Lattice_repeat grid = Lattice_repeat::fitted(held.period, float2(warp.pitch, weft.pitch), float2(unit(sett_yarns(warp.sett), ground.ends), unit(sett_yarns(weft.sett), ground.picks)));
    const float2 pitch = grid.pitch;
    const bool drawn = metal::all(figure.extent > 0.0F);
    const material_weave_figure drawing = [&] {
        material_weave_figure fitted = figure;
        fitted.extent = Lattice_repeat::fitted(held.period, figure.extent, float2(1.0F)).pitch;
        return drawn ? fitted : figure;
    }();
    const float facing = reverse != 0U ? -1.0F : 1.0F;

    const float2 squash = 1.0F - float2(warp.compression, weft.compression);
    const float2 thickness = float2(warp.yarn.diameter, weft.yarn.diameter);
    const float2 pressed = thickness * metal::sqrt(squash);
    const float2 crimps = float2(warp.crimp, weft.crimp) / metal::max(warp.crimp + weft.crimp, FLT_MIN);
    const float2 bending = 0.5F * (pressed.x + pressed.y) * crimps;
    const float2 strayed = distortion > 0.0F ? distortion / noise_deviation * float2(gradient_noise(branch(seed, 1U))(held.stock.point.xy / distortion_reach).value, gradient_noise(branch(seed, 2U))(held.stock.point.xy / distortion_reach).value) : float2(0.0F);
    const auto over = [&](const float2 cell) {
        const bool inside = drawn && figure_share(drawing, (cell + 0.5F) * pitch) > 0.5F;
        return draft_lifts(inside ? pattern : ground, cell) ? facing : -facing;
    };

    const auto near = [&](const float2 straight, const float pixel) {
        const float2 point = straight + strayed;
        const float2 first = metal::floor(point / pitch - 0.5F);
        const auto laid = [&](const uint index) {
            const uint side = index >> 1U;
            const auto turned = [&](const float2 value) { return side == 0U ? value.yx : value; };
            const material_yarns system = systems[side];
            const float2 place = turned(point);
            const float2 step = turned(pitch);
            const float number = turned(first).y + float(index & 1U);
            const float sign = side == 0U ? 1.0F : -1.0F;
            const auto bend = weave_bend(place.x, step.x, rise > 0.0F || system.bloom > 0.0F, [&](const float cell) { return sign * over(turned(float2(cell, number))); });
            const float above = 0.5F + 0.5F * bend.level;
            const float swell = metal::abs(bend.arch) / (1.0F + metal::abs(bend.arch));
            const float raise = rise * system.yarn.diameter;
            const float width = 0.5F * system.yarn.diameter * (1.0F + system.bloom * swell) * (1.0F - system.squeeze * (1.0F - above));
            return yarn_section(system.yarn, {place.x, float2(0.0F, -sign * (place.y - (number + 0.5F) * step.y)), turned(float2(1.0F, 0.0F)), bending[side] * bend.level + raise * bend.arch, bending[side] * bend.slope + raise * bend.arch_slope, 1.0F - system.compression * metal::mix(settled, 1.0F, bend.contact), width, above * above, grid.key(turned(float2(0.0F, number)), seed, side).x}, pixel);
        };
        const metal::array<Yarn_section, 4> sections{{laid(0U), laid(1U), laid(2U), laid(3U)}};
        return yarn_layered(sections, [&](const uint index) {
            const material_yarns system = systems[index >> 1U];
            const float number = (index < 2U ? first.x : first.y) + float(index & 1U);
            const float seen = reverse != 0U && index < 2U ? -1.0F - number : number;
            return yarn_shaded(system.yarn, sections[index], sett_mean(system, palette, seen, seen + 1.0F), pixel);
        });
    };
    const auto far = [&](const float width) {
        const float2 point = held.stock.point.xy + strayed;
        const auto patterned = [&] {
            const float cell = 0.5F * metal::min(drawing.extent.x, drawing.extent.y) / float(material_weave_figure_side);
            return metal::mix(draft_share(ground), draft_share(pattern), metal::smoothstep(-0.5F, 0.5F, (figure_share(drawing, point) - 0.5F) / metal::max(width / cell, 1.0F)));
        };
        const float lifted = drawn ? patterned() : draft_share(ground);
        const float share = reverse != 0U ? 1.0F - lifted : lifted;
        const float2 tops(share, 1.0F - share);
        const float2 arch = arch_mean * (tops / metal::max(metal::min(tops.x, tops.y), 1.0F / float(material_float_yarns)) - 1.0F);
        const float2 plain = thickness * metal::rsqrt(squash) / pitch;
        const float2 upper = plain * (1.0F + float2(warp.bloom, weft.bloom) * arch / (1.0F + arch));
        const float2 lower = metal::min(plain * (1.0F - float2(warp.squeeze, weft.squeeze)), 1.0F);
        const float2 shown = tops * metal::min(upper, 1.0F);
        const float2 hidden = shown * metal::saturate((upper.yx - 1.0F) * crimps.yx);
        const float2 areas = shown - hidden + hidden.yx + tops.yx * (1.0F - metal::min(upper.yx, 1.0F)) * lower;
        const auto mean = [&](const uint side) {
            const material_yarns system = systems[side];
            const float2 step = side == 0U ? pitch.yx : pitch;
            const float2 place = side == 0U ? point.yx : point;
            const float count = width / step.y;
            const float streak = gradient_noise(branch(seed, side + 3U))(float2(place.y / (2.0F * width), place.x / (10.0F * system.yarn.reach + width))).value / noise_deviation;
            const float3 color = sett_mean(system, palette, place.y / step.y - 0.5F * count, place.y / step.y + 0.5F * count) * metal::exp(system.yarn.shade * streak * metal::rsqrt(count));
            const float climb = M_PI_F * M_SQRT1_2_F * bending[side] / step.x;
            const auto along = [&](const float way) { return yarn_averaged(system.yarn, color, side == 0U ? float2(0.0F, 1.0F) : float2(1.0F, 0.0F), way * climb, system.compression); };
            return (along(1.0F) + along(-1.0F)) * (0.5F * areas[side]);
        };
        return mean(0U) + mean(1U);
    };
    return hairs(cloth_sampled<3U>(held.stock, metal::min(pitch.x, pitch.y), near, far).over(held, 0.5F * (pressed.x + pressed.y)));
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

