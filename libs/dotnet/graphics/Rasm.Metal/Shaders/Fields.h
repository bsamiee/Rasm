#pragma once

#include <ShaderTypes.h>

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum DistanceFieldCode {
    DistanceFieldCodeEmpty,
    DistanceFieldCodeEllipse,
    DistanceFieldCodeBox,
    DistanceFieldCodePolygon,
    DistanceFieldCodeRing,
    DistanceFieldCodeCross,
    DistanceFieldCodeHeart,
    DistanceFieldCodeTriangle,
    DistanceFieldCodeCapsule,
    DistanceFieldCodePlaced,
    DistanceFieldCodeInverted,
    DistanceFieldCodeUnion,
    DistanceFieldCodeDifference,
    DistanceFieldCodeIntersection,
    DistanceFieldCodeMorph,
} DistanceFieldCode;

typedef enum FieldLimit {
    FieldLimitStack = 8,
} FieldLimit;

typedef enum SpotFunctionCode {
    SpotFunctionCodeRound,
    SpotFunctionCodeEllipse,
    SpotFunctionCodeDiamond,
    SpotFunctionCodeSquare,
    SpotFunctionCodeLine,
    SpotFunctionCodeWavyLine,
    SpotFunctionCodeCross,
} SpotFunctionCode;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct FieldProgramParameters {
    uint32_t Count;
    uint32_t Depth;
} FieldProgramParameters;

typedef struct FieldInstructionParameters {
    DistanceFieldCode Code;
    packed_float3x2 Frame;
    packed_float4 First;
    packed_float4 Second;
} FieldInstructionParameters;

typedef struct FocusParameters {
    FieldProgramParameters Program;
    float Feather;
    int32_t Power;
    float Cap;
} FocusParameters;

#ifdef __METAL_VERSION__
struct FieldSample {
    float Distance;
    float Width;
};

struct BrickCell {
    int2 Cell;
    float Side;
    int2 Across;
};
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

// --- [GEOMETRY]

inline auto wedge(const float2 first, const float2 second) -> float { return first.x * second.y - first.y * second.x; }

inline auto segment_offset(const float2 point, const float2 start, const float2 end) -> float2 {
    const float2 edge = end - start;
    const float2 reach = point - start;
    return reach - edge * (metal::all(edge == 0.0f) ? 0.0f : metal::clamp(metal::dot(reach, edge) / metal::length_squared(edge), 0.0f, 1.0f));
}

inline auto segment_side(const float2 point, const float2 start, const float2 end) -> float { return wedge(end - start, point - start); }

inline auto rounded_box(const float2 point, const float2 extent, const float radius) -> float {
    const float2 corner = metal::abs(point) - extent + radius;
    return metal::length(metal::max(corner, 0.0f)) + metal::min(metal::max(corner.x, corner.y), 0.0f) - radius;
}

inline auto superellipse(const float2 point, const float2 extent, const float exponent) -> float {
    const float length = metal::length(point);
    const float2 direction = length > 0.0f ? metal::abs(point / length) / extent : float2(0.0f, 1.0f / extent.y);
    const float largest = metal::max(direction.x, direction.y);
    const float level = largest * metal::pow(metal::pow(direction.x / largest, exponent) + metal::pow(direction.y / largest, exponent), 1.0f / exponent);
    const float scaled = length * level - 1.0f;
    return exponent < 1.0f    ? scaled / level
           : exponent == 1.0f ? scaled / metal::length(1.0f / extent)
                              : scaled / metal::length(float2(metal::pow(direction.x / level, exponent - 1.0f) / extent.x, metal::pow(direction.y / level, exponent - 1.0f) / extent.y));
}

inline auto smooth_minimum(const float first, const float second, const float smoothing) -> float {
    const float low = metal::min(first, second);
    const float overlap = smoothing - metal::abs(first - second);
    return overlap > 0.0f ? low - overlap * overlap / (4.0f * smoothing) : low;
}

inline auto interpolated(const float from, const float to, const float amount) -> float { return from * (1.0f - amount) + to * amount; }

// --- [PRIMITIVES]

inline auto field_empty() -> FieldSample { return FieldSample{INFINITY, 0.0f}; }

inline auto field_ellipse(const float2 point, const float2 extent, const float exponent) -> FieldSample {
    return FieldSample{superellipse(point, extent, exponent), 2.0f * metal::min(extent.x, extent.y)};
}

inline auto field_box(const float2 point, const float2 extent, const float roundness) -> FieldSample {
    const float small = metal::min(extent.x, extent.y);
    return FieldSample{rounded_box(point, extent, roundness * small), 2.0f * small};
}

inline auto field_polygon(const float2 point, const float2 extent, const float sides, const float inset, const float roundness) -> FieldSample {
    const float span = M_PI_F / sides;
    const float radius = roundness * extent.x;
    float cosine = 0.0f;
    const float sine = metal::sincos(span, cosine);
    const float depth = cosine * (1.0f - inset);
    const float reach = extent.x - radius;
    const float2 outer = float2(0.0f, reach);
    const float2 inner = float2(reach * depth * sine, reach * depth * cosine);
    const float angle = metal::atan2(point.x, point.y);
    const float period = 2.0f * span;
    float turned_cosine = 0.0f;
    const float turned_sine = metal::sincos(metal::abs(angle - period * metal::rint(angle / period)), turned_cosine);
    const float2 folded = metal::length(point) * float2(turned_sine, turned_cosine);
    return FieldSample{metal::copysign(metal::length(segment_offset(folded, outer, inner)), segment_side(folded, outer, inner)) - radius, extent.x * (1.0f + depth)};
}

inline auto field_ring(const float2 point, const float2 extent, const float exponent, const float inset) -> FieldSample {
    const float band = inset * metal::min(extent.x, extent.y);
    return FieldSample{metal::abs(superellipse(point, extent, exponent) + band * 0.5f) - band * 0.5f, band};
}

inline auto field_cross(const float2 point, const float2 extent, const float inset, const float roundness) -> FieldSample {
    const float arm = (1.0f - inset) * metal::min(extent.x, extent.y);
    return FieldSample{metal::min(rounded_box(point, float2(extent.x, arm), roundness * arm), rounded_box(point, float2(arm, extent.y), roundness * arm)), 2.0f * arm};
}

inline auto field_heart(const float2 point, const float2 extent) -> FieldSample {
    const float2 center = float2(0.25f, 0.75f);
    const float radius = M_SQRT2_F * 0.25f;
    const float scale = extent.x / (center.x + radius);
    const float middle = (center.y + radius) * 0.5f;
    const float2 q = float2(metal::abs(point.x), point.y + middle * scale) / scale;
    const float lobe = scale * (metal::distance(q, center) - radius);
    const float point_end = scale * metal::min(metal::distance(q, float2(0.0f, 1.0f)), metal::distance(q, float2(0.5f * metal::max(q.x + q.y, 0.0f)))) * metal::sign(q.x - q.y);
    return FieldSample{q.x + q.y > 1.0f ? lobe : point_end, 2.0f * radius * scale};
}

inline auto field_triangle(const float2 point, const float2 extent, const float apex, const float roundness) -> FieldSample {
    const float2 a = -extent;
    const float2 b = float2(extent.x, -extent.y);
    const float2 c = float2(apex * extent.x, extent.y);
    const float opposite = metal::distance(b, c);
    const float across = metal::distance(c, a);
    const float under = metal::distance(a, b);
    const float perimeter = opposite + across + under;
    const float twice_area = 4.0f * extent.x * extent.y;
    const float2 incenter = (opposite * a + across * b + under * c) / perimeter;
    const float2 p = metal::mix(incenter, a, 1.0f - roundness);
    const float2 q = metal::mix(incenter, b, 1.0f - roundness);
    const float2 r = metal::mix(incenter, c, 1.0f - roundness);
    const float nearest = metal::min(metal::length(segment_offset(point, p, q)), metal::min(metal::length(segment_offset(point, q, r)), metal::length(segment_offset(point, r, p))));
    const float inside = metal::min(segment_side(point, p, q), metal::min(segment_side(point, q, r), segment_side(point, r, p)));
    return FieldSample{nearest * (inside > 0.0f ? -1.0f : 1.0f) - roundness * twice_area / perimeter, twice_area / metal::max(under, metal::max(opposite, across))};
}

inline auto field_capsule(const float2 point, const float2 start, const float2 end, const float from, const float to) -> FieldSample {
    const float2 axis = end - start;
    const float lean = from - to;
    const float squared = metal::length_squared(axis);
    const float2 tangent = float2(metal::sqrt(metal::max(squared - lean * lean, 0.0f)), lean);
    const float2 center = from >= to ? start : end;
    const float radius = from >= to ? from : to;
    const float2 q = float2(metal::abs(wedge(point - start, axis)), metal::dot(point - start, axis)) / squared;
    const float k = wedge(tangent, q);
    return tangent.x == 0.0f ? FieldSample{metal::distance(point, center) - radius, 2.0f * radius}
           : k < 0.0f        ? FieldSample{metal::sqrt(squared * metal::length_squared(q)) - from, 2.0f * from}
           : k > tangent.x   ? FieldSample{metal::sqrt(squared * (metal::length_squared(q) + 1.0f - 2.0f * q.y)) - to, 2.0f * to}
                             : FieldSample{metal::dot(tangent, q) - from, 2.0f * interpolated(from, to, k / tangent.x)};
}

// --- [OPERATORS]

inline auto field_inverted(const FieldSample field) -> FieldSample { return FieldSample{-field.Distance, INFINITY}; }

inline auto field_union(const FieldSample first, const FieldSample second, const float smoothing) -> FieldSample {
    return FieldSample{smooth_minimum(first.Distance, second.Distance, smoothing), metal::max(first.Width, second.Width)};
}

inline auto field_difference(const FieldSample first, const FieldSample second, const float smoothing) -> FieldSample {
    return FieldSample{-smooth_minimum(-first.Distance, second.Distance, smoothing), first.Width};
}

inline auto field_intersection(const FieldSample first, const FieldSample second, const float smoothing) -> FieldSample {
    return FieldSample{-smooth_minimum(-first.Distance, -second.Distance, smoothing), metal::min(first.Width, second.Width)};
}

inline auto field_morph(const FieldSample first, const FieldSample second, const float progress) -> FieldSample {
    return progress == 0.0f ? first
           : progress == 1.0f
               ? second
               : FieldSample{first.Width == 0.0f || second.Width == 0.0f ? INFINITY : interpolated(first.Distance, second.Distance, progress), interpolated(first.Width, second.Width, progress)};
}

// --- [PROGRAM]

inline auto field_pushed(thread FieldSample* const stack, const uint at, const FieldSample field) -> uint {
    stack[at] = field;
    return at + 1u;
}

inline auto field_step(thread FieldSample* const stack, const uint depth, const DistanceFieldCode code, const float2 point, const float4 first, const float4 second) -> uint {
    switch (code) {
    case DistanceFieldCodeEmpty:
        return field_pushed(stack, depth, field_empty());
    case DistanceFieldCodeEllipse:
        return field_pushed(stack, depth, field_ellipse(point, first.xy, first.z));
    case DistanceFieldCodeBox:
        return field_pushed(stack, depth, field_box(point, first.xy, first.z));
    case DistanceFieldCodePolygon:
        return field_pushed(stack, depth, field_polygon(point, first.xy, first.z, first.w, second.x));
    case DistanceFieldCodeRing:
        return field_pushed(stack, depth, field_ring(point, first.xy, first.z, first.w));
    case DistanceFieldCodeCross:
        return field_pushed(stack, depth, field_cross(point, first.xy, first.z, first.w));
    case DistanceFieldCodeHeart:
        return field_pushed(stack, depth, field_heart(point, first.xy));
    case DistanceFieldCodeTriangle:
        return field_pushed(stack, depth, field_triangle(point, first.xy, first.z, first.w));
    case DistanceFieldCodeCapsule:
        return field_pushed(stack, depth, field_capsule(point, first.xy, first.zw, second.x, second.y));
    case DistanceFieldCodePlaced:
        return depth;
    case DistanceFieldCodeInverted:
        return field_pushed(stack, depth - 1u, field_inverted(stack[depth - 1u]));
    case DistanceFieldCodeUnion:
        return field_pushed(stack, depth - 2u, field_union(stack[depth - 2u], stack[depth - 1u], first.x));
    case DistanceFieldCodeDifference:
        return field_pushed(stack, depth - 2u, field_difference(stack[depth - 2u], stack[depth - 1u], first.x));
    case DistanceFieldCodeIntersection:
        return field_pushed(stack, depth - 2u, field_intersection(stack[depth - 2u], stack[depth - 1u], first.x));
    case DistanceFieldCodeMorph:
        return field_pushed(stack, depth - 2u, field_morph(stack[depth - 2u], stack[depth - 1u], first.x));
    }
}

inline auto field_sample(const device uchar* const instructions, const FieldProgramParameters program, const float2 pixel) -> FieldSample {
    FieldSample stack[FieldLimitStack];
    uint depth = 0u;
    const device uchar* record = instructions;
    for (uint step = 0u; step < program.Count; ++step, record = next_record(record)) {
        const device FieldInstructionParameters& instruction = parameters_of<FieldInstructionParameters>(record);
        depth = field_step(stack, depth, instruction.Code, transform(instruction.Frame) * float3(pixel, 1.0f), float4(instruction.First), float4(instruction.Second));
    }
    return stack[0];
}

// --- [COVERAGE]

inline auto field_coverage(const float distance, const float band) -> float { return metal::clamp(0.5f - distance / band, 0.0f, 1.0f); }

inline auto field_coverage(const FieldSample field, const float growth, const float band) -> float {
    return metal::min(field_coverage(field.Distance - growth, band), (field.Width + 2.0f * growth) / band);
}

inline auto field_stroke(const float distance, const float width, const float band) -> float {
    const float small = metal::min(width, band);
    const float large = metal::max(width, band);
    return metal::max(0.0f, metal::min(small, small / 2.0f - (metal::abs(distance) - large / 2.0f))) / band;
}

inline auto smootherstep(const float edge0, const float edge1, const float x) -> float {
    const float t = metal::clamp((x - edge0) / (edge1 - edge0), 0.0f, 1.0f);
    return t * t * t * (t * (6.0f * t - 15.0f) + 10.0f);
}

// --- [SPOTS]

inline auto spot_arc(const float rho, const float x) -> float {
    const float y = metal::sqrt(rho * rho - x * x);
    return (x * y + rho * rho * metal::atan2(x, y)) / 2.0f;
}

inline auto spot_quarter(const float rho, const float width, const float height) -> float {
    const float reach = metal::min(rho, width);
    const float knee = metal::min(metal::sqrt(metal::max(rho * rho - height * height, 0.0f)), reach);
    return height * knee + spot_arc(rho, reach) - spot_arc(rho, knee);
}

inline auto spot_level(const SpotFunctionCode spot, const float2 offset) -> float {
    const float elongation = M_PI_F / 1.6f;
    const float diagonal = metal::abs(offset.x) + metal::abs(offset.y);
    const float largest = metal::max(metal::abs(offset.x), metal::abs(offset.y));
    const float wave = offset.y - 0.5f * metal::sinpi(offset.x);
    const float arm = 1.0f - metal::min(metal::abs(offset.x), metal::abs(offset.y));
    switch (spot) {
    case SpotFunctionCodeRound:
        return spot_quarter(metal::length(offset), 1.0f, 1.0f);
    case SpotFunctionCodeEllipse:
        return elongation * spot_quarter(metal::length(float2(offset.x, offset.y / elongation)), 1.0f, 1.0f / elongation);
    case SpotFunctionCodeDiamond:
        return diagonal <= 1.0f ? diagonal * diagonal / 2.0f : 1.0f - (2.0f - diagonal) * (2.0f - diagonal) / 2.0f;
    case SpotFunctionCodeSquare:
        return largest * largest;
    case SpotFunctionCodeLine:
        return metal::abs(offset.y);
    case SpotFunctionCodeWavyLine:
        return metal::abs(wave - 2.0f * metal::floor((wave + 1.0f) / 2.0f));
    case SpotFunctionCodeCross:
        return 1.0f - arm * arm;
    }
}

inline auto spot_threshold(const SpotFunctionCode spot, const float2 at) -> float { return spot_level(spot, 2.0f * (at - metal::floor(at)) - 1.0f); }

inline auto spot_coverage(const SpotFunctionCode spot, const float2 point, const float level, const packed_float3x2 screen, const float onset) -> float {
    const float2 at = transform(screen) * float3(point, 1.0f);
    const float t = spot_threshold(spot, at);
    const float k = metal::clamp((level - onset) / (1.0f - onset), 0.0f, 1.0f);
    const float w = metal::abs(spot_threshold(spot, at + float2(screen.Rows[0])) - t) + metal::abs(spot_threshold(spot, at + float2(screen.Rows[1])) - t);
    return w > 0.0f ? metal::clamp((k * (1.0f + w) - w / 2.0f - t) / w + 0.5f, 0.0f, 1.0f) : t < k ? 1.0f : 0.0f;
}

// --- [PATTERNS]

inline auto brick_span(const int row, const float width, const float squash, const int squash_frequency) -> float {
    return squash_frequency > 0 && row % squash_frequency == 0 ? width * squash : width;
}

inline auto brick_shift(const int row, const float offset, const int offset_frequency) -> float { return offset_frequency > 0 && row % offset_frequency == 0 ? offset : 0.0f; }

inline auto brick_column(const float x, const int row, const float width, const float offset, const int offset_frequency, const float squash, const int squash_frequency) -> int {
    return int(metal::floor(x / brick_span(row, width, squash, squash_frequency) + brick_shift(row, offset, offset_frequency)));
}

inline auto brick_cell(const float2 point, const float row_height, const float width, const float offset, const int offset_frequency, const float squash, const int squash_frequency) -> BrickCell {
    const float down = point.y / row_height;
    const int row = int(metal::floor(down));
    const float span = brick_span(row, width, squash, squash_frequency);
    const float along = point.x / span + brick_shift(row, offset, offset_frequency);
    const int column = int(metal::floor(along));
    const float horizontal = along - float(column);
    const float vertical = down - float(row);
    const float left = horizontal * span;
    const float top = vertical * row_height;
    const float right = (1.0f - horizontal) * span;
    const float bottom = (1.0f - vertical) * row_height;
    const float side = metal::min(metal::min(left, right), metal::min(top, bottom));
    const int2 across = side == left    ? int2(column - 1, row)
                        : side == right ? int2(column + 1, row)
                        : side == top   ? int2(brick_column(point.x, row - 1, width, offset, offset_frequency, squash, squash_frequency), row - 1)
                                        : int2(brick_column(point.x, row + 1, width, offset, offset_frequency, squash, squash_frequency), row + 1);
    return BrickCell{int2(column, row), side, across};
}

// --- [MEDIA]

inline auto extinction_path(const float distance, const float start, const float attenuation, const float cutoff) -> float {
    return distance > cutoff ? 0.0f : metal::fmax(distance - start, 0.0f) / attenuation;
}

inline auto extinction(const float path, const float density) -> float { return metal::isinf(path) ? 1.0f : 1.0f - metal::exp(-path * density); }

#endif
