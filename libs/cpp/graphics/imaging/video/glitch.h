#pragma once

#include "graphics/shading/fields/scatter.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "jpeg.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) Glitch_limit : uint32_t { glitch_limit_smear = 64U } Glitch_limit;

typedef struct Glitch {
    metal_scatter_parameters blocks MEANING("Damaged blocks over the frame, in short sides of it from its center. Gain is the strength of their damage");
    packed_float2 shift MEANING("Farthest a block moves its picture across and down, in pixels");
    packed_float2 freeze MEANING("Share of its picture a block replaces across and down by the line through its center, 1 along both leaving one color");
    packed_float2 heading MEANING("Unit vector lines run along and slide in, 1 across and 0 down for the lines of a screen");
    packed_float2 split MEANING("Offset between the color channels, in pixels");
    packed_float3 lean MEANING("Share of the split red, green and blue take, against its direction when negative");
    packed_float3 follow MEANING("Share of a block's movement red, green and blue take");
    packed_float2 weights MEANING("Shares of red and blue in luma");
    float aspect MEANING("Width of a block over its height");
    float snap MEANING("Grid blocks and lines move on, in pixels, 0 for none");
    float band MEANING("Height of a band of lines, in pixels");
    float tear MEANING("Sweep of the sawtooth lines follow through each band, in pixels");
    float drift MEANING("Farthest lines drift smoothly from band to band, in pixels");
    float torn PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of bands that come apart, the rest hold together");
    float ragged MEANING("Farthest a strip of a torn band slides, in pixels");
    float strip MEANING("Mean height of those strips, in pixels. Theirs and a band's vary from none to twice the mean");
    float jitter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which the split varies from one held frame to the next");
    float smear PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the split its channels streak along");
    float luma MEANING("Share of the bend luma takes inside a block");
    float chroma MEANING("Share of the bend color differences take inside a block");
    float stops PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Range of the bend's exponent in stops");
    metal_wrap_mode_code wrap MEANING("What lies past the edge of the picture");
    motion_field motion MEANING("What the picture of motion beside it holds: another clip, a simulation or a drawn stroke");
    float carried MEANING("Seconds of the motion under its center that a block is carried along, below 0 against it");
    uint32_t reserved;

#ifdef __METAL_VERSION__
    auto scale(const float2 extent) const -> float2 { return float2(aspect, 1.0F) * metal::min(extent.x, extent.y); }

    struct Still {
        auto operator()(const float2) const -> float2 { return float2(0.0F); }
    };

    template <typename Read, typename Tap, typename Drag = Still>
    [[gnu::always_inline]] auto operator()(const float2 point, const float2 extent, const Read read, const Tap tap, const Drag drag = {}) const -> float4;
#endif
} Glitch;

static_assert(sizeof(Glitch) == 464U && alignof(Glitch) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
template <typename Read, typename Tap, typename Drag>
[[gnu::always_inline]] inline auto Glitch::operator()(const float2 point, const float2 extent, const Read read, const Tap tap, const Drag drag) const -> float4 {
    const float2 unit = scale(extent);
    const bool bends = stops != 0.0F && metal::any(float2(luma, chroma) != 0.0F);
    const auto damaged = [&] {
        const auto reach = [&](const float size, const float, const Scatter_lattice) { return size + 0.5F / metal::min(unit.x, unit.y); };
        return scatter_fold(blocks, point / unit, reach, 0.0F, read, float4(0.0F), [&](const float4 held, const Scattered block, const float2 offset, const Scatter_lattice) {
            const float2 covered = metal::clamp(0.5F + (block.size - metal::abs(offset)) * unit, 0.0F, metal::min(2.0F * block.size * unit, 1.0F));
            const float2 dragged = carried != 0.0F ? drag(point - offset * unit) : float2(0.0F);
            const float2 moved = float2(shift) * (2.0F * block.draw.xy - 1.0F) + float2(freeze) * offset * unit + dragged;
            return metal::mix(held, block.gain * float4(moved, stops * (block.draw.yx - 0.5F)), metal::saturate(covered.x * covered.y * block.share));
        });
    };
    const float4 damage = bends || carried != 0.0F || metal::any(float4(shift, freeze) != 0.0F) ? damaged() : float4(0.0F);
    const uint field = branch(seeded(blocks.seed), 3U);
    const float2 frame = unit_draws(int4(0), field).xy;
    const float line = heading.x * point.y - heading.y * point.x;
    const auto drawn = [&](const float height, const uint stream) {
        const float place = line / height;
        const float cell = metal::floor(place);
        const auto draw = [&](const float index, const uint lane) { return unit_draws(pcg(uint3(as_type<uint>(int(index)), branch(field, stream), lane))).x; };
        return draw(cell - float(place - cell < draw(cell, 0U)), 1U);
    };
    const auto sawtooth = [](const float at, const float length) { return at + 0.5F * length - 0.5F; };
    const auto swept = [&] { return tear * periodic_box_average(line / band + frame.x, 1.0F / band, 0.0F, -1.0F, sawtooth); };
    const auto drifted = [&] { return drift * gradient_noise(lattice_at(line, 1.0F / band), branch(field, 0U)); };
    const auto apart = [&] { return ragged * (2.0F * drawn(strip, 2U) - 1.0F); };
    const float slid = (tear != 0.0F ? swept() : 0.0F) + (drift != 0.0F ? drifted() : 0.0F) + (ragged != 0.0F && drawn(band, 1U) < torn ? apart() : 0.0F);
    const auto placed = [&](const float at, const float3 moved) { return at - (snap > 0.0F ? snap * metal::rint(moved / snap) : moved); };
    const float3 across = placed(point.x, damage.x * float3(follow) + slid * heading.x);
    const float3 down = placed(point.y, damage.y * float3(follow) + slid * heading.y);
    const float2 parted = metal::mix(1.0F, 2.0F * frame.y - 1.0F, jitter) * float2(split);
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
    const float taps = metal::clamp(metal::ceil(streak), 1.0F, float(glitch_limit_smear));
    const float4 color = fold(Steps<glitch_limit_smear>(taps), float4(0.0F), [&](const uint index, const float4 held) { return held + channels(1.0F - smear * (float(index) + 0.5F) / taps); }) / taps;
    const auto bent = [&] {
        constexpr float3 range(1.0F, 0.5F, 0.5F);
        const float4 straight = unpremultiply(color);
        const float3 signal = jpeg::split(straight.rgb, weights);
        const float3 magnitude = metal::abs(signal);
        const float3 power = metal::fast::exp2(damage.zww);
        const float3 curve = metal::fma(metal::max(magnitude - range, 0.0F), power, range * metal::fast::powr(metal::min(magnitude / range, 1.0F), power));
        return premultiply(float4(jpeg::joined(metal::mix(signal, metal::copysign(curve, signal), float3(luma, chroma, chroma)), weights), straight.a));
    };
    return bends && metal::any(damage.zw != 0.0F) ? bent() : color;
}
#endif
