#pragma once

#include "metal/shaders/shared/shader_types.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_metal_iris_parameters {
    int32_t blades;
    float rotation;
    float roundness;
    float obstruction;
    float squeeze;
    float circumradius;
} rasm_metal_iris_parameters;

typedef struct rasm_metal_bokeh_gather_parameters {
    rasm_metal_iris_parameters iris;
    float fringe;
    float cap;
} rasm_metal_bokeh_gather_parameters;

typedef struct rasm_metal_spread_bokeh_parameters {
    rasm_metal_iris_parameters iris;
    float fringe;
    packed_float4 radii;
} rasm_metal_spread_bokeh_parameters;

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto iris_circular(const float half_sector) -> bool { return half_sector * half_sector <= FLT_EPSILON / 2.0F; }

inline auto iris_boundary(const rasm_metal_iris_parameters iris, const float angle) -> float {
    const float blades = float(iris.blades);
    const float half_sector = M_PI_F / blades;
    if (iris.roundness == 1.0F || iris_circular(half_sector)) {
        return iris.circumradius;
    }
    const float sector = 2.0F * half_sector;
    const float turned = angle - iris.rotation - half_sector;
    const float folded = turned - sector * metal::rint(turned / sector);
    const float half_chord = metal::sinpi(1.0F / blades);
    const float apothem = metal::cospi(1.0F / blades);
    const float root = metal::sqrt(1.0F - iris.roundness * iris.roundness * half_chord * half_chord);
    const float delta = root - iris.roundness * apothem;
    float cosine = 0.0F;
    const float across = metal::sincos(folded, cosine);
    return iris.circumradius * (2.0F * apothem * root - iris.roundness * (1.0F - 2.0F * half_chord * half_chord)) / (delta * cosine + metal::sqrt(1.0F - delta * delta * across * across));
}

inline auto iris_outline(const rasm_metal_iris_parameters iris, const float2 point) -> float2 {
    const float2 squeezed = float2(iris.squeeze * point.x, point.y);
    const float edge = iris_boundary(iris, metal::atan2(-squeezed.y, squeezed.x));
    return float2(metal::length(squeezed) / edge, edge);
}

inline auto iris_radii(const float radius, const float fringe) -> float3 { return radius * float3(1.0F - metal::max(fringe, 0.0F), 1.0F - metal::abs(fringe) / 2.0F, 1.0F + metal::min(fringe, 0.0F)); }

inline auto iris_profile(const float distance, const float3 edges, const float3 inners, const float ramp) -> float3 {
    return ramp == 0.0F ? metal::select(float3(0.0F), float3(1.0F), distance >= inners && distance <= edges)
                        : metal::clamp(metal::min(distance - inners + ramp, edges + ramp / 2.0F - distance) / ramp, 0.0F, 1.0F);
}

inline auto iris_weights(const rasm_metal_iris_parameters iris, const float fringe, const float2 outline, const float radius, const float ramp) -> float4 {
    const float3 edges = iris_radii(radius, fringe) * outline.y;
    const float3 weights = metal::select(float3(0.0F), iris_profile(outline.x * outline.y, edges, iris.obstruction * edges, ramp), edges > 0.0F && iris.obstruction < 1.0F);
    return float4(weights, (weights.x + weights.y + weights.z) / 3.0F);
}

inline auto iris_tap(const rasm_metal_iris_parameters iris, const float fringe, const float2 outline, const float radius) -> float4 {
    return outline.x == 0.0F ? float4(1.0F) : iris_weights(iris, fringe, outline, radius, 1.0F);
}

inline auto iris_crossing(const float low, const float high, const float direction) -> float2 {
    return direction == 0.0F ? (low <= 0.0F && high >= 0.0F ? float2(0.0F, INFINITY) : float2(INFINITY, -INFINITY))
                             : float2(metal::min(low / direction, high / direction), metal::max(low / direction, high / direction));
}

inline auto iris_linear_area(const float2 interval, const float2 weights) -> float { return ((interval.y - interval.x) / 6.0F) * metal::dot(2.0F * interval + interval.yx, weights); }

inline auto iris_swept(const float2 interval, const float edge, const float inner, const float ramp) -> float {
    if (ramp == 0.0F) {
        const float2 band = metal::clamp(interval, inner, edge);
        return iris_linear_area(band, float2(1.0F));
    }
    const float low = inner - ramp;
    const float high = edge + ramp / 2.0F;
    const float middle = (low + high) / 2.0F;
    const float rise_end = metal::min(inner, middle);
    const float fall_start = metal::max(high - ramp, middle);
    const float2 rise = metal::clamp(interval, low, rise_end);
    const float2 flat = metal::clamp(interval, rise_end, fall_start);
    const float2 fall = metal::clamp(interval, fall_start, high);
    return iris_linear_area(rise, metal::saturate((rise - low) / ramp)) + iris_linear_area(flat, float2(1.0F)) + iris_linear_area(fall, metal::saturate((high - fall) / ramp));
}

inline auto iris_section(const rasm_metal_iris_parameters iris, const float radius, const float ramp, const float4 box, const float angle) -> float {
    float cosine = 0.0F;
    const float sine = metal::sincos(angle, cosine);
    const float2 across = iris_crossing(box.x, box.z, cosine);
    const float2 down = iris_crossing(box.y, box.w, sine);
    const float edge = radius * iris_boundary(iris, -angle);
    const float inner = iris.obstruction * edge;
    const float near = metal::max(0.0F, metal::max(across.x, down.x));
    const float far = metal::min(edge + ramp, metal::min(across.y, down.y));
    return far > near ? iris_swept(float2(near, far), edge, inner, ramp) : 0.0F;
}

inline auto iris_sections(const rasm_metal_iris_parameters iris, const float radius, const float ramp, const float4 box, const float low, const float high, const rasm_metal_table_texture rule)
    -> float {
    const float middle = (low + high) / 2.0F;
    const float half_width = (high - low) / 2.0F;
    float sum = 0.0F;
    for (uint node = 0; node < rule.get_width(); ++node) {
        const float4 point = rule.read(uint2(node, 0));
        sum += point.y * iris_section(iris, radius, ramp, box, middle + half_width * point.x);
    }
    return sum * half_width;
}

inline auto iris_turn(const float angle) -> float { return angle - 2.0F * M_PI_F * metal::floor(angle / (2.0F * M_PI_F)); }

inline auto iris_mass(const rasm_metal_iris_parameters iris, const float radius, const float ramp, const float4 box, const rasm_metal_table_texture rule) -> float {
    if (radius <= 0.0F || iris.obstruction >= 1.0F) {
        return 0.0F;
    }
    const float half_sector = M_PI_F / float(iris.blades);
    const bool split_blades = !iris_circular(half_sector);
    const float4 squeezed = float4(iris.squeeze * box.x, box.y, iris.squeeze * box.z, box.w);
    const float reach = iris_outline(iris, (box.xy + box.zw) / 2.0F).x;
    const float apothem = iris.roundness == 1.0F || !split_blades ? iris.circumradius : iris.circumradius * metal::cospi(1.0F / float(iris.blades));
    const float slack = (metal::length(squeezed.zw - squeezed.xy) / 2.0F + ramp) / apothem;
    if (reach - slack >= radius || reach + slack <= iris.obstruction * radius) {
        return 0.0F;
    }
    if (reach + slack <= radius && reach - slack >= iris.obstruction * radius) {
        return (box.z - box.x) * (box.w - box.y);
    }
    metal::array<float, 9> marks = {0.0F,
                                    M_PI_F / 2.0F,
                                    M_PI_F,
                                    3.0F * M_PI_F / 2.0F,
                                    2.0F * M_PI_F,
                                    iris_turn(metal::atan2(squeezed.y, squeezed.x)),
                                    iris_turn(metal::atan2(squeezed.w, squeezed.x)),
                                    iris_turn(metal::atan2(squeezed.y, squeezed.z)),
                                    iris_turn(metal::atan2(squeezed.w, squeezed.z))};
    for (uint index = 1; index < marks.size(); ++index) {
        const float held = marks[index];
        uint at = index;
        for (; at > 0 && marks[at - 1] > held; --at) {
            marks[at] = marks[at - 1];
        }
        marks[at] = held;
    }
    const float sector = 2.0F * half_sector;
    const float rotation = iris_turn(-iris.rotation);
    const float phase = rotation - sector * metal::floor(rotation / sector);
    float sum = 0.0F;
    for (uint index = 1; index < marks.size(); ++index) {
        float start = marks[index - 1];
        const float end = marks[index];
        if (end <= start) {
            continue;
        }
        if (split_blades) {
            const int first_blade = int(metal::ceil((start - phase) / sector));
            for (int edge = first_blade; edge <= iris.blades; ++edge) {
                const float blade = phase + sector * float(edge);
                if (blade >= end) {
                    break;
                }
                if (blade > start) {
                    sum += iris_sections(iris, radius, ramp, squeezed, start, blade, rule);
                    start = blade;
                }
            }
        }
        sum += iris_sections(iris, radius, ramp, squeezed, start, end, rule);
    }
    return sum / iris.squeeze;
}
#endif
