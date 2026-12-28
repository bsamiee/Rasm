#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(relief) material_tread {
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth of the gaps, 0 for a plain face") USUAL(0.001F, 0.04F);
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
    float sweep PARAMETER(parameter_unit_per_meter, -20.0F, 20.0F, "Growth of the sine of that turn for each meter outward, as a curved lug has it, 0 for a straight bar") USUAL(0.0F, 2.0F);
    float inset PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance from the middle at which every other bar begins, 0 where all are as long") USUAL(0.0F, 0.15F);
    float overlap PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance a bar runs on past the middle, between those of the other half") USUAL(0.0F, 0.06F);
    float stagger PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift of one half against the other over the distance between bars");
#ifdef __METAL_VERSION__
    auto cut(const Dual<2> along, const Dual<2> across) const -> struct Tread_gap;

    auto operator()(const Dual<2> along, const Dual<2> across) const -> Dual<2>;
#endif
} material_tread;

typedef struct ROLE(finish, 0.2F) SUBJECT(relief) material_tread_face {
    material_tread tread MEANING("Grooves and bars of a tire, a sole or a mat. A second one turned across the first cuts its sipes, only as far as they reach below its grooves");
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the face rolls in");
    float bar_height PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Rise of the floor of a groove at a wear bar, which comes flush once the face is worn down to it, 0 for none") USUAL(0.0016F, 0.0032F);
    float bar_length PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length of a wear bar along its groove") USUAL(0.005F, 0.015F);
    float bar_spacing PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance around the tire between wear bars") USUAL(0.15F, 0.35F);
    STAGE
} material_tread_face;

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
        constexpr float steepest = 0.95F;
        const float2 middle = bearing(lean);
        const auto half = [&](const float side) {
            const Dual<2> outward = across * side;
            const Dual<2> sine = min(outward * sweep + middle.y, steepest);
            const Dual<2> cosine = sqrt(1.0F - squared(sine));
            const Dual<2> trailing = (along + outward * (sine + middle.y) / (cosine + middle.x)) / pitch + (side < 0.0F ? stagger : 0.0F);
            const float number = metal::rint(trailing.value);
            const float begins = inset > 0.0F && (int(number) & 1) != 0 ? inset : -metal::max(overlap, draft);
            return min((0.5F * land - abs(trailing - number)) * pitch * cosine, outward - begins);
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
    const auto unseen = [&](const Dual<2>& crossed, const float distance) {
        const float walls = 2.0F * depth * depth / (draft * distance);
        return distance > 0.0F ? hidden(crossed, walls, frequency_clamp(metal::length(crossed.slope) / distance)) : Dual<2>();
    };
    return depth > 0.0F ? cut(along, across).share * depth + unseen(along, pitch) + unseen(across, spacing) : Dual<2>();
}

// --- [FACE]

[[gnu::always_inline]] inline auto material_tread_face::operator()(const Surface_state held) const -> Surface_state {
    const auto molded = [&] {
        const float grooves = tread.width[0] != tread.width[1] ? 2.0F : 1.0F;
        const float bent = tread.spacing > 0.0F && tread.swing + tread.notch > 0.0F ? tread.period : 0.0F;
        const float longest = metal::max(tread.inset > 0.0F ? 2.0F * tread.pitch : tread.pitch, bent);
        const Repeating_guide face = straight_guide(held.site, turn, float2(longest, grooves * tread.spacing), held.period);
        const auto shared = [&](const float length) { return length > 0.0F ? face.step.x / metal::rint(longest / length) : length; };
        const auto made = with<&material_tread::spacing, &material_tread::period, &material_tread::pitch>(tread, face.step.y / grooves, bent > 0.0F ? shared(bent) : tread.period, shared(tread.pitch));
        const Tread_gap gap = made.cut(face.path.along, face.path.across);
        const auto barred = [&] {
            const Repeating_guide around = straight_guide(held.site, turn, float2(bar_spacing, 0.0F), held.period);
            const Dual<2> place = around.path.along - metal::rint(around.path.along.value / around.step.x) * around.step.x;
            return gap.share * shape_coverage(abs(place) - 0.5F * bar_length, tread.draft) * metal::min(bar_height, tread.depth);
        };
        const Dual<2> filled = bar_height * bar_length > 0.0F ? barred() : Dual<2>();
        const Dual<2> cut = max(made(face.path.along, face.path.across) - filled - held.recess, 0.0F);
        const float width = metal::max(tread.spacing > 0.0F ? metal::max(tread.width[0], tread.width[1]) : 0.0F, tread.pitch * (1.0F - tread.land));
        const float steepness = safe_div(tread.depth, width);
        const float shade = gap.share.value * (1.0F + steepness - metal::sqrt(1.0F + steepness * steepness)) * (1.0F - frequency_clamp(held.site.footprint() / width));
        return held.raised(-cut).with<&Surface_state::edge, &Surface_state::recess, &Surface_state::recess_extent, &Surface_state::local_visibility>(max(held.edge, -gap.beside),
            held.recess + cut,
            tread.depth > held.recess_extent.x ? float2(tread.depth, width) : held.recess_extent,
            held.local_visibility * (1.0F - metal::min(shade, 1.0F)));
    };
    return tread.depth > 0.0F ? molded() : held;
}

#endif
