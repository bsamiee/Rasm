#pragma once

#include "primitives.h"
#ifdef __METAL_VERSION__
#include "sampling.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_metal_distance_field_code {
    rasm_metal_distance_field_code_empty,
    rasm_metal_distance_field_code_ellipse,
    rasm_metal_distance_field_code_box,
    rasm_metal_distance_field_code_polygon,
    rasm_metal_distance_field_code_ring,
    rasm_metal_distance_field_code_cross,
    rasm_metal_distance_field_code_heart,
    rasm_metal_distance_field_code_triangle,
    rasm_metal_distance_field_code_capsule,
    rasm_metal_distance_field_code_placed,
    rasm_metal_distance_field_code_inverted,
    rasm_metal_distance_field_code_union,
    rasm_metal_distance_field_code_difference,
    rasm_metal_distance_field_code_intersection,
    rasm_metal_distance_field_code_morph,
} rasm_metal_distance_field_code;

typedef enum rasm_metal_field_limit {
    rasm_metal_field_limit_stack = 8,
} rasm_metal_field_limit;

typedef enum rasm_metal_spot_function_code {
    rasm_metal_spot_function_code_round,
    rasm_metal_spot_function_code_ellipse,
    rasm_metal_spot_function_code_diamond,
    rasm_metal_spot_function_code_square,
    rasm_metal_spot_function_code_line,
    rasm_metal_spot_function_code_wavy_line,
    rasm_metal_spot_function_code_cross,
} rasm_metal_spot_function_code;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_metal_field_program_parameters {
    uint32_t count;
    uint32_t depth;
} rasm_metal_field_program_parameters;

typedef struct rasm_metal_field_instruction_parameters {
    rasm_metal_distance_field_code code;
    rasm_metal_packed_float3x2 frame;
    packed_float4 first;
    packed_float4 second;
} rasm_metal_field_instruction_parameters;

typedef struct rasm_metal_focus_parameters {
    rasm_metal_field_program_parameters program;
    float feather;
    int32_t power;
    float cap;
} rasm_metal_focus_parameters;

static_assert(sizeof(rasm_metal_field_program_parameters) == 8U && alignof(rasm_metal_field_program_parameters) == 4U);
static_assert(sizeof(rasm_metal_field_instruction_parameters) == 60U && alignof(rasm_metal_field_instruction_parameters) == 4U);
static_assert(sizeof(rasm_metal_focus_parameters) == 20U && alignof(rasm_metal_focus_parameters) == 4U);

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

static inline auto rounded_box(const float2 point, const float2 extent, const float radius) -> float {
    const float2 corner = metal::abs(point) - extent + radius;
    return metal::length(metal::max(corner, 0.0F)) + metal::min(metal::max(corner.x, corner.y), 0.0F) - radius;
}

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
    return radial ? length - 1.0F / (largest * root) : (length * (largest * root) - 1.0F) * sum / (root * metal::length(metal::select(float2(bend), float2(1.0F), direction == largest) * inverse));
}

static inline auto smooth_minimum(const float first, const float second, const float smoothing) -> float {
    const float low = metal::min(first, second);
    const float overlap = smoothing - metal::abs(first - second);
    return overlap > 0.0F ? metal::fma(-0.25F * (overlap / smoothing), overlap, low) : low;
}

static inline auto hexagon_rounded(const float2 axial) -> float2 {
    const float3 cube = float3(axial, -axial.x - axial.y);
    const float3 rounded = metal::round(cube);
    const float3 error = metal::abs(rounded - cube);
    const bool fix_x = error.x > metal::max(error.y, error.z);
    return metal::select(rounded.xy, -rounded.yx - rounded.z, bool2(fix_x, !fix_x && error.y > error.z));
}

static inline auto interpolated(const float from, const float to, const float amount) -> float { return from * (1.0F - amount) + to * amount; }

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
    const float radius = roundness * extent.x;
    const float2 side = bearing(span);
    const float depth = side.x * (1.0F - inset);
    const float reach = extent.x - radius;
    const float2 outer = float2(0.0F, reach);
    const float2 inner = reach * depth * side.yx;
    const float angle = metal::precise::atan2(point.x, point.y);
    const float2 folded = metal::length(point) * bearing(metal::abs(angle - 2.0F * span * metal::rint(angle * sides * (0.5F * M_1_PI_F)))).yx;
    return Field_sample{metal::copysign(metal::length(segment_offset(folded, outer, inner)), segment_side(folded, outer, inner)) - radius, extent.x * (1.0F + depth)};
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
    const float2 center = float2(0.25F, 0.75F);
    const float radius = M_SQRT2_F * 0.25F;
    const float scale = extent.x / (center.x + radius);
    const float2 q = float2(metal::abs(point.x), point.y) * ((center.x + radius) / extent.x) + float2(0.0F, (center.y + radius) * 0.5F);
    const auto lobe = [&] { return metal::distance(q, center) - radius; };
    const auto tip = [&] {
        const float nearest = metal::min(metal::distance_squared(q, float2(0.0F, 1.0F)), metal::distance_squared(q, float2(0.5F * metal::max(q.x + q.y, 0.0F))));
        return metal::sqrt(nearest) * metal::sign(q.x - q.y);
    };
    return Field_sample{scale * (q.x + q.y > 1.0F ? lobe() : tip()), 2.0F * radius * scale};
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
    const float2 q = float2(metal::abs(wedge(reach, axis)), metal::dot(reach, axis)) * (1.0F / squared);
    const float k = wedge(tangent, q);
    const bool contained = tangent.x == 0.0F;
    const float3 cap = contained ? float3(from >= to ? start : end, metal::max(from, to)) : k < 0.0F ? float3(start, from) : float3(end, to);
    return contained || k < 0.0F || k > tangent.x ? Field_sample{metal::distance(point, cap.xy) - cap.z, 2.0F * cap.z}
                                                  : Field_sample{metal::dot(tangent, q) - from, 2.0F * interpolated(from, to, k / tangent.x)};
}

// --- [OPERATORS]

static inline auto field_inverted(const Field_sample field) -> Field_sample { return Field_sample{-field.distance, INFINITY}; }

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
    return progress == 0.0F ? first
           : progress == 1.0F
               ? second
               : Field_sample{first.width == 0.0F || second.width == 0.0F ? INFINITY : interpolated(first.distance, second.distance, progress), interpolated(first.width, second.width, progress)};
}

// --- [PROGRAM]

static inline auto field_composed(const rasm_metal_field_instruction_parameters instruction, const float2 pixel, const Field_sample top, const Field_sample below) -> Field_sample {
    const float4 first = instruction.first;
    const float4 second = instruction.second;
    const float2 point = transform(instruction.frame) * float3(pixel, 1.0F);
    switch (instruction.code) {
    case rasm_metal_distance_field_code_empty:
        return field_empty();
    case rasm_metal_distance_field_code_ellipse:
        return field_ellipse(point, first.xy, first.z);
    case rasm_metal_distance_field_code_box:
        return field_box(point, first.xy, first.z);
    case rasm_metal_distance_field_code_polygon:
        return field_polygon(point, first.xy, first.z, first.w, second.x);
    case rasm_metal_distance_field_code_ring:
        return field_ring(point, first.xy, first.z, first.w);
    case rasm_metal_distance_field_code_cross:
        return field_cross(point, first.xy, first.z, first.w);
    case rasm_metal_distance_field_code_heart:
        return field_heart(point, first.xy);
    case rasm_metal_distance_field_code_triangle:
        return field_triangle(point, first.xy, first.z, first.w);
    case rasm_metal_distance_field_code_capsule:
        return field_capsule(point, first.xy, first.zw, second.x, second.y);
    case rasm_metal_distance_field_code_placed:
        return top;
    case rasm_metal_distance_field_code_inverted:
        return field_inverted(top);
    case rasm_metal_distance_field_code_union:
        return field_union(below, top, first.x);
    case rasm_metal_distance_field_code_difference:
        return field_difference(below, top, first.x);
    case rasm_metal_distance_field_code_intersection:
        return field_intersection(below, top, first.x);
    case rasm_metal_distance_field_code_morph:
        return field_morph(below, top, first.x);
    }
}

template <ushort... Slot>
[[gnu::always_inline]] static inline auto field_sample(const device uchar* const instructions, const uint count, const float2 pixel, const metal::integer_sequence<ushort, Slot...>) -> Field_sample {
    const auto shifted = [](const auto stack, const Field_sample top, const ushort drop) {
        return metal::array<Field_sample, sizeof...(Slot)>{{(Slot == 0U ? top : stack[(Slot + drop - 1U) % sizeof...(Slot)])...}};
    };
    const auto stepped = [&](const auto stack, const rasm_metal_field_instruction_parameters instruction) __attribute__((always_inline)) {
        const Field_sample top = field_composed(instruction, pixel, stack[0], stack[1]);
        return instruction.code <= rasm_metal_distance_field_code_capsule    ? shifted(stack, top, 0U)
               : instruction.code <= rasm_metal_distance_field_code_inverted ? shifted(stack, top, 1U)
                                                                             : shifted(stack, top, 2U);
    };
    const auto run = [&](const auto& self, const device uchar* const record, const uint left, const metal::array<Field_sample, sizeof...(Slot)> stack) __attribute__((always_inline)) -> float2 {
        return left == 0U ? float2(stack[0].distance, stack[0].width) : self(self, next_record(record), left - 1U, stepped(stack, parameters_of<rasm_metal_field_instruction_parameters>(record)));
    };
    const float2 sampled = run(run, instructions, count, metal::array<Field_sample, sizeof...(Slot)>{{(void(Slot), field_empty())...}});
    return Field_sample{sampled.x, sampled.y};
}

[[gnu::always_inline]] static inline auto field_sample(const device uchar* const instructions, const rasm_metal_field_program_parameters program, const float2 pixel) -> Field_sample {
    return program.depth <= 2U ? field_sample(instructions, program.count, pixel, metal::make_integer_sequence<ushort, 2>{})
                               : field_sample(instructions, program.count, pixel, metal::make_integer_sequence<ushort, rasm_metal_field_limit_stack>{});
}

// --- [COVERAGE]

static inline auto field_coverage(const float distance, const float band) -> float { return metal::saturate(0.5F - distance / band); }

static inline auto field_coverage(const Field_sample field, const float growth, const float band) -> float {
    return metal::min(field_coverage(field.distance - growth, band), metal::max((field.width + 2.0F * growth) / band, 0.0F));
}

static inline auto field_stroke(const float distance, const float width, const float band) -> float {
    const float small = metal::min(width, band);
    const float large = metal::max(width, band);
    return metal::max(0.0F, metal::min(small, small / 2.0F - (metal::abs(distance) - large / 2.0F))) / band;
}

// --- [SPOTS]

static inline auto spot_threshold(const rasm_metal_spot_function_code spot, const float2 at) -> float {
    constexpr float elongation = M_PI_F / 1.6F;
    const float2 offset = 2.0F * (at - metal::floor(at)) - 1.0F;
    const float2 magnitude = metal::abs(offset);
    const float diagonal = magnitude.x + magnitude.y;
    const float largest = metal::max(magnitude.x, magnitude.y);
    const float arm = 1.0F - metal::min(magnitude.x, magnitude.y);
    const auto quarter = [](const float rho, const float height) {
        const auto chord = [rho](const float distance) { return metal::sqrt(metal::max(rho - distance, 0.0F) * (rho + distance)); };
        const float reach = metal::min(rho, 1.0F);
        const float knee = metal::min(chord(height), reach);
        const float2 low = float2(chord(knee), knee);
        const float2 high = float2(chord(reach), reach);
        return height * knee + (high.x * high.y - low.x * low.y + rho * rho * metal::precise::atan2(wedge(low, high), metal::dot(low, high))) / 2.0F;
    };
    const auto wavy = [&] {
        const float wave = offset.y - 0.5F * metal::sinpi(offset.x);
        return metal::abs(wave - 2.0F * metal::floor((wave + 1.0F) / 2.0F));
    };
    switch (spot) {
    case rasm_metal_spot_function_code_round:
        return quarter(metal::length(offset), 1.0F);
    case rasm_metal_spot_function_code_ellipse:
        return elongation * quarter(metal::length(offset * float2(1.0F, 1.0F / elongation)), 1.0F / elongation);
    case rasm_metal_spot_function_code_diamond:
        return diagonal <= 1.0F ? diagonal * diagonal / 2.0F : 1.0F - (2.0F - diagonal) * (2.0F - diagonal) / 2.0F;
    case rasm_metal_spot_function_code_square:
        return largest * largest;
    case rasm_metal_spot_function_code_line:
        return magnitude.y;
    case rasm_metal_spot_function_code_wavy_line:
        return wavy();
    case rasm_metal_spot_function_code_cross:
        return 1.0F - arm * arm;
    }
}

static inline auto spot_coverage(const rasm_metal_spot_function_code spot, const float2 point, const float level, const rasm_metal_packed_float3x2 screen, const float onset) -> float {
    const float2 at = transform(screen) * float3(point, 1.0F);
    const float t = spot_threshold(spot, at);
    const float k = metal::saturate((level - onset) / (1.0F - onset));
    const float w = metal::abs(spot_threshold(spot, at + float2(screen.rows[0])) - t) + metal::abs(spot_threshold(spot, at + float2(screen.rows[1])) - t);
    return w > 0.0F ? metal::saturate((k * (1.0F + w) - t) / w) : t < k ? 1.0F : 0.0F;
}

// --- [MEDIA]

static inline auto optical_coverage(const float optical_depth) -> float {
    const float half_depth = optical_depth / 2.0F;
    return metal::abs(half_depth) < 0.25F ? (2.0F * metal::precise::sinh(half_depth)) * metal::exp(-half_depth) : 1.0F - metal::exp(-optical_depth);
}

// --- [JUMP_FLOOD]

template <typename Label>
static inline auto seed_distances_squared(const int2 point, const metal::vec<Label, 4> seeds) -> int2 {
    const int4 delta = point.xyxy - int4(seeds);
    return metal::select(int2(INT_MAX), delta.xz * delta.xz + delta.yw * delta.yw, seeds.xz >= Label(0));
}

template <typename Label>
static inline auto jump_flood_step(const metal::texture2d<Label, metal::access::read> labels, const uint2 point, const int stride) -> metal::vec<Label, 4> {
    const uint2 extent = texture_extent(labels);
    const int2 own = int2(point);
    const metal::vec<Label, 4> center = labels.read(point);
    const auto flooded = [&](const auto& self, const int tap, const metal::vec<Label, 4> best, const int2 distances) -> metal::vec<Label, 4> {
        const int cell = tap + tap / 4;
        const uint2 at = uint2(own + stride * int2(cell % 3 - 1, cell / 3 - 1));
        const metal::vec<Label, 4> candidate = metal::all(at < extent) ? labels.read(at) : best;
        const int2 separations = seed_distances_squared(own, candidate);
        const metal::vec<Label, 4> nearest = metal::select(best, candidate, (separations < distances).xxyy);
        return tap < 7 ? self(self, tap + 1, nearest, metal::min(separations, distances)) : nearest;
    };
    return flooded(flooded, 0, center, seed_distances_squared(own, center));
}

// --- [SIGNED_DISTANCE_AND_ANTIALIASING]

constexpr constant float squircle_exponent = 3.2588473F;
constexpr constant float squircle_extent = 1.52866495F;

static inline auto sdf_rounded_box(const float2 point, const float2 half_size, const float radius) -> float {
    return rounded_box(point, half_size, metal::clamp(radius, 0.0F, metal::max(metal::min(half_size.x, half_size.y), 0.0F)));
}

static inline auto squircle_corner(const float2 q, const float extent) -> float3 {
    const float far = metal::max(q.x, q.y);
    const float2 powered = metal::fast::exp2(float2(squircle_exponent, 2.0F * squircle_exponent - 2.0F) * metal::fast::log2(metal::min(q.x, q.y) / far));
    const float sum = 1.0F + powered.x;
    return float3((far - extent * metal::fast::powr(sum, -1.0F / squircle_exponent)) * sum * metal::fast::rsqrt(1.0F + powered.y), powered);
}

static inline auto sdf_continuous_squircle(const float2 point, const float2 half_size, const float radius) -> float {
    const float extent = metal::clamp(radius * squircle_extent, 0.0F, metal::max(metal::min(half_size.x, half_size.y), 0.0F));
    const float2 q = metal::abs(point) - (half_size - extent);
    return extent > 1e-4F && metal::all(q > 0.0F) ? squircle_corner(q, extent).x : rounded_box(point, half_size, 0.0F);
}

static inline auto sdf_shape_distance(const float2 local, const float2 half_size, const float4 radii, const bool continuous) -> float {
    const float2 selected = metal::select(radii.xz, radii.yw, local.x > 0.0F);
    const float radius = metal::select(selected.x, selected.y, local.y > 0.0F);
    return continuous ? sdf_continuous_squircle(local, half_size, radius) : sdf_rounded_box(local, half_size, radius);
}

static inline auto sdf_shape_contour(const float2 local, const float2 half_size, const float radius, const bool continuous) -> Field_contour {
    const float extent = metal::clamp(radius * (continuous ? squircle_extent : 1.0F), 0.0F, metal::max(metal::min(half_size.x, half_size.y), 0.0F));
    const float2 q = metal::abs(local) - (half_size - extent);
    const bool2 farther = q >= q.yx;
    const auto round = [&] {
        const float reach = metal::fast::length(q);
        return Field_contour{reach - extent, q / reach};
    };
    const auto bent = [&] {
        const float3 corner = squircle_corner(q, extent);
        const float2 shares = corner.yz / (1.0F + corner.yz);
        const float2 turned = corner.x * (squircle_exponent - 1.0F) * (shares.y - shares.x) / q;
        return Field_contour{corner.x, metal::select(float2(metal::fast::sqrt(corner.z)), float2(1.0F), farther) * metal::fast::rsqrt(1.0F + corner.z) + metal::select(-turned, turned, farther)};
    };
    const Field_contour found = metal::any(q <= 0.0F) ? Field_contour{metal::max(q.x, q.y) - extent, q.x > q.y ? float2(1.0F, 0.0F) : float2(0.0F, 1.0F)} : continuous ? bent() : round();
    return {found.distance, metal::select(found.slope, -found.slope, local < 0.0F)};
}

static inline auto sdf_smin_cubic_blend(const float a, const float b, const float k) -> float2 {
    const float safe_k = metal::max(k, 1e-5F);
    const float h = metal::max(safe_k - metal::abs(a - b), 0.0F) / safe_k;
    const float m = h * h * h * 0.5F;
    const float s = m * safe_k * (1.0F / 3.0F);
    const bool a_lt_b = a < b;
    const float dist = metal::select(b - s, a - s, a_lt_b);
    const float blend = metal::select(1.0F - m, m, a_lt_b);
    return metal::select(float2(metal::min(a, b), metal::select(1.0F, 0.0F, a_lt_b)), float2(dist, blend), k > 0.0F);
}

static inline auto sdf_aa_fill(const float distance, const float pixel_width) -> float { return field_coverage(distance, metal::max(pixel_width, 1e-4F)); }

static inline auto sdf_aa_stroke(const float distance, const float stroke_width, const float pixel_width) -> float {
    const float pw = metal::max(pixel_width, 1e-4F);
    const float w = metal::max(stroke_width, 0.0F);
    return metal::saturate(w * (1.0F / pw)) * sdf_aa_fill(metal::abs(distance) - 0.5F * metal::max(w, pw), pixel_width);
}

static inline auto sdf_analytic_shadow(const float distance, const float feather) -> float {
    constexpr float a = 0.147F;
    const float x = distance / (M_SQRT2_F * metal::max(feather, 0.5F));
    const float x2 = x * x;
    const float ax2 = a * x2;
    const float erf = metal::copysign(metal::fast::sqrt(metal::max(0.0F, 1.0F - metal::fast::exp(-x2 * (4.0F / M_PI_F + ax2) / (1.0F + ax2)))), x);
    return 0.5F - 0.5F * erf;
}

#endif
