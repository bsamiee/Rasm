#pragma once

#include "primitives.h"
#ifdef __METAL_VERSION__
#include "hash.h"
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

typedef enum metal_field_limit : uint32_t { metal_field_limit_stack = 8U } metal_field_limit;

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
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

// --- [GEOMETRY]

static inline auto wedge(const float2 first, const float2 second) -> float { return first.x * second.y - first.y * second.x; }

static inline auto segment_side(const float2 point, const float2 start, const float2 end) -> float { return wedge(end - start, point - start); }

static inline auto field_extent(const float2 extent) -> float2 { return float2(extent.x, extent.y > 0.0F && metal::isfinite(extent.y) ? extent.y : extent.x); }

static inline auto field_metric(const float2 normal, const float2 extent) -> float {
    const float narrow = metal::min(extent.x, extent.y);
    return safe_div(narrow, metal::length(safe_normalize(normal) * (narrow / extent)), narrow);
}

static inline auto box_contour(const float2 q, const float radius) -> Field_contour {
    const float2 outside = metal::max(q, 0.0F);
    const float reach = metal::length(outside);
    const float2 side = q.x > q.y ? float2(1.0F, 0.0F) : float2(0.0F, 1.0F);
    return {reach + metal::min(metal::max(q.x, q.y), 0.0F) - radius, reach > 0.0F ? outside / reach : side};
}

static inline auto rounded_box(const float2 point, const float2 extent, const float radius) -> float { return box_contour(metal::abs(point) - (extent - radius), radius).distance; }

static inline auto superellipse(const float2 point, const float2 extent, const float exponent) -> float {
    const float length = metal::length(point);
    const float2 inverse = 1.0F / extent;
    const float2 direction = length > 0.0F ? metal::abs(point / length) * inverse : float2(0.0F, inverse.y);
    const float largest = metal::max(direction.x, direction.y);
    const float smallest = metal::min(direction.x, direction.y);
    const bool radial = exponent < 1.0F;
    const float ratio = smallest / largest;
    const bool round = exponent == 2.0F;
    const float bend = round ? ratio : metal::pow(ratio, radial ? exponent : exponent - 1.0F);
    const float sum = 1.0F + metal::select(0.0F, radial ? bend : ratio * bend, smallest > 0.0F);
    const float root = round ? metal::sqrt(sum) : metal::pow(sum, 1.0F / exponent);
    const float norm = length * (largest * root);
    const float interior = metal::min(extent.x, extent.y);
    const float unit = radial ? 1.0F / (largest * root) : sum / (root * metal::length(metal::select(float2(bend), float2(1.0F), direction == largest) * inverse));
    return length > 0.0F ? (norm - 1.0F) * metal::mix(interior, unit, metal::smoothstep(0.0F, 1.0F, norm)) : -interior;
}

static inline auto hexagon_rounded(const float2 axial) -> float2 {
    const float3 cube = float3(axial, -axial.x - axial.y);
    const float3 rounded = metal::round(cube);
    const float3 error = metal::abs(rounded - cube);
    const bool fix_x = error.x > metal::max(error.y, error.z);
    return metal::select(rounded.xy, -rounded.yx - rounded.z, bool2(fix_x, !fix_x && error.y > error.z));
}

// --- [PRIMITIVES]

static inline auto field_empty() -> Field_sample { return Field_sample{INFINITY, 0.0F}; }

static inline auto field_ellipse(const float2 point, const float2 extent, const float exponent) -> Field_sample {
    return Field_sample{superellipse(point, extent, exponent), 2.0F * metal::min(extent.x, extent.y)};
}

static inline auto field_box(const float2 point, const float2 extent, const float roundness) -> Field_sample {
    const float small = metal::min(extent.x, extent.y);
    return Field_sample{rounded_box(point, extent, roundness * small), 2.0F * small};
}

static inline auto field_polygon(const float2 point, const float2 extent, const float sides, const float inset, const float roundness) -> Field_sample {
    const float span = M_PI_F / sides;
    const float2 side = bearing(span);
    const float depth = side.x * (1.0F - inset);
    const float2 scale = field_extent(extent);
    const float2 local = point / scale;
    const float angle = metal::precise::atan2(local.x, local.y);
    const float turn = (2.0F * span) * metal::rint(angle * sides * (0.5F * M_1_PI_F));
    const float phase = angle - turn;
    const float2 folded = metal::length(local) * bearing(metal::abs(phase)).yx;
    const float2 outer(0.0F, 1.0F - roundness);
    const float2 inner = outer.y * depth * side.yx;
    const float2 offset = segment_offset(folded, outer, inner);
    const float length = metal::length(offset);
    const float distance = metal::copysign(length, segment_side(folded, outer, inner)) - roundness;
    const auto stretched = [&] {
        const float2 normal = length > 0.0F ? offset : float2(outer.y - inner.y, inner.x);
        return field_metric(rotation(-turn) * (normal * float2(metal::copysign(1.0F, phase), 1.0F)), scale);
    };
    return {distance * (scale.x == scale.y ? scale.x : stretched()), metal::min(scale.x, scale.y) * (1.0F + depth)};
}

static inline auto field_ring(const float2 point, const float2 extent, const float exponent, const float inset) -> Field_sample {
    const float band = inset * metal::min(extent.x, extent.y);
    return Field_sample{metal::abs(superellipse(point, extent, exponent) + band * 0.5F) - band * 0.5F, band};
}

static inline auto field_cross(const float2 point, const float2 extent, const float inset, const float roundness) -> Field_sample {
    const float arm = (1.0F - inset) * metal::min(extent.x, extent.y);
    return Field_sample{metal::min(rounded_box(point, float2(extent.x, arm), roundness * arm), rounded_box(point, float2(arm, extent.y), roundness * arm)), 2.0F * arm};
}

static inline auto field_heart(const float2 point, const float2 extent) -> Field_sample {
#pragma METAL fp math_mode(safe)
    const float2 center = float2(0.25F, 0.75F);
    const float radius = M_SQRT2_F * 0.25F;
    const float2 scales = field_extent(extent) / (center.x + radius);
    const float2 q = float2(metal::abs(point.x), point.y) / scales + float2(0.0F, (center.y + radius) * 0.5F);
    const bool lobe = q.x + q.y > 1.0F;
    const float2 tip = q - float2(0.5F * metal::max(q.x + q.y, 0.0F));
    const float2 notch = q - float2(0.0F, 1.0F);
    const float2 offset = lobe ? q - center : metal::length_squared(tip) < metal::length_squared(notch) ? tip : notch;
    const float length = metal::length(offset);
    const float distance = lobe ? length - radius : length * metal::sign(q.x - q.y);
    return {distance * (scales.x == scales.y ? scales.x : field_metric(offset, scales)), 2.0F * radius * metal::min(scales.x, scales.y)};
}

static inline auto field_triangle(const float2 point, const float2 extent, const float apex, const float roundness) -> Field_sample {
    const float2 a = -extent;
    const float2 b = float2(extent.x, -extent.y);
    const float2 c = float2(apex * extent.x, extent.y);
    const float opposite = metal::distance(b, c);
    const float across = metal::distance(c, a);
    const float under = metal::distance(a, b);
    const float twice_area = 4.0F * extent.x * extent.y;
    const float inverse = 1.0F / (opposite + across + under);
    const float2 incenter = (opposite * a + across * b + under * c) * inverse;
    const float2 p = metal::mix(incenter, a, 1.0F - roundness);
    const float2 q = metal::mix(incenter, b, 1.0F - roundness);
    const float2 r = metal::mix(incenter, c, 1.0F - roundness);
    const auto apart = [point](const float2 start, const float2 end) { return metal::length_squared(segment_offset(point, start, end)); };
    const float nearest = metal::sqrt(metal::min3(apart(p, q), apart(q, r), apart(r, p)));
    const float inside = metal::min3(segment_side(point, p, q), segment_side(point, q, r), segment_side(point, r, p));
    return Field_sample{metal::select(nearest, -nearest, inside > 0.0F) - roundness * twice_area * inverse, twice_area / metal::max3(under, opposite, across)};
}

static inline auto field_capsule(const float2 point, const float2 start, const float2 end, const float from, const float to) -> Field_sample {
    const float2 axis = end - start;
    const float2 reach = point - start;
    const float lean = from - to;
    const float squared = metal::length_squared(axis);
    const float2 tangent = float2(metal::sqrt(metal::max(squared - lean * lean, 0.0F)), lean);
    const auto cap = [&](const float2 center, const float radius) { return Field_sample{metal::distance(point, center) - radius, 2.0F * radius}; };
    const auto span = [&] {
        const float2 q = float2(metal::abs(wedge(reach, axis)), metal::dot(reach, axis)) / squared;
        const float k = wedge(tangent, q);
        return k < 0.0F ? cap(start, from) : k > tangent.x ? cap(end, to) : Field_sample{metal::dot(tangent, q) - from, 2.0F * metal::mix(from, to, k / tangent.x)};
    };
    return tangent.x > 0.0F ? span() : from >= to ? cap(start, from) : cap(end, to);
}

// --- [CONTOURS]

static inline auto corner_extent(const float2 half_size, const float radius) -> float { return metal::clamp(radius, 0.0F, metal::max(metal::min(half_size.x, half_size.y), 0.0F)); }

static inline auto sdf_rounded_box(const float2 point, const float2 half_size, const float radius) -> float { return rounded_box(point, half_size, corner_extent(half_size, radius)); }

static inline auto squircle_corner(const float2 q, const float extent) -> Field_contour {
    const bool wide = q.x >= q.y;
    const float far = metal::max(q.x, q.y);
    const float ratio = metal::min(q.x, q.y) / far;
    const float power = metal::fast::powr(ratio, squircle_exponent - 2.0F);
    const float minor = ratio * power;
    const float sum = 1.0F + ratio * minor;
    const float squared = 1.0F + minor * minor;
    const float root = metal::fast::powr(sum, 1.0F / squircle_exponent);
    const float norm = far * root;
    const float outside = norm - extent;
    const float2 normal = (root / sum) * float2(1.0F, minor);
    const float correction = sum * metal::rsqrt(squared) / root - 1.0F;
    const float unit = metal::min(norm, extent) / extent;
    const float blend = unit * unit * (3.0F - 2.0F * unit);
    const float scale = 1.0F + blend * correction;
    const float rise = minor / sum - minor * power / squared;
    const float turn = ((outside * (unit / far)) * unit) * (3.0F - 2.0F * unit) * (1.0F + correction) * (squircle_exponent - 1.0F) * rise;
    const float2 slope = normal * (scale + outside * (6.0F * (unit / extent) * (1.0F - unit) * correction)) + turn * float2(-ratio, 1.0F);
    return {outside * scale, wide ? slope : slope.yx};
}

static inline auto sdf_shape_contour(const float2 local, const float2 half_size, const float radius, const bool continuous) -> Field_contour {
    const float extent = corner_extent(half_size, radius * (continuous ? squircle_extent : 1.0F));
    const float2 q = metal::abs(local) - (half_size - extent);
    const Field_contour shape = continuous && extent > 0.0F && metal::all(q > 0.0F) ? squircle_corner(q, extent) : box_contour(q, extent);
    return {shape.distance, metal::select(shape.slope, -shape.slope, local < 0.0F)};
}

static inline auto sdf_continuous_squircle(const float2 point, const float2 half_size, const float radius) -> float { return sdf_shape_contour(point, half_size, radius, true).distance; }

static inline auto sdf_shape_contour(const float2 local, const float2 half_size, const float4 radii, const bool continuous) -> Field_contour {
    const float2 selected = metal::select(radii.xz, radii.yw, local.x > 0.0F);
    const float radius = metal::select(selected.x, selected.y, local.y > 0.0F);
    return sdf_shape_contour(local, half_size, radius, continuous);
}

static inline auto sdf_shape_distance(const float2 local, const float2 half_size, const float4 radii, const bool continuous) -> float {
    return sdf_shape_contour(local, half_size, radii, continuous).distance;
}

// --- [OPERATORS]

static inline auto field_inverted(const Field_sample field) -> Field_sample { return Field_sample{-field.distance, INFINITY}; }

static inline auto smooth_minimum(const float first, const float second, const float smoothing) -> float {
    const float low = metal::min(first, second);
    const float overlap = smoothing - metal::abs(first - second);
    return overlap > 0.0F ? metal::fma(-0.25F * (overlap / smoothing), overlap, low) : low;
}

static inline auto field_union(const Field_sample first, const Field_sample second, const float smoothing) -> Field_sample {
    return Field_sample{smooth_minimum(first.distance, second.distance, smoothing), metal::max(first.width, second.width)};
}

static inline auto field_difference(const Field_sample first, const Field_sample second, const float smoothing) -> Field_sample {
    return Field_sample{-smooth_minimum(-first.distance, second.distance, smoothing), first.width};
}

static inline auto field_intersection(const Field_sample first, const Field_sample second, const float smoothing) -> Field_sample {
    return Field_sample{-smooth_minimum(-first.distance, -second.distance, smoothing), metal::min(first.width, second.width)};
}

static inline auto field_morph(const Field_sample first, const Field_sample second, const float progress) -> Field_sample {
#pragma METAL fp math_mode(safe)
    const float2 a(first.distance, first.width);
    const float2 b(second.distance, second.width);
    const float2 extended = metal::select(b, a, metal::isinf(a));
    const float2 finite = metal::fma(float2(progress), metal::select(b, float2(0.0F), metal::isinf(b)), (1.0F - progress) * metal::select(a, float2(0.0F), metal::isinf(a)));
    const float2 result = metal::select(finite, extended, metal::isinf(a) || metal::isinf(b));
    return progress == 0.0F ? first : progress == 1.0F ? second : Field_sample{first.width == 0.0F || second.width == 0.0F ? INFINITY : result.x, result.y};
}

static inline auto sdf_smin_cubic_blend(const float a, const float b, const float k) -> float2 {
    const float h = k > 0.0F ? metal::saturate(1.0F - metal::abs(a - b) / k) : 0.0F;
    const float share = 0.5F * h * h * h;
    return float2(metal::min(a, b) - k * share / 3.0F, a < b ? share : 1.0F - share);
}

// --- [PROGRAM]

static inline auto field_composed(const metal_field_instruction_parameters instruction, const float2 pixel, const Field_sample top, const Field_sample below) -> Field_sample {
    const float4 first = instruction.first;
    const float4 second = instruction.second;
    const auto point = [&] { return transform(instruction.frame) * float3(pixel, 1.0F); };
    switch (instruction.code) {
    case metal_distance_field_code_empty:
        return field_empty();
    case metal_distance_field_code_ellipse:
        return field_ellipse(point(), first.xy, first.z);
    case metal_distance_field_code_box:
        return field_box(point(), first.xy, first.z);
    case metal_distance_field_code_polygon:
        return field_polygon(point(), first.xy, first.z, first.w, second.x);
    case metal_distance_field_code_ring:
        return field_ring(point(), first.xy, first.z, first.w);
    case metal_distance_field_code_cross:
        return field_cross(point(), first.xy, first.z, first.w);
    case metal_distance_field_code_heart:
        return field_heart(point(), first.xy);
    case metal_distance_field_code_triangle:
        return field_triangle(point(), first.xy, first.z, first.w);
    case metal_distance_field_code_capsule:
        return field_capsule(point(), first.xy, first.zw, second.x, second.y);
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

static inline auto field_arity(const metal_distance_field_code code) -> ushort { return ushort(int(code >= metal_distance_field_code_placed) + int(code >= metal_distance_field_code_union)); }

template <ushort... Slot>
[[gnu::always_inline]] static inline auto field_sample(const device uchar* const instructions, const uint count, const float2 pixel, const metal::integer_sequence<ushort, Slot...>) -> Field_sample {
    struct Stack {
        const device uchar* record;
        metal::array<Field_sample, sizeof...(Slot)> samples;
    };

    const auto stepped = [&](const uint, const Stack stack) {
        const auto instruction = parameters_of<metal_field_instruction_parameters>(stack.record);
        const ushort drop = field_arity(instruction.code);
        const Field_sample top = field_composed(instruction, pixel, stack.samples[0], stack.samples[1]);
        return Stack{next_record(stack.record), {{(Slot == 0U ? top : Slot + drop <= sizeof...(Slot) ? stack.samples[Slot + drop - 1U] : field_empty())...}}};
    };
    return fold(0U, count, 1U, Stack{instructions, {{(void(Slot), field_empty())...}}}, stepped).samples[0];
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

static inline auto sdf_aa_fill(const float distance, const float pixel_width) -> float { return field_coverage(distance, metal::max(pixel_width, 1e-4F)); }

static inline auto sdf_aa_stroke(const float distance, const float stroke_width, const float pixel_width) -> float { return field_stroke(distance, stroke_width, metal::max(pixel_width, 1e-4F)); }

static inline auto sdf_analytic_shadow(const float distance, const float feather) -> float { return normal_survival(distance / metal::max(feather, 0.5F)); }

// --- [SPOTS]

static inline auto spot_threshold(const metal_spot_function_code spot, const float2 at) -> float {
    constexpr float elongation = M_PI_F / 1.6F;
    const float2 offset = 2.0F * (at - metal::floor(at)) - 1.0F;
    const float2 magnitude = metal::abs(offset);
    const float diagonal = magnitude.x + magnitude.y;
    const float largest = metal::max(magnitude.x, magnitude.y);
    const float arm = 1.0F - metal::min(magnitude.x, magnitude.y);
    const auto wavy = [&] {
        const float wave = offset.y - 0.5F * metal::sinpi(offset.x);
        return metal::abs(wave - 2.0F * metal::floor((wave + 1.0F) / 2.0F));
    };
    switch (spot) {
    case metal_spot_function_code_round:
        return disc_coverage(metal::length(offset), 1.0F);
    case metal_spot_function_code_ellipse:
        return disc_coverage(metal::length(offset * float2(1.0F, 1.0F / elongation)), 1.0F / elongation);
    case metal_spot_function_code_diamond:
        return diagonal <= 1.0F ? diagonal * diagonal / 2.0F : 1.0F - (2.0F - diagonal) * (2.0F - diagonal) / 2.0F;
    case metal_spot_function_code_square:
        return largest * largest;
    case metal_spot_function_code_line:
        return magnitude.y;
    case metal_spot_function_code_wavy_line:
        return wavy();
    case metal_spot_function_code_cross:
        return 1.0F - arm * arm;
    }
}

static inline auto spot_coverage(const metal_spot_function_code spot, const float2 point, const float level, const metal_packed_float3x2 screen, const float onset = 0.0F) -> float {
    const float tone = onset < 1.0F ? metal::saturate((level - onset) / (1.0F - onset)) : float(level >= onset);
    const float2 dx = float2(screen.rows[0]);
    const float2 dy = float2(screen.rows[1]);
    const float frequency = metal::max(metal::length(dx), metal::length(dy));
    const float resolved = 1.0F - metal::smoothstep(0.25F, 0.5F, frequency);
    const auto screened = [&] {
        const float2 at = transform(screen) * float3(point, 1.0F);
        const auto contrast = [&](const float2 step) { return metal::abs(spot_threshold(spot, at + 0.5F * step) - spot_threshold(spot, at - 0.5F * step)); };
        const float2 widths(contrast(dx), contrast(dy));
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
    const uint2 extent = texture_extent(labels);
    const int2 own = int2(point);
    const metal::vec<Label, 4> center = labels.read(point);

    struct Nearest_seeds {
        metal::vec<Label, 4> sites;
        int2 squared;
    };

    const auto flooded = [&](const uint tap, const Nearest_seeds held) {
        const int cell = int(tap + tap / 4U);
        const uint2 at = uint2(own + stride * int2(cell % 3 - 1, cell / 3 - 1));
        const auto visited = [&] {
            const auto candidate = labels.read(at);
            const int2 squared = seed_distances_squared(own, candidate);
            const bool2 earlier = candidate.yw < held.sites.yw || (candidate.yw == held.sites.yw && candidate.xz < held.sites.xz);
            const bool2 closer = squared < held.squared || (squared == held.squared && squared < INT_MAX && earlier);
            return Nearest_seeds{metal::select(held.sites, candidate, closer.xxyy), metal::min(squared, held.squared)};
        };
        return metal::all(at < extent) ? visited() : held;
    };
    return fold(0U, 8U, 1U, Nearest_seeds{center, seed_distances_squared(own, center)}, flooded).sites;
}

#endif
