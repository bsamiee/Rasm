#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "section.h"
#ifdef __METAL_VERSION__
#include "filtered.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/surfaces/location.h"
#include "sample.h"
#include "site.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct field_pressing {
    field_section_corner_rows corners MEANING("One rib as it is drawn from seam to seam, by rising place. The first corner stands on the seam. Fewer than 2 give an even round") SUBJECT(relief);
    packed_float2 pitch PARAMETER(
        parameter_unit_drawing, 0.0F, INFINITY, "Distance from seam to seam across the ribs and along them, in the unit of the place. A second distance of 0 runs the ribs on without end")
        SUBJECT(pattern);
    packed_float2 origin PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Place where two seams cross") SUBJECT(pattern);
    float turn PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction across the ribs") SUBJECT(pattern);
    float depth PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Rise of a height of 1 above the seams, below 0 for flutes that meet in ridges") SUBJECT(relief);
    float fillet PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Breadth to each side of every corner over which it is rounded off further, as by the tip of a tool") SUBJECT(relief);
    float crossing PARAMETER(parameter_unit_one,
        0.0F,
        1.0F,
        "Height where two seams cross. Ribs cut both ways lie as far below their seams there as they rise above them at 0, blocks and cushions stand apart in level seams at 1") SUBJECT(relief);
    float alternation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "What every other rib or block does: rise like its neighbors at 0, lie flat at one half, sink as far as they rise at 1")
        SUBJECT(pattern);
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
    auto operator()(Dual<2> across, Dual<2> along, const device field_section_corner* drawn) const -> Dual<2>;
#endif
} field_pressing;

static_assert(sizeof(field_pressing) == 56U && alignof(field_pressing) == 8U && __builtin_offsetof(field_pressing, depth) == 36U);

#ifdef __METAL_VERSION__

struct Pressed_axis {
    Dual<2> place MEANING("Ribs passed from the origin");
    float3 level MEANING("Mean of 1, of the section and of the section with every other rib turned over");
    float3 slope;
    float3 bend;
    metal::float3x3 heights MEANING("Mean products of those three");
    metal::float3x3 slopes;
    metal::float3x3 leanings MEANING("Mean products of a slope, by column, and a height");

    template <typename Section>
    [[gnu::always_inline]] static auto of(const Dual<2>& across, const float pitch, const Section rib, const bool turning) -> Pressed_axis {
        const Dual<2> place = across / pitch;
        const Blur blur = Blur::of(place.slope, place.variance);
        const Section_moments even = Section_mean::under(Repeated<Section>{rib}, place.value, blur).moments;
        const Section_moments turned = turning ? Section_mean::under(Repeated<Section, true>{rib}, place.value, blur).moments : Section_moments{};
        const float3 level(1.0F, even.height, turned.height);
        return {
            .place = place,
            .level = level,
            .slope = float3(0.0F, even.slope, turned.slope),
            .bend = float3(0.0F, even.bend, turned.bend),
            .heights = {level, float3(even.height, even.square, turned.square), float3(turned.height, turned.square, even.square)},
            .slopes = {float3(0.0F), float3(0.0F, even.power, turned.power), float3(0.0F, turned.power, even.power)},
            .leanings = {float3(0.0F), float3(even.slope, even.leaning, turned.leaning), float3(turned.slope, turned.leaning, even.leaning)}
        };
    }

    [[gnu::always_inline]] static auto endless() -> Pressed_axis {
        const float3 whole(1.0F);
        return {.level = whole, .slope = 0.0F, .bend = 0.0F, .heights = {whole, whole, whole}, .slopes = metal::float3x3(0.0F), .leanings = metal::float3x3(0.0F)};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto field_pressing::operator()(const Dual<2> across, const Dual<2> along, const device field_section_corner* const drawn) const -> Dual<2> {
    const auto figured = [&] {
        const auto cut = [&](const Dual<2>& way, const float distance) __attribute__((always_inline)) {
            return distance > 0.0F ? Pressed_axis::of(way, distance, drawn_section(drawn, corners.count, fillet / distance), alternation > 0.0F) : Pressed_axis::endless();
        };
        const auto summed = [](const metal::float3x3 a, const metal::float3x3 b) { return metal::dot(a[0], b[0]) + metal::dot(a[1], b[1]) + metal::dot(a[2], b[2]); };
        const Pressed_axis x = cut(across, pitch.x);
        const Pressed_axis y = cut(along, pitch.y);
        const float both = 1.0F - crossing;
        const metal::float3x3 joined(float3(-both, both, 0.0F), float3(both, crossing - alternation, 0.0F), float3(0.0F, 0.0F, alternation));
        const float level = metal::dot(x.level, joined * y.level);
        const float2 slope(metal::dot(x.slope, joined * y.level), metal::dot(x.level, joined * y.slope));
        const float2 bend(metal::dot(x.bend, joined * y.level), metal::dot(x.level, joined * y.bend));
        const float twist = metal::dot(x.slope, joined * y.slope);
        const metal::float3x3 beside = joined * y.heights * joined;
        const float square = summed(x.heights, beside);
        const float2 power(summed(x.slopes, beside), summed(joined * x.heights * joined, y.slopes));
        const float shared = summed(x.leanings, metal::transpose(joined * y.leanings * joined));
        const float2 hidden = metal::max(power - slope * slope, 0.0F);
        const auto sheared = Dual<2>::outer(x.place.slope, y.place.slope);
        const auto paired = sheared + metal::transpose(sheared);
        const auto along_each = [&](const float2 rate) { return Dual<2>::outer(x.place.slope, x.place.slope * rate.x) + Dual<2>::outer(y.place.slope, y.place.slope * rate.y); };
        return Dual<2>{
            depth * level,
            depth * (slope.x * x.place.slope + slope.y * y.place.slope),
            depth * (along_each(bend) + paired * twist + x.place.curvature * slope.x + y.place.curvature * slope.y),
            depth * depth * metal::max(square - level * level, 0.0F),
            depth * depth * (along_each(hidden) + paired * (shared - slope.x * slope.y) + x.place.slope_covariance * power.x + y.place.slope_covariance * power.y)
        };
    };
    return pitch.x > 0.0F && depth != 0.0F ? figured() : Dual<2>();
}

template <typename Read>
[[gnu::always_inline]] inline auto field_pressing::operator()(const Field_site at, const Read read) const -> Field_sample {
    const Surface_location place = at.location();
    const float2 heading = bearing(turn);
    const float2 beside(-heading.y, heading.x);
    const Dual<2> pressed = (*this)(plane_axis(place, heading) - metal::dot(float2(origin), heading), plane_axis(place, beside) - metal::dot(float2(origin), beside), read.rows(corners));
    return with<&Dual<2>::variance>(pressed, metal::fdim(pressed.variance, metal::length_squared(pressed.slope) / 12.0F));
}

#endif
