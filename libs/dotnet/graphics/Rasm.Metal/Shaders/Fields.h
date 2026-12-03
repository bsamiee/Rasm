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
    const float level = largest * metal::pow(metal::pow(direction.x / largest, exponent) + metal::pow(direction.y / largest, exponent), 1.0F / exponent);
    const float scaled = length * level - 1.0F;
    return exponent < 1.0F    ? scaled / level
           : exponent == 1.0F ? scaled / metal::length(1.0F / extent)
                              : scaled / metal::length(float2(metal::pow(direction.x / level, exponent - 1.0F) / extent.x, metal::pow(direction.y / level, exponent - 1.0F) / extent.y));
}

inline auto smooth_minimum(const float first, const float second, const float smoothing) -> float {
    const float low = metal::min(first, second);
    const float overlap = smoothing - metal::abs(first - second);
    return overlap > 0.0F ? low - overlap * overlap / (4.0F * smoothing) : low;
}

inline auto interpolated(const float from, const float to, const float amount) -> float { return from * (1.0F - amount) + to * amount; }

// --- [PRIMITIVES]

inline auto field_empty() -> FieldSample { return FieldSample{INFINITY, 0.0F}; }

inline auto field_ellipse(const float2 point, const float2 extent, const float exponent) -> FieldSample {
    return FieldSample{superellipse(point, extent, exponent), 2.0F * metal::min(extent.x, extent.y)};
}

inline auto field_box(const float2 point, const float2 extent, const float roundness) -> FieldSample {
    const float small = metal::min(extent.x, extent.y);
    return FieldSample{rounded_box(point, extent, roundness * small), 2.0F * small};
}

inline auto field_polygon(const float2 point, const float2 extent, const float sides, const float inset, const float roundness) -> FieldSample {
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
    return FieldSample{metal::copysign(metal::length(segment_offset(folded, outer, inner)), segment_side(folded, outer, inner)) - radius, extent.x * (1.0F + depth)};
}

inline auto field_ring(const float2 point, const float2 extent, const float exponent, const float inset) -> FieldSample {
    const float band = inset * metal::min(extent.x, extent.y);
    return FieldSample{metal::abs(superellipse(point, extent, exponent) + band * 0.5F) - band * 0.5F, band};
}

inline auto field_cross(const float2 point, const float2 extent, const float inset, const float roundness) -> FieldSample {
    const float arm = (1.0F - inset) * metal::min(extent.x, extent.y);
    return FieldSample{metal::min(rounded_box(point, float2(extent.x, arm), roundness * arm), rounded_box(point, float2(arm, extent.y), roundness * arm)), 2.0F * arm};
}

inline auto field_heart(const float2 point, const float2 extent) -> FieldSample {
    const float2 center = float2(0.25F, 0.75F);
    const float radius = M_SQRT2_F * 0.25F;
    const float scale = extent.x / (center.x + radius);
    const float middle = (center.y + radius) * 0.5F;
    const float2 q = float2(metal::abs(point.x), point.y + middle * scale) / scale;
    const float lobe = scale * (metal::distance(q, center) - radius);
    const float point_end = scale * metal::min(metal::distance(q, float2(0.0F, 1.0F)), metal::distance(q, float2(0.5F * metal::max(q.x + q.y, 0.0F)))) * metal::sign(q.x - q.y);
    return FieldSample{q.x + q.y > 1.0F ? lobe : point_end, 2.0F * radius * scale};
}

inline auto field_triangle(const float2 point, const float2 extent, const float apex, const float roundness) -> FieldSample {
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
    return FieldSample{nearest * (inside > 0.0F ? -1.0F : 1.0F) - roundness * twice_area / perimeter, twice_area / metal::max(under, metal::max(opposite, across))};
}

inline auto field_capsule(const float2 point, const float2 start, const float2 end, const float from, const float to) -> FieldSample {
    const float2 axis = end - start;
    const float lean = from - to;
    const float squared = metal::length_squared(axis);
    const float2 tangent = float2(metal::sqrt(metal::max(squared - lean * lean, 0.0F)), lean);
    const float2 center = from >= to ? start : end;
    const float radius = from >= to ? from : to;
    const float2 q = float2(metal::abs(wedge(point - start, axis)), metal::dot(point - start, axis)) / squared;
    const float k = wedge(tangent, q);
    return tangent.x == 0.0F ? FieldSample{metal::distance(point, center) - radius, 2.0F * radius}
           : k < 0.0F        ? FieldSample{metal::sqrt(squared * metal::length_squared(q)) - from, 2.0F * from}
           : k > tangent.x   ? FieldSample{metal::sqrt(squared * (metal::length_squared(q) + 1.0F - 2.0F * q.y)) - to, 2.0F * to}
                             : FieldSample{metal::dot(tangent, q) - from, 2.0F * interpolated(from, to, k / tangent.x)};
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
    return progress == 0.0F ? first
           : progress == 1.0F
               ? second
               : FieldSample{first.Width == 0.0F || second.Width == 0.0F ? INFINITY : interpolated(first.Distance, second.Distance, progress), interpolated(first.Width, second.Width, progress)};
}

// --- [PROGRAM]

inline auto field_pushed(thread FieldSample* const stack, const uint at, const FieldSample field) -> uint {
    stack[at] = field;
    return at + 1U;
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
        return field_pushed(stack, depth - 1U, field_inverted(stack[depth - 1U]));
    case DistanceFieldCodeUnion:
        return field_pushed(stack, depth - 2U, field_union(stack[depth - 2U], stack[depth - 1U], first.x));
    case DistanceFieldCodeDifference:
        return field_pushed(stack, depth - 2U, field_difference(stack[depth - 2U], stack[depth - 1U], first.x));
    case DistanceFieldCodeIntersection:
        return field_pushed(stack, depth - 2U, field_intersection(stack[depth - 2U], stack[depth - 1U], first.x));
    case DistanceFieldCodeMorph:
        return field_pushed(stack, depth - 2U, field_morph(stack[depth - 2U], stack[depth - 1U], first.x));
    }
}

inline auto field_sample(const device uchar* const instructions, const FieldProgramParameters program, const float2 pixel) -> FieldSample {
    FieldSample stack[FieldLimitStack];
    uint depth = 0U;
    const device uchar* record = instructions;
    for (uint step = 0U; step < program.Count; ++step, record = next_record(record)) {
        const device FieldInstructionParameters& instruction = parameters_of<FieldInstructionParameters>(record);
        depth = field_step(stack, depth, instruction.Code, transform(instruction.Frame) * float3(pixel, 1.0F), float4(instruction.First), float4(instruction.Second));
    }
    return stack[0];
}

// --- [COVERAGE]

inline auto field_coverage(const float distance, const float band) -> float { return metal::clamp(0.5F - distance / band, 0.0F, 1.0F); }

inline auto field_coverage(const FieldSample field, const float growth, const float band) -> float {
    return metal::min(field_coverage(field.Distance - growth, band), (field.Width + 2.0F * growth) / band);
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

inline auto spot_level(const SpotFunctionCode spot, const float2 offset) -> float {
    const float elongation = M_PI_F / 1.6F;
    const float diagonal = metal::abs(offset.x) + metal::abs(offset.y);
    const float largest = metal::max(metal::abs(offset.x), metal::abs(offset.y));
    const float wave = offset.y - 0.5F * metal::sinpi(offset.x);
    const float arm = 1.0F - metal::min(metal::abs(offset.x), metal::abs(offset.y));
    switch (spot) {
    case SpotFunctionCodeRound:
        return spot_quarter(metal::length(offset), 1.0F, 1.0F);
    case SpotFunctionCodeEllipse:
        return elongation * spot_quarter(metal::length(float2(offset.x, offset.y / elongation)), 1.0F, 1.0F / elongation);
    case SpotFunctionCodeDiamond:
        return diagonal <= 1.0F ? diagonal * diagonal / 2.0F : 1.0F - (2.0F - diagonal) * (2.0F - diagonal) / 2.0F;
    case SpotFunctionCodeSquare:
        return largest * largest;
    case SpotFunctionCodeLine:
        return metal::abs(offset.y);
    case SpotFunctionCodeWavyLine:
        return metal::abs(wave - 2.0F * metal::floor((wave + 1.0F) / 2.0F));
    case SpotFunctionCodeCross:
        return 1.0F - arm * arm;
    }
}

inline auto spot_threshold(const SpotFunctionCode spot, const float2 at) -> float { return spot_level(spot, 2.0F * (at - metal::floor(at)) - 1.0F); }

inline auto spot_coverage(const SpotFunctionCode spot, const float2 point, const float level, const packed_float3x2 screen, const float onset) -> float {
    const float2 at = transform(screen) * float3(point, 1.0F);
    const float t = spot_threshold(spot, at);
    const float k = metal::clamp((level - onset) / (1.0F - onset), 0.0F, 1.0F);
    const float w = metal::abs(spot_threshold(spot, at + float2(screen.Rows[0])) - t) + metal::abs(spot_threshold(spot, at + float2(screen.Rows[1])) - t);
    return w > 0.0F ? metal::clamp((k * (1.0F + w) - w / 2.0F - t) / w + 0.5F, 0.0F, 1.0F) : t < k ? 1.0F : 0.0F;
}

// --- [PATTERNS]

inline auto brick_span(const int row, const float width, const float squash, const int squash_frequency) -> float {
    return squash_frequency > 0 && row % squash_frequency == 0 ? width * squash : width;
}

inline auto brick_shift(const int row, const float offset, const int offset_frequency) -> float { return offset_frequency > 0 && row % offset_frequency == 0 ? offset : 0.0F; }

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
    const float right = (1.0F - horizontal) * span;
    const float bottom = (1.0F - vertical) * row_height;
    const float side = metal::min(metal::min(left, right), metal::min(top, bottom));
    const int2 across = side == left    ? int2(column - 1, row)
                        : side == right ? int2(column + 1, row)
                        : side == top   ? int2(brick_column(point.x, row - 1, width, offset, offset_frequency, squash, squash_frequency), row - 1)
                                        : int2(brick_column(point.x, row + 1, width, offset, offset_frequency, squash, squash_frequency), row + 1);
    return BrickCell{int2(column, row), side, across};
}

// --- [MEDIA]

inline auto extinction_path(const float distance, const float start, const float attenuation, const float cutoff) -> float {
    return distance > cutoff ? 0.0F : metal::fmax(distance - start, 0.0F) / attenuation;
}

inline auto extinction(const float path, const float density) -> float { return metal::isinf(path) ? 1.0F : 1.0F - metal::exp(-path * density); }

#endif
