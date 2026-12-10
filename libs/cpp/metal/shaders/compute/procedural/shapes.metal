#include "metal/shaders/compute/procedural/shapes.h"
#include "metal/shaders/shared/fields.h"
#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/noise.h"
#include "metal/shaders/shared/shader_types.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [BOLTS]

inline auto bolt_draw(const int x, const int y, const int z, const float clock, const uint field) -> float {
    return 0.5F + 0.5F * gradient_noise(4, float4(2.0F * float(x) + 0.5F, 2.0F * float(y) + 0.5F, 2.0F * float(z) + 0.5F, clock), field);
}

inline auto bolt_offset(const Bolt_path parameters, const int node, const int levels, const int row, const float length, const uint field) -> float {
    const int segments = 1 << levels;
    float offset = 0.0F;
    for (int level = 1; level <= metal::min(levels, parameters.depth); ++level) {
        const int step = segments >> level;
        const int middle = (node / (2 * step) * 2 + 1) * step;
        const float tent = 1.0F - float(metal::abs(node - middle)) / float(step);
        offset += tent * parameters.displacement * (2.0F * float(step) * length / float(segments)) * (2.0F * bolt_draw(middle, row, 0, parameters.clock, field) - 1.0F);
    }
    return offset;
}

inline auto bolt_vertex(const Bolt_path parameters, const int node, const int levels, const int row, const float2 start, const float2 direction, const float length, const uint field) -> float2 {
    return start + float(node) * length / float(1 << levels) * direction + bolt_offset(parameters, node, levels, row, length, field) * float2(-direction.y, direction.x);
}

inline auto bolt_channel(const Bolt_path parameters, const int node, const uint field) -> float2 {
    return bolt_vertex(parameters, node, bolt_limit_levels, 0, float2(0.0F, parameters.length), float2(0.0F, -1.0F), 2.0F * parameters.length, field);
}

inline auto bolt_branch(const Bolt_path parameters, const int node, const int branch, const uint field) -> float2 {
    const int level = 31 - metal::clz(branch);
    float cosine = 0.0F;
    const float sine = metal::sincos((branch % 2 == 0 ? 1.0F : -1.0F) * parameters.spread * (0.5F + bolt_draw(branch, 0, 1, parameters.clock, field)), cosine);
    return bolt_vertex(parameters,
                       node,
                       bolt_limit_forks,
                       branch,
                       bolt_channel(parameters, (2 * (branch - (1 << level)) + 1) * (1 << bolt_limit_levels) / (2 << level), field),
                       float2(sine, -cosine),
                       parameters.reach * 2.0F * parameters.length * (0.5F + bolt_draw(branch, 0, 2, parameters.clock, field)),
                       field);
}

// --- [SHADING]

inline auto shape_growth(const Shape_layer parameters, const float distance, const float2 point) -> float {
    const bool banded = distance >= -parameters.roughness - parameters.band / 2.0F && distance <= parameters.outline_offset + parameters.outline_width + parameters.roughness + parameters.band / 2.0F;
    return parameters.roughness == 0.0F || !banded
               ? 0.0F
               : -parameters.roughness * (2.0F * metal::clamp(basis_sample(parameters.gate, float4(2.5F * point, 0.0F, 0.0F), seeded(parameters.seed)).value, 0.0F, 1.0F) - 1.0F);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void bolt_path(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Bolt_path& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const uint field = seeded(parameters.seed);
    const int node = int(position.x);
    const int branch = int(position.y);
    output.write(branch == 0 ? float4(bolt_channel(parameters, node, field), parameters.thickness / 2.0F, 1.0F)
                 : node <= (1 << bolt_limit_forks)
                     ? float4(bolt_branch(parameters, node, branch, field), parameters.taper * parameters.thickness * (1.0F - float(node) / float(1 << bolt_limit_forks)) / 2.0F, 1.0F)
                     : float4(0.0F),
                 position);
}

[[kernel]] void bolt_field(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                           metal::texture2d<float, metal::access::read> paths [[texture(1)]],
                           constant Bolt_field& parameters [[buffer(0)]],
                           const uint2 position [[thread_position_in_grid]]) {
    const float2 point = transform(parameters.frame) * float3(float2(position), 1.0F);
    Field_sample bolt = field_empty();
    for (uint row = 0U; row < paths.get_height(); ++row) {
        float4 start = paths.read(uint2(0U, row));
        const uint segments = row == 0U ? 1U << bolt_limit_levels : 1U << bolt_limit_forks;
        for (uint node = 1U; node <= segments; ++node) {
            const float4 end = paths.read(uint2(node, row));
            bolt = field_union(bolt, field_capsule(point, start.xy, end.xy, start.z, end.z), 0.0F);
            start = end;
        }
    }
    output.write(float4(bolt.distance, bolt.width, 0.0F, 1.0F), position);
}

[[kernel]] void shape_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                            metal::texture2d<float, metal::access::read> distances [[texture(1)]],
                            metal::texture2d<float, metal::access::read> colors [[texture(2)]],
                            constant Shape_layer& parameters [[buffer(0)]],
                            const uint2 position [[thread_position_in_grid]]) {
    const float4 sampled = distances.read(position);
    const Field_sample field{sampled.x, sampled.y};
    const Field_sample shape = parameters.inverted != 0U ? field_inverted(field) : field;
    const float growth = shape_growth(parameters, shape.distance, transform(parameters.frame) * float3(float2(position), 1.0F));
    const bool filled = colors.get_width() > 1U;
    const float covered = filled ? field_coverage(shape, growth, parameters.band) : 0.0F;
    const float ring = parameters.outline_width == 0.0F ? 0.0F
                                                        : field_coverage(shape, parameters.outline_offset + parameters.outline_width + growth, parameters.band)
                                                              - field_coverage(shape, parameters.outline_offset + growth, parameters.band);
    output.write(float4(covered * (filled ? colors.read(uint2(1U, 0U)).rgb : float3(0.0F)) + ring * colors.read(uint2(0U, 0U)).rgb, covered + ring), position);
}
