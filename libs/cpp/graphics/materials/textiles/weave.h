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
            const Cloth_sample lit = yarn_shaded(system.yarn, sections[index], sett_mean(system, palette, seen, seen + 1.0F), pixel);
            return index < 2U ? Crossed_sample{lit, {}} : Crossed_sample{{}, lit};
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
        return Crossed_sample{mean(0U), mean(1U)};
    };
    return hairs(cloth_sampled<3U>(held.stock, metal::min(pitch.x, pitch.y), near, far).over(held, 0.5F * (pressed.x + pressed.y)));
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_weave material_weave_hessian = {
    .warp = {.yarn = material_yarn_jute, .pitch = 0.00156F, .crimp = 0.5F, .compression = 0.3F},
    .weft = {.yarn = material_yarn_jute, .pitch = 0.00143F, .crimp = 0.5F, .compression = 0.3F},
    .ground = {.crossings = {0x9U}, .ends = 2U, .picks = 2U},
    .hairs = material_hairs_jute,
    .distortion = 0.0002F,
    .distortion_reach = 0.02F,
    .seed = 1U
};

PRESET material_weave material_weave_linen = {
    .warp = {.yarn = material_yarn_linen, .pitch = 0.00055F, .crimp = 0.5F, .compression = 0.3F},
    .weft = {.yarn = material_yarn_linen, .pitch = 0.00073F, .crimp = 0.5F, .compression = 0.3F},
    .ground = {.crossings = {0x9U}, .ends = 2U, .picks = 2U},
    .hairs = material_hairs_cotton,
    .distortion = 0.00012F,
    .distortion_reach = 0.02F,
    .seed = 1U
};

PRESET material_weave material_weave_canvas = {
    .warp = {.yarn = {.color = {0.56F, 0.5F, 0.4F, 1.0F}, .fiber = material_fiber_cotton, .diameter = 0.00035F, .plies = 2U, .ply_twist = -380.0F, .reach = 0.012F, .shade = 0.05F, .wander = 0.06F, .twist = 560.0F, .unevenness = 0.1F, .looseness = 0.22F}, .pitch = 0.000435F, .crimp = 0.5F, .compression = 0.3F},
    .weft = {.yarn = {.color = {0.56F, 0.5F, 0.4F, 1.0F}, .fiber = material_fiber_cotton, .diameter = 0.00041F, .plies = 3U, .ply_twist = -380.0F, .reach = 0.012F, .shade = 0.05F, .wander = 0.06F, .twist = 560.0F, .unevenness = 0.1F, .looseness = 0.22F}, .pitch = 0.000556F, .crimp = 0.5F, .compression = 0.3F},
    .ground = {.crossings = {0x9U}, .ends = 2U, .picks = 2U},
    .hairs = material_hairs_cotton,
    .distortion = 0.0001F,
    .distortion_reach = 0.02F,
    .seed = 1U
};

PRESET material_weave material_weave_poplin = {
    .warp = {.yarn = {.color = {0.8F, 0.82F, 0.85F, 1.0F}, .fiber = material_fiber_cotton, .diameter = 0.00013F, .reach = 0.012F, .shade = 0.02F, .wander = 0.06F, .twist = 1100.0F, .unevenness = 0.07F, .looseness = 0.12F}, .pitch = 0.00018F, .crimp = 0.77F, .compression = 0.3F},
    .weft = {.yarn = {.color = {0.8F, 0.82F, 0.85F, 1.0F}, .fiber = material_fiber_cotton, .diameter = 0.00013F, .reach = 0.012F, .shade = 0.02F, .wander = 0.06F, .twist = 1100.0F, .unevenness = 0.07F, .looseness = 0.12F}, .pitch = 0.00023F, .crimp = 0.23F, .compression = 0.3F},
    .ground = {.crossings = {0x9U}, .ends = 2U, .picks = 2U},
    .seed = 1U
};

PRESET material_weave material_weave_organza = {
    .warp = {.yarn = {.color = {0.85F, 0.82F, 0.76F, 1.0F}, .fiber = material_fiber_polyester, .diameter = 0.00007F, .reach = 0.012F, .shade = 0.03F, .wander = 0.06F, .twist = 900.0F, .unevenness = 0.04F}, .pitch = 0.00025F, .crimp = 0.5F, .compression = 0.1F},
    .weft = {.yarn = {.color = {0.85F, 0.82F, 0.76F, 1.0F}, .fiber = material_fiber_polyester, .diameter = 0.00007F, .reach = 0.012F, .shade = 0.03F, .wander = 0.06F, .twist = 900.0F, .unevenness = 0.04F}, .pitch = 0.00028F, .crimp = 0.5F, .compression = 0.1F},
    .ground = {.crossings = {0x9U}, .ends = 2U, .picks = 2U},
    .distortion = 0.0001F,
    .distortion_reach = 0.02F,
    .seed = 1U
};

PRESET material_weave material_weave_denim = {
    .warp = {.yarn = {.color = {0.019F, 0.027F, 0.047F, 1.0F}, .blend = {0.045F, 0.062F, 0.1F, 0.1F}, .core = {0.44F, 0.45F, 0.43F, 0.03F}, .fiber = material_fiber_cotton, .diameter = 0.00041F, .reach = 0.018F, .shade = 0.1F, .wander = 0.06F, .twist = 477.0F, .unevenness = 0.13F, .slubs = 3.0F, .looseness = 0.3F, .slub_length = 0.03F, .slub_swell = 0.25F}, .pitch = 0.000368F, .crimp = 0.66F, .compression = 0.4F, .squeeze = 0.1F, .bloom = 0.35F},
    .weft = {.yarn = {.color = {0.44F, 0.44F, 0.41F, 1.0F}, .fiber = material_fiber_cotton, .diameter = 0.00041F, .reach = 0.012F, .shade = 0.05F, .wander = 0.06F, .twist = 433.0F, .unevenness = 0.18F, .looseness = 0.3F}, .pitch = 0.000508F, .crimp = 0.34F, .compression = 0.35F},
    .ground = {.crossings = {0xBDE7U}, .ends = 4U, .picks = 4U},
    .hairs = material_hairs_cotton,
    .rise = 0.04F,
    .distortion = 0.0001F,
    .distortion_reach = 0.02F,
    .seed = 1U
};

PRESET material_weave material_weave_denim_back = {
    .warp = {.yarn = {.color = {0.019F, 0.027F, 0.047F, 1.0F}, .blend = {0.045F, 0.062F, 0.1F, 0.1F}, .core = {0.44F, 0.45F, 0.43F, 0.03F}, .fiber = material_fiber_cotton, .diameter = 0.00041F, .reach = 0.018F, .shade = 0.1F, .wander = 0.06F, .twist = 477.0F, .unevenness = 0.13F, .slubs = 3.0F, .looseness = 0.3F, .slub_length = 0.03F, .slub_swell = 0.25F}, .pitch = 0.000368F, .crimp = 0.66F, .compression = 0.4F, .squeeze = 0.1F, .bloom = 0.35F},
    .weft = {.yarn = {.color = {0.44F, 0.44F, 0.41F, 1.0F}, .fiber = material_fiber_cotton, .diameter = 0.00041F, .reach = 0.012F, .shade = 0.05F, .wander = 0.06F, .twist = 433.0F, .unevenness = 0.18F, .looseness = 0.3F}, .pitch = 0.000508F, .crimp = 0.34F, .compression = 0.35F},
    .ground = {.crossings = {0xBDE7U}, .ends = 4U, .picks = 4U},
    .hairs = material_hairs_cotton,
    .rise = 0.04F,
    .distortion = 0.0001F,
    .distortion_reach = 0.02F,
    .reverse = 1U,
    .seed = 1U
};

PRESET material_weave material_weave_denim_washed = {
    .warp = {.yarn = {.color = {0.019F, 0.027F, 0.047F, 1.0F}, .blend = {0.045F, 0.062F, 0.1F, 0.1F}, .core = {0.44F, 0.45F, 0.43F, 0.5F}, .fiber = material_fiber_cotton, .diameter = 0.00041F, .reach = 0.018F, .shade = 0.1F, .wander = 0.06F, .twist = 477.0F, .unevenness = 0.13F, .slubs = 3.0F, .looseness = 0.3F, .slub_length = 0.03F, .slub_swell = 0.25F}, .pitch = 0.000368F, .crimp = 0.66F, .compression = 0.4F, .squeeze = 0.1F, .bloom = 0.35F},
    .weft = {.yarn = {.color = {0.44F, 0.44F, 0.41F, 1.0F}, .fiber = material_fiber_cotton, .diameter = 0.00041F, .reach = 0.012F, .shade = 0.05F, .wander = 0.06F, .twist = 433.0F, .unevenness = 0.18F, .looseness = 0.3F}, .pitch = 0.000508F, .crimp = 0.34F, .compression = 0.35F},
    .ground = {.crossings = {0xBDE7U}, .ends = 4U, .picks = 4U},
    .hairs = material_hairs_cotton,
    .rise = 0.04F,
    .distortion = 0.0001F,
    .distortion_reach = 0.02F,
    .seed = 1U
};

PRESET material_weave material_weave_herringbone = {
    .warp = {.yarn = {.color = {0.15F, 0.155F, 0.165F, 1.0F}, .blend = {0.33F, 0.31F, 0.28F, 0.3F}, .fiber = material_fiber_wool, .diameter = 0.00066F, .plies = 2U, .ply_twist = -140.0F, .reach = 0.012F, .shade = 0.05F, .wander = 0.06F, .twist = 210.0F, .unevenness = 0.12F, .looseness = 0.65F}, .pitch = 0.00076F, .crimp = 0.5F, .compression = 0.35F},
    .weft = {.yarn = {.color = {0.32F, 0.275F, 0.215F, 1.0F}, .blend = {0.16F, 0.18F, 0.2F, 0.25F}, .fiber = material_fiber_wool, .diameter = 0.00066F, .plies = 2U, .ply_twist = -140.0F, .reach = 0.012F, .shade = 0.05F, .wander = 0.06F, .twist = 210.0F, .unevenness = 0.12F, .looseness = 0.65F}, .pitch = 0.0008F, .crimp = 0.5F, .compression = 0.35F},
    .ground = {.crossings = {0x66CCC333U, 0x3CCC6666U, 0x99999933U}, .ends = 24U, .picks = 4U},
    .hairs = material_hairs_wool,
    .seed = 1U
};

PRESET material_weave material_weave_houndstooth = {
    .warp = {.yarn = material_yarn_tweed, .sett = {.dyes = {1U, 2U}, .counts = {4U, 4U}, .runs = 2U}, .pitch = 0.00105F, .crimp = 0.5F, .compression = 0.35F},
    .weft = {.yarn = material_yarn_tweed, .sett = {.dyes = {1U, 2U}, .counts = {4U, 4U}, .runs = 2U}, .pitch = 0.00105F, .crimp = 0.5F, .compression = 0.35F},
    .ground = {.crossings = {0x9C63U}, .ends = 4U, .picks = 4U},
    .hairs = material_hairs_wool,
    .dyes = {{0.62F, 0.59F, 0.52F, 1.0F}, {0.018F, 0.016F, 0.017F, 1.0F}},
    .distortion = 0.0003F,
    .distortion_reach = 0.02F,
    .seed = 1U
};

PRESET material_weave material_weave_royal_stewart = {
    .warp = {.yarn = material_yarn_worsted, .sett = {.dyes = {1U, 2U, 3U, 5U, 3U, 6U, 3U, 4U, 1U, 3U, 1U, 6U}, .counts = {36U, 4U, 6U, 2U, 2U, 2U, 2U, 8U, 4U, 2U, 2U, 2U}, .runs = 12U, .mirrored = 1U}, .pitch = 0.00045F, .crimp = 0.5F, .compression = 0.38F},
    .weft = {.yarn = material_yarn_worsted, .sett = {.dyes = {1U, 2U, 3U, 5U, 3U, 6U, 3U, 4U, 1U, 3U, 1U, 6U}, .counts = {36U, 4U, 6U, 2U, 2U, 2U, 2U, 8U, 4U, 2U, 2U, 2U}, .runs = 12U, .mirrored = 1U}, .pitch = 0.00045F, .crimp = 0.5F, .compression = 0.38F},
    .ground = {.crossings = {0x9C63U}, .ends = 4U, .picks = 4U},
    .hairs = material_hairs_wool,
    .dyes = {{0.3F, 0.012F, 0.015F, 1.0F}, {0.01F, 0.016F, 0.075F, 1.0F}, {0.012F, 0.011F, 0.012F, 1.0F}, {0.01F, 0.075F, 0.028F, 1.0F}, {0.62F, 0.4F, 0.03F, 1.0F}, {0.62F, 0.6F, 0.55F, 1.0F}},
    .seed = 1U
};

PRESET material_weave material_weave_black_watch = {
    .warp = {.yarn = material_yarn_worsted, .sett = {.dyes = {1U, 2U, 1U, 2U, 1U, 2U, 3U, 2U, 3U, 2U, 1U, 2U, 1U}, .counts = {24U, 4U, 4U, 4U, 4U, 20U, 24U, 6U, 24U, 20U, 22U, 4U, 4U}, .runs = 13U, .mirrored = 1U}, .pitch = 0.00045F, .crimp = 0.5F, .compression = 0.38F},
    .weft = {.yarn = material_yarn_worsted, .sett = {.dyes = {1U, 2U, 1U, 2U, 1U, 2U, 3U, 2U, 3U, 2U, 1U, 2U, 1U}, .counts = {24U, 4U, 4U, 4U, 4U, 20U, 24U, 6U, 24U, 20U, 22U, 4U, 4U}, .runs = 13U, .mirrored = 1U}, .pitch = 0.00045F, .crimp = 0.5F, .compression = 0.38F},
    .ground = {.crossings = {0x9C63U}, .ends = 4U, .picks = 4U},
    .hairs = material_hairs_wool,
    .dyes = {{0.008F, 0.018F, 0.055F, 1.0F}, {0.01F, 0.009F, 0.01F, 1.0F}, {0.008F, 0.05F, 0.026F, 1.0F}},
    .seed = 1U
};

PRESET material_weave material_weave_satin = {
    .warp = {.yarn = {.color = {0.55F, 0.42F, 0.3F, 1.0F}, .fiber = material_fiber_silk, .diameter = 0.00008F, .reach = 0.03F, .shade = 0.03F, .wander = 0.03F, .twist = 40.0F, .unevenness = 0.05F}, .pitch = 0.000074F, .crimp = 0.2F, .compression = 0.5F, .bloom = 0.2F},
    .weft = {.yarn = {.color = {0.55F, 0.42F, 0.3F, 1.0F}, .fiber = material_fiber_silk, .diameter = 0.00021F, .reach = 0.03F, .shade = 0.03F, .wander = 0.03F, .twist = 40.0F, .unevenness = 0.05F}, .pitch = 0.000222F, .crimp = 0.8F, .compression = 0.4F},
    .ground = {.crossings = {0xFDBFF7FEU, 0xDFFB7FEFU}, .ends = 8U, .picks = 8U},
    .seed = 1U
};

PRESET material_weave material_weave_damask = {
    .warp = {.yarn = {.color = {0.34F, 0.005F, 0.02F, 1.0F}, .fiber = material_fiber_silk, .diameter = 0.00012F, .reach = 0.03F, .shade = 0.03F, .wander = 0.03F, .twist = 40.0F, .unevenness = 0.05F}, .pitch = 0.000128F, .crimp = 0.25F, .compression = 0.5F, .bloom = 0.2F},
    .weft = {.yarn = {.color = {0.34F, 0.005F, 0.02F, 1.0F}, .fiber = material_fiber_silk, .diameter = 0.00022F, .reach = 0.03F, .shade = 0.03F, .wander = 0.03F, .twist = 40.0F, .unevenness = 0.05F}, .pitch = 0.000279F, .crimp = 0.75F, .compression = 0.4F, .bloom = 0.2F},
    .ground = {.crossings = {0xFDBFF7FEU, 0xDFFB7FEFU}, .ends = 8U, .picks = 8U},
    .pattern = {.crossings = {0x2400801U, 0x20048010U}, .ends = 8U, .picks = 8U},
    .figure = {.rows = {0xE0000FF0U, 0x70000FF0U, 0x3C0007F8U, 0xE0001FCU, 0x78001FFU, 0x1C003FFU, 0xE003FFU, 0x7003FFU, 0x3801FFU, 0x1C00E7U, 0xE0007U, 0xF0003U, 0x70000U, 0x78000U, 0x40038000U, 0xE003C000U, 0xF003C000U, 0xF001C000U, 0xF8E1E000U, 0xFBF0E000U, 0xFFE8F000U, 0xFFDC7000U, 0xFFBC3800U, 0xFF7C1C00U, 0xFEF80E00U, 0x1DF80700U, 0x3F00380U, 0xE3FC01E0U, 0xE3FF0070U, 0xD9FF803CU, 0xB9FFC00EU, 0x79FF8007U}, .extent = {0.045F, 0.06F}},
    .rise = 0.06F,
    .seed = 1U
};

PRESET material_weave material_weave_brocade = {
    .warp = {.yarn = {.color = {0.02F, 0.045F, 0.1F, 1.0F}, .fiber = material_fiber_silk, .diameter = 0.00012F, .reach = 0.03F, .shade = 0.03F, .wander = 0.03F, .twist = 40.0F, .unevenness = 0.05F}, .pitch = 0.000167F, .crimp = 0.3F, .compression = 0.4F},
    .weft = {.yarn = {.color = {0.02F, 0.045F, 0.1F, 1.0F}, .fiber = material_fiber_silk, .diameter = 0.00015F, .reach = 0.03F, .shade = 0.03F, .wander = 0.03F, .twist = 40.0F, .unevenness = 0.05F}, .sett = {.dyes = {0U, 1U}, .counts = {1U, 1U}, .runs = 2U}, .pitch = 0.00014F, .crimp = 0.7F, .compression = 0.45F, .bloom = 0.4F},
    .ground = {.crossings = {0xF7AAFE55U, 0xFDAABF55U, 0x7FAAEF55U, 0xDFAAFB55U}, .ends = 8U, .picks = 16U},
    .pattern = {.crossings = {0x8AA0155U, 0x2AA4055U, 0x80AA1055U, 0x20AA0455U}, .ends = 8U, .picks = 16U},
    .figure = {.rows = {0xE0000FF0U, 0x70000FF0U, 0x3C0007F8U, 0xE0001FCU, 0x78001FFU, 0x1C003FFU, 0xE003FFU, 0x7003FFU, 0x3801FFU, 0x1C00E7U, 0xE0007U, 0xF0003U, 0x70000U, 0x78000U, 0x40038000U, 0xE003C000U, 0xF003C000U, 0xF001C000U, 0xF8E1E000U, 0xFBF0E000U, 0xFFE8F000U, 0xFFDC7000U, 0xFFBC3800U, 0xFF7C1C00U, 0xFEF80E00U, 0x1DF80700U, 0x3F00380U, 0xE3FC01E0U, 0xE3FF0070U, 0xD9FF803CU, 0xB9FFC00EU, 0x79FF8007U}, .extent = {0.05F, 0.066F}},
    .dyes = {{0.62F, 0.4F, 0.1F, 1.0F}},
    .rise = 0.1F,
    .seed = 1U
};

PRESET material_weave material_weave_waffle = {
    .warp = {.yarn = material_yarn_cable_cotton, .pitch = 0.0006F, .crimp = 0.5F, .compression = 0.3F},
    .weft = {.yarn = material_yarn_cable_cotton, .pitch = 0.0006F, .crimp = 0.5F, .compression = 0.3F},
    .ground = {.crossings = {0xE0300420U, 0x7AAF57C9U, 0x603C9F5U, 0x0U}, .ends = 10U, .picks = 10U},
    .hairs = material_hairs_cotton,
    .rise = 0.3F,
    .seed = 1U
};

PRESET material_weave material_weave_basket = {
    .warp = {.yarn = {.color = {0.6F, 0.55F, 0.48F, 1.0F}, .fiber = material_fiber_polyester, .diameter = 0.0002F, .reach = 0.012F, .shade = 0.08F, .wander = 0.2F, .twist = 40.0F, .unevenness = 0.12F}, .pitch = 0.00021F, .crimp = 0.5F, .compression = 0.3F},
    .weft = {.yarn = {.color = {0.1F, 0.1F, 0.105F, 1.0F}, .fiber = material_fiber_polyester, .diameter = 0.0002F, .reach = 0.012F, .shade = 0.08F, .wander = 0.2F, .twist = 40.0F, .unevenness = 0.12F}, .pitch = 0.00021F, .crimp = 0.5F, .compression = 0.3F},
    .ground = {.crossings = {0xC0007FFFU, 0xF0001FFFU, 0xFC0007FFU, 0xFF0001FFU, 0xFFC0007FU, 0xFFF0001FU, 0xFFFC0007U, 0x7FFF0001U, 0x1FFFC000U, 0x7FFF000U, 0x1FFFC00U, 0x7FFF00U, 0x1FFFC0U, 0x7FFF0U, 0xFFFE0000U, 0x3FFF8000U, 0xFFFE000U, 0x3FFF800U, 0xFFFE00U, 0x3FFF80U, 0xFFFE0U, 0x3FFF8U, 0x8000FFFEU, 0xE0003FFFU, 0xF8000FFFU, 0xFE0003FFU, 0xFF8000FFU, 0xFFE0003FU, 0xFU}, .ends = 30U, .picks = 30U},
    .hairs = material_hairs_lint,
    .rise = 0.08F,
    .seed = 1U
};
