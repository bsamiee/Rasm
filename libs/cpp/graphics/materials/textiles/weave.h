#pragma once

#include "yarn.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_shafts = 16, material_draft_yarns = 32, material_figure_side = 32, material_sett_runs = 16, material_sett_dyes = 6 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_draft {
    uint16_t ties MEANING("Shafts each treadle lifts, one bit per shaft, so their warp passes over the weft")[material_shafts];
    uint8_t threading MEANING("Shaft each warp yarn of the repeat runs through")[material_draft_yarns];
    uint8_t treadling MEANING("Treadle pressed for each weft yarn of the repeat")[material_draft_yarns];
    uint32_t ends PARAMETER(parameter_unit_one, 1, 32, "Warp yarns in the repeat");
    uint32_t picks PARAMETER(parameter_unit_one, 1, 32, "Weft yarns in the repeat");
    uint32_t figure_ties PARAMETER(parameter_unit_one, 0, 15, "Treadles after which the ties of the figure begin, 0 for a cloth without one");
    uint32_t figure MEANING("Quarter of the figure, one bit per place, mirrored across both axes")[material_figure_side];
    simd_float2 figure_extent PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Size of the whole mirrored figure") USUAL(0.02F, 0.6F);
} material_draft;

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
    float compression PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Thickness a yarn loses where another crosses it") USUAL(0.1F, 0.6F);
    float squeeze PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Width a yarn loses where it dives between its neighbors") USUAL(0.1F, 0.4F);
    float bloom PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Width a yarn gains in the middle of a float") USUAL(0.0F, 0.6F);
} material_yarns;

typedef struct material_weave {
    material_yarns warp MEANING("Yarns along y");
    material_yarns weft MEANING("Yarns along x");
    material_draft draft;
    material_hairs hairs;
    simd_float4 dyes MEANING("Colors the setts name, linear Rec.709")[material_sett_dyes];
    float rise PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Height a long float gains over its cloth, in yarn diameters per yarn it passes") USUAL(0.0F, 0.4F);
    float distortion PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of the grid from straight lines") USUAL(0.0F, 0.001F);
    float distortion_reach PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance over which the grid strays") USUAL(0.01F, 0.2F);
    uint32_t reverse MEANING("1 shows the back");
    uint32_t seed MEANING("Draw of the cloth");
    STAGE
} material_weave;

#ifdef __METAL_VERSION__

// --- [INTERLACING] ---------------------------------------------------------------------

struct Weave_draft {
    material_draft draft;
    float2 pitch;
    bool reverse;

    auto figured(const float2 at) const -> float {
        const float2 turn = metal::fract(at / draft.figure_extent);
        const float2 place = (1.0F - metal::abs(2.0F * turn - 1.0F)) * float(material_figure_side) - 0.5F;
        const float2 whole = metal::floor(place);
        const float2 share = place - whole;
        const auto bit = [&](const float2 corner) {
            const uint2 cell = uint2(metal::clamp(whole + corner, 0.0F, float(material_figure_side - 1)));
            return float(metal::extract_bits(draft.figure[cell.y], cell.x, 1U));
        };
        const float2 rows = metal::mix(float2(bit(float2(0.0F)), bit(float2(0.0F, 1.0F))), float2(bit(float2(1.0F, 0.0F)), bit(float2(1.0F))), share.x);
        return metal::mix(rows.x, rows.y, share.y);
    }

    auto crossing(const float2 cell) const -> float {
        const uint end = uint(cell.x - float(draft.ends) * metal::floor(cell.x / float(draft.ends)));
        const uint pick = uint(cell.y - float(draft.picks) * metal::floor(cell.y / float(draft.picks)));
        const uint figure = draft.figure_ties > 0U && figured((cell + 0.5F) * pitch) > 0.5F ? draft.figure_ties : 0U;
        const bool lifted = ((uint(draft.ties[draft.treadling[pick] + figure]) >> draft.threading[end]) & 1U) != 0U;
        return lifted != reverse ? 1.0F : -1.0F;
    }

    auto shafts() const -> metal::array<ushort, 6> {
        return fold(0U, draft.ends, 1U, metal::array<ushort, 6>{}, [&](const uint end, metal::array<ushort, 6> planes) {
            fold(0U, uint(planes.size()), 1U, ushort(1U << draft.threading[end]), [&](const uint plane, const ushort carry) {
                const ushort next = planes[plane] & carry;
                planes[plane] ^= carry;
                return next;
            });
            return planes;
        });
    }

    auto warp_share(const metal::array<ushort, 6> planes, const uint figure) const -> float {
        const uint lifted = fold(0U, draft.picks, 1U, 0U, [&](const uint pick, const uint held) {
            const ushort tie = draft.ties[draft.treadling[pick] + figure];
            return fold(0U, uint(planes.size()), 1U, held, [&](const uint plane, const uint count) { return count + (uint(metal::popcount(ushort(planes[plane] & tie))) << plane); });
        });
        const float share = float(lifted) / float(draft.ends * draft.picks);
        return reverse ? 1.0F - share : share;
    }

    auto warp_share(const float2 at, const float width) const -> float {
        const auto planes = shafts();
        const float ground = warp_share(planes, 0U);
        const auto drawn = [&] {
            const float cell = 0.5F * metal::min(draft.figure_extent.x, draft.figure_extent.y) / float(material_figure_side);
            const float blend = metal::max(width / cell, 1.0F);
            return metal::mix(ground, warp_share(planes, draft.figure_ties), metal::smoothstep(-0.5F, 0.5F, (figured(at) - 0.5F) / blend));
        };
        return draft.figure_ties > 0U ? drawn() : ground;
    }
};

struct Weave_bend {
    float level;
    float slope;
    float arch;
    float arch_slope;
    float contact;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COLORS]

static inline auto sett_mean(const material_yarns system, const metal::array<float3, material_sett_dyes> dyes, const float first, const float last) -> float3 {
    const material_sett sett = system.sett;
    const float3 own = system.yarn.fiber.color.rgb;
    const auto ordered = [&] {
        const float total = float(fold(0U, sett.runs, 1U, 0U, [&](const uint run, const uint sum) { return sum + sett.counts[run]; }));
        const float period = sett.mirrored != 0U ? 2.0F * total : total;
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
        return fold(0U, sett.runs, 1U, float4(0.0F), summed).rgb / (last - first);
    };
    return sett.runs > 0U ? ordered() : own;
}

// --- [PATHS]

template <typename Crossing>
static inline auto weave_bend(const float at, const float pitch, const uint reach, const Crossing crossing) -> Weave_bend {
    const float place = at / pitch - 0.5F;
    const float cell = metal::floor(place);
    const float share = place - cell;
    const float2 sides(crossing(cell), crossing(cell + 1.0F));
    const float level = metal::mix(sides.x, sides.y, 0.5F - 0.5F * metal::cos(M_PI_F * share));
    const float slope = (sides.y - sides.x) * M_PI_2_F * metal::sin(M_PI_F * share) / pitch;
    const float contact = 0.5F + 0.5F * metal::cos(math_tau * share);
    const auto run = [&](const float from, const float way, const float side) {
        return fold(1U, reach, 1U, float2(1.0F, 1.0F), [&](const uint step, const float2 held) {
            const float same = held.y * float(crossing(from + way * float(step)) == side);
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
    return reach > 1U ? arched() : Weave_bend{level, slope, 0.0F, 0.0F, contact};
}

inline auto material_weave::operator()(const Surface_state held) const -> Surface_state {
    constexpr float resolved = 0.4F;
    constexpr uint finest = 3U;
    constexpr uint longest = 8U;
    constexpr float contact_mean = 0.8F;
    const Surface_location at = held.stock;
    const auto ordered = [](const material_sett sett, const uint draft_yarns) {
        const uint yarns = fold(0U, sett.runs, 1U, 0U, [&](const uint run, const uint sum) { return sum + sett.counts[run]; }) * (sett.mirrored != 0U ? 2U : 1U);
        return float(yarns == 0U ? draft_yarns : yarns % draft_yarns == 0U ? yarns : yarns * draft_yarns);
    };
    const float2 counts(repeats_in(held.period.x, warp.pitch, ordered(warp.sett, draft.ends)), repeats_in(held.period.y, weft.pitch, ordered(weft.sett, draft.picks)));
    const float2 pitch(fitted_pitch(held.period.x, warp.pitch, counts.x), fitted_pitch(held.period.y, weft.pitch, counts.y));
    material_draft figured = draft;
    figured.figure_extent = float2(fitted_pitch(held.period.x, draft.figure_extent.x, repeats_in(held.period.x, draft.figure_extent.x, 1.0F)), fitted_pitch(held.period.y, draft.figure_extent.y, repeats_in(held.period.y, draft.figure_extent.y, 1.0F)));
    const Weave_draft interlacing{figured, pitch, reverse != 0U};
    const metal::array<float3, material_sett_dyes> palette{{dyes[0].rgb, dyes[1].rgb, dyes[2].rgb, dyes[3].rgb, dyes[4].rgb, dyes[5].rgb}};
    const float width = at.footprint();
    const float narrow = metal::min(pitch.x, pitch.y);
    const uint side = uint(metal::clamp(metal::ceil(width / (resolved * narrow)), 1.0F, float(finest)));
    const float pixel = width / float(side);
    const float distance = metal::smoothstep(0.75F, 1.0F, width / (resolved * narrow * float(finest)));

    const float2 thickness = float2(warp.yarn.diameter, weft.yarn.diameter);
    const float2 pressed = thickness * metal::sqrt(1.0F - float2(warp.compression, weft.compression));
    const float gap = 0.5F * (pressed.x + pressed.y);
    const float2 bending = gap * float2(warp.crimp, weft.crimp) / metal::max(warp.crimp + weft.crimp, FLT_MIN);
    const auto strayed = [&] {
        const auto noise = [&](const uint lane) { return gradient_noise(at.point.xy / distortion_reach, branch(seed, lane)); };
        return distortion > 0.0F ? 2.8F * distortion * float2(noise(1U), noise(2U)) : float2(0.0F);
    };
    const float2 place = at.point.xy + strayed();

    const auto laid = [&](const material_yarns system, const bool upright, const float index, const float2 point) {
        const float along = upright ? point.y : point.x;
        const float offset = upright ? -(point.x - (index + 0.5F) * pitch.x) : point.y - (index + 0.5F) * pitch.y;
        const float sign = upright ? 1.0F : -1.0F;
        const uint reach = rise > 0.0F || system.bloom > 0.0F ? longest : 1U;
        const auto bend = weave_bend(along, upright ? pitch.y : pitch.x, reach, [&](const float cell) { return sign * interlacing.crossing(upright ? float2(index, cell) : float2(cell, index)); });
        const float amplitude = upright ? bending.x : bending.y;
        const float raise = rise * system.yarn.diameter;
        const float press = system.compression * metal::mix(2.0F * contact_mean - 1.0F, 1.0F, bend.contact);
        const float above = 0.5F + 0.5F * bend.level;
        const float spread = (1.0F + system.bloom * metal::abs(bend.arch) / (1.0F + metal::abs(bend.arch))) * (1.0F - system.squeeze * (1.0F - above));
        const Yarn_path path{along, offset, upright ? float2(0.0F, 1.0F) : float2(1.0F, 0.0F), amplitude * bend.level + raise * bend.arch, amplitude * bend.slope + raise * bend.arch_slope, 1.0F - press, spread, pcg(uint3(as_type<uint>(int(repeated_index(index, upright ? counts.x : counts.y))), uint(upright), seed)).x, above * above};
        return yarn_section(system.yarn, path, pixel);
    };
    const auto colored = [&](const material_yarns system, const Yarn_section section, const float index) {
        const float place_in = reverse != 0U && section.path.heading.x == 0.0F ? -1.0F - index : index;
        return yarn_shaded(system.yarn, section, sett_mean(system, palette, place_in, place_in + 1.0F), pixel);
    };
    const auto near = [&](const uint tap, const Cloth_sample sum) {
        const float2 shift = (float2(tap % side, tap / side) + 0.5F) / float(side) - 0.5F;
        const float2 point = place + at.dx.xy * shift.x + at.dy.xy * shift.y;
        const float2 first = metal::floor(point / pitch - 0.5F);
        const metal::array<Yarn_section, 4> sections{{laid(warp, true, first.x, point), laid(warp, true, first.x + 1.0F, point), laid(weft, false, first.y, point), laid(weft, false, first.y + 1.0F, point)}};
        const auto visible = yarn_visible(sections);
        const auto lit = [&](const uint index, const Cloth_sample held_sum) {
            const bool upright = index < 2U;
            const float number = (upright ? first.x : first.y) + float(index & 1U);
            return visible[index] > 0x1p-9F ? held_sum + (upright ? colored(warp, sections[index], number) : colored(weft, sections[index], number)) * visible[index] : held_sum;
        };
        return sum + fold(0U, 4U, 1U, Cloth_sample{}, lit);
    };
    const auto far = [&]() -> Cloth_sample {
        const float share = interlacing.warp_share(place, width);
        const float2 tops(share, 1.0F - share);
        const float2 floats = tops / metal::max(metal::min(tops.x, tops.y), 0.05F);
        const float2 arch = (floats - 1.0F) * (2.0F / 3.0F);
        const float2 squeezed(warp.squeeze, weft.squeeze);
        const float2 plain = thickness * metal::rsqrt(1.0F - contact_mean * float2(warp.compression, weft.compression)) / pitch;
        const float2 over = plain * (1.0F + float2(warp.bloom, weft.bloom) * arch / (1.0F + arch));
        const float2 under = metal::min(plain * (1.0F - squeezed), 1.0F);
        const float2 spilled = metal::saturate((over - 1.0F) * float2(warp.crimp, weft.crimp) / metal::max(warp.crimp + weft.crimp, FLT_MIN));
        const float2 upper = tops * metal::min(over, 1.0F);
        const float2 taken = upper * (1.0F - spilled.yx);
        const float2 areas = taken + tops.yx * (1.0F - metal::min(over.yx, 1.0F)) * under + (upper - taken).yx;
        const auto mean = [&](const material_yarns system, const bool upright) -> Cloth_sample {
            const float own = upright ? pitch.x : pitch.y;
            const float other = upright ? pitch.y : pitch.x;
            const float center = (upright ? place.x : place.y) / own;
            const float count = width / own;
            const float streak = gradient_noise(float2(center / (2.0F * count), (upright ? place.y : place.x) / (10.0F * system.yarn.reach + width)), branch(seed, uint(upright) + 3U));
            const float3 color = sett_mean(system, palette, center - 0.5F * count, center + 0.5F * count) * metal::exp(2.0F * (system.yarn.shade + 0.5F * system.yarn.unevenness) * streak * metal::rsqrt(count));
            const float bent = M_PI_F * 0.5F * (upright ? bending.x : bending.y) / other;
            Cloth_sample level = yarn_averaged(system.yarn, color, upright ? float2(0.0F, 1.0F) : float2(1.0F, 0.0F), bent, system.compression, upright ? areas.x : areas.y);
            level.lateral = float3(0.0F);
            return level;
        };
        return mean(warp, true) + mean(weft, false);
    };
    const Cloth_sample close = distance < 1.0F ? fold(0U, side * side, 1U, Cloth_sample{}, near) * ((1.0F - distance) / float(side * side)) : Cloth_sample{};
    return hairs(clothed(held, distance > 0.0F ? close + far() * distance : close, gap));
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_weave material_weave_hessian = {
    .warp = {.yarn = {.fiber = {.color = {0.5F, 0.31F, 0.14F, 0.1F}, .blend = {0.6F, 0.42F, 0.22F, 0.35F}, .diameter = 0.000035F, .roughness = 0.45F, .ior = 1.55F, .disorder = 0.24F, .mottle = 0.2F, .relief = 0.3F}, .diameter = 0.00106F, .plies = 1U, .ply_twist = 0.0F, .twist = 150.0F, .unevenness = 0.13F, .reach = 0.01F, .slubs = 2.0F, .slub_length = 0.012F, .slub_swell = 0.3F, .shade = 0.07F, .wander = 0.08F}, .pitch = 0.00142F, .crimp = 0.5F, .compression = 0.3F, .squeeze = 0.1F, .bloom = 0.0F},
    .weft = {.yarn = {.fiber = {.color = {0.5F, 0.31F, 0.14F, 0.1F}, .blend = {0.6F, 0.42F, 0.22F, 0.35F}, .diameter = 0.000035F, .roughness = 0.45F, .ior = 1.55F, .disorder = 0.24F, .mottle = 0.2F, .relief = 0.3F}, .diameter = 0.00106F, .plies = 1U, .ply_twist = 0.0F, .twist = 140.0F, .unevenness = 0.13F, .reach = 0.01F, .slubs = 2.0F, .slub_length = 0.012F, .slub_swell = 0.3F, .shade = 0.07F, .wander = 0.08F}, .pitch = 0.00138F, .crimp = 0.5F, .compression = 0.3F, .squeeze = 0.1F, .bloom = 0.0F},
    .draft = {.ties = {1U, 2U}, .threading = {0U, 1U}, .treadling = {0U, 1U}, .ends = 2U, .picks = 2U},
    .hairs = {.strands = {.length = 0.004F, .length_spread = 1.2F, .width = 0.000026F, .width_spread = 0.4F, .depth = 0.000013F, .curvature_spread = 700.0F, .orientation_spread = 3.1416F, .density = 0.035F, .density_spread = 1.0F, .taper = 0.1F, .seed = 9U}, .color = {0.66F, 0.5F, 0.3F, 0.6F}, .lift = 0.0004F, .fuzz = 0.1F, .lie = 0.5F},
    .rise = 0.0F,
    .distortion = 0.0002F,
    .distortion_reach = 0.02F,
    .reverse = 0U,
    .seed = 1U
};

PRESET material_weave material_weave_linen = {
    .warp = {.yarn = {.fiber = {.color = {0.25F, 0.4F, 0.68F, 0.1F}, .diameter = 0.000018F, .roughness = 0.45F, .ior = 1.55F, .disorder = 0.07F, .mottle = 0.07F, .relief = 0.1F}, .diameter = 0.00042F, .plies = 1U, .ply_twist = 0.0F, .twist = 450.0F, .unevenness = 0.13F, .reach = 0.02F, .slubs = 3.0F, .slub_length = 0.02F, .slub_swell = 0.3F, .shade = 0.05F, .wander = 0.06F}, .pitch = 0.00062F, .crimp = 0.5F, .compression = 0.3F, .squeeze = 0.12F, .bloom = 0.0F},
    .weft = {.yarn = {.fiber = {.color = {0.25F, 0.4F, 0.68F, 0.1F}, .diameter = 0.000018F, .roughness = 0.45F, .ior = 1.55F, .disorder = 0.07F, .mottle = 0.07F, .relief = 0.1F}, .diameter = 0.00043F, .plies = 1U, .ply_twist = 0.0F, .twist = 450.0F, .unevenness = 0.15F, .reach = 0.02F, .slubs = 5.0F, .slub_length = 0.025F, .slub_swell = 0.4F, .shade = 0.05F, .wander = 0.06F}, .pitch = 0.00066F, .crimp = 0.5F, .compression = 0.3F, .squeeze = 0.12F, .bloom = 0.0F},
    .draft = {.ties = {1U, 2U}, .threading = {0U, 1U}, .treadling = {0U, 1U}, .ends = 2U, .picks = 2U},
    .hairs = {.strands = {.length = 0.0025F, .length_spread = 1.2F, .width = 0.000016F, .width_spread = 0.4F, .depth = 0.000008F, .curvature_spread = 900.0F, .orientation_spread = 3.1416F, .density = 0.006F, .density_spread = 1.0F, .taper = 0.1F, .seed = 9U}, .color = {0.45F, 0.6F, 0.85F, 0.5F}, .lift = 0.0002F, .fuzz = 0.08F, .lie = 0.5F},
    .rise = 0.0F,
    .distortion = 0.0002F,
    .distortion_reach = 0.02F,
    .reverse = 0U,
    .seed = 1U
};

PRESET material_weave material_weave_organza = {
    .warp = {.yarn = {.fiber = {.color = {0.85F, 0.82F, 0.76F, 0.5F}, .diameter = 0.000012F, .roughness = 0.25F, .ior = 1.55F, .disorder = 0.01F, .mottle = 0.02F, .relief = 0.05F}, .diameter = 0.00007F, .plies = 1U, .ply_twist = 0.0F, .twist = 900.0F, .unevenness = 0.05F, .reach = 0.01F, .shade = 0.03F, .wander = 0.06F}, .pitch = 0.00022F, .crimp = 0.5F, .compression = 0.2F, .squeeze = 0.22F, .bloom = 0.0F},
    .weft = {.yarn = {.fiber = {.color = {0.85F, 0.82F, 0.76F, 0.5F}, .diameter = 0.000012F, .roughness = 0.25F, .ior = 1.55F, .disorder = 0.01F, .mottle = 0.02F, .relief = 0.05F}, .diameter = 0.00007F, .plies = 1U, .ply_twist = 0.0F, .twist = 900.0F, .unevenness = 0.05F, .reach = 0.01F, .shade = 0.03F, .wander = 0.06F}, .pitch = 0.00024F, .crimp = 0.5F, .compression = 0.2F, .squeeze = 0.22F, .bloom = 0.0F},
    .draft = {.ties = {1U, 2U}, .threading = {0U, 1U}, .treadling = {0U, 1U}, .ends = 2U, .picks = 2U},
    .hairs = {.strands = {.length = 0.003F, .length_spread = 1.2F, .width = 0.000018F, .width_spread = 0.4F, .depth = 0.000009F, .curvature_spread = 900.0F, .orientation_spread = 3.1416F, .density = 0.0F, .density_spread = 1.0F, .taper = 0.1F, .seed = 9U}, .color = {0.9F, 0.9F, 0.9F, 1.0F}, .lift = 0.0002F, .fuzz = 0.0F, .lie = 0.5F},
    .rise = 0.0F,
    .distortion = 0.0001F,
    .distortion_reach = 0.02F,
    .reverse = 0U,
    .seed = 1U
};

PRESET material_weave material_weave_denim = {
    .warp = {.yarn = {.fiber = {.color = {0.007F, 0.011F, 0.024F, 0.1F}, .blend = {0.03F, 0.042F, 0.072F, 0.1F}, .diameter = 0.000016F, .roughness = 0.45F, .ior = 1.55F, .disorder = 0.12F, .mottle = 0.22F, .relief = 0.14F}, .core = {0.24F, 0.27F, 0.31F, 0.035F}, .diameter = 0.00044F, .plies = 1U, .ply_twist = 0.0F, .twist = -430.0F, .unevenness = 0.13F, .reach = 0.012F, .slubs = 3.0F, .slub_length = 0.03F, .slub_swell = 0.25F, .shade = 0.16F, .wander = 0.06F}, .pitch = 0.0004F, .crimp = 0.88F, .compression = 0.35F, .squeeze = 0.25F, .bloom = 0.7F},
    .weft = {.yarn = {.fiber = {.color = {0.42F, 0.42F, 0.4F, 0.1F}, .diameter = 0.000016F, .roughness = 0.45F, .ior = 1.55F, .disorder = 0.12F, .mottle = 0.08F, .relief = 0.15F}, .diameter = 0.00042F, .plies = 1U, .ply_twist = 0.0F, .twist = 430.0F, .unevenness = 0.2F, .reach = 0.02F, .shade = 0.05F, .wander = 0.06F}, .pitch = 0.00056F, .crimp = 0.12F, .compression = 0.35F, .squeeze = 0.22F, .bloom = 0.0F},
    .draft = {.ties = {14U, 13U, 11U, 7U}, .threading = {0U, 1U, 2U, 3U}, .treadling = {0U, 1U, 2U, 3U}, .ends = 4U, .picks = 4U},
    .hairs = {.strands = {.length = 0.0016F, .length_spread = 1.2F, .width = 0.000015F, .width_spread = 0.4F, .depth = 0.0000075F, .curvature_spread = 1300.0F, .orientation_spread = 3.1416F, .density = 0.03F, .density_spread = 1.0F, .taper = 0.1F, .seed = 9U}, .color = {0.06F, 0.08F, 0.13F, 0.8F}, .lift = 0.00015F, .fuzz = 0.12F, .lie = 0.5F},
    .rise = 0.05F,
    .distortion = 0.0001F,
    .distortion_reach = 0.02F,
    .reverse = 0U,
    .seed = 1U
};

PRESET material_weave material_weave_denim_washed = {
    .warp = {.yarn = {.fiber = {.color = {0.007F, 0.011F, 0.024F, 0.1F}, .blend = {0.03F, 0.042F, 0.072F, 0.1F}, .diameter = 0.000016F, .roughness = 0.45F, .ior = 1.55F, .disorder = 0.12F, .mottle = 0.22F, .relief = 0.14F}, .core = {0.24F, 0.27F, 0.31F, 0.6F}, .diameter = 0.00044F, .plies = 1U, .ply_twist = 0.0F, .twist = -430.0F, .unevenness = 0.13F, .reach = 0.012F, .slubs = 3.0F, .slub_length = 0.03F, .slub_swell = 0.25F, .shade = 0.16F, .wander = 0.06F}, .pitch = 0.0004F, .crimp = 0.88F, .compression = 0.35F, .squeeze = 0.25F, .bloom = 0.7F},
    .weft = {.yarn = {.fiber = {.color = {0.42F, 0.42F, 0.4F, 0.1F}, .diameter = 0.000016F, .roughness = 0.45F, .ior = 1.55F, .disorder = 0.12F, .mottle = 0.08F, .relief = 0.15F}, .diameter = 0.00042F, .plies = 1U, .ply_twist = 0.0F, .twist = 430.0F, .unevenness = 0.2F, .reach = 0.02F, .shade = 0.05F, .wander = 0.06F}, .pitch = 0.00056F, .crimp = 0.12F, .compression = 0.35F, .squeeze = 0.22F, .bloom = 0.0F},
    .draft = {.ties = {14U, 13U, 11U, 7U}, .threading = {0U, 1U, 2U, 3U}, .treadling = {0U, 1U, 2U, 3U}, .ends = 4U, .picks = 4U},
    .hairs = {.strands = {.length = 0.0016F, .length_spread = 1.2F, .width = 0.000015F, .width_spread = 0.4F, .depth = 0.0000075F, .curvature_spread = 1300.0F, .orientation_spread = 3.1416F, .density = 0.03F, .density_spread = 1.0F, .taper = 0.1F, .seed = 9U}, .color = {0.06F, 0.08F, 0.13F, 0.8F}, .lift = 0.00015F, .fuzz = 0.12F, .lie = 0.5F},
    .rise = 0.05F,
    .distortion = 0.0001F,
    .distortion_reach = 0.02F,
    .reverse = 0U,
    .seed = 1U
};

PRESET material_weave material_weave_denim_back = {
    .warp = {.yarn = {.fiber = {.color = {0.007F, 0.011F, 0.024F, 0.1F}, .blend = {0.03F, 0.042F, 0.072F, 0.1F}, .diameter = 0.000016F, .roughness = 0.45F, .ior = 1.55F, .disorder = 0.12F, .mottle = 0.22F, .relief = 0.14F}, .core = {0.24F, 0.27F, 0.31F, 0.035F}, .diameter = 0.00044F, .plies = 1U, .ply_twist = 0.0F, .twist = -430.0F, .unevenness = 0.13F, .reach = 0.012F, .slubs = 3.0F, .slub_length = 0.03F, .slub_swell = 0.25F, .shade = 0.16F, .wander = 0.06F}, .pitch = 0.0004F, .crimp = 0.88F, .compression = 0.35F, .squeeze = 0.25F, .bloom = 0.7F},
    .weft = {.yarn = {.fiber = {.color = {0.42F, 0.42F, 0.4F, 0.1F}, .diameter = 0.000016F, .roughness = 0.45F, .ior = 1.55F, .disorder = 0.12F, .mottle = 0.08F, .relief = 0.15F}, .diameter = 0.00042F, .plies = 1U, .ply_twist = 0.0F, .twist = 430.0F, .unevenness = 0.2F, .reach = 0.02F, .shade = 0.05F, .wander = 0.06F}, .pitch = 0.00056F, .crimp = 0.12F, .compression = 0.35F, .squeeze = 0.22F, .bloom = 0.0F},
    .draft = {.ties = {14U, 13U, 11U, 7U}, .threading = {0U, 1U, 2U, 3U}, .treadling = {0U, 1U, 2U, 3U}, .ends = 4U, .picks = 4U},
    .hairs = {.strands = {.length = 0.0016F, .length_spread = 1.2F, .width = 0.000015F, .width_spread = 0.4F, .depth = 0.0000075F, .curvature_spread = 1300.0F, .orientation_spread = 3.1416F, .density = 0.03F, .density_spread = 1.0F, .taper = 0.1F, .seed = 9U}, .color = {0.06F, 0.08F, 0.13F, 0.8F}, .lift = 0.00015F, .fuzz = 0.12F, .lie = 0.5F},
    .rise = 0.05F,
    .distortion = 0.0001F,
    .distortion_reach = 0.02F,
    .reverse = 1U,
    .seed = 1U
};

PRESET material_weave material_weave_herringbone = {
    .warp = {.yarn = {.fiber = {.color = {0.17F, 0.175F, 0.185F, 0.1F}, .blend = {0.32F, 0.31F, 0.29F, 0.3F}, .diameter = 0.000022F, .roughness = 0.45F, .ior = 1.55F, .disorder = 0.25F, .mottle = 0.2F, .relief = 0.2F}, .diameter = 0.00072F, .plies = 2U, .ply_twist = 330.0F, .twist = -480.0F, .unevenness = 0.14F, .reach = 0.008F, .shade = 0.12F, .wander = 0.06F}, .pitch = 0.00076F, .crimp = 0.5F, .compression = 0.35F, .squeeze = 0.22F, .bloom = 0.0F},
    .weft = {.yarn = {.fiber = {.color = {0.33F, 0.28F, 0.22F, 0.1F}, .blend = {0.2F, 0.2F, 0.2F, 0.3F}, .diameter = 0.000022F, .roughness = 0.45F, .ior = 1.55F, .disorder = 0.25F, .mottle = 0.2F, .relief = 0.2F}, .diameter = 0.00072F, .plies = 2U, .ply_twist = 330.0F, .twist = -480.0F, .unevenness = 0.14F, .reach = 0.008F, .shade = 0.12F, .wander = 0.06F}, .pitch = 0.0008F, .crimp = 0.5F, .compression = 0.35F, .squeeze = 0.22F, .bloom = 0.0F},
    .draft = {.ties = {3U, 6U, 12U, 9U}, .threading = {0U, 1U, 2U, 3U, 0U, 1U, 2U, 3U, 0U, 1U, 2U, 3U, 1U, 0U, 3U, 2U, 1U, 0U, 3U, 2U, 1U, 0U, 3U, 2U}, .treadling = {0U, 1U, 2U, 3U}, .ends = 24U, .picks = 4U},
    .hairs = {.strands = {.length = 0.003F, .length_spread = 1.2F, .width = 0.000022F, .width_spread = 0.4F, .depth = 0.000011F, .curvature_spread = 900.0F, .orientation_spread = 3.1416F, .density = 0.05F, .density_spread = 1.0F, .taper = 0.1F, .seed = 9U}, .color = {0.4F, 0.4F, 0.4F, 0.5F}, .lift = 0.0003F, .fuzz = 0.3F, .lie = 0.5F},
    .rise = 0.0F,
    .distortion = 0.0002F,
    .distortion_reach = 0.02F,
    .reverse = 0U,
    .seed = 1U
};

PRESET material_weave material_weave_houndstooth = {
    .warp = {.yarn = {.fiber = {.color = {0.62F, 0.59F, 0.52F, 0.1F}, .diameter = 0.000026F, .roughness = 0.45F, .ior = 1.55F, .disorder = 0.3F, .mottle = 0.15F, .relief = 0.22F}, .diameter = 0.0013F, .plies = 2U, .ply_twist = 180.0F, .twist = -260.0F, .unevenness = 0.16F, .reach = 0.01F, .shade = 0.08F, .wander = 0.06F}, .sett = {.dyes = {1U, 2U}, .counts = {4U, 4U}, .runs = 2U, .mirrored = 0U}, .pitch = 0.0013F, .crimp = 0.5F, .compression = 0.35F, .squeeze = 0.22F, .bloom = 0.0F},
    .weft = {.yarn = {.fiber = {.color = {0.62F, 0.59F, 0.52F, 0.1F}, .diameter = 0.000026F, .roughness = 0.45F, .ior = 1.55F, .disorder = 0.3F, .mottle = 0.15F, .relief = 0.22F}, .diameter = 0.0013F, .plies = 2U, .ply_twist = 180.0F, .twist = -260.0F, .unevenness = 0.16F, .reach = 0.01F, .shade = 0.08F, .wander = 0.06F}, .sett = {.dyes = {1U, 2U}, .counts = {4U, 4U}, .runs = 2U, .mirrored = 0U}, .pitch = 0.0013F, .crimp = 0.5F, .compression = 0.35F, .squeeze = 0.22F, .bloom = 0.0F},
    .draft = {.ties = {3U, 6U, 12U, 9U}, .threading = {0U, 1U, 2U, 3U}, .treadling = {0U, 1U, 2U, 3U}, .ends = 4U, .picks = 4U},
    .hairs = {.strands = {.length = 0.005F, .length_spread = 1.2F, .width = 0.000026F, .width_spread = 0.4F, .depth = 0.000013F, .curvature_spread = 800.0F, .orientation_spread = 3.1416F, .density = 0.14F, .density_spread = 1.0F, .taper = 0.1F, .seed = 9U}, .color = {0.4F, 0.4F, 0.4F, 0.4F}, .lift = 0.0008F, .fuzz = 0.35F, .lie = 0.5F},
    .dyes = {{0.62F, 0.59F, 0.52F, 1.0F}, {0.018F, 0.016F, 0.017F, 1.0F}, {0.62F, 0.3F, 0.02F, 1.0F}},
    .rise = 0.0F,
    .distortion = 0.0004F,
    .distortion_reach = 0.02F,
    .reverse = 0U,
    .seed = 1U
};

PRESET material_weave material_weave_tartan = {
    .warp = {.yarn = {.fiber = {.color = {0.3F, 0.01F, 0.01F, 0.1F}, .diameter = 0.000022F, .roughness = 0.45F, .ior = 1.55F, .disorder = 0.2F, .mottle = 0.14F, .relief = 0.18F}, .diameter = 0.0005F, .plies = 2U, .ply_twist = 450.0F, .twist = -650.0F, .unevenness = 0.1F, .reach = 0.01F, .shade = 0.06F, .wander = 0.06F}, .sett = {.dyes = {1U, 2U, 1U, 3U, 4U, 3U, 5U}, .counts = {24U, 8U, 4U, 16U, 2U, 12U, 2U}, .runs = 7U, .mirrored = 1U}, .pitch = 0.00046F, .crimp = 0.5F, .compression = 0.38F, .squeeze = 0.22F, .bloom = 0.0F},
    .weft = {.yarn = {.fiber = {.color = {0.3F, 0.01F, 0.01F, 0.1F}, .diameter = 0.000022F, .roughness = 0.45F, .ior = 1.55F, .disorder = 0.2F, .mottle = 0.14F, .relief = 0.18F}, .diameter = 0.0005F, .plies = 2U, .ply_twist = 450.0F, .twist = -650.0F, .unevenness = 0.1F, .reach = 0.01F, .shade = 0.06F, .wander = 0.06F}, .sett = {.dyes = {1U, 2U, 1U, 3U, 4U, 3U, 5U}, .counts = {24U, 8U, 4U, 16U, 2U, 12U, 2U}, .runs = 7U, .mirrored = 1U}, .pitch = 0.00046F, .crimp = 0.5F, .compression = 0.38F, .squeeze = 0.22F, .bloom = 0.0F},
    .draft = {.ties = {3U, 6U, 12U, 9U}, .threading = {0U, 1U, 2U, 3U}, .treadling = {0U, 1U, 2U, 3U}, .ends = 4U, .picks = 4U},
    .hairs = {.strands = {.length = 0.0025F, .length_spread = 1.2F, .width = 0.000022F, .width_spread = 0.4F, .depth = 0.000011F, .curvature_spread = 900.0F, .orientation_spread = 3.1416F, .density = 0.03F, .density_spread = 1.0F, .taper = 0.1F, .seed = 9U}, .color = {0.4F, 0.35F, 0.35F, 0.4F}, .lift = 0.0003F, .fuzz = 0.25F, .lie = 0.5F},
    .dyes = {{0.3F, 0.012F, 0.015F, 1.0F}, {0.008F, 0.012F, 0.045F, 1.0F}, {0.01F, 0.055F, 0.022F, 1.0F}, {0.62F, 0.4F, 0.03F, 1.0F}, {0.62F, 0.6F, 0.55F, 1.0F}},
    .rise = 0.0F,
    .distortion = 0.0002F,
    .distortion_reach = 0.02F,
    .reverse = 0U,
    .seed = 1U
};

PRESET material_weave material_weave_satin = {
    .warp = {.yarn = {.fiber = {.color = {0.55F, 0.42F, 0.3F, 0.15F}, .diameter = 0.000012F, .roughness = 0.22F, .ior = 1.54F, .disorder = 0.012F, .mottle = 0.04F, .relief = 0.05F}, .diameter = 0.00016F, .plies = 1U, .ply_twist = 0.0F, .twist = 60.0F, .unevenness = 0.05F, .reach = 0.02F, .shade = 0.03F, .wander = 0.06F}, .pitch = 0.00012F, .crimp = 0.25F, .compression = 0.5F, .squeeze = 0.22F, .bloom = 0.3F},
    .weft = {.yarn = {.fiber = {.color = {0.55F, 0.42F, 0.3F, 0.15F}, .diameter = 0.000012F, .roughness = 0.22F, .ior = 1.54F, .disorder = 0.012F, .mottle = 0.04F, .relief = 0.05F}, .diameter = 0.00016F, .plies = 1U, .ply_twist = 0.0F, .twist = 60.0F, .unevenness = 0.05F, .reach = 0.02F, .shade = 0.03F, .wander = 0.06F}, .pitch = 0.0002F, .crimp = 0.75F, .compression = 0.4F, .squeeze = 0.22F, .bloom = 0.0F},
    .draft = {.ties = {254U, 247U, 191U, 253U, 239U, 127U, 251U, 223U}, .threading = {0U, 1U, 2U, 3U, 4U, 5U, 6U, 7U}, .treadling = {0U, 1U, 2U, 3U, 4U, 5U, 6U, 7U}, .ends = 8U, .picks = 8U},
    .hairs = {.strands = {.length = 0.003F, .length_spread = 1.2F, .width = 0.000018F, .width_spread = 0.4F, .depth = 0.000009F, .curvature_spread = 900.0F, .orientation_spread = 3.1416F, .density = 0.0F, .density_spread = 1.0F, .taper = 0.1F, .seed = 9U}, .color = {1.0F, 1.0F, 1.0F, 1.0F}, .lift = 0.0002F, .fuzz = 0.0F, .lie = 0.5F},
    .rise = 0.05F,
    .distortion = 0.00006F,
    .distortion_reach = 0.02F,
    .reverse = 0U,
    .seed = 1U
};

PRESET material_weave material_weave_damask = {
    .warp = {.yarn = {.fiber = {.color = {0.33F, 0.004F, 0.018F, 0.15F}, .diameter = 0.000012F, .roughness = 0.22F, .ior = 1.54F, .disorder = 0.012F, .mottle = 0.04F, .relief = 0.05F}, .diameter = 0.00016F, .plies = 1U, .ply_twist = 0.0F, .twist = 60.0F, .unevenness = 0.05F, .reach = 0.02F, .shade = 0.03F, .wander = 0.06F}, .pitch = 0.00016F, .crimp = 0.3F, .compression = 0.5F, .squeeze = 0.22F, .bloom = 0.3F},
    .weft = {.yarn = {.fiber = {.color = {0.36F, 0.012F, 0.05F, 0.1F}, .diameter = 0.000014F, .roughness = 0.3F, .ior = 1.55F, .disorder = 0.03F, .mottle = 0.06F, .relief = 0.08F}, .diameter = 0.00026F, .plies = 1U, .ply_twist = 0.0F, .twist = 250.0F, .unevenness = 0.08F, .reach = 0.01F, .shade = 0.04F, .wander = 0.06F}, .pitch = 0.00026F, .crimp = 0.7F, .compression = 0.4F, .squeeze = 0.22F, .bloom = 0.2F},
    .draft = {.ties = {254U, 247U, 191U, 253U, 239U, 127U, 251U, 223U, 1U, 8U, 64U, 2U, 16U, 128U, 4U, 32U}, .threading = {0U, 1U, 2U, 3U, 4U, 5U, 6U, 7U}, .treadling = {0U, 1U, 2U, 3U, 4U, 5U, 6U, 7U}, .ends = 8U, .picks = 8U, .figure_ties = 8U, .figure = {0xE0000FF0U, 0x70000FF0U, 0x3C0007F8U, 0x0E0001FCU, 0x078001FFU, 0x01C003FFU, 0x00E003FFU, 0x007003FFU, 0x003801FFU, 0x001C00E7U, 0x000E0007U, 0x000F0003U, 0x00070000U, 0x00078000U, 0x40038000U, 0xE003C000U, 0xF003C000U, 0xF001C000U, 0xF8E1E000U, 0xFBF0E000U, 0xFFE8F000U, 0xFFDC7000U, 0xFFBC3800U, 0xFF7C1C00U, 0xFEF80E00U, 0x1DF80700U, 0x03F00380U, 0xE3FC01E0U, 0xE3FF0070U, 0xD9FF803CU, 0xB9FFC00EU, 0x79FF8007U}, .figure_extent = {0.06F, 0.08F}},
    .hairs = {.strands = {.length = 0.004F, .length_spread = 1.2F, .width = 0.000015F, .width_spread = 0.4F, .depth = 0.0000075F, .curvature_spread = 600.0F, .orientation_spread = 3.1416F, .density = 0.001F, .density_spread = 1.0F, .taper = 0.1F, .seed = 9U}, .color = {0.7F, 0.4F, 0.45F, 0.6F}, .lift = 0.0002F, .fuzz = 0.05F, .lie = 0.5F},
    .rise = 0.12F,
    .distortion = 0.0001F,
    .distortion_reach = 0.02F,
    .reverse = 0U,
    .seed = 1U
};

PRESET material_weave material_weave_waffle = {
    .warp = {.yarn = {.fiber = {.color = {0.7F, 0.66F, 0.57F, 0.1F}, .diameter = 0.000016F, .roughness = 0.45F, .ior = 1.55F, .disorder = 0.12F, .mottle = 0.05F, .relief = 0.14F}, .diameter = 0.00066F, .plies = 2U, .ply_twist = 420.0F, .twist = -600.0F, .unevenness = 0.09F, .reach = 0.01F, .shade = 0.03F, .wander = 0.06F}, .pitch = 0.00066F, .crimp = 0.5F, .compression = 0.3F, .squeeze = 0.22F, .bloom = 0.0F},
    .weft = {.yarn = {.fiber = {.color = {0.7F, 0.66F, 0.57F, 0.1F}, .diameter = 0.000016F, .roughness = 0.45F, .ior = 1.55F, .disorder = 0.12F, .mottle = 0.05F, .relief = 0.14F}, .diameter = 0.00066F, .plies = 2U, .ply_twist = 420.0F, .twist = -600.0F, .unevenness = 0.09F, .reach = 0.01F, .shade = 0.03F, .wander = 0.06F}, .pitch = 0.00066F, .crimp = 0.5F, .compression = 0.3F, .squeeze = 0.22F, .bloom = 0.0F},
    .draft = {.ties = {32U, 1U, 3U, 39U, 23U, 43U}, .threading = {0U, 1U, 2U, 3U, 4U, 5U, 4U, 3U, 2U, 1U}, .treadling = {0U, 1U, 2U, 3U, 4U, 5U, 4U, 3U, 2U, 1U}, .ends = 10U, .picks = 10U},
    .hairs = {.strands = {.length = 0.002F, .length_spread = 1.2F, .width = 0.000016F, .width_spread = 0.4F, .depth = 0.000008F, .curvature_spread = 1000.0F, .orientation_spread = 3.1416F, .density = 0.012F, .density_spread = 1.0F, .taper = 0.1F, .seed = 9U}, .color = {0.9F, 0.88F, 0.82F, 0.7F}, .lift = 0.0003F, .fuzz = 0.15F, .lie = 0.5F},
    .rise = 0.3F,
    .distortion = 0.0002F,
    .distortion_reach = 0.02F,
    .reverse = 0U,
    .seed = 1U
};

PRESET material_weave material_weave_basket = {
    .warp = {.yarn = {.fiber = {.color = {0.6F, 0.55F, 0.48F, 0.1F}, .diameter = 0.000016F, .roughness = 0.45F, .ior = 1.55F, .disorder = 0.1F, .mottle = 0.08F, .relief = 0.14F}, .diameter = 0.00108F, .plies = 3U, .ply_twist = 260.0F, .twist = -380.0F, .unevenness = 0.08F, .reach = 0.01F, .shade = 0.05F, .wander = 0.06F}, .pitch = 0.00104F, .crimp = 0.5F, .compression = 0.35F, .squeeze = 0.22F, .bloom = 0.0F},
    .weft = {.yarn = {.fiber = {.color = {0.1F, 0.1F, 0.105F, 0.1F}, .diameter = 0.000016F, .roughness = 0.45F, .ior = 1.55F, .disorder = 0.1F, .mottle = 0.08F, .relief = 0.14F}, .diameter = 0.00108F, .plies = 3U, .ply_twist = 260.0F, .twist = -380.0F, .unevenness = 0.08F, .reach = 0.01F, .shade = 0.05F, .wander = 0.06F}, .pitch = 0.00104F, .crimp = 0.5F, .compression = 0.35F, .squeeze = 0.22F, .bloom = 0.0F},
    .draft = {.ties = {1U, 2U}, .threading = {0U, 0U, 0U, 1U, 1U, 1U}, .treadling = {0U, 0U, 0U, 1U, 1U, 1U}, .ends = 6U, .picks = 6U},
    .hairs = {.strands = {.length = 0.005F, .length_spread = 1.2F, .width = 0.00003F, .width_spread = 0.4F, .depth = 0.000015F, .curvature_spread = 500.0F, .orientation_spread = 3.1416F, .density = 0.01F, .density_spread = 1.0F, .taper = 0.1F, .seed = 9U}, .color = {0.8F, 0.76F, 0.68F, 0.8F}, .lift = 0.0005F, .fuzz = 0.12F, .lie = 0.5F},
    .rise = 0.0F,
    .distortion = 0.0002F,
    .distortion_reach = 0.02F,
    .reverse = 0U,
    .seed = 1U
};
