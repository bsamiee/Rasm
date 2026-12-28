#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "signed_distance.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) metal_spot_function_code : uint32_t {
    metal_spot_function_code_round,
    metal_spot_function_code_ellipse,
    metal_spot_function_code_diamond,
    metal_spot_function_code_square,
    metal_spot_function_code_line,
    metal_spot_function_code_wavy_line,
    metal_spot_function_code_cross
} metal_spot_function_code;

typedef struct periodic_pulse {
    float rise PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a period over which it rises");
    float hold PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a period it stays at its height, whose middle lies at a whole turn");
    float fall PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a period over which it falls");
} periodic_pulse;

static_assert(sizeof(periodic_pulse) == 12U && alignof(periodic_pulse) == 4U);

#ifdef __METAL_VERSION__
struct Shape_bounds {
    float2 half_size;
    float filled MEANING("Share of the box the figure covers");

    static auto disc(const float2 half_size) -> Shape_bounds { return {half_size, M_PI_4_F}; }

    static auto ring(const float radius, const float band) -> Shape_bounds {
        const float hole = metal::saturate(1.0F - safe_div(band, radius, 1.0F));
        return {float2(radius), M_PI_4_F * (1.0F - hole * hole)};
    }

    static auto box(const float2 half_size, const float radius = 0.0F) -> Shape_bounds { return {half_size, 1.0F - safe_div((1.0F - M_PI_4_F) * radius * radius, half_size.x * half_size.y)}; }

    static auto cross(const float2 half_size, const float arm) -> Shape_bounds { return {half_size, safe_div(arm * (half_size.x + half_size.y - arm), half_size.x * half_size.y)}; }
};

struct Disc_moments {
    float4 integral;
    metal::float2x4 slope;
    float spread;

    auto covered() const -> Dual<2> { return {integral.x, float2(slope[0].x, slope[1].x), metal::float2x2(0.0F), integral.x * (1.0F - integral.x)}; }

    auto first(const uint axis) const -> Dual<2> { return {integral[axis + 1U], float2(slope[0][axis + 1U], slope[1][axis + 1U])}; }

    auto bowl() const -> Dual<2> {
        const float power = 4.0F * metal::max(integral.w - metal::length_squared(integral.yz), 0.0F);
        return {integral.x - integral.w, float2(slope[0].x - slope[0].w, slope[1].x - slope[1].w), metal::float2x2(0.0F), 0.0F, power * spread};
    }
};
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PULSES]

static inline float pulse_level(const periodic_pulse pulse, const float turns) {
    const float from = turns + pulse.rise + 0.5F * pulse.hold;
    const float passed = from - __builtin_floorf(from);
    const float beyond = passed - pulse.rise - pulse.hold;
    const float rising = passed < pulse.rise ? passed / pulse.rise : 1.0F;
    const float falling = beyond <= 0.0F ? 0.0F : beyond < pulse.fall ? beyond / pulse.fall : 1.0F;
    return rising * rising * (3.0F - 2.0F * rising) * (1.0F - falling * falling * (3.0F - 2.0F * falling));
}

static inline float shadow_deviation(const float feather) { return feather > 0.5F ? feather : 0.5F; }

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__
namespace shading {

template <typename T, typename Passed, typename Level>
static inline auto periodic_mean(const T position, const float footprint, const T whole, const Passed passed, const Level level) -> T {
#pragma METAL fp math_mode(safe)
    constexpr float least = 0x1p-16F;
    const T at = metal::fract(position);
    const T first = at - 0.5F * footprint;
    const T last = at + 0.5F * footprint;
    const auto before = [&](const T point) { return metal::floor(point) * whole + passed(T(metal::fract(point))); };
    return footprint > least ? metal::saturate((before(last) - before(first)) / (last - first)) : level(at);
}

template <typename T>
static inline auto periodic_distance(const T level) -> T {
    return metal::abs(level - metal::round(level));
}

template <typename T>
static inline auto periodic_area(const T start, const T length, const float position, const float footprint) -> T {
    return periodic_mean(T(metal::fract(position) - start), footprint, length, [&](const T share) { return metal::min(share, length); }, [&](const T share) { return T(share < length); });
}

static inline auto strip_coverage(const float position, const float footprint, const float diameter) -> float {
    const float duty = metal::saturate(diameter);
    return periodic_area(-0.5F * duty, duty, position, footprint);
}

static inline auto with_coverage(const float4 color, const float coverage) -> float4 { return premultiply(color, metal::saturate(coverage)); }

}

template <typename T>
static inline auto pulse_mean(const periodic_pulse pulse, const T turns, const float footprint) -> T {
    const auto rising = [&](const T share) { return metal::saturate(share / metal::max(pulse.rise, FLT_MIN)); };
    const auto falling = [&](const T share) { return metal::saturate((share - pulse.rise - pulse.hold) / metal::max(pulse.fall, FLT_MIN)); };
    const auto ramp = [](const T share) { return share * share * (3.0F - 2.0F * share); };
    const auto grown = [](const T share) { return share * share * share * (1.0F - 0.5F * share); };
    const auto passed = [&](const T share) {
        const T up = rising(share);
        const T down = falling(share);
        return pulse.rise * grown(up) + metal::clamp(share - pulse.rise, T(0.0F), T(pulse.hold)) + pulse.fall * (down - grown(down));
    };
    const auto level = [&](const T share) { return ramp(rising(share)) * (1.0F - ramp(falling(share))); };
    return shading::periodic_mean(T(turns + pulse.rise + 0.5F * pulse.hold), footprint, T(pulse.hold + 0.5F * (pulse.rise + pulse.fall)), passed, level);
}

// --- [SHAPES]

static inline auto shape_coverage(const float distance, const float band) -> float { return band > 0.0F ? metal::saturate(0.5F - distance / band) : float(distance <= 0.0F); }

template <int N, typename Blend = float>
[[gnu::always_inline]] static inline auto shape_coverage(const Dual<N>& distance, const Blend blend = 0.0F) -> Dual<N> {
    const auto width = length(length(gradient(distance.without_unresolved_variance())), Dual<N>(blend));
    const auto edge = [&] { return smoothstep(-0.5F, 0.5F, -distance / max(width, 0x1p-60F)); };
    return metal::abs(distance.value) > 0.5F * width.value ? Dual<N>(float(distance.value < 0.0F)) : edge();
}

static inline auto shape_coverage(const Shape_sample<float> shape, const float growth, const float band) -> float {
    const float distance = shape.distance - growth;
    const float width = shape.width + 2.0F * growth;
    const float gap = metal::max(shape.gap - 2.0F * growth, 0.0F);
    const float beyond = gap < INFINITY ? shape_coverage(gap - distance, band) : 0.0F;
    return width > 0.0F ? metal::saturate(shape_coverage(distance, band) - (width < INFINITY ? shape_coverage(distance + width, band) : 0.0F) + beyond) : 0.0F;
}

template <typename Shape>
[[gnu::always_inline]] static inline auto shape_coverage(const Shape shape, const float2 point, const Shape_bounds bounds, const metal::float2x2 step = metal::float2x2(1.0F)) -> float {
    constexpr uint side = 3U;
    constexpr uint taps = side * side;
    const metal::float2x2 across = metal::transpose(step);
    const float2 pixel(metal::length(across[0]), metal::length(across[1]));
    const float2 inside = metal::max(metal::min(point + 0.5F * pixel, bounds.half_size) - metal::max(point - 0.5F * pixel, -bounds.half_size), 0.0F) / pixel;
    const float2 span = 2.0F * bounds.half_size / pixel;
    const float cut = 0.25F * (1.0F - bounds.filled) * span.x * span.y;
    const float resolved = metal::smoothstep(0.75F, 1.5F, metal::min(span.x, span.y)) * metal::smoothstep(0.0F, 0.1F, cut);
    const float averaged = bounds.filled * inside.x * inside.y;
    const auto drawn = [&]() __attribute__((always_inline)) {
        const float distance = shape_sample(shape, point).distance;
        const float reach = 0.5F * (metal::length(step[0]) + metal::length(step[1]));
        const auto edged = [&]() __attribute__((always_inline)) {
            const float sum = fold(Steps<taps>(), 0.0F, [&](const uint index, const float held) {
                const float2 cell = (float2(uint2(index % side, index / side)) + 0.5F) / float(side) - 0.5F;
                return held + Shape_contour::of(shape, point + step * cell).turned(across).area(float2(1.0F / float(side)));
            });
            return sum / float(taps);
        };
        return metal::abs(distance) >= reach ? float(distance < 0.0F) : edged();
    };
    return resolved > 0.0F ? metal::mix(averaged, drawn(), resolved) : averaged;
}

static inline auto outline_coverage(const float distance, const float width, const float band) -> float {
    const float overlap = 0.5F * (width + band) - metal::abs(distance);
    return band > 0.0F ? metal::saturate(metal::min(width, overlap) / band) : float(width > 0.0F && overlap >= 0.0F);
}

template <int N, typename Width, typename Blend = float>
[[gnu::always_inline]] static inline auto outline_coverage(const Dual<N>& center, const Width width, const Blend blend = 0.0F) -> Dual<N> {
    const Dual<N> radius = 0.5F * Dual<N>(width);
    const auto projected = [](const Dual<N>& field) { return length(gradient(field.without_unresolved_variance())); };
    const auto footprint = length(Dual_vector<3, N>{{{projected(center), projected(radius), Dual<N>(blend)}}});
    const float distance = metal::abs(center.value);
    const float edge = distance - radius.value;
    const auto partial = [&] {
        const Dual<N> span = max(footprint, 0x1p-60F);
        const auto narrow = [&] {
            const auto coordinates = Dual_vector<3, N>{{{center, radius, span}}} * (1.0F / span.value);
            const float2 at = coordinates.value().xy;
            const float area = metal::saturate(at.y * (3.0F - 12.0F * at.x * at.x - 4.0F * at.y * at.y));
            const float2 rate(-24.0F * at.x * at.y, 3.0F - 12.0F * metal::length_squared(at));
            const auto bend = -24.0F * metal::float2x2(at.yx, at);
            const float2 varying = -rate - bend * at;
            const metal::float3x3 curvature(float3(bend[0], varying.x), float3(bend[1], varying.y), float3(varying, metal::dot(at, rate - varying)));
            return composed<3>(Dual<3>(area, float3(rate, -metal::dot(at, rate)), curvature), coordinates);
        };
        return distance + radius.value < 0.5F * footprint.value ? narrow() : smoothstep(-0.5F, 0.5F, (radius - abs(center)) / span);
    };
    return radius.value <= 0.0F || edge > 0.5F * footprint.value ? Dual<N>() : edge < -0.5F * footprint.value ? Dual<N>(1.0F) : partial();
}

static inline auto defocus_fraction(const float distance, const float feather, const float power) -> float {
    const float reach = feather > 0.0F ? metal::saturate(distance / feather) : float(distance > 0.0F);
    return reach > 0.0F ? metal::fast::powr(reach, power) : 0.0F;
}

static inline auto blurred_coverage(const float distance, const float feather) -> float { return normal_survival(distance / shadow_deviation(feather)); }

static inline auto quad_corner(const uint corner) -> float2 { return float2(corner & 1U, corner >> 1U); }

static inline auto segment_corner(const float2 start, const float2 end, const float reach, const float2 side) -> float2 {
    const float2 heading = safe_normalize(end - start);
    const float2 along = metal::any(heading != 0.0F) ? heading : float2(1.0F, 0.0F);
    return metal::mix(start - reach * along, end + reach * along, side.x) + reach * (2.0F * side.y - 1.0F) * float2(-along.y, along.x);
}

// --- [OUTLINES]

template <typename Shape>
static inline auto shape_repeated(const Shape shape, const Shape_contour contour, const Outline_place place, const float period, const float offset = 0.0F) -> Shape_contour {
    const float step = place.period(period);
    const float turns = (place.along - offset) / step;
    const float own = step * (turns - metal::rint(turns));
    const auto drawn = [&](const float along) { return shape(Dual<2>(along, place.slope), Dual<2>(contour.distance, contour.slope)); };
    return Shape_contour::of(shape_union(drawn(own), drawn(own - metal::copysign(step, own)), 0.0F));
}

static inline auto dashed_outline(
    const Shape_contour contour, const Outline_place place, const float width, const float2 dash, const float roundness, const float offset = 0.0F, const float pixel = 1.0F) -> float {
    const float step = place.period(dash.x + dash.y);
    const float length = step * dash.x / (dash.x + dash.y);
    const float corner = 0.5F * roundness * metal::min(length, width);
    const float footprint = pixel * (metal::abs(place.slope.x) + metal::abs(place.slope.y));
    const float resolved = corner > 0.0F ? metal::saturate(metal::min(length, step - length) / footprint - 1.0F) : 0.0F;
    const auto averaged = [&] {
        const float filled = 1.0F - safe_div((4.0F - M_PI_F) * corner * corner, length * width);
        return contour.outlined(width).area(float2(pixel)) * shading::strip_coverage((place.along - offset) / step, footprint / step, filled * length / step);
    };
    const auto drawn = [&] { return shape_repeated(rounded_box(0.5F * float2(length, width), corner), contour, place, step, offset).area(float2(pixel)); };
    return resolved > 0.0F ? metal::mix(averaged(), drawn(), resolved) : averaged();
}

// --- [DISCS]

template <typename T>
static inline auto disc_coverage(const T diameter, const float aspect) -> T {
    const float height = metal::abs(aspect);
    const T radius = metal::clamp(diameter, T(0.0F), T(metal::length(float2(1.0F, height))));
    const auto chord = [&](const T distance) { return metal::sqrt(metal::max(radius - distance, T(0.0F)) * (radius + distance)); };
    const T reach = metal::min(radius, T(1.0F));
    const T knee = metal::min(chord(T(height)), reach);
    const auto integrated = [&] {
        const T low = chord(knee);
        const T high = chord(reach);
        const T angle = metal::precise::atan2(low * reach - knee * high, low * high + knee * reach);
        const T area = knee + safe_div(high * reach - low * knee + radius * radius * angle, T(2.0F * height));
        return metal::select(metal::saturate(area), reach, knee >= reach);
    };
    return metal::all(knee >= reach) ? reach : integrated();
}

static inline auto disc_moments(const Dual<2> x, const Dual<2> y) -> Disc_moments {
    constexpr float thinnest = 0x1p-6F;
    const float2 at(x.value, y.value);
    const float2 dx(x.slope.x, y.slope.x);
    const float2 dy(x.slope.y, y.slope.y);
    const float spread = 0.5F * (metal::length_squared(dx) + metal::length_squared(dy));
    const float handed = metal::copysign(1.0F, wedge(dx, dy));
    const bool wide = metal::length_squared(dx) >= metal::length_squared(dy);
    const float2 longer = wide ? dx : dy;
    const float square = metal::max(metal::length_squared(longer), FLT_MIN);
    const float aspect = metal::abs(wedge(dx, dy)) / square;
    const float direction = wide ? handed : -handed;
    const auto turn = [&](const float2 u, const float2 v, const float2 pad) {
        const float2 first = wide ? u : u + pad;
        const float2 last = wide ? v + pad : v;
        return handed > 0.0F ? metal::float2x2(first, last) : metal::float2x2(last, first);
    };
    const auto transverse = [&](const float2 edge) { return direction * float2(-edge.y, edge.x); };
    const float pad = metal::max(thinnest - aspect, 0.0F);
    const metal::float2x2 turned = turn(dx, dy, pad * transverse(longer));
    const auto change = [&](const int axis) {
        const float2 u(x.curvature[axis].x, y.curvature[axis].x);
        const float2 v(x.curvature[axis].y, y.curvature[axis].y);
        const float2 lengthwise = wide ? u : v;
        const float rate = (handed * (wedge(u, dy) + wedge(dx, v)) - aspect * 2.0F * metal::dot(longer, lengthwise)) / square;
        return turn(u, v, pad > 0.0F ? pad * transverse(lengthwise) - rate * transverse(longer) : float2(0.0F));
    };
    const metal::float2x2 horizontal = change(0);
    const metal::float2x2 vertical = change(1);
    const Disc_moments none{float4(0.0F), metal::float2x4(0.0F), spread};
    const auto corner = [](const uint index) { return float2(((index + 1U) >> 1U) & 1U, (index >> 1U) & 1U) - 0.5F; };
    const auto triangle = [&](const float2 u, const float2 v) {
        const float doubled = wedge(u, v);
        const float2 offset = doubled * (u + v) / 6.0F;
        const float area = 0.5F * doubled;
        const float second = metal::length_squared(at) * area + 2.0F * metal::dot(at, offset) + doubled * (metal::dot(u, u + v) + metal::length_squared(v)) / 12.0F;
        return float4(area, at * area + offset, second);
    };
    const auto arc = [&](const float2 a, const float2 b) {
        constexpr float narrow = 0.25F;
        const float2 from = safe_normalize(a);
        const float2 to = safe_normalize(b);
        const float2 normal(to.y - from.y, from.x - to.x);
        const float angle = metal::precise::atan2(wedge(from, to), metal::dot(from, to));
        const float squared = angle * angle;
        const float sine = metal::sin(angle);
        const float2 remainder = squared * (float2(1.0F, 11.0F) / 10080.0F - squared * float2(1.0F, 43.0F) / 725760.0F);
        const float2 segment = metal::abs(angle) < narrow ? angle * squared * (1.0F / 12.0F + squared * (remainder - 1.0F / float2(240.0F, 80.0F)))
                                                          : float2(0.5F * (angle - sine), 0.25F * angle - sine * (2.0F + metal::cos(angle)) / 12.0F);
        return triangle(from - at, to - at) + float4(segment.x, normal * metal::length_squared(normal) / 12.0F, segment.y);
    };
    const auto walked = [&](const uint index, const Disc_moments sum) {
        const float2 origin = corner(index);
        const float2 step = corner(index + 1U) - origin;
        const float2 start = turned * origin;
        const float2 edge = turned * step;
        const float2 a = at + start;
        const float2 b = a + edge;
        const float squared = metal::length_squared(edge);
        const float middle = -metal::dot(a, edge) / squared;
        const float miss = wedge(a, edge);
        const float half_chord = metal::sqrt(metal::max(squared - miss * miss, 0.0F)) / squared;
        const float first = metal::saturate(middle - half_chord);
        const float last = metal::saturate(middle + half_chord);
        const float2 enter = start + first * edge;
        const float2 leave = start + last * edge;
        const auto crossed = [&] {
            const float4 piece = (first > 0.0F ? arc(a, at + enter) : float4(0.0F)) + triangle(enter, leave) + (last < 1.0F ? arc(at + leave, b) : float4(0.0F));
            const float2 midpoint = at + 0.5F * (enter + leave);
            const float2 chord = (last - first) * edge;
            const float4 average(1.0F, midpoint, metal::length_squared(midpoint) + metal::length_squared(chord) / 12.0F);
            const float4 tilt = float4(0.0F, chord, 2.0F * metal::dot(midpoint, chord)) / 12.0F;
            const auto flux = [&](const float2 shift, const metal::float2x2 bend) {
                const float2 drift = bend * step;
                const float2 motion = shift + bend * origin + 0.5F * (first + last) * drift;
                return average * wedge(motion, chord) + tilt * ((last - first) * wedge(drift, chord));
            };
            return Disc_moments{sum.integral + piece, sum.slope + metal::float2x4(flux(dx, horizontal), flux(dy, vertical)), spread};
        };
        return last > first ? crossed() : Disc_moments{sum.integral + arc(a, b), sum.slope, spread};
    };
    const float reach = 0.5F * (metal::length(turned[0]) + metal::length(turned[1]));
    const float distance = metal::length(at);
    const float extent = metal::determinant(turned);
    const auto normalized = [&](const Disc_moments sum) {
        const float scale = 1.0F / extent;
        const float4 mean = sum.integral * scale;
        const auto rate = [&](const metal::float2x2 bend, const float4 flux) {
            const float4 derivative = (flux - mean * (wedge(bend[0], turned[1]) + wedge(turned[0], bend[1]))) * scale;
            return float4(mean.x > 0.0F && mean.x < 1.0F ? derivative.x : 0.0F, derivative.yz, derivative.w);
        };
        return Disc_moments{float4(metal::saturate(mean.x), mean.yz, mean.w), metal::float2x4(rate(horizontal, sum.slope[0]), rate(vertical, sum.slope[1])), spread};
    };
    const auto cut = [&] {
        const Disc_moments sum = fold(Steps<4>(), none, walked);
        return normalized(sum);
    };
    const auto whole = [&] {
        const float2 rate = 2.0F * (x.value * x.slope + y.value * y.slope) + (x.curvature * x.slope + y.curvature * y.slope) / 6.0F;
        return Disc_moments{float4(1.0F, at, metal::length_squared(at) + spread / 6.0F), metal::float2x4(float4(0.0F, dx, rate.x), float4(0.0F, dy, rate.y)), spread};
    };
    const float2 nearest = 0.5F * extent - metal::abs(float2(wedge(at, turned[0]), wedge(at, turned[1]))) - float2(metal::length(turned[0]), metal::length(turned[1]));
    const auto inside = [&] { return normalized({float4(M_PI_F, 0.0F, 0.0F, 0.5F * M_PI_F), metal::float2x4(0.0F), spread}); };
    return distance >= 1.0F + reach ? none : distance <= 1.0F - reach ? whole() : metal::all(nearest >= 0.0F) ? inside() : cut();
}

static inline auto disc_moments(const float2 at, const float2 dx, const float2 dy) -> Disc_moments { return disc_moments(Dual<2>(at.x, float2(dx.x, dy.x)), Dual<2>(at.y, float2(dx.y, dy.y))); }

static inline auto soft_disc_share(const float softness) -> float {
    constexpr float smoothstep_square = 0.3F;
    return 1.0F - softness * (1.0F - smoothstep_square * softness);
}

static inline auto soft_disc_coverage(const float radius, const float2 offset, const float softness, const float2 footprint) -> float {
    const float width = softness * radius;
    const float resolved = metal::saturate(width / metal::max(footprint.x, footprint.y) - 1.0F);
    const float distance = metal::length(offset);
    const auto hard = [&] {
        const float mean = radius * metal::sqrt(soft_disc_share(softness));
        return mean > 0.0F ? disc_moments(offset / mean, float2(footprint.x / mean, 0.0F), float2(0.0F, footprint.y / mean)).covered().value : 0.0F;
    };
    const float soft = resolved > 0.0F ? 1.0F - metal::smoothstep(radius - width, radius, distance) : 0.0F;
    return resolved < 1.0F ? metal::mix(hard(), soft, resolved) : soft;
}

// --- [SPOTS]

static inline auto spot_threshold(const metal_spot_function_code spot, const float2 at) -> float {
    constexpr float flattened = 1.6F * M_1_PI_F;
    constexpr float swing = 0.5F;
    const float2 offset = 2.0F * metal::fract(at) - 1.0F;
    const float2 magnitude = metal::abs(offset);
    const auto disc = [&](const float aspect) { return disc_coverage(metal::length(offset * float2(1.0F, aspect)), aspect); };
    const auto wavy = [&] {
        const float wave = offset.y - swing * metal::sinpi(offset.x);
        return metal::abs(wave - 2.0F * metal::rint(0.5F * wave));
    };
    const float largest = metal::max(magnitude.x, magnitude.y);
    const float outside = 1.0F - metal::min(magnitude.x, magnitude.y);
    switch (spot) {
    case metal_spot_function_code_round:
        return disc(1.0F);
    case metal_spot_function_code_ellipse:
        return disc(flattened);
    case metal_spot_function_code_diamond:
        return trapezoid_cdf(magnitude.x + magnitude.y, float2(1.0F));
    case metal_spot_function_code_square:
        return largest * largest;
    case metal_spot_function_code_line:
        return magnitude.y;
    case metal_spot_function_code_wavy_line:
        return wavy();
    case metal_spot_function_code_cross:
        return 1.0F - outside * outside;
    }
}

static inline auto spot_coverage(const metal_spot_function_code spot, const float2 point, const float level, const metal_packed_float3x2 screen, const float onset = 0.0F) -> float {
    constexpr float nyquist = 0.5F;
    const float tone = onset < 1.0F ? metal::saturate((level - onset) / (1.0F - onset)) : float(level >= onset);
    const auto frame = transform(screen);
    const float resolved = 1.0F - metal::smoothstep(0.5F * nyquist, nyquist, metal::max(metal::length(frame[0]), metal::length(frame[1])));
    const auto screened = [&] {
        const float2 at = frame * float3(point, 1.0F);
        const auto contrast = [&](const float2 step) { return metal::abs(spot_threshold(spot, at + 0.5F * step) - spot_threshold(spot, at - 0.5F * step)); };
        const float2 widths(contrast(frame[0]), contrast(frame[1]));
        return metal::mix(tone, trapezoid_cdf(tone - spot_threshold(spot, at) + 0.5F * (widths.x + widths.y), widths), resolved);
    };
    return tone > 0.0F && tone < 1.0F && resolved > 0.0F ? screened() : tone;
}
#endif
