#include <Fields.h>
#include <Hash.h>
#include <Noise.h>
#include <ShaderTypes.h>

#include "Shapes.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [BOLTS]

inline auto bolt_draw(const int x, const int y, const int z, const float clock, const uint field) -> float {
    return 0.5f + 0.5f * gradient_noise(4, float4(2.0f * float(x) + 0.5f, 2.0f * float(y) + 0.5f, 2.0f * float(z) + 0.5f, clock), field);
}

inline auto bolt_offset(const BoltPath parameters, const int node, const int levels, const int row, const float length, const uint field) -> float {
    const int segments = 1 << levels;
    float offset = 0.0f;
    for (int level = 1; level <= metal::min(levels, parameters.Depth); ++level) {
        const int step = segments >> level;
        const int middle = (node / (2 * step) * 2 + 1) * step;
        const float tent = 1.0f - float(metal::abs(node - middle)) / float(step);
        offset += tent * parameters.Displacement * (2.0f * float(step) * length / float(segments)) * (2.0f * bolt_draw(middle, row, 0, parameters.Clock, field) - 1.0f);
    }
    return offset;
}

inline auto bolt_vertex(const BoltPath parameters, const int node, const int levels, const int row, const float2 start, const float2 direction, const float length, const uint field) -> float2 {
    return start + float(node) * length / float(1 << levels) * direction + bolt_offset(parameters, node, levels, row, length, field) * float2(-direction.y, direction.x);
}

inline auto bolt_channel(const BoltPath parameters, const int node, const uint field) -> float2 {
    return bolt_vertex(parameters, node, BoltLimitLevels, 0, float2(0.0f, parameters.Length), float2(0.0f, -1.0f), 2.0f * parameters.Length, field);
}

inline auto bolt_branch(const BoltPath parameters, const int node, const int branch, const uint field) -> float2 {
    const int level = 31 - metal::clz(branch);
    float cosine = 0.0f;
    const float sine = metal::sincos((branch % 2 == 0 ? 1.0f : -1.0f) * parameters.Spread * (0.5f + bolt_draw(branch, 0, 1, parameters.Clock, field)), cosine);
    return bolt_vertex(parameters,
                       node,
                       BoltLimitForks,
                       branch,
                       bolt_channel(parameters, (2 * (branch - (1 << level)) + 1) * (1 << BoltLimitLevels) / (2 << level), field),
                       float2(sine, -cosine),
                       parameters.Reach * 2.0f * parameters.Length * (0.5f + bolt_draw(branch, 0, 2, parameters.Clock, field)),
                       field);
}

// --- [SHADING]

inline auto shape_growth(const ShapeLayer parameters, const float distance, const float2 point) -> float {
    const bool banded = distance >= -parameters.Roughness - parameters.Band / 2.0f && distance <= parameters.OutlineOffset + parameters.OutlineWidth + parameters.Roughness + parameters.Band / 2.0f;
    return parameters.Roughness == 0.0f || !banded
               ? 0.0f
               : -parameters.Roughness * (2.0f * metal::clamp(basis_sample(parameters.Gate, float4(2.5f * point, 0.0f, 0.0f), seeded(parameters.Seed)).Value, 0.0f, 1.0f) - 1.0f);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void bolt_path(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant BoltPath& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const uint field = seeded(parameters.Seed);
    const int node = int(position.x);
    const int branch = int(position.y);
    output.write(branch == 0 ? float4(bolt_channel(parameters, node, field), parameters.Thickness / 2.0f, 1.0f)
                 : node <= (1 << BoltLimitForks)
                     ? float4(bolt_branch(parameters, node, branch, field), parameters.Taper * parameters.Thickness * (1.0f - float(node) / float(1 << BoltLimitForks)) / 2.0f, 1.0f)
                     : float4(0.0f),
                 position);
}

[[kernel]] void bolt_field(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                           metal::texture2d<float, metal::access::read> paths [[texture(1)]],
                           constant BoltField& parameters [[buffer(0)]],
                           const uint2 position [[thread_position_in_grid]]) {
    const float2 point = transform(parameters.Frame) * float3(float2(position), 1.0f);
    FieldSample bolt = field_empty();
    for (uint row = 0u; row < paths.get_height(); ++row) {
        for (uint node = 0u; node < (row == 0u ? 1u << BoltLimitLevels : 1u << BoltLimitForks); ++node) {
            const float4 start = paths.read(uint2(node, row));
            const float4 end = paths.read(uint2(node + 1u, row));
            bolt = field_union(bolt, field_capsule(point, start.xy, end.xy, start.z, end.z), 0.0f);
        }
    }
    output.write(float4(bolt.Distance, bolt.Width, 0.0f, 1.0f), position);
}

[[kernel]] void shape_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                            metal::texture2d<float, metal::access::read> distances [[texture(1)]],
                            metal::texture2d<float, metal::access::read> colors [[texture(2)]],
                            constant ShapeLayer& parameters [[buffer(0)]],
                            const uint2 position [[thread_position_in_grid]]) {
    const float4 sampled = distances.read(position);
    const FieldSample shape = parameters.Inverted != 0u ? field_inverted(FieldSample{sampled.x, sampled.y}) : FieldSample{sampled.x, sampled.y};
    const float growth = shape_growth(parameters, shape.Distance, transform(parameters.Frame) * float3(float2(position), 1.0f));
    const bool filled = colors.get_width() > 1u;
    const float covered = filled ? field_coverage(shape, growth, parameters.Band) : 0.0f;
    const float ring = parameters.OutlineWidth == 0.0f ? 0.0f
                                                       : field_coverage(shape, parameters.OutlineOffset + parameters.OutlineWidth + growth, parameters.Band)
                                                             - field_coverage(shape, parameters.OutlineOffset + growth, parameters.Band);
    output.write(float4(covered * (filled ? colors.read(uint2(1u, 0u)).rgb : float3(0.0f)) + ring * colors.read(uint2(0u, 0u)).rgb, covered + ring), position);
}
