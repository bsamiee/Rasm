#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_tread {
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth of the gaps when new, 0 for a plain face") USUAL(0.001F, 0.04F);
    float worn PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth the road took off, which leaves the gaps shallower") USUAL(0.0F, 0.007F);
    float draft PARAMETER(parameter_unit_meter, 0.00001F, 0.05F, "Width of the sloping side of a gap");
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between grooves that run along the face, 0 for none") USUAL(0.01F, 0.12F);
    packed_float2 width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Widths those grooves alternate between") USUAL(0.002F, 0.015F);
    float period PARAMETER(parameter_unit_meter, 0.001F, 1.0F, "Length of a zigzag");
    float swing PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Largest departure of a zigzag from its line, 0 for a straight groove");
    float notch PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the slot cut outward at each corner of a zigzag, 0 for none");
    float notch_length PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Length of that slot past the groove");
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Distance between the bars that press, 0 for ribs that run on") USUAL(0.01F, 0.2F);
    float land PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that distance a bar takes") USUAL(0.25F, 0.7F);
    float lean PARAMETER(parameter_unit_radian, 0.0F, 1.4F, "Turn of a bar from straight across, both halves trailing from the middle") USUAL(0.0F, 0.8F);
    float overlap PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance a bar runs on past the middle, between those of the other half") USUAL(0.0F, 0.06F);
    float stagger PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift of one half against the other over the distance between bars");
#ifdef __METAL_VERSION__
    auto left() const -> float { return metal::max(depth - worn, 0.0F); }

    auto cut(const Dual<2> along, const Dual<2> across) const -> struct Tread_gap;

    auto operator()(const Dual<2> along, const Dual<2> across) const -> Dual<2>;
#endif
} material_tread;

#ifdef __METAL_VERSION__

struct Tread_gap {
    Dual<2> beside = FLT_MAX;
    Dual<2> share;
};

struct Zigzag {
    Dual<2> run;
    float outward;

    static auto at(const Dual<2> along, const float period) -> Zigzag {
        const Dual<2> phase = along * (2.0F / period);
        const float corner = metal::rint(phase.value);
        return {abs(phase - corner), 4.0F * metal::fract(0.5F * corner) - 1.0F};
    }

    auto offset(const float swing) const -> Dual<2> { return (1.0F - run * 2.0F) * (outward * swing); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_tread::cut(const Dual<2> along, const Dual<2> across) const -> Tread_gap {
    const float pixel = metal::max(metal::length(along.slope), metal::length(across.slope));
    const auto grooved = [&]() -> Tread_gap {
        const Zigzag bend = swing > 0.0F ? Zigzag::at(along, period) : Zigzag{1.0F, 1.0F};
        const Dual<2> strayed = across - bend.offset(swing);
        const float upright = swing > 0.0F ? metal::rsqrt(1.0F + 16.0F * swing * swing / (period * period)) : 1.0F;
        const float line = metal::floor(strayed.value / spacing);
        const float half_width = 0.5F * width[int(line) & 1];
        const Dual<2> from = (strayed - (line + 0.5F) * spacing) * (upright * bend.outward);
        const Dual<2> slot = max(bend.run * (0.5F * period) - 0.5F * notch, max(from - (half_width + notch_length), -from));
        const Dual<2> edge = abs(from) - half_width;
        const float mean = metal::min(0.5F * (width[0] + width[1]) / spacing, 1.0F);
        return {notch > 0.0F ? min(edge, slot) : edge, mean};
    };
    const auto barred = [&]() -> Tread_gap {
        const auto half = [&](const float side) {
            const Dual<2> outward = across * side;
            const Dual<2> trailing = (along + outward * metal::tan(lean)) / pitch + (side < 0.0F ? stagger : 0.0F);
            const Dual<2> bar = abs(trailing - metal::floor(trailing.value) - 0.5F) - 0.5F * (1.0F - land);
            return min(bar * (pitch * metal::cos(lean)), outward + metal::max(overlap, draft));
        };
        return {max(half(1.0F), half(-1.0F)), 1.0F - land};
    };
    const Tread_gap lengthwise = spacing > 0.0F ? grooved() : Tread_gap{};
    const Tread_gap crosswise = pitch > 0.0F ? barred() : Tread_gap{};
    const Dual<2> beside = min(lengthwise.beside, crosswise.beside);
    const float finest = metal::min(spacing > 0.0F ? spacing : FLT_MAX, pitch > 0.0F ? pitch : FLT_MAX);
    const Dual<2> mean = 1.0F - (1.0F - lengthwise.share) * (1.0F - crosswise.share);
    return {beside, mix(mean, shape_coverage(beside, draft), frequency_clamp(pixel / finest))};
}

inline auto material_tread::operator()(const Dual<2> along, const Dual<2> across) const -> Dual<2> {
    const float deep = left();
    const auto unseen = [&](const Dual<2>& crossed, const float distance) {
        const float walls = 2.0F * deep * deep / (draft * distance);
        return distance > 0.0F ? hidden(crossed, walls, frequency_clamp(metal::length(crossed.slope) / distance)) : Dual<2>();
    };
    return deep > 0.0F ? cut(along, across).share * deep + unseen(along, pitch) + unseen(across, spacing) : Dual<2>();
}

#endif
