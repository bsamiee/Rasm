#pragma once

#include "metal/shaders/shared/shader_types.h"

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

#ifdef __METAL_VERSION__
struct Field_sample {
    float distance;
    float width;
};
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

// --- [GEOMETRY]

inline auto wedge(const float2 first, const float2 second) -> float { return first.x * second.y - first.y * second.x; }

inline auto segment_offset(const float2 point, const float2 start, const float2 end) -> float2 {
    const float2 edge = end - start;
    const float2 reach = point - start;
    return reach - edge * (metal::all(edge == 0.0F) ? 0.0F : metal::clamp(metal::dot(reach, edge) / metal::length_squared(edge), 0.0F, 1.0F));
}

inline auto segment_side(const float2 point, const float2 start, const float2 end) -> float { return wedge(end - start, point - start); }

inline auto rounded_box(const float2 point, const float2 extent, const float radius) -> float {
    const float2 corner = metal::abs(point) - extent + radius;
    return metal::length(metal::max(corner, 0.0F)) + metal::min(metal::max(corner.x, corner.y), 0.0F) - radius;
}

inline auto superellipse(const float2 point, const float2 extent, const float exponent) -> float {
    const float length = metal::length(point);
    const float2 direction = length > 0.0F ? metal::abs(point / length) / extent : float2(0.0F, 1.0F / extent.y);
    const float largest = metal::max(direction.x, direction.y);
    const float smallest = metal::min(direction.x, direction.y);
    const float sum = smallest > 0.0F ? 1.0F + metal::pow(smallest / largest, exponent) : 1.0F;
    if (exponent < 1.0F) {
        return length - (sum == 1.0F ? 1.0F : metal::exp(-metal::log(sum) / exponent)) / largest;
    }
    const float level = largest * metal::pow(sum, 1.0F / exponent);
    const float scaled = length * level - 1.0F;
    return exponent == 1.0F ? scaled / metal::length(1.0F / extent)
                            : scaled / metal::length(float2(metal::pow(direction.x / level, exponent - 1.0F) / extent.x, metal::pow(direction.y / level, exponent - 1.0F) / extent.y));
}

inline auto smooth_minimum(const float first, const float second, const float smoothing) -> float {
    const float low = metal::min(first, second);
    const float overlap = smoothing - metal::abs(first - second);
    return overlap > 0.0F ? metal::fma(-0.25F * (overlap / smoothing), overlap, low) : low;
}

inline auto interpolated(const float from, const float to, const float amount) -> float { return from * (1.0F - amount) + to * amount; }

// --- [PRIMITIVES]

inline auto field_empty() -> Field_sample { return Field_sample{INFINITY, 0.0F}; }

inline auto field_ellipse(const float2 point, const float2 extent, const float exponent) -> Field_sample {
    return Field_sample{superellipse(point, extent, exponent), 2.0F * metal::min(extent.x, extent.y)};
}

inline auto field_box(const float2 point, const float2 extent, const float roundness) -> Field_sample {
    const float small = metal::min(extent.x, extent.y);
    return Field_sample{rounded_box(point, extent, roundness * small), 2.0F * small};
}

inline auto field_polygon(const float2 point, const float2 extent, const float sides, const float inset, const float roundness) -> Field_sample {
    const float span = M_PI_F / sides;
    const float radius = roundness * extent.x;
    float cosine = 0.0F;
    const float sine = metal::sincos(span, cosine);
    const float depth = cosine * (1.0F - inset);
    const float reach = extent.x - radius;
    const float2 outer = float2(0.0F, reach);
    const float2 inner = float2(reach * depth * sine, reach * depth * cosine);
    const float angle = metal::atan2(point.x, point.y);
    const float period = 2.0F * span;
    float turned_cosine = 0.0F;
    const float turned_sine = metal::sincos(metal::abs(angle - period * metal::rint(angle / period)), turned_cosine);
    const float2 folded = metal::length(point) * float2(turned_sine, turned_cosine);
    return Field_sample{metal::copysign(metal::length(segment_offset(folded, outer, inner)), segment_side(folded, outer, inner)) - radius, extent.x * (1.0F + depth)};
}

inline auto field_ring(const float2 point, const float2 extent, const float exponent, const float inset) -> Field_sample {
    const float band = inset * metal::min(extent.x, extent.y);
    return Field_sample{metal::abs(superellipse(point, extent, exponent) + band * 0.5F) - band * 0.5F, band};
}

inline auto field_cross(const float2 point, const float2 extent, const float inset, const float roundness) -> Field_sample {
    const float arm = (1.0F - inset) * metal::min(extent.x, extent.y);
    return Field_sample{metal::min(rounded_box(point, float2(extent.x, arm), roundness * arm), rounded_box(point, float2(arm, extent.y), roundness * arm)), 2.0F * arm};
}

inline auto field_heart(const float2 point, const float2 extent) -> Field_sample {
    const float2 center = float2(0.25F, 0.75F);
    const float radius = M_SQRT2_F * 0.25F;
    const float scale = extent.x / (center.x + radius);
    const float middle = (center.y + radius) * 0.5F;
    const float2 q = float2(metal::abs(point.x), point.y + middle * scale) / scale;
    const float lobe = scale * (metal::distance(q, center) - radius);
    const float point_end = scale * metal::min(metal::distance(q, float2(0.0F, 1.0F)), metal::distance(q, float2(0.5F * metal::max(q.x + q.y, 0.0F)))) * metal::sign(q.x - q.y);
    return Field_sample{q.x + q.y > 1.0F ? lobe : point_end, 2.0F * radius * scale};
}

inline auto field_triangle(const float2 point, const float2 extent, const float apex, const float roundness) -> Field_sample {
    const float2 a = -extent;
    const float2 b = float2(extent.x, -extent.y);
    const float2 c = float2(apex * extent.x, extent.y);
    const float opposite = metal::distance(b, c);
    const float across = metal::distance(c, a);
    const float under = metal::distance(a, b);
    const float perimeter = opposite + across + under;
    const float twice_area = 4.0F * extent.x * extent.y;
    const float2 incenter = (opposite * a + across * b + under * c) / perimeter;
    const float2 p = metal::mix(incenter, a, 1.0F - roundness);
    const float2 q = metal::mix(incenter, b, 1.0F - roundness);
    const float2 r = metal::mix(incenter, c, 1.0F - roundness);
    const float nearest = metal::min(metal::length(segment_offset(point, p, q)), metal::min(metal::length(segment_offset(point, q, r)), metal::length(segment_offset(point, r, p))));
    const float inside = metal::min(segment_side(point, p, q), metal::min(segment_side(point, q, r), segment_side(point, r, p)));
    return Field_sample{nearest * (inside > 0.0F ? -1.0F : 1.0F) - roundness * twice_area / perimeter, twice_area / metal::max(under, metal::max(opposite, across))};
}

inline auto field_capsule(const float2 point, const float2 start, const float2 end, const float from, const float to) -> Field_sample {
    const float2 axis = end - start;
    const float lean = from - to;
    const float squared = metal::length_squared(axis);
    const float2 tangent = float2(metal::sqrt(metal::max(squared - lean * lean, 0.0F)), lean);
    if (tangent.x == 0.0F) {
        const float2 center = from >= to ? start : end;
        const float radius = metal::max(from, to);
        return Field_sample{metal::distance(point, center) - radius, 2.0F * radius};
    }
    const float2 q = float2(metal::abs(wedge(point - start, axis)), metal::dot(point - start, axis)) / squared;
    const float k = wedge(tangent, q);
    return k < 0.0F        ? Field_sample{metal::distance(point, start) - from, 2.0F * from}
           : k > tangent.x ? Field_sample{metal::distance(point, end) - to, 2.0F * to}
                           : Field_sample{metal::dot(tangent, q) - from, 2.0F * interpolated(from, to, k / tangent.x)};
}

// --- [OPERATORS]

inline auto field_inverted(const Field_sample field) -> Field_sample { return Field_sample{-field.distance, INFINITY}; }

inline auto field_union(const Field_sample first, const Field_sample second, const float smoothing) -> Field_sample {
    return Field_sample{smooth_minimum(first.distance, second.distance, smoothing), metal::max(first.width, second.width)};
}

inline auto field_difference(const Field_sample first, const Field_sample second, const float smoothing) -> Field_sample {
    return Field_sample{-smooth_minimum(-first.distance, second.distance, smoothing), first.width};
}

inline auto field_intersection(const Field_sample first, const Field_sample second, const float smoothing) -> Field_sample {
    return Field_sample{-smooth_minimum(-first.distance, -second.distance, smoothing), metal::min(first.width, second.width)};
}

inline auto field_morph(const Field_sample first, const Field_sample second, const float progress) -> Field_sample {
    return progress == 0.0F ? first
           : progress == 1.0F
               ? second
               : Field_sample{first.width == 0.0F || second.width == 0.0F ? INFINITY : interpolated(first.distance, second.distance, progress), interpolated(first.width, second.width, progress)};
}

// --- [PROGRAM]

inline auto field_pushed(thread Field_sample* const stack, const uint at, const Field_sample field) -> uint {
    stack[at] = field;
    return at + 1U;
}

inline auto field_step(thread Field_sample* const stack, const uint depth, const rasm_metal_distance_field_code code, const float2 point, const float4 first, const float4 second) -> uint {
    switch (code) {
    case rasm_metal_distance_field_code_empty:
        return field_pushed(stack, depth, field_empty());
    case rasm_metal_distance_field_code_ellipse:
        return field_pushed(stack, depth, field_ellipse(point, first.xy, first.z));
    case rasm_metal_distance_field_code_box:
        return field_pushed(stack, depth, field_box(point, first.xy, first.z));
    case rasm_metal_distance_field_code_polygon:
        return field_pushed(stack, depth, field_polygon(point, first.xy, first.z, first.w, second.x));
    case rasm_metal_distance_field_code_ring:
        return field_pushed(stack, depth, field_ring(point, first.xy, first.z, first.w));
    case rasm_metal_distance_field_code_cross:
        return field_pushed(stack, depth, field_cross(point, first.xy, first.z, first.w));
    case rasm_metal_distance_field_code_heart:
        return field_pushed(stack, depth, field_heart(point, first.xy));
    case rasm_metal_distance_field_code_triangle:
        return field_pushed(stack, depth, field_triangle(point, first.xy, first.z, first.w));
    case rasm_metal_distance_field_code_capsule:
        return field_pushed(stack, depth, field_capsule(point, first.xy, first.zw, second.x, second.y));
    case rasm_metal_distance_field_code_placed:
        return depth;
    case rasm_metal_distance_field_code_inverted:
        return field_pushed(stack, depth - 1U, field_inverted(stack[depth - 1U]));
    case rasm_metal_distance_field_code_union:
        return field_pushed(stack, depth - 2U, field_union(stack[depth - 2U], stack[depth - 1U], first.x));
    case rasm_metal_distance_field_code_difference:
        return field_pushed(stack, depth - 2U, field_difference(stack[depth - 2U], stack[depth - 1U], first.x));
    case rasm_metal_distance_field_code_intersection:
        return field_pushed(stack, depth - 2U, field_intersection(stack[depth - 2U], stack[depth - 1U], first.x));
    case rasm_metal_distance_field_code_morph:
        return field_pushed(stack, depth - 2U, field_morph(stack[depth - 2U], stack[depth - 1U], first.x));
    }
}

inline auto field_sample(const device uchar* const instructions, const rasm_metal_field_program_parameters program, const float2 pixel) -> Field_sample {
    Field_sample stack[rasm_metal_field_limit_stack];
    uint depth = 0U;
    const device uchar* record = instructions;
    for (uint step = 0U; step < program.count; ++step, record = next_record(record)) {
        const device rasm_metal_field_instruction_parameters& instruction = parameters_of<rasm_metal_field_instruction_parameters>(record);
        depth = field_step(stack, depth, instruction.code, transform(instruction.frame) * float3(pixel, 1.0F), float4(instruction.first), float4(instruction.second));
    }
    return stack[0];
}

// --- [COVERAGE]

inline auto field_coverage(const float distance, const float band) -> float { return metal::clamp(0.5F - distance / band, 0.0F, 1.0F); }

inline auto field_coverage(const Field_sample field, const float growth, const float band) -> float {
    return metal::min(field_coverage(field.distance - growth, band), metal::max((field.width + 2.0F * growth) / band, 0.0F));
}

inline auto field_stroke(const float distance, const float width, const float band) -> float {
    const float small = metal::min(width, band);
    const float large = metal::max(width, band);
    return metal::max(0.0F, metal::min(small, small / 2.0F - (metal::abs(distance) - large / 2.0F))) / band;
}

inline auto smootherstep(const float edge0, const float edge1, const float x) -> float {
    const float t = metal::clamp((x - edge0) / (edge1 - edge0), 0.0F, 1.0F);
    return t * t * t * (t * (6.0F * t - 15.0F) + 10.0F);
}

// --- [SPOTS]

inline auto spot_arc(const float rho, const float x) -> float {
    const float y = metal::sqrt(rho * rho - x * x);
    return (x * y + rho * rho * metal::atan2(x, y)) / 2.0F;
}

inline auto spot_quarter(const float rho, const float width, const float height) -> float {
    const float reach = metal::min(rho, width);
    const float knee = metal::min(metal::sqrt(metal::max(rho * rho - height * height, 0.0F)), reach);
    return height * knee + spot_arc(rho, reach) - spot_arc(rho, knee);
}

inline auto spot_level(const rasm_metal_spot_function_code spot, const float2 offset) -> float {
    switch (spot) {
    case rasm_metal_spot_function_code_round:
        return spot_quarter(metal::length(offset), 1.0F, 1.0F);
    case rasm_metal_spot_function_code_ellipse: {
        constexpr float elongation = M_PI_F / 1.6F;
        return elongation * spot_quarter(metal::length(float2(offset.x, offset.y / elongation)), 1.0F, 1.0F / elongation);
    }
    case rasm_metal_spot_function_code_diamond: {
        const float diagonal = metal::abs(offset.x) + metal::abs(offset.y);
        return diagonal <= 1.0F ? diagonal * diagonal / 2.0F : 1.0F - (2.0F - diagonal) * (2.0F - diagonal) / 2.0F;
    }
    case rasm_metal_spot_function_code_square: {
        const float largest = metal::max(metal::abs(offset.x), metal::abs(offset.y));
        return largest * largest;
    }
    case rasm_metal_spot_function_code_line:
        return metal::abs(offset.y);
    case rasm_metal_spot_function_code_wavy_line: {
        const float wave = offset.y - 0.5F * metal::sinpi(offset.x);
        return metal::abs(wave - 2.0F * metal::floor((wave + 1.0F) / 2.0F));
    }
    case rasm_metal_spot_function_code_cross: {
        const float arm = 1.0F - metal::min(metal::abs(offset.x), metal::abs(offset.y));
        return 1.0F - arm * arm;
    }
    }
}

inline auto spot_threshold(const rasm_metal_spot_function_code spot, const float2 at) -> float { return spot_level(spot, 2.0F * (at - metal::floor(at)) - 1.0F); }

inline auto spot_coverage(const rasm_metal_spot_function_code spot, const float2 point, const float level, const rasm_metal_packed_float3x2 screen, const float onset) -> float {
    const float2 at = transform(screen) * float3(point, 1.0F);
    const float t = spot_threshold(spot, at);
    const float k = metal::clamp((level - onset) / (1.0F - onset), 0.0F, 1.0F);
    const float w = metal::abs(spot_threshold(spot, at + float2(screen.rows[0])) - t) + metal::abs(spot_threshold(spot, at + float2(screen.rows[1])) - t);
    return w > 0.0F ? metal::clamp((k * (1.0F + w) - w / 2.0F - t) / w + 0.5F, 0.0F, 1.0F) : t < k ? 1.0F : 0.0F;
}

// --- [MEDIA]

inline auto extinction_path(const float distance, const float start, const float attenuation, const float cutoff) -> float {
    return distance > start && distance <= cutoff ? (distance - start) / attenuation : 0.0F;
}

inline auto optical_coverage(const float optical_depth) -> float {
    const float half_depth = optical_depth / 2.0F;
    return metal::abs(half_depth) < 0.25F ? (2.0F * metal::precise::sinh(half_depth)) * metal::exp(-half_depth) : 1.0F - metal::exp(-optical_depth);
}

inline auto extinction(const float path, const float density) -> float { return metal::isinf(path) ? 1.0F : optical_coverage(path * density); }

#endif
