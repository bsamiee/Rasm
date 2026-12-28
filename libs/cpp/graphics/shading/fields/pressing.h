#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "repeats.h"
#include "section.h"
#ifdef __METAL_VERSION__
#include "filtered.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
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
        2.0F,
        "How ribs cut both ways meet. They run on through each other at 0, swell out of level seams as cushions do at 1, and keep flat faces to straight mitres as the points of a knurl do at 2")
        SUBJECT(relief);
    float alternation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "What every other rib or block does: rise like its neighbors at 0, lie flat at one half, sink as far as they rise at 1")
        SUBJECT(pattern);
    float skew PARAMETER(parameter_unit_radian, -1.5F, 1.5F, "Turn of the second ribs from square to the first, as of the two spirals of a knurl") SUBJECT(pattern);
    uint32_t path FIELD("Field whose first two lanes give the distance across the ribs and along them, as beside a drawn seam or round a handle, counted from 1, 0 for straight ribs");
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
    auto operator()(Surface_location at, Pattern_period period, const device field_section_corner* drawn) const -> Dual<2>;
    auto operator()(Dual<2> x, Dual<2> y, const device field_section_corner* drawn) const -> Dual<2>;
    auto steps() const -> Pattern_steps;

private:
    auto pressed(Dual<2> across, Dual<2> along, const device field_section_corner* drawn) const -> Dual<2>;

public:
#endif
} field_pressing;

static_assert(sizeof(field_pressing) == 64U && alignof(field_pressing) == 8U && __builtin_offsetof(field_pressing, depth) == 36U);

#ifdef __METAL_VERSION__

struct Pressed_axis {
    Dual<2> place MEANING("Ribs passed from the origin");
    Alternated_moments rib;

    template <typename Section>
    [[gnu::always_inline]] static auto of(const Dual<2>& across, const float pitch, const Section drawn) -> Pressed_axis {
        const Dual<2> passed = across / pitch;
        return {passed, Repeated<Section>{drawn}.alternated(passed.value, Blur::of(passed.slope, passed.variance))};
    }

    template <auto Moment>
    auto mean(const float plain = 0.0F) const -> float3 {
        return float3(plain, rib.even.*Moment, rib.turned.*Moment);
    }

    template <auto Moment>
    auto product(const float3 plain = 0.0F, const float3 beside = 0.0F) const -> metal::float3x3 {
        const float2 own(rib.even.*Moment, rib.turned.*Moment);
        return {plain, float3(beside.y, own), float3(beside.z, own.yx)};
    }
};

struct Pressed_face {
    float level;
    float variance;
    float2 slope;
    float2 hidden MEANING("Variance of the slope each way");
    float2 bend;
    float twist;
    float shared MEANING("Covariance of the two slopes");

    auto toward(const Pressed_face other, const float share) const -> Pressed_face {
        return {
            metal::mix(level, other.level, share),
            metal::mix(variance, other.variance, share),
            metal::mix(slope, other.slope, share),
            metal::mix(hidden, other.hidden, share),
            metal::mix(bend, other.bend, share),
            metal::mix(twist, other.twist, share),
            metal::mix(shared, other.shared, share)
        };
    }

    static auto swelled(const Pressed_axis x, const Pressed_axis y, const float crossing, const float alternation) -> Pressed_face {
        const auto summed = [](const metal::float3x3 a, const metal::float3x3 b) { return metal::dot(a[0], b[0]) + metal::dot(a[1], b[1]) + metal::dot(a[2], b[2]); };
        const float both = 1.0F - crossing;
        const metal::float3x3 joined(float3(-both, both, 0.0F), float3(both, crossing - alternation, 0.0F), float3(0.0F, 0.0F, alternation));
        const auto across = x.mean<&Section_moments::height>(1.0F);
        const auto along = y.mean<&Section_moments::height>(1.0F);
        const auto rate_across = x.mean<&Section_moments::slope>();
        const auto rate_along = y.mean<&Section_moments::slope>();
        const auto heights = x.product<&Section_moments::square>(across, across);
        const auto beside = joined * y.product<&Section_moments::square>(along, along) * joined;
        const auto leaning = joined * y.product<&Section_moments::leaning>(0.0F, rate_along) * joined;
        const float level = metal::dot(across, joined * along);
        const float2 slope(metal::dot(rate_across, joined * along), metal::dot(across, joined * rate_along));
        const float2 power(summed(x.product<&Section_moments::power>(), beside), summed(joined * heights * joined, y.product<&Section_moments::power>()));
        return {
            level,
            metal::fdim(summed(heights, beside), level * level),
            slope,
            metal::fdim(power, slope * slope),
            float2(metal::dot(x.mean<&Section_moments::bend>(), joined * along), metal::dot(across, joined * y.mean<&Section_moments::bend>())),
            metal::dot(rate_across, joined * rate_along),
            summed(x.product<&Section_moments::leaning>(0.0F, rate_across), metal::transpose(leaning)) - slope.x * slope.y
        };
    }

    static auto mitred(const Pressed_axis x, const Pressed_axis y, const float2 levels, const float alternation) -> Pressed_face {
        constexpr float finest = 0x1p-20F;
        const Section_moments a = x.rib.even;
        const Section_moments b = y.rib.even;
        const float2 height(a.height, b.height);
        const float2 square(a.square, b.square);
        const float2 rate(a.slope, b.slope);
        const float apart = metal::length(float3(metal::sqrt(metal::fdim(square, height * height)), finest));
        const float standard = (height.y - height.x) / apart;
        const float density = normal_density(standard);
        const float turning = density / apart;
        const float2 share(normal_survival(-standard), normal_survival(standard));
        const float over = levels.x < 0.0F ? 0.0F : safe_div(1.0F, levels.y);
        const auto least = [&](const auto met, const auto product) { return over > 0.0F ? metal::max(met, product) : met; };
        const float level = least(metal::dot(share, height) - apart * density, height.x * height.y * over);
        const float energy = least(metal::dot(share, square) - (height.x + height.y) * apart * density, square.x * square.y * over * over);
        const float turned = metal::clamp(safe_div(x.rib.turned.height * y.rib.turned.height, height.x * height.y), -1.0F, 1.0F);
        const float kept = metal::mix(1.0F, turned, alternation);
        const float whole = kept * kept + alternation * alternation * (1.0F - turned * turned);
        const float2 slope = share * rate * kept;
        return {
            level * kept,
            metal::fdim(energy * whole, level * level * kept * kept),
            slope,
            metal::fdim(least(share, square.yx * (over * over)) * float2(a.power, b.power) * whole, slope * slope),
            (share * float2(a.bend, b.bend) - turning * rate * rate) * kept,
            turning * rate.x * rate.y * kept,
            -slope.x * slope.y
        };
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto field_pressing::steps() const -> Pattern_steps {
    const float2 step = (alternation > 0.0F ? 2.0F : 1.0F) * float2(pitch);
    const float2 way = bearing(skew);
    return {float2(step.x, pitch.y > 0.0F ? step.x * way.y / way.x : 0.0F), float2(0.0F, step.y / way.x), turn};
}

inline auto field_pressing::pressed(const Dual<2> across, const Dual<2> along, const device field_section_corner* const drawn) const -> Dual<2> {
    const auto figured = [&] {
        constexpr Section_moments even{.height = 1.0F, .square = 1.0F};
        const auto cut = [&](const Dual<2>& way, const float distance)
                             __attribute__((always_inline)) { return Pressed_axis::of(way, distance, drawn_section(drawn, corners.count, fillet / distance)); };
        const float2 lean = bearing(skew);
        const bool blocks = pitch.y > 0.0F;
        const float flat = blocks ? metal::saturate(crossing - 1.0F) : 0.0F;
        const Pressed_axis x = cut(across, pitch.x);
        const Pressed_axis y = blocks ? cut(along * lean.x - across * lean.y, pitch.y) : Pressed_axis{Dual<2>(), {even, even}};
        const auto swelled = [&] { return Pressed_face::swelled(x, y, metal::min(crossing, 1.0F), alternation); };
        const auto mitred = [&] { return Pressed_face::mitred(x, y, drawn_section(drawn, corners.count, fillet / pitch.x).levels(), alternation); };
        const Pressed_face face = flat <= 0.0F ? swelled() : flat >= 1.0F ? mitred() : swelled().toward(mitred(), flat);
        const float2 power = face.hidden + face.slope * face.slope;
        const auto sheared = Dual<2>::outer(x.place.slope, y.place.slope);
        const auto paired = sheared + metal::transpose(sheared);
        const auto along_each = [&](const float2 rate) { return Dual<2>::outer(x.place.slope, x.place.slope * rate.x) + Dual<2>::outer(y.place.slope, y.place.slope * rate.y); };
        return Dual<2>{
            depth * face.level,
            depth * (face.slope.x * x.place.slope + face.slope.y * y.place.slope),
            depth * (along_each(face.bend) + paired * face.twist + x.place.curvature * face.slope.x + y.place.curvature * face.slope.y),
            depth * depth * face.variance,
            depth * depth * (along_each(face.hidden) + paired * face.shared + x.place.slope_covariance * power.x + y.place.slope_covariance * power.y)
        };
    };
    return pitch.x > 0.0F && depth != 0.0F ? figured() : Dual<2>();
}

inline auto field_pressing::operator()(const Dual<2> x, const Dual<2> y, const device field_section_corner* const drawn) const -> Dual<2> {
    const float2 heading = bearing(turn);
    return pressed(x * heading.x + y * heading.y - metal::dot(float2(origin), heading), y * heading.x - x * heading.y - wedge(heading, float2(origin)), drawn);
}

inline auto field_pressing::operator()(const Surface_location at, const Pattern_period period, const device field_section_corner* const drawn) const -> Dual<2> {
    const float2 heading = bearing(turn);
    const metal::float2x2 axes = metal::transpose(pitch.y > 0.0F ? repeating(steps(), period).stated : repeating_lines(steps().along.x, period, turn).stated);
    return pressed(plane_axis(at, axes[0]) - metal::dot(float2(origin), heading), plane_axis(at, axes[1]) - wedge(heading, float2(origin)), drawn);
}

template <typename Read>
[[gnu::always_inline]] inline auto field_pressing::operator()(const Field_site at, const Read read) const -> Field_sample {
    const auto followed = [&] {
        const Field_sample course = read.before(path);
        const auto way = [&](const field_lane lane) {
            const Dual<2> own = course.lane(lane);
            return with<&Dual<2>::variance>(own, own.variance + metal::length_squared(own.slope) / 12.0F);
        };
        return (*this)(way(field_lane_x), way(field_lane_y), read.rows(corners));
    };
    return beyond_slope(path != 0U ? followed() : (*this)(at.location(), Pattern_period(at.period.xy), read.rows(corners)));
}

#endif
