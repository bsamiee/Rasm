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

inline auto bolt_offset(const BoltPath terms, const int vertex, const int levels, const int row, const float length, const uint field) -> float {
    const int segments = 1 << levels;
    float offset = 0.0f;
    for (int level = 1; level <= metal::min(levels, terms.Depth); ++level) {
        const int step = segments >> level;
        const int middle = (vertex / (2 * step) * 2 + 1) * step;
        const float tent = 1.0f - float(metal::abs(vertex - middle)) / float(step);
        offset += tent * terms.Displacement * (2.0f * float(step) * length / float(segments)) * (2.0f * bolt_draw(middle, row, 0, terms.Clock, field) - 1.0f);
    }
    return offset;
}

inline auto bolt_vertex(const BoltPath terms, const int vertex, const int levels, const int row, const float2 start, const float2 direction, const float length, const uint field) -> float2 {
    return start + float(vertex) * length / float(1 << levels) * direction + bolt_offset(terms, vertex, levels, row, length, field) * float2(-direction.y, direction.x);
}

inline auto bolt_channel(const BoltPath terms, const int vertex, const uint field) -> float2 {
    return bolt_vertex(terms, vertex, BoltLimitLevels, 0, float2(0.0f, terms.Length), float2(0.0f, -1.0f), 2.0f * terms.Length, field);
}

inline auto bolt_branch(const BoltPath terms, const int vertex, const int branch, const uint field) -> float2 {
    const int level = 31 - metal::clz(branch);
    float cosine = 0.0f;
    const float sine = metal::sincos((branch % 2 == 0 ? 1.0f : -1.0f) * terms.Spread * (0.5f + bolt_draw(branch, 0, 1, terms.Clock, field)), cosine);
    return bolt_vertex(terms,
                       vertex,
                       BoltLimitForks,
                       branch,
                       bolt_channel(terms, (2 * (branch - (1 << level)) + 1) * (1 << BoltLimitLevels) / (2 << level), field),
                       float2(sine, -cosine),
                       terms.Reach * 2.0f * terms.Length * (0.5f + bolt_draw(branch, 0, 2, terms.Clock, field)),
                       field);
}

// --- [SHADING]

inline auto shape_growth(const ShapeLayer terms, const float distance, const float2 point) -> float {
    const bool banded = distance >= -terms.Roughness - terms.Band / 2.0f && distance <= terms.OutlineOffset + terms.OutlineWidth + terms.Roughness + terms.Band / 2.0f;
    return terms.Roughness == 0.0f || !banded ? 0.0f
                                              : -terms.Roughness * (2.0f * metal::clamp(basis_sample(terms.Gate, float4(2.5f * point, 0.0f, 0.0f), seeded(terms.Seed)).Value, 0.0f, 1.0f) - 1.0f);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void bolt_path(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant BoltPath& terms [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const uint field = seeded(terms.Seed);
    const int vertex = int(position.x);
    const int branch = int(position.y);
    output.write(branch == 0                       ? float4(bolt_channel(terms, vertex, field), terms.Thickness / 2.0f, 1.0f)
                 : vertex <= (1 << BoltLimitForks) ? float4(bolt_branch(terms, vertex, branch, field), terms.Taper * terms.Thickness * (1.0f - float(vertex) / float(1 << BoltLimitForks)) / 2.0f, 1.0f)
                                                   : float4(0.0f),
                 position);
}

[[kernel]] void bolt_field(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                           metal::texture2d<float, metal::access::read> paths [[texture(1)]],
                           constant BoltField& terms [[buffer(0)]],
                           const uint2 position [[thread_position_in_grid]]) {
    const float2 point = transform(terms.Frame) * float3(float2(position), 1.0f);
    FieldSample bolt = field_empty();
    for (uint row = 0u; row < paths.get_height(); ++row) {
        for (uint vertex = 0u; vertex < (row == 0u ? 1u << BoltLimitLevels : 1u << BoltLimitForks); ++vertex) {
            const float4 start = paths.read(uint2(vertex, row));
            const float4 end = paths.read(uint2(vertex + 1u, row));
            bolt = field_union(bolt, field_capsule(point, start.xy, end.xy, start.z, end.z), 0.0f);
        }
    }
    output.write(float4(bolt.Distance, bolt.Width, 0.0f, 1.0f), position);
}

[[kernel]] void shape_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                            metal::texture2d<float, metal::access::read> distances [[texture(1)]],
                            metal::texture2d<float, metal::access::read> colors [[texture(2)]],
                            constant ShapeLayer& terms [[buffer(0)]],
                            const uint2 position [[thread_position_in_grid]]) {
    const float4 sampled = distances.read(position);
    const FieldSample shape = terms.Inverted != 0u ? field_inverted(FieldSample{sampled.x, sampled.y}) : FieldSample{sampled.x, sampled.y};
    const float growth = shape_growth(terms, shape.Distance, transform(terms.Frame) * float3(float2(position), 1.0f));
    const bool filled = colors.get_width() > 1u;
    const float covered = filled ? field_coverage(shape, growth, terms.Band) : 0.0f;
    const float ring =
        terms.OutlineWidth == 0.0f ? 0.0f : field_coverage(shape, terms.OutlineOffset + terms.OutlineWidth + growth, terms.Band) - field_coverage(shape, terms.OutlineOffset + growth, terms.Band);
    output.write(float4(covered * (filled ? colors.read(uint2(1u, 0u)).rgb : float3(0.0f)) + ring * colors.read(uint2(0u, 0u)).rgb, covered + ring), position);
}
