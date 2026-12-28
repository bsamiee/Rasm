#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/imaging/color/measures.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/scatter.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_glitch_limit : uint32_t { imaging_glitch_limit_smear = 128U } imaging_glitch_limit;

typedef enum __attribute__((enum_extensibility(closed))) imaging_glitch_layout : uint32_t {
    imaging_glitch_layout_scattered MEANING("Blocks fall where their scatter puts them, and the later ones lie over the earlier"),
    imaging_glitch_layout_nested MEANING("Blocks share one grid, the smaller inside the larger and none over another. The widest is the coarsest of the levels, and spacing, levels, density, gain and "
                                         "seed are all it reads of the scatter")
} imaging_glitch_layout;

#ifdef __METAL_VERSION__
struct Glitch_place {
    float2 block;
    float2 line;
    float2 bend;
    float wraps;
};
#endif

typedef struct SUBJECT(age) imaging_glitch_settings {
    shading_scatter_settings blocks MEANING("Damaged blocks over the frame, in short sides of it from its center. Gain is the strength of their damage");
    imaging_glitch_layout layout;
    float divided PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of nested blocks that divide in four again, down to the finest level");
    packed_float2 shift PARAMETER(parameter_unit_short_side, 0.0F, 16.0F, "Farthest a block moves its picture across and down") USUAL(0.0F, 0.2F);
    packed_float2 freeze PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its picture a block replaces across and down by the line through its center, 1 along both leaving one color");
    packed_float2 speeds PARAMETER(parameter_unit_per_second,
        0.0F,
        __FLT_MAX__,
        "Short sides the picture of motion moves in a second where its blocks start to break, and the faster ones where all of them do. 0 for both breaks blocks wherever they fall") USUAL(0.0F, 2.0F);
    packed_float2 heading PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Unit vector lines run along and slide in, 1 across and 0 down for the lines of a screen");
    packed_float2 split PARAMETER(parameter_unit_short_side, -16.0F, 16.0F, "Offset between the color channels, right and down") USUAL(-0.05F, 0.05F);
    packed_float3 lean PARAMETER(parameter_unit_one, -16.0F, 16.0F, "Share of the split red, green and blue take, against its direction when negative") LANES("red", "green", "blue")
        USUAL(-1.5F, 1.5F);
    packed_float3 follow PARAMETER(parameter_unit_one, -16.0F, 16.0F, "Share of a block's movement red, green and blue take") LANES("red", "green", "blue") USUAL(0.0F, 1.0F);
    imaging_light_weights light MEANING("Shares of red, green and blue in the luma a bend tells from color");
    float aspect PARAMETER(parameter_unit_one, 0.001F, 1000.0F, "Width of a block over its height") USUAL(0.25F, 8.0F);
    float snap PARAMETER(parameter_unit_short_side, 0.0F, 1.0F, "Grid blocks and lines move on, taken to whole pixels, so a picture torn twice stays as sharp. 0 for none") USUAL(0.0F, 0.02F);
    float band PARAMETER(parameter_unit_short_side, 0.0F, 16.0F, "Height of a band of lines") USUAL(0.01F, 0.5F);
    float tear PARAMETER(parameter_unit_short_side, -16.0F, 16.0F, "Sweep of the sawtooth lines follow through each band") USUAL(0.0F, 0.2F);
    float drift PARAMETER(parameter_unit_short_side, 0.0F, 16.0F, "Farthest lines drift smoothly from band to band") USUAL(0.0F, 0.1F);
    float torn PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of bands that come apart, the rest hold together");
    float ragged PARAMETER(parameter_unit_short_side, 0.0F, 16.0F, "Farthest a strip of a torn band slides") USUAL(0.0F, 0.2F);
    float strip PARAMETER(parameter_unit_short_side, 0.0F, 16.0F, "Mean height of those strips, a pixel or more. Theirs and a band's vary from none to twice the mean, less by their evenness")
        USUAL(0.002F, 0.05F);
    float evenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of chance taken out of the heights of bands and strips, 1 for slices of one width");
    float joint PARAMETER(parameter_unit_short_side, 0.0F, 1.0F, "Height over which a strip passes into the next by a slanted step, 0 for a clean cut") USUAL(0.0F, 0.01F);
    float jitter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which the split varies from one held frame to the next");
    float smear PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the split its channels streak along");
    float luma PARAMETER(parameter_unit_one, -16.0F, 16.0F, "Share of the bend luma takes inside a block") USUAL(0.0F, 1.0F);
    float chroma PARAMETER(parameter_unit_one, -16.0F, 16.0F, "Share of the bend color differences take inside a block") USUAL(0.0F, 1.0F);
    float stops PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Range of the bend's exponent in stops");
    float wraps PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Times the luma of a block runs through its range, which turns form into contour stripes. 0 leaves it") USUAL(0.0F, 16.0F);
    float fall PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of each run spent coming back down, 0 to drop at once and 0.5 to mirror");
    float grain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a run by which grain moves each pixel along it, so a stripe thins into dots on its slope and stays hard at its drop")
        USUAL(0.0F, 0.5F);
    shading_texture_wrap wrap MEANING("What lies past the edge of the picture");
    shading_motion_field motion MEANING("What the picture of motion beside it holds: another clip, a simulation or a drawn stroke");
    float carried PARAMETER(
        parameter_unit_second, -INFINITY, INFINITY, "Time of the motion under its middle by which a block is carried along and a strip of a torn band slides. Below 0 they run against it")
        USUAL(-1.0F, 1.0F);
    uint32_t reserved;

#ifdef __METAL_VERSION__
    auto scale(const float2 extent) const -> float2 { return float2(aspect, 1.0F) * metal::min(extent.x, extent.y); }

    template <typename T>
    auto stepped(const T moved, const float side) const -> T {
        const float grid = metal::max(metal::rint(snap * side), 1.0F);
        return snap > 0.0F ? grid * metal::rint(moved / grid) : moved;
    }

    template <typename Read, typename Drag>
    [[gnu::always_inline]] auto place(const float2 point, const float2 extent, const Read read, const Drag drag) const -> Glitch_place;

    template <typename Tap>
    [[gnu::always_inline]] auto shown(const float2 point, const float2 extent, const Glitch_place moved, const Tap tap) const -> float4;
#endif
} imaging_glitch_settings;

static_assert(sizeof(imaging_glitch_settings) == 456U && alignof(imaging_glitch_settings) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Whether its blocks change anything of the picture") [[gnu::always_inline]] static inline bool imaging_glitch_breaks(const imaging_glitch_settings glitch) {
    const bool bends = glitch.stops != 0.0F && (glitch.luma != 0.0F || glitch.chroma != 0.0F);
    const bool moves = glitch.shift.x != 0.0F || glitch.shift.y != 0.0F || glitch.freeze.x != 0.0F || glitch.freeze.y != 0.0F;
    return bends || moves || glitch.wraps != 0.0F || glitch.carried != 0.0F;
}

#ifndef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(open))) imaging_glitch_role : uint32_t {
    imaging_glitch_role_picture MEANING("Picture before the damage"),
    imaging_glitch_role_motion MEANING("Picture of motion its blocks and strips are carried along, of any size"),
    imaging_glitch_role_torn MEANING("The damaged picture"),
    imaging_glitch_role_moves
    MEANING("Way from each pixel to the one it takes, in pixels right and down with 1 in the third lane. It tears a matte, a depth or the picture of motion the same way before a second pass"),
    imaging_glitch_role_followed MEANING("First picture the fields read. The others take the roles after it, by their number in the chain")
} imaging_glitch_role;

typedef struct imaging_glitch {
    imaging_glitch_settings glitch;
    const void* _Nullable fields MEANING("Chain of the fields its blocks follow, as field_graph_lower writes it for the record above. They are read at the middle of each block, in pixels");
    shading_color_pixel pixels MEANING("How the picture and the damaged one hold color. Channels are averaged and signal is bent as display values, whatever is handed over");
} imaging_glitch;

static_assert(sizeof(imaging_glitch) == 472U && alignof(imaging_glitch) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#pragma clang assume_nonnull begin

[[gnu::nothrow]] MEANING("Pass that breaks a picture into moved blocks, torn lines, split channels and bent signal") size_t imaging_glitch_plan(
    const imaging_glitch* glitch, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Whether a pixel of a picture this wide and high can visit every place its scattered blocks ask for. Past that blocks would go missing. "
                         "Where not, the refusal names the control to change, its value and the nearest one that passes. imaging_glitch_plan refuses the same way") bool
imaging_glitch_fits(const imaging_glitch_settings* glitch, uint32_t width, uint32_t height, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#else

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Read, typename Drag>
[[gnu::always_inline]] inline auto imaging_glitch_settings::place(const float2 point, const float2 extent, const Read read, const Drag drag) const -> Glitch_place {
    struct Damage {
        float4 placed;
        float wrapped;
    };

    const float side = metal::min(extent.x, extent.y);
    const uint seed = seeded(blocks.seed);

    // --- [BLOCKS]

    const float2 unit = scale(extent);
    const bool follows = metal::any(float2(speeds) != 0.0F);
    const auto broken = [&](const Damage held, const float4 draw, const float2 offset, const float gain, const float share) {
        const graphics::shading::Motion way = follows || carried != 0.0F ? drag(point - offset * unit) : graphics::shading::Motion{float2(0.0F), 1.0F, 0.0F};
        const float woken = follows ? way.confidence * linearstep(speeds[0], speeds[1], metal::length(way.offset) / side) : 1.0F;
        const float2 moved = side * float2(shift) * (2.0F * draw.xy - 1.0F) + float2(freeze) * offset * unit + carried * way.confidence * way.offset;
        return Damage{metal::mix(held.placed, gain * float4(moved, stops * (draw.yx - 0.5F)), share * woken), metal::mix(held.wrapped, gain * wraps, share * woken)};
    };
    const auto scattered = [&] {
        const auto reach = [&](const float size, const float, const Scatter_lattice) { return size + 0.5F / metal::min(unit.x, unit.y); };
        return Scatter(blocks).fold(point / unit, reach, 0.0F, read, Damage{float4(0.0F), 0.0F}, [&](const Damage held, const Scatter_element& block, const float2 offset, const Scatter_lattice) {
            const float2 covered = metal::clamp(0.5F + (block.size - metal::abs(offset)) * unit, 0.0F, metal::min(2.0F * block.size * unit, 1.0F));
            const float share = metal::saturate(covered.x * covered.y * block.share);
            return share > 0.0F ? broken(held, block.draw, offset, block.gain, share) : held;
        });
    };
    const auto nested = [&] {
        struct Cell {
            float size;
            bool divides;
        };

        const float2 at = point / unit;
        const uint stream = branch(seed, 4U);
        const uint levels = metal::min(blocks.levels, uint(shading_scatter_levels));
        const auto draws = [&](const float size, const int lane) { return unit_draws(int4(int2(metal::floor(at / size)), int(metal::rint(metal::log2(size / blocks.spacing))), lane), stream); };
        const auto divided_once = [&](const uint, const Cell held) {
            const bool divides = draws(held.size, 0).x < divided;
            return Cell{divides ? 0.5F * held.size : held.size, divides};
        };
        const Cell cell =
            fold(Steps<shading_scatter_levels>(metal::subsat(levels, 1U)), Cell{metal::ldexp(blocks.spacing, int(levels) - 1), true}, divided_once, [](const Cell held) { return held.divides; });
        const float2 middle = (metal::floor(at / cell.size) + 0.5F) * cell.size;
        const float4 chance = draws(cell.size, 1);
        const Damage whole{float4(0.0F), 0.0F};
        const Scatter_numbers there = read(blocks, middle);
        return levels > 0U && chance.x < there.density ? broken(whole, draws(cell.size, 2), at - middle, there.gain, 1.0F) : whole;
    };
    const Damage damage = !imaging_glitch_breaks(*this) ? Damage{float4(0.0F), 0.0F} : layout == imaging_glitch_layout_nested ? nested() : scattered();

    // --- [LINES]

    const uint field = branch(seed, 3U);
    const float2 along(heading);
    const float pixel = 1.0F / side;
    const float line = wedge(along, point) * pixel;
    const float bands = metal::max(band, pixel);
    const auto drawn = [&](const uint stream, const float index, const uint lane) { return unit_draws(as_type<uint>(int(index)), branch(field, stream), lane).x; };
    const auto edge = [&](const uint stream, const float index) { return index + (1.0F - evenness) * drawn(stream, index, 0U); };
    const auto slice = [&](const uint stream, const float height) {
        const float cell = metal::floor(line / height);
        return cell - float(line / height < edge(stream, cell));
    };
    const auto swept = [&] {
        const float start = unit_draws(int4(0), field).x;
        return tear * (wave_form(1.0F, 0.0F, 0.0F).averaged(line / bands + start, Blur::of(float2(pixel / bands, 0.0F), 0.0F)).level - 0.5F);
    };
    const auto drifted = [&] { return drift * perlin_noise(lattice_at(line, 1.0F / bands), branch(field, 0U)); };
    const auto apart = [&] {
        constexpr uint stream = 2U;
        const float height = metal::max(strip, pixel);
        const float own = slice(stream, height);
        const auto slide = [&](const float index) {
            const auto dragged = [&]() __attribute__((always_inline)) {
                const float middle = 0.5F * height * (edge(stream, index) + edge(stream, index + 1.0F));
                const graphics::shading::Motion way = drag(side * middle * float2(-along.y, along.x));
                return carried * way.confidence * pixel * metal::dot(way.offset, along);
            };
            return ragged * (2.0F * drawn(stream, index, 1U) - 1.0F) + (carried != 0.0F ? dragged() : 0.0F);
        };
        const auto slanted = [&] {
            const float2 gaps(line - height * edge(stream, own), height * edge(stream, own + 1.0F) - line);
            const float share = metal::saturate(0.5F - metal::min(gaps.x, gaps.y) / joint);
            return share > 0.0F ? metal::mix(slide(own), slide(own + (gaps.x < gaps.y ? -1.0F : 1.0F)), share) : slide(own);
        };
        return joint > 0.0F ? slanted() : slide(own);
    };
    const bool parts = torn > 0.0F && (ragged != 0.0F || carried != 0.0F) && drawn(1U, slice(1U, bands), 1U) < torn;
    const float slid = (tear != 0.0F ? swept() : 0.0F) + (drift != 0.0F ? drifted() : 0.0F) + (parts ? apart() : 0.0F);
    return {damage.placed.xy, side * slid * along, damage.placed.zw, damage.wrapped};
}

template <typename Tap>
[[gnu::always_inline]] inline auto imaging_glitch_settings::shown(const float2 point, const float2 extent, const Glitch_place moved, const Tap tap) const -> float4 {
    const float side = metal::min(extent.x, extent.y);
    const float3 across = point.x - stepped(moved.block.x * float3(follow) + moved.line.x, side);
    const float3 down = point.y - stepped(moved.block.y * float3(follow) + moved.line.y, side);
    const auto wavering = [&] { return metal::mix(1.0F, 2.0F * unit_draws(int4(0), branch(seeded(blocks.seed), 3U)).y - 1.0F, jitter); };
    const float2 parted = (jitter > 0.0F ? wavering() : 1.0F) * side * float2(split);
    const auto channels = [&](const float share) {
        const float3 x = across - share * parted.x * float3(lean);
        const float3 y = down - share * parted.y * float3(lean);
        const auto each_apart = [&] {
            const float4 red = tap(float2(x.r, y.r));
            const float4 green = tap(float2(x.g, y.g));
            const float4 blue = tap(float2(x.b, y.b));
            return float4(red.r, green.g, blue.b, metal::max3(red.a, green.a, blue.a));
        };
        return metal::all(x == x.g && y == y.g) ? tap(float2(x.g, y.g)) : each_apart();
    };
    const float streak = smear * metal::length(parted) * metal::max3(metal::abs(lean.x), metal::abs(lean.y), metal::abs(lean.z));
    const float taps = metal::clamp(metal::ceil(streak), 1.0F, float(imaging_glitch_limit_smear));
    const float4 color =
        fold(Steps<imaging_glitch_limit_smear>(taps), float4(0.0F), [&](const uint index, const float4 held) { return held + channels(1.0F - smear * (float(index) + 0.5F) / taps); }) / taps;
    const auto bent = [&] {
        const float2 weights = light.shares().rb;
        const float3 range(1.0F, 1.0F - weights.yx);
        const float4 straight = unpremultiply(color);
        const float3 signal = component_signal(straight.rgb, weights);
        const float3 magnitude = metal::abs(signal);
        const float3 curve = metal::max(magnitude - range, 0.0F) + range * metal::fast::powr(metal::min(magnitude / range, 1.0F), metal::fast::exp2(moved.bend.xyy));
        const float3 powered = metal::mix(signal, metal::copysign(curve, signal), float3(luma, chroma, chroma));
        const auto wrapped = [&] {
            const auto change = [&](const float2 step) { return component_signal(unpremultiply(tap(float2(across.g, down.g) + step)).rgb, weights).x - signal.x; };
            const float rate = moved.wraps * metal::length(float2(change(float2(1.0F, 0.0F)), change(float2(0.0F, 1.0F))));
            const float stray = grain * (unit_draws(int4(int2(metal::floor(point + 0.5F * extent)), 0, 0), branch(seeded(blocks.seed), 5U)).x - 0.5F);
            return wave_form(1.0F - fall, 0.0F, fall).averaged(moved.wraps * powered.x + stray, Blur::of(float2(rate, 0.0F), 0.0F)).level;
        };
        const float3 striped = moved.wraps > 0.0F ? float3(wrapped(), powered.yz) : powered;
        return premultiply(float4(component_code(striped, weights), straight.a));
    };
    return moved.wraps > 0.0F || (metal::any(moved.bend != 0.0F) && metal::any(float2(luma, chroma) != 0.0F)) ? bent() : color;
}
#endif
