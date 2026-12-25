#pragma once

#include "primitives.h"
#ifdef __METAL_VERSION__
#include "procedural.h"
#include "sampling.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __METAL_VERSION__
constexpr constant float squircle_exponent = 3.2588473F;
constexpr constant float squircle_extent = 1.52866495F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum metal_distance_field_code : uint32_t {
    metal_distance_field_code_empty,
    metal_distance_field_code_ellipse,
    metal_distance_field_code_box,
    metal_distance_field_code_polygon,
    metal_distance_field_code_ring,
    metal_distance_field_code_cross,
    metal_distance_field_code_heart,
    metal_distance_field_code_triangle,
    metal_distance_field_code_capsule,
    metal_distance_field_code_placed,
    metal_distance_field_code_inverted,
    metal_distance_field_code_union,
    metal_distance_field_code_difference,
    metal_distance_field_code_intersection,
    metal_distance_field_code_morph
} metal_distance_field_code;

typedef enum metal_field_limit : uint32_t { metal_field_limit_stack = 8U, metal_field_limit_instructions = 1024U } metal_field_limit;

typedef enum metal_spot_function_code : uint32_t {
    metal_spot_function_code_round,
    metal_spot_function_code_ellipse,
    metal_spot_function_code_diamond,
    metal_spot_function_code_square,
    metal_spot_function_code_line,
    metal_spot_function_code_wavy_line,
    metal_spot_function_code_cross
} metal_spot_function_code;

typedef struct metal_field_program_parameters {
    uint32_t count;
    uint32_t depth;
} metal_field_program_parameters;

typedef struct metal_field_instruction_parameters {
    metal_distance_field_code code;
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
struct Field_sample {
    float distance;
    float width;
};

struct Field_contour {
    float distance;
    float2 slope;
};

template <typename Number>
struct Shape_sample {
    Number distance;
    float width;
};

template <typename Number>
Shape_sample(Number, float) -> Shape_sample<Number>;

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
    const Dual<N> across = x - x.value;
    const Dual<N> up = y - y.value;
    const metal::float2x2 bend = level.curvature * 0.5F;
    return level.value + across * (level.slope.x + across * bend[0].x + up * (2.0F * bend[0].y)) + up * (level.slope.y + up * bend[1].y);
}

// --- [GEOMETRY]

static inline auto wedge(const float2 first, const float2 second) -> float { return first.x * second.y - first.y * second.x; }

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

template <typename Number>
static inline auto onion(const Number level, const float thickness) -> Number {
    return abs(level) - 0.5F * thickness;
}

static inline auto sdf_smin_cubic_blend(const float a, const float b, const float k) -> float2 {
    const float h = k > 0.0F ? metal::saturate(1.0F - metal::abs(a - b) / k) : 0.0F;
    const float share = 0.5F * h * h * h;
    return float2(metal::min(a, b) - k * share / 3.0F, a < b ? share : 1.0F - share);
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

// --- [FIELDS]

template <typename Shape>
static inline auto shape_field(const Shape shape) {
    return field_of([shape](const auto at) { return shape(at.at[0], at.at[1]).distance; });
}

template <typename First, typename Second>
static inline auto united(const Field<First> first, const Field<Second> second, const float smoothing = 0.0F) {
    return first.then([=](const auto level, const auto at) { return smooth_minimum(level, second(at), smoothing); });
}

template <typename First, typename Second>
static inline auto intersected(const Field<First> first, const Field<Second> second, const float smoothing = 0.0F) {
    return first.then([=](const auto level, const auto at) { return smooth_maximum(level, second(at), smoothing); });
}

template <typename First, typename Second>
static inline auto subtracted(const Field<First> first, const Field<Second> second, const float smoothing = 0.0F) {
    return intersected(first, second * -1.0F, smoothing);
}

template <typename Body>
static inline auto onion(const Field<Body> outline, const float thickness) {
    return outline.then([=](const auto level, const auto) { return onion(level, thickness); });
}

template <typename Body>
static inline auto elongated(const Field<Body> outline, const float2 extent) {
    return field_of([=](const auto at) {
        const auto beyond = [&](const int axis) { return abs(at.at[axis]) - extent[axis]; };
        const auto drawn = [&](const int axis) { return axis < 2 ? max(beyond(axis), 0.0F) * metal::copysign(1.0F, at.at[axis].value) : at.at[axis]; };
        return outline(at.moved(decltype(at.at)::made(drawn))) + min(max(beyond(0), beyond(1)), 0.0F);
    });
}

template <typename Body>
static inline auto repeated(const Field<Body> outline, const float2 pitch, const float2 copies = float2(INFINITY)) {
    return outline.over([=](const auto at) {
        const float2 cell = metal::clamp(metal::rint(float2(at.at[0].value, at.at[1].value) / pitch), -copies, copies);
        const auto drawn = [&](const int axis) { return axis < 2 ? at.at[axis] - cell[axis] * pitch[axis] : at.at[axis]; };
        return at.moved(decltype(at.at)::made(drawn)).branched(hashed(as_type<int2>(wrap_hash_cell<uint2>(cell)), 0U).x);
    });
}

template <int Rank, int N, bool Filtered, bool Tiled>
static inline auto cross_section(const Place<Rank, N, Filtered, Tiled> at, const Dual<N> x, const Dual<N> y) -> Place<2, N, Filtered, Tiled> {
    return {Dual_vector<2, N>{{{x, y}}}, at.pixel, at.period.xy, at.stream, at.phase};
}

template <typename Body>
static inline auto extruded(const Field<Body> outline, const float half_height) {
    return field_of([=](const auto at) { return corner_distance(outline(cross_section(at, at.at[0], at.at[1])), abs(at.at[2]) - half_height); });
}

template <typename Body>
static inline auto revolved(const Field<Body> outline, const float radius) {
    return outline.over([=](const auto at) { return cross_section(at, length(at.at[0], at.at[2]) - radius, at.at[1]); });
}

// --- [RECTANGLES]

static inline auto corner_extent(const float2 half_size, const float radius) -> float { return metal::clamp(radius, 0.0F, metal::max(metal::min(half_size.x, half_size.y), 0.0F)); }

template <typename Number>
static inline auto rounded_rectangle(const Number x, const Number y, const float2 half_size, const float radius, const bool continuous) -> Number {
    const auto drawn = [&](const float corner, const float exponent) { return rounded_box(half_size, corner_extent(half_size, corner), exponent)(x, y).distance; };
    return continuous ? drawn(radius * squircle_extent, squircle_exponent) : drawn(radius, 2.0F);
}

static inline auto sdf_rounded_box(const float2 point, const float2 half_size, const float radius) -> float { return rounded_rectangle(point.x, point.y, half_size, radius, false); }

static inline auto sdf_continuous_squircle(const float2 point, const float2 half_size, const float radius) -> float { return rounded_rectangle(point.x, point.y, half_size, radius, true); }

static inline auto sdf_shape_distance(const float2 local, const float2 half_size, const float4 radii, const bool continuous) -> float {
    const float2 side = metal::select(radii.xz, radii.yw, local.x > 0.0F);
    return rounded_rectangle(local.x, local.y, half_size, metal::select(side.x, side.y, local.y > 0.0F), continuous);
}

static inline auto sdf_shape_contour(const float2 local, const float2 half_size, const float radius, const bool continuous) -> Field_contour {
    const auto at = placed(local).at;
    const Dual<2> level = rounded_rectangle(at[0], at[1], half_size, radius, continuous);
    return {level.value, level.slope};
}

// --- [SAMPLES]

static inline auto field_empty() -> Field_sample { return Field_sample{INFINITY, 0.0F}; }

template <typename Shape>
static inline auto field_sample(const Shape shape, const float2 point) -> Field_sample {
    const auto drawn = shape(point.x, point.y);
    return Field_sample{drawn.distance, drawn.width};
}

static inline auto field_inverted(const Field_sample field) -> Field_sample { return Field_sample{-field.distance, INFINITY}; }

static inline auto field_union(const Field_sample first, const Field_sample second, const float smoothing) -> Field_sample {
    return Field_sample{smooth_minimum(first.distance, second.distance, smoothing), metal::max(first.width, second.width)};
}

static inline auto field_difference(const Field_sample first, const Field_sample second, const float smoothing) -> Field_sample {
    return Field_sample{smooth_maximum(first.distance, -second.distance, smoothing), first.width};
}

static inline auto field_intersection(const Field_sample first, const Field_sample second, const float smoothing) -> Field_sample {
    return Field_sample{smooth_maximum(first.distance, second.distance, smoothing), metal::min(first.width, second.width)};
}

static inline auto field_morph(const Field_sample first, const Field_sample second, const float progress) -> Field_sample {
#pragma METAL fp math_mode(safe)
    const auto blended = [=](const float from, const float to) { return metal::isinf(from) ? from : metal::isinf(to) ? to : metal::fma(progress, to, (1.0F - progress) * from); };
    const bool open = first.width == 0.0F || second.width == 0.0F;
    return progress == 0.0F ? first : progress == 1.0F ? second : Field_sample{open ? INFINITY : blended(first.distance, second.distance), blended(first.width, second.width)};
}

// --- [PROGRAM]

static inline auto field_composed(const metal_field_instruction_parameters instruction, const float2 pixel, const Field_sample top, const Field_sample below) -> Field_sample {
    const float4 first = instruction.first;
    const float4 second = instruction.second;
    const float narrow = metal::min(first.x, first.y);
    const auto drawn = [&](const auto shape) { return field_sample(shape, transform(instruction.frame) * float3(pixel, 1.0F)); };
    switch (instruction.code) {
    case metal_distance_field_code_empty:
        return field_empty();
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
    case metal_distance_field_code_placed:
        return top;
    case metal_distance_field_code_inverted:
        return field_inverted(top);
    case metal_distance_field_code_union:
        return field_union(below, top, first.x);
    case metal_distance_field_code_difference:
        return field_difference(below, top, first.x);
    case metal_distance_field_code_intersection:
        return field_intersection(below, top, first.x);
    case metal_distance_field_code_morph:
        return field_morph(below, top, first.x);
    }
}

template <ushort... Slot>
[[gnu::always_inline]] static inline auto field_sample(const device uchar* const instructions, const uint count, const float2 pixel, const metal::integer_sequence<ushort, Slot...>) -> Field_sample {
    struct Stack {
        const device uchar* record;
        metal::array<Field_sample, sizeof...(Slot)> samples;
    };

    const auto stepped = [&](const uint, const Stack stack) {
        const auto instruction = parameters_of<metal_field_instruction_parameters>(stack.record);
        const ushort drop = ushort(int(instruction.code >= metal_distance_field_code_placed) + int(instruction.code >= metal_distance_field_code_union));
        const Field_sample top = field_composed(instruction, pixel, stack.samples[0], stack.samples[1]);
        return Stack{next_record(stack.record), {{(Slot == 0U ? top : Slot + drop <= sizeof...(Slot) ? stack.samples[Slot + drop - 1U] : field_empty())...}}};
    };
    return fold(Steps<metal_field_limit_instructions>(count), Stack{instructions, {{(void(Slot), field_empty())...}}}, stepped).samples[0];
}

[[gnu::always_inline]] static inline auto field_sample(const device uchar* const instructions, const metal_field_program_parameters program, const float2 pixel) -> Field_sample {
    return program.depth <= 2U ? field_sample(instructions, program.count, pixel, metal::make_integer_sequence<ushort, 2>{})
                               : field_sample(instructions, program.count, pixel, metal::make_integer_sequence<ushort, metal_field_limit_stack>{});
}

// --- [COVERAGE]

static inline auto defocus_fraction(const float distance, const float feather, const float power) -> float {
    const float reach = feather > 0.0F ? metal::saturate(distance / feather) : float(distance > 0.0F);
    return reach > 0.0F ? metal::fast::powr(reach, power) : 0.0F;
}

static inline auto field_coverage(const float distance, const float band) -> float { return band > 0.0F ? metal::saturate(0.5F - distance / band) : float(distance <= 0.0F); }

static inline auto field_coverage(const Field_sample field, const float growth, const float band) -> float {
    const float width = field.width + 2.0F * growth;
    return metal::min(field_coverage(field.distance - growth, band), band > 0.0F ? metal::saturate(width / band) : float(width > 0.0F));
}

static inline auto field_stroke(const float distance, const float width, const float band) -> float {
    const float overlap = 0.5F * (width + band) - metal::abs(distance);
    return band > 0.0F ? metal::saturate(metal::min(width, overlap) / band) : float(width > 0.0F && overlap >= 0.0F);
}

static inline auto optical_coverage(const float optical_depth) -> float {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const float half_depth = optical_depth / 2.0F;
    return metal::abs(half_depth) < 0.25F ? (2.0F * metal::precise::sinh(half_depth)) * metal::exp(-half_depth) : 1.0F - metal::exp(-optical_depth);
}

static inline auto sdf_analytic_shadow(const float distance, const float feather) -> float {
    constexpr float least = 0.5F;
    return normal_survival(distance / metal::max(feather, least));
}

// --- [SPOTS]

static inline auto spot_threshold(const metal_spot_function_code spot, const float2 at) -> float {
    constexpr float flattened = 1.6F * M_1_PI_F;
    constexpr float swing = 0.5F;
    const float2 offset = 2.0F * metal::fract(at) - 1.0F;
    const float2 magnitude = metal::abs(offset);
    const auto disc = [&](const float aspect) { return disc_coverage(metal::length(offset * float2(1.0F, aspect)), aspect); };
    const auto stripe = [&](const float amplitude) {
        const float wave = offset.y - amplitude * metal::sinpi(offset.x);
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
        return uniform_cdf(magnitude.x + magnitude.y, float2(1.0F));
    case metal_spot_function_code_square:
        return largest * largest;
    case metal_spot_function_code_line:
        return magnitude.y;
    case metal_spot_function_code_wavy_line:
        return stripe(swing);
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
        return metal::mix(tone, uniform_cdf(tone - spot_threshold(spot, at) + 0.5F * (widths.x + widths.y), widths), resolved);
    };
    return tone > 0.0F && tone < 1.0F && resolved > 0.0F ? screened() : tone;
}

// --- [JUMP_FLOOD]

template <typename Label>
static inline auto seed_distances_squared(const int2 point, const metal::vec<Label, 4> seeds) -> int2 {
    const int4 delta = point.xyxy - int4(seeds);
    const bool2 valid = seeds.xz >= Label(0) && seeds.yw >= Label(0);
    return metal::select(int2(INT_MAX), delta.xz * delta.xz + delta.yw * delta.yw, valid);
}

template <typename Label>
static inline auto jump_flood_step(const metal::texture2d<Label, metal::access::read> labels, const uint2 point, const int stride) -> metal::vec<Label, 4> {
    struct Nearest_seeds {
        metal::vec<Label, 4> sites;
        int2 squared;
    };

    const int2 own = int2(point);
    const auto flooded = [&](const uint tap, const Nearest_seeds held) {
        const int cell = int(tap + tap / 4U);
        const auto candidate = clamped(labels, own + stride * int2(cell % 3 - 1, cell / 3 - 1));
        const int2 squared = seed_distances_squared(own, candidate);
        const bool2 earlier = candidate.yw < held.sites.yw || (candidate.yw == held.sites.yw && candidate.xz < held.sites.xz);
        const bool2 closer = squared < held.squared || (squared == held.squared && squared < INT_MAX && earlier);
        return Nearest_seeds{metal::select(held.sites, candidate, closer.xxyy), metal::min(squared, held.squared)};
    };
    const metal::vec<Label, 4> center = labels.read(point);
    return fold(Steps<8U>(), Nearest_seeds{center, seed_distances_squared(own, center)}, flooded).sites;
}

// --- [FORMER_NAMES]

static inline auto superellipse(const float2 point, const float2 extent, const float exponent) -> float { return field_sample(superellipse(extent, exponent), point).distance; }

static inline auto rounded_box(const float2 point, const float2 extent, const float radius) -> float { return field_sample(rounded_box(extent, radius), point).distance; }

static inline auto field_triangle(const float2 point, const float2 extent, const float apex, const float roundness) -> Field_sample { return field_sample(triangle(extent, apex, roundness), point); }

static inline auto field_capsule(const float2 point, const float2 start, const float2 end, const float from, const float to) -> Field_sample {
    return field_sample(capsule(start, end, from, to), point);
}

static inline auto sdf_aa_fill(const float distance, const float pixel_width) -> float { return field_coverage(distance, pixel_width); }

static inline auto sdf_aa_stroke(const float distance, const float stroke_width, const float pixel_width) -> float { return field_stroke(distance, stroke_width, pixel_width); }

#endif
