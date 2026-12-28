#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/surfaces/location.h"
#include "sample.h"
#include "site.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct field_pressing {
    packed_float2 pitch PARAMETER(
        parameter_unit_drawing, 0.0F, INFINITY, "Distance from seam to seam across the ribs and along them, in the unit of the place. A second distance of 0 runs the ribs on without end")
        SUBJECT(pattern);
    packed_float2 origin PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Place where two seams cross") SUBJECT(pattern);
    float turn PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction across the ribs") SUBJECT(pattern);
    float depth PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Rise of a crown above its seams, below 0 for dishes that meet in ridges") SUBJECT(relief);
    float crown PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the rise that is one even lens from seam to seam, the rest standing in the shoulders under a flat top") SUBJECT(relief);
    float facet PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Way from a lens at 0 to two straight flanks that meet in a ridge at 1, as in prisms and pyramids") SUBJECT(relief);
    float shoulder PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a rib its two rounded shoulders take, 1 for a rib round throughout") SUBJECT(relief);
    float fillet PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Breadth to each side of a seam and of a ridge over which the flanks are rounded off, 0 for a crease") SUBJECT(relief);
    float corners PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height where two seams cross, level with the seams at 1 and as far below them as the crown stands above at 0") SUBJECT(relief);
    float weave PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share in which every other cell sinks as far as its neighbor rises") SUBJECT(relief);
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
    auto operator()(Dual<2> across, Dual<2> along) const -> Dual<2>;
    auto section(Dual<2> across, float distance) const -> struct Pressed_section;
#endif
} field_pressing;

static_assert(sizeof(field_pressing) == 48U && alignof(field_pressing) == 4U && __builtin_offsetof(field_pressing, depth) == 20U);

#ifdef __METAL_VERSION__

struct Pressed_moments {
    float3 height MEANING("Mean height, mean of its square, mean bend");
    float3 slope MEANING("Mean slope, mean of its square, mean of slope times height");

    friend auto operator+(const Pressed_moments a, const Pressed_moments b) -> Pressed_moments { return {a.height + b.height, a.slope + b.slope}; }

    friend auto operator*(const Pressed_moments a, const float share) -> Pressed_moments { return {a.height * share, a.slope * share}; }
};

struct Pressed_section {
    Pressed_moments level;
    Pressed_moments alternating MEANING("The same with every other rib taken negative");
    float2 rate MEANING("Ribs crossed in a step to the right and down");
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto field_pressing::section(const Dual<2> across, const float distance) const -> Pressed_section {
    constexpr float widest = 0.5F;
    const float shoulder_width = widest * shoulder;
    const float standing = shoulder > 0.0F ? 1.0F - crown : 0.0F;
    const float rounding = metal::min(fillet / distance, 0.5F * widest);
    const float ridge = widest - rounding;
    const auto pressed = [&](const float place) -> Pressed_moments {
        const float side = place > widest ? -1.0F : 1.0F;
        const float inset = widest - metal::abs(place - widest);
        const auto flank = [&](const float at) { return float3((1.0F - facet) * at * (1.0F - at) + 0.5F * facet * at, (1.0F - facet) * (1.0F - 2.0F * at) + 0.5F * facet, -2.0F * (1.0F - facet)); };
        const auto rounded = [&](const float edge, const float away) {
            const float3 end = flank(edge);
            const float turned = away * away / rounding;
            const float way = metal::copysign(0.5F, inset - widest * 0.5F);
            return float3(end.x + way * end.y * (rounding - turned), end.y * away / rounding, -2.0F * way * end.y / rounding);
        };
        const float3 lens = 4.0F * crown * (inset < rounding ? rounded(rounding, inset) : inset > ridge ? rounded(ridge, widest - inset) : flank(inset));
        const float rise = inset / shoulder_width;
        const float3 fallen =
            inset < shoulder_width
                ? standing * float3(rise * rise * (3.0F - 2.0F * rise) - 1.0F, 6.0F * rise * (1.0F - rise) / shoulder_width, 6.0F * (1.0F - 2.0F * rise) / (shoulder_width * shoulder_width))
                : float3(0.0F);
        const float3 made = lens + fallen + float3(1.0F - crown, 0.0F, 0.0F);
        const float leaning = side * made.y;
        return {float3(made.x, made.x * made.x, made.z), float3(leaning, leaning * leaning, leaning * made.x)};
    };
    const auto averaged = [&](const float start, const float end) -> Pressed_moments {
        constexpr float2 nodes(0.16999052F, 0.43056816F);
        constexpr float2 weights(0.32607258F, 0.17392742F);
        const float near = metal::min(shoulder_width, rounding);
        const float middle_bound = metal::clamp(shoulder_width, rounding, ridge);
        const float far = metal::max(shoulder_width, ridge);
        const metal::array<float, 9> bounds{{0.0F, near, middle_bound, far, widest, 1.0F - far, 1.0F - middle_bound, 1.0F - near, 1.0F}};
        return fold(Steps<8U>(), Pressed_moments{}, [&](const uint index, const Pressed_moments held) {
            const float from = metal::max(start, bounds[index]);
            const float span = metal::min(end, bounds[index + 1U]) - from;
            const float middle = from + 0.5F * span;
            const auto sampled = [&] {
                return (pressed(middle - nodes.x * span) + pressed(middle + nodes.x * span)) * (weights.x * span)
                       + (pressed(middle - nodes.y * span) + pressed(middle + nodes.y * span)) * (weights.y * span);
            };
            return span > 0.0F ? held + sampled() : held;
        });
    };
    const Dual<2> place = across / distance;
    const float span = metal::sqrt(metal::length_squared(place.slope) + 12.0F * place.variance);
    const float start = place.value - 0.5F * span;
    const float first = metal::floor(start);
    const float sense = 1.0F - 2.0F * metal::abs(first - 2.0F * metal::floor(0.5F * first));
    const float from = start - first;
    const auto met = [&] {
        const float reached = from + span;
        const float cells = metal::max(metal::ceil(reached) - 1.0F, 0.0F);
        const float odd = cells - 2.0F * metal::floor(0.5F * cells);
        const Pressed_moments leading = averaged(from, metal::min(reached, 1.0F));
        const Pressed_moments whole = cells > 1.0F ? averaged(0.0F, 1.0F) : Pressed_moments{};
        const Pressed_moments trailing = cells > 0.0F ? averaged(0.0F, reached - cells) : Pressed_moments{};
        const float share = 1.0F / span;
        return Pressed_section{(leading + whole * (cells - 1.0F) + trailing) * share, (leading + whole * (odd - 1.0F) + trailing * (1.0F - 2.0F * odd)) * (sense * share), place.slope};
    };
    const auto touched = [&] {
        const Pressed_moments found = pressed(from);
        return Pressed_section{found, found * sense, place.slope};
    };
    return distance > 0.0F ? (span > 0x1p-12F ? met() : touched()) : Pressed_section{{{1.0F, 1.0F, 0.0F}, {}}, {{1.0F, 1.0F, 0.0F}, {}}, {}};
}

inline auto field_pressing::operator()(const Dual<2> across, const Dual<2> along) const -> Dual<2> {
    const auto figured = [&] {
        const Pressed_section x = section(across, pitch.x);
        const Pressed_section y = section(along, pitch.y);
        const float plain = 1.0F - weave;
        const float base = plain * (corners - 1.0F) + 0.5F * weave;
        const float each_way = plain * (1.0F - corners);
        const float joint = plain * corners;
        const float woven = 0.5F * weave;
        const float power = joint * joint + woven * woven;
        const float crossed = 2.0F * joint * woven;
        const float2 height(x.level.height.x, y.level.height.x);
        const float2 square(x.level.height.y, y.level.height.y);
        const float2 turned(x.alternating.height.x, y.alternating.height.x);
        const float2 turned_square(x.alternating.height.y, y.alternating.height.y);
        const float level = base + each_way * (height.x + height.y) + joint * height.x * height.y + woven * turned.x * turned.y;
        const float2 lean = float2(x.level.slope.x, y.level.slope.x) * (each_way + joint * height.yx) + woven * float2(x.alternating.slope.x, y.alternating.slope.x) * turned.yx;
        const float2 bend = float2(x.level.height.z, y.level.height.z) * (each_way + joint * height.yx) + woven * float2(x.alternating.height.z, y.alternating.height.z) * turned.yx;
        const float twist = joint * x.level.slope.x * y.level.slope.x + woven * x.alternating.slope.x * y.alternating.slope.x;
        const float2 energy = float2(x.level.slope.y, y.level.slope.y) * (each_way * each_way + 2.0F * each_way * joint * height.yx + power * square.yx)
                              + float2(x.alternating.slope.y, y.alternating.slope.y) * (2.0F * each_way * woven * turned.yx + crossed * turned_square.yx);
        const float shared = each_way
                                 * (each_way * x.level.slope.x * y.level.slope.x + joint * (x.level.slope.z * y.level.slope.x + x.level.slope.x * y.level.slope.z)
                                     + woven * (x.alternating.slope.z * y.alternating.slope.x + x.alternating.slope.x * y.alternating.slope.z))
                             + power * x.level.slope.z * y.level.slope.z + crossed * x.alternating.slope.z * y.alternating.slope.z;
        const float mean_square = base * base + each_way * each_way * (square.x + square.y + 2.0F * height.x * height.y) + power * square.x * square.y + crossed * turned_square.x * turned_square.y
                                  + 2.0F * base * (each_way * (height.x + height.y) + joint * height.x * height.y + woven * turned.x * turned.y)
                                  + 2.0F * each_way * (joint * (square.x * height.y + height.x * square.y) + woven * (turned_square.x * turned.y + turned.x * turned_square.y));
        const float2 hidden = metal::max(energy - lean * lean, 0.0F);
        const auto sheared = Dual<2>::outer(x.rate, y.rate);
        const auto paired = sheared + metal::transpose(sheared);
        return Dual<2>{
            depth * level,
            depth * (lean.x * x.rate + lean.y * y.rate),
            depth * (Dual<2>::outer(x.rate, x.rate * bend.x) + Dual<2>::outer(y.rate, y.rate * bend.y) + paired * twist),
            depth * depth * metal::max(mean_square - level * level, 0.0F),
            depth * depth * (Dual<2>::outer(x.rate, x.rate * hidden.x) + Dual<2>::outer(y.rate, y.rate * hidden.y) + paired * (shared - lean.x * lean.y))
        };
    };
    return pitch.x > 0.0F && depth != 0.0F ? figured() : Dual<2>();
}

template <typename Read>
[[gnu::always_inline]] inline auto field_pressing::operator()(const Field_site at, const Read) const -> Field_sample {
    const Surface_location place = at.location();
    const float2 heading = bearing(turn);
    const float2 beside(-heading.y, heading.x);
    return (*this)(plane_axis(place, heading) - metal::dot(float2(origin), heading), plane_axis(place, beside) - metal::dot(float2(origin), beside));
}

#endif
