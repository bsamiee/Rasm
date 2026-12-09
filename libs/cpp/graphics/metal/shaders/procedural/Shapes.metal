#include "metal/shaders/procedural/shapes.h"
#include "metal/shaders/shared/fields.h"
#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/noise.h"
#include "metal/shaders/shared/shader_types.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [BOLTS]

inline auto bolt_draw(const int x, const int y, const int z, const float clock, const uint field) -> float {
    return 0.5F + 0.5F * gradient_noise(4, float4(2.0F * float(x) + 0.5F, 2.0F * float(y) + 0.5F, 2.0F * float(z) + 0.5F, clock), field);
}

inline auto bolt_offset(const BoltPath parameters, const int node, const int levels, const int row, const float length, const uint field) -> float {
    const int segments = 1 << levels;
    float offset = 0.0F;
    for (int level = 1; level <= metal::min(levels, parameters.Depth); ++level) {
        const int step = segments >> level;
        const int middle = (node / (2 * step) * 2 + 1) * step;
        const float tent = 1.0F - float(metal::abs(node - middle)) / float(step);
        offset += tent * parameters.Displacement * (2.0F * float(step) * length / float(segments)) * (2.0F * bolt_draw(middle, row, 0, parameters.Clock, field) - 1.0F);
    }
    return offset;
}

inline auto bolt_vertex(const BoltPath parameters, const int node, const int levels, const int row, const float2 start, const float2 direction, const float length, const uint field) -> float2 {
    return start + float(node) * length / float(1 << levels) * direction + bolt_offset(parameters, node, levels, row, length, field) * float2(-direction.y, direction.x);
}

inline auto bolt_channel(const BoltPath parameters, const int node, const uint field) -> float2 {
    return bolt_vertex(parameters, node, BoltLimitLevels, 0, float2(0.0F, parameters.Length), float2(0.0F, -1.0F), 2.0F * parameters.Length, field);
}

inline auto bolt_branch(const BoltPath parameters, const int node, const int branch, const uint field) -> float2 {
    const int level = 31 - metal::clz(branch);
    float cosine = 0.0F;
    const float sine = metal::sincos((branch % 2 == 0 ? 1.0F : -1.0F) * parameters.Spread * (0.5F + bolt_draw(branch, 0, 1, parameters.Clock, field)), cosine);
    return bolt_vertex(parameters,
                       node,
                       BoltLimitForks,
                       branch,
                       bolt_channel(parameters, (2 * (branch - (1 << level)) + 1) * (1 << BoltLimitLevels) / (2 << level), field),
                       float2(sine, -cosine),
                       parameters.Reach * 2.0F * parameters.Length * (0.5F + bolt_draw(branch, 0, 2, parameters.Clock, field)),
                       field);
}

// --- [SHADING]

inline auto shape_growth(const ShapeLayer parameters, const float distance, const float2 point) -> float {
    const bool banded = distance >= -parameters.Roughness - parameters.Band / 2.0F && distance <= parameters.OutlineOffset + parameters.OutlineWidth + parameters.Roughness + parameters.Band / 2.0F;
    return parameters.Roughness == 0.0F || !banded
               ? 0.0F
               : -parameters.Roughness * (2.0F * metal::clamp(basis_sample(parameters.Gate, float4(2.5F * point, 0.0F, 0.0F), seeded(parameters.Seed)).Value, 0.0F, 1.0F) - 1.0F);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void bolt_path(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant BoltPath& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const uint field = seeded(parameters.Seed);
    const int node = int(position.x);
    const int branch = int(position.y);
    output.write(branch == 0 ? float4(bolt_channel(parameters, node, field), parameters.Thickness / 2.0F, 1.0F)
                 : node <= (1 << BoltLimitForks)
                     ? float4(bolt_branch(parameters, node, branch, field), parameters.Taper * parameters.Thickness * (1.0F - float(node) / float(1 << BoltLimitForks)) / 2.0F, 1.0F)
                     : float4(0.0F),
                 position);
}

[[kernel]] void bolt_field(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                           metal::texture2d<float, metal::access::read> paths [[texture(1)]],
                           constant BoltField& parameters [[buffer(0)]],
                           const uint2 position [[thread_position_in_grid]]) {
    const float2 point = transform(parameters.Frame) * float3(float2(position), 1.0F);
    FieldSample bolt = field_empty();
    for (uint row = 0U; row < paths.get_height(); ++row) {
        float4 start = paths.read(uint2(0U, row));
        const uint segments = row == 0U ? 1U << BoltLimitLevels : 1U << BoltLimitForks;
        for (uint node = 1U; node <= segments; ++node) {
            const float4 end = paths.read(uint2(node, row));
            bolt = field_union(bolt, field_capsule(point, start.xy, end.xy, start.z, end.z), 0.0F);
            start = end;
        }
    }
    output.write(float4(bolt.Distance, bolt.Width, 0.0F, 1.0F), position);
}

[[kernel]] void shape_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                            metal::texture2d<float, metal::access::read> distances [[texture(1)]],
                            metal::texture2d<float, metal::access::read> colors [[texture(2)]],
                            constant ShapeLayer& parameters [[buffer(0)]],
                            const uint2 position [[thread_position_in_grid]]) {
    const float4 sampled = distances.read(position);
    const FieldSample field{sampled.x, sampled.y};
    const FieldSample shape = parameters.Inverted != 0U ? field_inverted(field) : field;
    const float growth = shape_growth(parameters, shape.Distance, transform(parameters.Frame) * float3(float2(position), 1.0F));
    const bool filled = colors.get_width() > 1U;
    const float covered = filled ? field_coverage(shape, growth, parameters.Band) : 0.0F;
    const float ring = parameters.OutlineWidth == 0.0F ? 0.0F
                                                       : field_coverage(shape, parameters.OutlineOffset + parameters.OutlineWidth + growth, parameters.Band)
                                                             - field_coverage(shape, parameters.OutlineOffset + growth, parameters.Band);
    output.write(float4(covered * (filled ? colors.read(uint2(1U, 0U)).rgb : float3(0.0F)) + ring * colors.read(uint2(0U, 0U)).rgb, covered + ring), position);
}
