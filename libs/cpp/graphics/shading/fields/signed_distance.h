#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "chain.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "noise.h"
#include "symmetry.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __METAL_VERSION__
constexpr constant float squircle_exponent = 3.2588473F;
constexpr constant float squircle_extent = 1.52866495F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) metal_distance_field_code : uint32_t {
    metal_distance_field_code_empty,
    metal_distance_field_code_ellipse,
    metal_distance_field_code_box,
    metal_distance_field_code_polygon,
    metal_distance_field_code_ring,
    metal_distance_field_code_cross,
    metal_distance_field_code_heart,
    metal_distance_field_code_triangle,
    metal_distance_field_code_capsule,
    metal_distance_field_code_picture MEANING("Distance read from a picture of the caller: half its size, its slot and the width of its lines, 0 for a filled figure"),
    metal_distance_field_code_repeated MEANING("Next steps read at the nearest copy of a pattern, with both steps of it and the middle of a figure as the frame"),
    metal_distance_field_code_placed,
    metal_distance_field_code_inverted,
    metal_distance_field_code_banded MEANING("Outline on top of the stack as a line of the width given"),
    metal_distance_field_code_union,
    metal_distance_field_code_difference,
    metal_distance_field_code_intersection,
    metal_distance_field_code_morph
} metal_distance_field_code;

typedef enum __attribute__((enum_extensibility(closed))) metal_field_limit : uint32_t { metal_field_limit_stack = 8U, metal_field_limit_instructions = 1024U } metal_field_limit;

typedef struct metal_field_program_parameters {
    uint32_t count;
    uint32_t depth;
} metal_field_program_parameters;

typedef struct metal_field_instruction_parameters {
    metal_distance_field_code operation;
    metal_packed_float3x2 frame;
    packed_float4 first;
    packed_float4 second;
} metal_field_instruction_parameters;

typedef struct metal_focus_parameters {
    metal_field_program_parameters program;
    float feather;
    int32_t power;
    float cap;
} metal_focus_parameters;

static_assert(sizeof(metal_field_program_parameters) == 8U && alignof(metal_field_program_parameters) == 4U);
static_assert(sizeof(metal_field_instruction_parameters) == 60U && alignof(metal_field_instruction_parameters) == 4U);
static_assert(sizeof(metal_focus_parameters) == 20U && alignof(metal_focus_parameters) == 4U);

#ifdef __METAL_VERSION__
template <typename Number>
struct Shape_sample {
    Number distance;
    float width;
};

template <typename Number>
Shape_sample(Number, float) -> Shape_sample<Number>;

struct Shape_contour {
    float distance;
    float2 slope;
    float width = INFINITY;

    template <typename Shape>
    static auto of(const Shape shape, const float2 point) -> Shape_contour {
        const auto at = Dual_vector<2, 2>::variables(point);
        const auto drawn = shape(at[0], at[1]);
        return {drawn.distance.value, drawn.distance.slope, drawn.width};
    }

    static auto around(const float2 offset, const float radius) -> Shape_contour { return {metal::length(offset) - radius, safe_normalize(offset), 2.0F * radius}; }

    auto turned(const metal::float2x2 frame) const -> Shape_contour { return {distance, frame * slope, width}; }

    auto grown(const float reach) const -> Shape_contour { return {distance - reach, slope, width + 2.0F * reach}; }

    auto outlined(const float line) const -> Shape_contour { return {metal::abs(distance) - 0.5F * line, metal::copysign(1.0F, distance) * slope, line}; }

    auto area(const float2 pixel = float2(1.0F)) const -> float {
        const float2 reach = pixel * (metal::any(slope != 0.0F) ? metal::abs(slope) : float2(0.0F, 1.0F));
        const float level = 0.5F * (reach.x + reach.y) - distance;
        return width > 0.0F ? trapezoid_cdf(level, reach) - trapezoid_cdf(level - width, reach) : 0.0F;
    }
};

struct Outline_place {
    float along;
    float2 slope;
    float length;

    auto period(const float wanted) const -> float { return length / metal::max(metal::rint(length / wanted), 1.0F); }
};

template <typename Carried>
struct Shape_join {
    float reach;
    Carried carried;
    float distance = INFINITY;
    float2 slope = float2(0.0F);
    float width = 0.0F;
    float weight = 0.0F;

    auto counts(const float outside) const -> bool { return outside <= metal::max(distance, 0.0F) + 2.0F * reach; }

    [[gnu::always_inline]] auto joined(const Shape_contour shape, const Carried held) const -> Shape_join {
        const auto share = [&](const float lead) { return reach > 0.0F ? metal::exp2(6.0F * lead / reach) : float(lead == 0.0F); };
        const auto merged = [&]() __attribute__((always_inline)) -> Shape_join {
            const float nearest = metal::min(distance, shape.distance);
            const float kept = share(nearest - distance);
            const float added = share(nearest - shape.distance);
            return {reach, kept * carried + added * held, nearest, kept * slope + added * shape.slope, shape.distance < distance ? shape.width : width, kept * weight + added};
        };
        return shape.distance < INFINITY ? merged() : *this;
    }

    auto contour() const -> Shape_contour { return {weight > 0.0F ? distance - reach / 6.0F * metal::log2(weight) : distance, safe_div(1.0F, weight) * slope, width}; }

    [[gnu::always_inline]] auto mixed() const -> Carried { return safe_div(1.0F, weight) * carried; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [NUMBERS]

static inline auto primal(const float level) -> float { return level; }

template <int N>
static inline auto primal(const Dual<N> level) -> float {
    return level.value;
}

static inline auto abs(const float level) -> float { return metal::abs(level); }

static inline auto sqrt(const float level) -> float { return metal::sqrt(level); }

static inline auto powr(const float level, const float exponent) -> float { return metal::fast::powr(level, exponent); }

static inline auto min(const float first, const float second) -> float { return metal::min(first, second); }

static inline auto max(const float first, const float second) -> float { return metal::max(first, second); }

static inline auto length(const float x, const float y) -> float { return metal::length(float2(x, y)); }

static inline auto chained(const Dual<2> level, const float, const float) -> float { return level.value; }

template <int N>
static inline auto chained(const Dual<2> level, const Dual<N> x, const Dual<N> y) -> Dual<N> {
    return composed<2>(level, Dual_vector<2, N>{{{x, y}}});
}

// --- [GEOMETRY]

static inline auto segment_side(const float2 point, const float2 start, const float2 end) -> float { return wedge(end - start, point - start); }

template <typename Number>
static inline auto segment_distance_squared(const Number x, const Number y, const float2 start, const float2 end) -> Number {
    const float2 edge = end - start;
    const float2 rate = edge * safe_div(1.0F, metal::length_squared(edge));
    const Number across = x - start.x;
    const Number up = y - start.y;
    const Number along = min(max(across * rate.x + up * rate.y, 0.0F), 1.0F);
    const Number beside = across - along * edge.x;
    const Number above = up - along * edge.y;
    return beside * beside + above * above;
}

template <typename Number>
static inline auto corner_distance(const Number x, const Number y) -> Number {
    return length(max(x, 0.0F), max(y, 0.0F)) + min(max(x, y), 0.0F);
}

static inline auto field_extent(const float2 extent) -> float2 { return float2(extent.x, extent.y > 0.0F && metal::isfinite(extent.y) ? extent.y : extent.x); }

static inline auto hexagon_rounded(const float2 axial) -> float2 {
    const float3 cube = float3(axial, -axial.x - axial.y);
    const float3 rounded = metal::round(cube);
    const float3 error = metal::abs(rounded - cube);
    const bool fix_x = error.x > metal::max(error.y, error.z);
    return metal::select(rounded.xy, -rounded.yx - rounded.z, bool2(fix_x, !fix_x && error.y > error.z));
}

// --- [OPERATORS]

template <typename Number>
static inline auto smooth_minimum(const Number first, const Number second, const float smoothing) -> Number {
    const Number low = min(first, second);
    const Number overlap = smoothing - abs(first - second);
    return primal(overlap) > 0.0F ? low - overlap * overlap * (0.25F / smoothing) : low;
}

template <typename Number>
static inline auto smooth_maximum(const Number first, const Number second, const float smoothing) -> Number {
    return -smooth_minimum(-first, -second, smoothing);
}

template <int N>
[[gnu::always_inline]] static inline auto exponential_maximum(const Dual<N>& first, const Dual<N>& second, const float rounding, const float least = -INFINITY) -> Dual<N> {
    const bool later = second.value > first.value;
    const Dual<N> high = select(first, second, later);
    const Dual<N> low = select(second, first, later);
    const auto rounded = [&]() __attribute__((always_inline)) {
        const float2 scaled = metal::exp((float2(low.value, least) - high.value) / rounding);
        const float total = 1.0F + (scaled.x - scaled.y);
        const float2 share = float2(1.0F, scaled.x) / total;
        const float2 power = share * share;
        const metal::vec<float, N> slope = share.x * high.slope + share.y * low.slope;
        const auto bent = [&](const Dual<N>& side) __attribute__((always_inline)) { return side.curvature + Dual<N>::outer(side.slope, (side.slope - slope) / rounding); };
        return Dual<N>{
            high.value + rounding * metal::log(total),
            slope,
            share.x * bent(high) + share.y * bent(low),
            metal::dot(power, float2(high.variance, low.variance)),
            power.x * high.slope_covariance + power.y * low.slope_covariance
        };
    };
    return rounding > 0.0F && low.value > least ? rounded() : high;
}

template <typename Number>
static inline auto onion(const Number level, const float thickness) -> Number {
    return abs(level) - 0.5F * thickness;
}

// --- [SHAPES]

static inline auto superellipse(const float2 extent, const float exponent) {
    return [=](const auto x, const auto y) {
        const float2 inverse = 1.0F / extent;
        const float interior = metal::min(extent.x, extent.y);
        const auto across = abs(x) * inverse.x;
        const auto up = abs(y) * inverse.y;
        const auto longest = max(across, up);
        const auto measured = [&] {
            const bool round = exponent == 2.0F;
            const bool radial = exponent < 1.0F;
            const float2 rate = primal(across) >= primal(up) ? inverse : inverse.yx;
            const auto ratio = max(min(across, up) / longest, FLT_MIN);
            const auto bend = round ? ratio : powr(ratio, radial ? exponent : exponent - 1.0F);
            const auto sum = 1.0F + (radial ? bend : ratio * bend);
            const auto root = round ? sqrt(sum) : powr(sum, 1.0F / exponent);
            const auto norm = longest * root;
            const auto unit = radial ? length(x, y) / norm : sum / (root * sqrt(rate.x * rate.x + bend * bend * (rate.y * rate.y)));
            const auto inside = min(norm, 1.0F);
            return (norm - 1.0F) * (interior + inside * inside * (3.0F - 2.0F * inside) * (unit - interior));
        };
        return Shape_sample{primal(longest) > 0.0F ? measured() : decltype(measured())(-interior), 2.0F * interior};
    };
}

static inline auto rounded_box(const float2 extent, const float radius, const float exponent = 2.0F) {
    return [=](const auto x, const auto y) {
        const auto across = abs(x) - (extent.x - radius);
        const auto up = abs(y) - (extent.y - radius);
        const bool curved = exponent != 2.0F && radius > 0.0F && metal::min(primal(across), primal(up)) > 0.0F;
        return Shape_sample{curved ? superellipse(float2(radius), exponent)(across, up).distance : corner_distance(across, up) - radius, 2.0F * metal::min(extent.x, extent.y)};
    };
}

static inline auto superellipse_ring(const float2 extent, const float exponent, const float band) {
    return [=](const auto x, const auto y) { return Shape_sample{onion(superellipse(extent, exponent)(x, y).distance + 0.5F * band, band), band}; };
}

static inline auto cross_bars(const float2 extent, const float arm, const float radius) {
    return
        [=](const auto x, const auto y) { return Shape_sample{min(rounded_box(float2(extent.x, arm), radius)(x, y).distance, rounded_box(float2(arm, extent.y), radius)(x, y).distance), 2.0F * arm}; };
}

static inline auto triangle(const float2 extent, const float apex, const float roundness) {
    return [=](const auto x, const auto y) {
        const metal::float3x2 corners(-extent, float2(extent.x, -extent.y), float2(apex * extent.x, extent.y));
        const float3 sides(metal::distance(corners[1], corners[2]), metal::distance(corners[2], corners[0]), metal::distance(corners[0], corners[1]));
        const float inverse = 1.0F / (sides.x + sides.y + sides.z);
        const float twice_area = 4.0F * extent.x * extent.y;
        const float2 incenter = corners * sides * inverse;
        const auto drawn = [&](const int index) { return metal::mix(incenter, corners[index], 1.0F - roundness); };
        const float2 a = drawn(0);
        const float2 b = drawn(1);
        const float2 c = drawn(2);
        const float2 point(primal(x), primal(y));
        const auto apart = [&](const float2 start, const float2 end) { return segment_distance_squared(x, y, start, end); };
        const auto nearest = sqrt(min(min(apart(a, b), apart(b, c)), apart(c, a)));
        const bool inside = metal::min3(segment_side(point, a, b), segment_side(point, b, c), segment_side(point, c, a)) > 0.0F;
        return Shape_sample{(inside ? -nearest : nearest) - roundness * twice_area * inverse, twice_area / metal::max3(sides.x, sides.y, sides.z)};
    };
}

static inline auto capsule(const float2 start, const float2 end, const float from, const float to) {
    return [=](const auto x, const auto y) {
        const float2 axis = end - start;
        const float2 rate = axis * safe_div(1.0F, metal::length_squared(axis));
        const float lean = from - to;
        const float slant = metal::sqrt(metal::max(metal::length_squared(axis) - lean * lean, 0.0F));
        const auto across = x - start.x;
        const auto up = y - start.y;
        const auto beside = abs(across * rate.y - up * rate.x);
        const auto along = across * rate.x + up * rate.y;
        const float place = slant > 0.0F ? primal(along) - lean * primal(beside) / slant : float(lean < 0.0F);
        const auto distance = place <= 0.0F ? length(across, up) - from : place >= 1.0F ? length(x - end.x, y - end.y) - to : beside * slant + along * lean - from;
        return Shape_sample{distance, 2.0F * metal::mix(from, to, metal::saturate(place))};
    };
}

template <typename Shape>
static inline auto stretched(const Shape shape, const float2 scale) {
    return [=](const auto x, const auto y) {
        const float2 inverse = 1.0F / scale;
        const float narrow = metal::min(scale.x, scale.y);
        const auto even = [&] {
            const auto drawn = shape(x * inverse.x, y * inverse.x);
            return Shape_sample{drawn.distance * narrow, drawn.width * narrow};
        };
        const auto uneven = [&] {
            const auto drawn = shape(Dual<2>(primal(x) * inverse.x, float2(inverse.x, 0.0F)), Dual<2>(primal(y) * inverse.y, float2(0.0F, inverse.y)));
            const Dual<2> steepness = length(gradient(drawn.distance));
            return Shape_sample{chained(steepness.value > 0.0F ? drawn.distance / steepness : drawn.distance * narrow, x, y), drawn.width * narrow};
        };
        return scale.x == scale.y ? even() : uneven();
    };
}

static inline auto star_polygon(const float2 extent, const float sides, const float inset, const float roundness) {
    return stretched(
        [=](const auto x, const auto y) {
            const float2 half_sector = bearing(M_PI_F / sides);
            const float valley = half_sector.x * (1.0F - inset);
            const float2 turn = bearing(math_tau / sides * metal::rint(metal::precise::atan2(primal(x), primal(y)) * sides / math_tau));
            const auto across = abs(x * turn.x - y * turn.y);
            const auto up = x * turn.y + y * turn.x;
            const float2 tip(0.0F, 1.0F - roundness);
            const float2 notch = tip.y * valley * half_sector.yx;
            const auto apart = sqrt(segment_distance_squared(across, up, tip, notch));
            return Shape_sample{(segment_side(float2(primal(across), primal(up)), tip, notch) < 0.0F ? -apart : apart) - roundness, 1.0F + valley};
        },
        field_extent(extent));
}

static inline auto heart(const float2 extent) {
#pragma METAL fp math_mode(safe)
    constexpr float2 lobe(0.25F, 0.75F);
    constexpr float radius = 0.25F * M_SQRT2_F;
    return stretched(
        [=](const auto x, const auto y) {
            const auto across = abs(x);
            const auto up = y + 0.5F * (lobe.y + radius);
            const auto sum = across + up;
            const auto pointed = [&] {
                const auto foot = max(sum, 0.0F) * 0.5F;
                const auto below = up - 1.0F;
                const auto apart = sqrt(min((across - foot) * (across - foot) + (up - foot) * (up - foot), across * across + below * below));
                return primal(across) < primal(up) ? -apart : apart;
            };
            return Shape_sample{primal(sum) > 1.0F ? length(across - lobe.x, up - lobe.y) - radius : pointed(), 2.0F * radius};
        },
        field_extent(extent) / (lobe.x + radius));
}

// --- [RECTANGLES]

static inline auto corner_extent(const float2 half_size, const float radius) -> float { return metal::clamp(radius, 0.0F, metal::max(metal::min(half_size.x, half_size.y), 0.0F)); }

static inline auto corner_radius(const float4 radii, const float2 local) -> float {
    const float2 sides = metal::select(radii.xz, radii.yw, local.x > 0.0F);
    return metal::select(sides.x, sides.y, local.y > 0.0F);
}

struct Rounded_corner {
    float extent;
    float exponent;

    static auto of(const float2 half_size, const float radius, const float smoothness) -> Rounded_corner {
        const float sides = safe_div(metal::min(half_size.x, half_size.y), radius, squircle_extent);
        const float share = smoothness * metal::saturate((sides - 1.0F) / (squircle_extent - 1.0F));
        return {corner_extent(half_size, radius * metal::mix(1.0F, squircle_extent, share)), metal::mix(2.0F, squircle_exponent, share)};
    }

    auto length() const -> float {
        const float bend = exponent - 2.0F;
        return extent * (M_PI_2_F + bend * (0.15158887F + bend * (0.0069471353F * bend - 0.043099259F)));
    }

    auto passed(const float turn) const -> float {
        const float bend = exponent - 2.0F;
        const float2 waves(-0.012781819F + bend * (0.0049417172F - 0.0013335692F * bend), -0.00085005F);
        return turn + bend * metal::dot(waves, metal::sinpi(turn * float2(2.0F, 4.0F)));
    }
};

struct Rounded_rectangle {
    float2 half_size;
    float4 radii;
    float smoothness;

    template <typename Number>
    auto operator()(const Number x, const Number y) const -> Shape_sample<Number> {
        const Rounded_corner corner = Rounded_corner::of(half_size, corner_radius(radii, float2(primal(x), primal(y))), smoothness);
        return rounded_box(half_size, corner.extent, corner.exponent)(x, y);
    }

    auto quarter(const float2 side) const -> float {
        const Rounded_corner corner = Rounded_corner::of(half_size, corner_radius(radii, side), smoothness);
        return half_size.x + half_size.y - 2.0F * corner.extent + corner.length();
    }

    auto length() const -> float { return quarter(float2(1.0F, -1.0F)) + quarter(float2(1.0F)) + quarter(float2(-1.0F, 1.0F)) + quarter(float2(-1.0F)); }

    auto place(const float2 local, const Shape_contour contour) const -> Outline_place {
        const float whole = length();
        const Rounded_corner corner = Rounded_corner::of(half_size, corner_radius(radii, local), smoothness);
        const float inverse = safe_div(1.0F, metal::length(contour.slope));
        const float2 outward = inverse * contour.slope;
        const bool2 beyond = local > 0.0F;
        const float2 foot = metal::max(metal::select(float2(-1.0F), float2(1.0F), beyond) * (local - contour.distance * inverse * outward), 0.0F);
        const float2 inner = half_size - corner.extent;
        const float2 arm = foot - inner;
        const float2 apart = metal::abs(local) - inner;
        const auto curved = [&] { return inner.x + corner.length() * corner.passed(M_2_PI_F * metal::precise::atan2(arm.x, arm.y)); };
        const float reach = metal::min(arm.x, arm.y) > 0.0F ? curved() : arm.y > arm.x ? foot.x : quarter(local) - foot.y;
        const float spread = metal::min(apart.x, apart.y) > 0.0F ? metal::length(metal::max(arm, 0.0F)) / metal::length(apart) : 1.0F;
        const float right = quarter(float2(1.0F, -1.0F)) + quarter(float2(1.0F));
        const float start = beyond.y ? right : beyond.x ? 0.0F : whole;
        return {start + (beyond.x == beyond.y ? -reach : reach), spread * float2(-outward.y, outward.x), whole};
    }
};

static inline auto optical_coverage(const float optical_depth) -> float { return -expm1(-optical_depth); }

// --- [SAMPLES]

template <typename Number = float>
static inline auto shape_empty() -> Shape_sample<Number> {
    return Shape_sample<Number>{Number(INFINITY), 0.0F};
}

template <typename Shape>
static inline auto shape_sample(const Shape shape, const float2 point) -> Shape_sample<float> {
    const auto drawn = shape(point.x, point.y);
    return Shape_sample<float>{drawn.distance, drawn.width};
}

template <typename Number>
static inline auto shape_inverted(const Shape_sample<Number> shape) -> Shape_sample<Number> {
    return Shape_sample<Number>{-shape.distance, INFINITY};
}

template <typename Number>
static inline auto shape_union(const Shape_sample<Number> first, const Shape_sample<Number> second, const float smoothing) -> Shape_sample<Number> {
    return Shape_sample<Number>{smooth_minimum(first.distance, second.distance, smoothing), metal::max(first.width, second.width)};
}

template <typename Number>
static inline auto shape_difference(const Shape_sample<Number> first, const Shape_sample<Number> second, const float smoothing) -> Shape_sample<Number> {
    return Shape_sample<Number>{smooth_maximum(first.distance, -second.distance, smoothing), first.width};
}

template <typename Number>
static inline auto shape_intersection(const Shape_sample<Number> first, const Shape_sample<Number> second, const float smoothing) -> Shape_sample<Number> {
    return Shape_sample<Number>{smooth_maximum(first.distance, second.distance, smoothing), metal::min(first.width, second.width)};
}

static inline auto passed_between(const float from, const float to, const float share) -> float { return metal::fma(share, to, (1.0F - share) * from); }

template <int N>
static inline auto passed_between(const Dual<N> from, const Dual<N> to, const float share) -> Dual<N> {
    return from * (1.0F - share) + to * share;
}

template <typename Number>
static inline auto shape_morph(const Shape_sample<Number> first, const Shape_sample<Number> second, const float progress) -> Shape_sample<Number> {
#pragma METAL fp math_mode(safe)
    const auto passed = [=](const auto from, const auto to) { return metal::isinf(primal(from)) ? from : metal::isinf(primal(to)) ? to : passed_between(from, to, progress); };
    const bool open = first.width == 0.0F || second.width == 0.0F;
    return progress == 0.0F ? first : progress == 1.0F ? second : Shape_sample<Number>{open ? Number(INFINITY) : passed(first.distance, second.distance), passed(first.width, second.width)};
}

// --- [PICTURES]

struct No_pictures {
    template <typename Number>
    auto operator()(const uint, const Number, const Number, const float2) const -> Number {
        return Number(INFINITY);
    }
};

template <typename Number>
static inline auto picture_distance(const metal::texture2d<float, metal::access::read> picture, const Number x, const Number y, const float2 extent, const float2 coding) -> Number {
    const float2 rate = 0.5F * float2(texture_extent(picture)) / extent;
    const float2 at = rate * (float2(primal(x), primal(y)) + extent) - 0.5F;
    const float2 share = metal::fract(at);
    const auto read = [&](const int2 offset) { return clamped(picture, int2(metal::floor(at)), offset).r; };
    const float4 corners(read(int2(0)), read(int2(1, 0)), read(int2(0, 1)), read(int2(1)));
    const float2 across = corners.yw - corners.xz;
    const float2 rows = corners.xz + share.x * across;
    const float2 slope(metal::mix(across.x, across.y, share.y), rows.y - rows.x);
    return chained(Dual<2>(coding.x + coding.y * metal::mix(rows.x, rows.y, share.y), coding.y * rate * slope), x, y);
}

// --- [PROGRAM]

template <typename Number, typename Pictures = No_pictures>
static inline auto shape_composed(
    const metal_field_instruction_parameters instruction, const Number x, const Number y, const Shape_sample<Number> top, const Shape_sample<Number> below, const Pictures pictures = {})
    -> Shape_sample<Number> {
    const float4 first = instruction.first;
    const float4 second = instruction.second;
    const float narrow = metal::min(first.x, first.y);
    const auto drawn = [&](const auto shape) {
        const auto frame = transform(instruction.frame);
        return shape(x * frame[0].x + y * frame[1].x + frame[2].x, x * frame[0].y + y * frame[1].y + frame[2].y);
    };
    const auto pictured = [&](const Number across, const Number up) {
        const Number inside = pictures(uint(first.z), min(max(across, -first.x), first.x), min(max(up, -first.y), first.y), first.xy);
        const Number beyond = corner_distance(abs(across) - first.x, abs(up) - first.y);
        return Shape_sample<Number>{inside + max(beyond, 0.0F), first.w > 0.0F ? first.w : INFINITY};
    };
    switch (instruction.operation) {
    case metal_distance_field_code_empty:
        return shape_empty<Number>();
    case metal_distance_field_code_ellipse:
        return drawn(superellipse(first.xy, first.z));
    case metal_distance_field_code_box:
        return drawn(rounded_box(first.xy, first.z * narrow));
    case metal_distance_field_code_polygon:
        return drawn(star_polygon(first.xy, first.z, first.w, second.x));
    case metal_distance_field_code_ring:
        return drawn(superellipse_ring(first.xy, first.z, first.w * narrow));
    case metal_distance_field_code_cross:
        return drawn(cross_bars(first.xy, (1.0F - first.z) * narrow, first.w * (1.0F - first.z) * narrow));
    case metal_distance_field_code_heart:
        return drawn(heart(first.xy));
    case metal_distance_field_code_triangle:
        return drawn(triangle(first.xy, first.z, first.w));
    case metal_distance_field_code_capsule:
        return drawn(capsule(first.xy, first.zw, second.x, second.y));
    case metal_distance_field_code_picture:
        return drawn(pictured);
    case metal_distance_field_code_repeated:
    case metal_distance_field_code_placed:
        return top;
    case metal_distance_field_code_inverted:
        return shape_inverted(top);
    case metal_distance_field_code_banded:
        return Shape_sample<Number>{onion(top.distance, first.x), first.x};
    case metal_distance_field_code_union:
        return shape_union(below, top, first.x);
    case metal_distance_field_code_difference:
        return shape_difference(below, top, first.x);
    case metal_distance_field_code_intersection:
        return shape_intersection(below, top, first.x);
    case metal_distance_field_code_morph:
        return shape_morph(below, top, first.x);
    }
}

template <typename Number>
static inline auto shape_repeat(const metal_field_instruction_parameters instruction, const Number x, const Number y) -> metal::array<Number, 2> {
    const auto frame = transform(instruction.frame);
    const float4 mirror = instruction.first;
    const float4 counts = instruction.second;
    const shading_symmetry symmetry{uint(counts.x), uint(counts.y), mirror.x, packed_float2(mirror.yz), uint(shading_reversing_flags_none)};
    const Pattern_copy own = repeating(symmetry, metal::float2x2(frame[0], frame[1])).nearest(frame[2], float2(primal(x), primal(y)));
    const Number across = x - own.origin.x;
    const Number up = y - own.origin.y;
    return {{across * own.inverse[0].x + up * own.inverse[1].x, across * own.inverse[0].y + up * own.inverse[1].y}};
}

template <typename Number = float, typename Slots = metal::make_integer_sequence<ushort, metal_field_limit_stack>>
struct Shape_stack;

template <typename Number, ushort... Slot>
struct Shape_stack<Number, metal::integer_sequence<ushort, Slot...>> {
    metal::array<Shape_sample<Number>, sizeof...(Slot)> samples = {{(void(Slot), shape_empty<Number>())...}};
    metal::array<Number, 2> place = {{Number(0.0F), Number(0.0F)}};
    uint repeated = 0U;

    template <typename Pictures = No_pictures>
    [[gnu::always_inline]] auto after(const metal_field_instruction_parameters instruction, const Number x, const Number y, const Pictures pictures = {}) const -> Shape_stack {
        const Number across = repeated > 0U ? place[0] : x;
        const Number up = repeated > 0U ? place[1] : y;
        const auto moved = [&]() __attribute__((always_inline)) -> Shape_stack { return {samples, shape_repeat(instruction, across, up), uint(float(instruction.second.z))}; };
        const auto drawn = [&]() __attribute__((always_inline)) -> Shape_stack {
            const ushort drop = ushort(int(instruction.operation >= metal_distance_field_code_placed) + int(instruction.operation >= metal_distance_field_code_union));
            const Shape_sample<Number> top = shape_composed(instruction, across, up, samples[0], samples[1], pictures);
            return {{{(Slot == 0U ? top : Slot + drop <= sizeof...(Slot) ? samples[Slot + drop - 1U] : shape_empty<Number>())...}}, place, metal::subsat(repeated, 1U)};
        };
        return instruction.operation == metal_distance_field_code_repeated ? moved() : drawn();
    }
};

template <typename Stack = Shape_stack<>>
struct Shape_walk {
    const device uchar* record;
    Stack stack = {};

    template <typename Number, typename Pictures = No_pictures>
    [[gnu::always_inline]] auto stepped(const Number x, const Number y, const Pictures pictures = {}) const -> Shape_walk {
        return {next_record(record), stack.after(parameters_of<metal_field_instruction_parameters>(record), x, y, pictures)};
    }
};

template <typename Pictures = No_pictures>
struct Shape_program {
    const device uchar* instructions;
    metal_field_program_parameters extent;
    Pictures pictures = {};

    template <typename Slots, typename Number>
    [[gnu::always_inline]] auto walked(const Number x, const Number y) const -> Shape_sample<Number> {
        const auto step = [&](const device uchar* const record, const Shape_stack<Number, Slots> held)
                              __attribute__((always_inline)) { return held.after(parameters_of<metal_field_instruction_parameters>(record), x, y, pictures); };
        return fold_chain<metal_field_limit_instructions>(instructions, extent.count, Shape_stack<Number, Slots>{}, step).samples[0];
    }

    template <typename Number>
    [[gnu::always_inline]] auto operator()(const Number x, const Number y) const -> Shape_sample<Number> {
        return extent.depth <= 2U ? walked<metal::make_integer_sequence<ushort, 2>>(x, y) : walked<metal::make_integer_sequence<ushort, metal_field_limit_stack>>(x, y);
    }
};

Shape_program(const device uchar*, metal_field_program_parameters) -> Shape_program<>;

template <typename Pictures>
Shape_program(const device uchar*, metal_field_program_parameters, Pictures) -> Shape_program<Pictures>;

#endif
