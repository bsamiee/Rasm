#pragma once

#include <ShaderTypes.h>

// --- [MODELS] --------------------------------------------------------------------------

typedef struct IrisParameters {
    int32_t Blades;
    float Rotation;
    float Roundness;
    float Obstruction;
    float Squeeze;
    float Circumradius;
} IrisParameters;

typedef struct BokehGatherParameters {
    IrisParameters Iris;
    float Fringe;
    float Cap;
} BokehGatherParameters;

typedef struct SpreadBokehParameters {
    IrisParameters Iris;
    float Fringe;
    packed_float4 Radii;
} SpreadBokehParameters;

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto iris_boundary(const IrisParameters iris, const float angle) -> float {
    const float blades = float(iris.Blades);
    const float sector = 2.0f * M_PI_F / blades;
    const float turned = angle - iris.Rotation - M_PI_F / blades;
    const float folded = turned - sector * metal::rint(turned / sector);
    const float half_chord = metal::sinpi(1.0f / blades);
    const float root = metal::sqrt(1.0f - iris.Roundness * iris.Roundness * half_chord * half_chord);
    const float delta = root - iris.Roundness * metal::cospi(1.0f / blades);
    const float across = metal::sin(folded);
    return iris.Circumradius * (2.0f * metal::cospi(1.0f / blades) * root - iris.Roundness * (1.0f - 2.0f * half_chord * half_chord))
           / (delta * metal::cos(folded) + metal::sqrt(1.0f - delta * delta * across * across));
}

inline auto iris_outline(const IrisParameters iris, const float2 point) -> float2 {
    const float2 squeezed = float2(iris.Squeeze * point.x, point.y);
    const float edge = iris_boundary(iris, metal::atan2(-squeezed.y, squeezed.x));
    return float2(metal::length(squeezed) / edge, edge);
}

inline auto iris_radii(const float radius, const float fringe) -> float3 { return radius * float3(1.0f - metal::max(fringe, 0.0f), 1.0f - metal::abs(fringe) / 2.0f, 1.0f + metal::min(fringe, 0.0f)); }

inline auto iris_profile(const float distance, const float3 edges, const float3 inners, const float ramp) -> float3 {
    return ramp == 0.0f ? metal::select(float3(0.0f), float3(1.0f), distance >= inners && distance <= edges)
                        : metal::clamp(metal::min(distance - inners + ramp, edges + ramp / 2.0f - distance) / ramp, 0.0f, 1.0f);
}

inline auto iris_weights(const IrisParameters iris, const float fringe, const float2 outline, const float radius, const float ramp) -> float4 {
    const float3 edges = iris_radii(radius, fringe) * outline.y;
    const float3 weights = metal::select(float3(0.0f), iris_profile(outline.x * outline.y, edges, iris.Obstruction * edges, ramp), edges > 0.0f && iris.Obstruction < 1.0f);
    return float4(weights, (weights.x + weights.y + weights.z) / 3.0f);
}

inline auto iris_tap(const IrisParameters iris, const float fringe, const float2 outline, const float radius) -> float4 {
    return outline.x == 0.0f ? float4(1.0f) : iris_weights(iris, fringe, outline, radius, 1.0f);
}

inline auto iris_crossing(const float low, const float high, const float direction) -> float2 {
    return direction == 0.0f ? (low <= 0.0f && high >= 0.0f ? float2(0.0f, INFINITY) : float2(INFINITY, -INFINITY))
                             : float2(metal::min(low / direction, high / direction), metal::max(low / direction, high / direction));
}

inline auto iris_primitive(const float at, const float start) -> float { return at * at * (at / 3.0f - start / 2.0f); }

inline auto iris_rise(const float distance, const float start) -> float {
    const float from = metal::max(start, 0.0f);
    return distance > from ? iris_primitive(distance, start) - iris_primitive(from, start) : 0.0f;
}

inline auto iris_swept(const float distance, const float edge, const float inner, const float ramp) -> float {
    const float low = inner - ramp;
    const float high = edge + ramp / 2.0f;
    const float middle = (low + high) / 2.0f;
    const float reached = metal::clamp(distance, inner, edge);
    return ramp == 0.0f ? (reached * reached - inner * inner) / 2.0f
                        : (iris_rise(distance, low) - iris_rise(distance, metal::min(low + ramp, middle)) - iris_rise(distance, metal::max(high - ramp, middle)) + iris_rise(distance, high)) / ramp;
}

inline auto iris_section(const IrisParameters iris, const float radius, const float ramp, const float4 box, const float angle) -> float {
    const float2 across = iris_crossing(box.x, box.z, metal::cos(angle));
    const float2 down = iris_crossing(box.y, box.w, metal::sin(angle));
    const float edge = radius * iris_boundary(iris, -angle);
    const float inner = iris.Obstruction * edge;
    const float near = metal::max(0.0f, metal::max(across.x, down.x));
    const float far = metal::min(edge + ramp, metal::min(across.y, down.y));
    return far > near ? iris_swept(far, edge, inner, ramp) - iris_swept(near, edge, inner, ramp) : 0.0f;
}

inline auto iris_sections(const IrisParameters iris, const float radius, const float ramp, const float4 box, const float low, const float high, const TableTexture rule) -> float {
    const float middle = (low + high) / 2.0f;
    const float half_width = (high - low) / 2.0f;
    float sum = 0.0f;
    for (uint node = 0; node < rule.get_width(); ++node) {
        const float4 point = rule.read(uint2(node, 0));
        sum += point.y * iris_section(iris, radius, ramp, box, middle + half_width * point.x);
    }
    return sum * half_width;
}

inline auto iris_turn(const float angle) -> float { return angle - 2.0f * M_PI_F * metal::floor(angle / (2.0f * M_PI_F)); }

inline auto iris_mass(const IrisParameters iris, const float radius, const float ramp, const float4 box, const TableTexture rule) -> float {
    const float4 squeezed = float4(iris.Squeeze * box.x, box.y, iris.Squeeze * box.z, box.w);
    const float reach = iris_outline(iris, (box.xy + box.zw) / 2.0f).x;
    const float slack = (metal::length(squeezed.zw - squeezed.xy) / 2.0f + ramp) / (iris.Circumradius * metal::cospi(1.0f / float(iris.Blades)));
    const float area = (box.z - box.x) * (box.w - box.y);
    if (radius <= 0.0f || iris.Obstruction >= 1.0f || reach - slack >= radius || reach + slack <= iris.Obstruction * radius) {
        return 0.0f;
    }
    if (reach + slack <= radius && reach - slack >= iris.Obstruction * radius) {
        return area;
    }
    metal::array<float, 9> marks = {0.0f,
                                    M_PI_F / 2.0f,
                                    M_PI_F,
                                    3.0f * M_PI_F / 2.0f,
                                    2.0f * M_PI_F,
                                    iris_turn(metal::atan2(squeezed.y, squeezed.x)),
                                    iris_turn(metal::atan2(squeezed.w, squeezed.x)),
                                    iris_turn(metal::atan2(squeezed.y, squeezed.z)),
                                    iris_turn(metal::atan2(squeezed.w, squeezed.z))};
    for (uint index = 1; index < marks.size(); ++index) {
        for (uint at = index; at > 0 && marks[at - 1] > marks[at]; --at) {
            const float held = marks[at];
            marks[at] = marks[at - 1];
            marks[at - 1] = held;
        }
    }
    const float sector = 2.0f * M_PI_F / float(iris.Blades);
    const float phase = iris_turn(-iris.Rotation) - sector * metal::floor(iris_turn(-iris.Rotation) / sector);
    float sum = 0.0f;
    for (uint index = 1; index < marks.size(); ++index) {
        float start = marks[index - 1];
        for (float blade = phase + sector * metal::ceil((marks[index - 1] - phase) / sector); blade < marks[index]; blade += sector) {
            sum += blade > start ? iris_sections(iris, radius, ramp, squeezed, start, blade, rule) : 0.0f;
            start = metal::max(start, blade);
        }
        sum += iris_sections(iris, radius, ramp, squeezed, start, marks[index], rule);
    }
    return sum / iris.Squeeze;
}
#endif
