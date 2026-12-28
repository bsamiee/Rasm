#pragma once

#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/scatter.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) Bolt_limit : uint32_t { bolt_limit_forks = 4, bolt_limit_levels = 6 } Bolt_limit;

static_assert(bolt_limit_forks <= bolt_limit_levels);

typedef struct Bolt_path {
    float length;
    float thickness;
    float displacement;
    float reach;
    float spread;
    float taper;
    float clock;
    int32_t depth;
    metal_seed_parameters seed;
    float roughness;
    float chance;
} Bolt_path;

typedef struct Bolt_field {
    metal_packed_float3x2 frame MEANING("Pixels, counted from the corner of the picture, to places of the bolt");
    float reach MEANING("Distance over which air lets 1/e of the light through");
    float gain MEANING("Light at the edge of a stroke over that of its core");
} Bolt_field;

typedef struct Shape_layer {
    metal_packed_float3x2 frame;
    metal_noise_source_parameters gate;
    metal_seed_parameters seed;
    float band;
    float outline_offset;
    float outline_width;
    float roughness;
    uint32_t inverted;
    float roughness_frequency;
} Shape_layer;

typedef struct Shape_copies {
    metal_scatter_parameters elements;
    Shape_layer style;
    metal_field_program_parameters program;
    float radius;
    float turn;
    float size_spread;
    float thinness;
    uint32_t reserved;
} Shape_copies;

static_assert(sizeof(Bolt_path) == 52U && alignof(Bolt_path) == 4U);
static_assert(sizeof(Bolt_field) == 32U && alignof(Bolt_field) == 4U);
static_assert(sizeof(Shape_layer) == 188U && alignof(Shape_layer) == 4U);
static_assert(sizeof(Shape_copies) == 520U && alignof(Shape_copies) == 8U);
static_assert(__builtin_offsetof(Bolt_path, depth) == 28U && __builtin_offsetof(Bolt_path, seed) == 32U);
static_assert(__builtin_offsetof(Shape_layer, gate) == 24U && __builtin_offsetof(Shape_layer, band) == 164U);

#ifdef __METAL_VERSION__
constexpr constant float bolt_unevenness = 0.22F;

struct Bolt_subfork {
    float2 start;
    float2 direction;
    float reach;
    float scale;
    bool active;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto bolt_draw(const Bolt_path parameters, const int3 cell) -> float {
    const uint field = hashed(cell, seeded(parameters.seed)).x;
    return metal::saturate(0.5F + 0.5F * gradient_noise(parameters.clock, field));
}

template <int Levels>
static inline auto bolt_vertex(const Bolt_path parameters, const int2 at, const float2 start, const float2 direction, const float length) -> float2 {
    constexpr int segments = 1 << Levels;
    const auto displaced = [&](const uint order, const float offset) -> float {
        const int step = segments >> (order + 1U);
        const int middle = (at.x / (2 * step)) * (2 * step) + step;
        const float tent = 1.0F - float(metal::abs(at.x - middle)) / float(step);
        const float persistence = order == 0U ? 1.0F : metal::fast::powr(parameters.roughness, float(order));
        return offset + tent * parameters.displacement * length * persistence * (2.0F * bolt_draw(parameters, int3(middle, at.y, 0)) - 1.0F);
    };
    const int vertex_depth = Levels - metal::ctz(at.x | segments);
    const int detail = metal::min(vertex_depth, parameters.roughness > 0.0F ? Levels : 1);
    const uint depth = parameters.displacement != 0.0F && length != 0.0F ? uint(metal::clamp(parameters.depth, 0, detail)) : 0U;
    return start + float(at.x) * length / float(segments) * direction + fold(Steps<Levels>(depth), 0.0F, displaced) * float2(-direction.y, direction.x);
}

static inline auto bolt_channel(const Bolt_path parameters, const int node) -> float2 {
    return bolt_vertex<bolt_limit_levels>(parameters, int2(node, 0), float2(0.0F, parameters.length), float2(0.0F, -1.0F), 2.0F * parameters.length);
}

static inline auto bolt_trunk_share(const int node) -> float { return 1.0F - bolt_unevenness * float(node) / float(1 << bolt_limit_levels); }

static inline auto bolt_trunk_radius(const Bolt_path parameters, const int node) -> float {
    return 0.5F * parameters.thickness * bolt_trunk_share(node) * (1.0F + bolt_unevenness * (2.0F * bolt_draw(parameters, int3(node, 0, 4)) - 1.0F));
}

static inline auto bolt_branch_radius(const Bolt_path parameters, const float scale, const int node) -> float {
    const float remain = 1.0F - float(node) / float(1 << bolt_limit_forks);
    return 0.5F * parameters.taper * parameters.thickness * scale * remain * remain;
}

static inline auto bolt_subfork(const Bolt_path parameters, const int index) -> Bolt_subfork {
    constexpr int channel = 1 << bolt_limit_levels;
    constexpr int forks = 1 << bolt_limit_forks;
    constexpr int primary_count = (1 << 3) - 1;
    constexpr float halved = M_SQRT1_2_F;
    const bool primary = index <= primary_count;
    const int twig = index - primary_count - 1;
    const int parent = 1 + twig % primary_count;
    const auto fixed = [&](const int id) { return unit_draws(int4(id, 0, 0, 3), seeded(parameters.seed)); };
    const auto varied_by = [&](const int id, const int stream) { return 0.5F + bolt_draw(parameters, int3(id, 0, stream)); };
    const auto turned = [&](const int id) { return bearing((id % 2 == 0 ? 1.0F : -1.0F) * parameters.spread * varied_by(id, 1)); };
    const auto trunk_branch = [&](const int id) -> Bolt_subfork {
        const int level = int(sizeof(id) * CHAR_BIT) - 1 - metal::clz(id);
        const int anchor = (2 * (id - (1 << level)) + 1) * channel >> (level + 1);
        const float2 turn = turned(id);
        const float share = bolt_trunk_share(anchor);
        return {bolt_channel(parameters, anchor), float2(turn.y, -turn.x), parameters.reach * 2.0F * parameters.length * share * varied_by(id, 2), share, true};
    };
    const auto twig_branch = [&]() -> Bolt_subfork {
        const Bolt_subfork base = trunk_branch(parent);
        const float place = golden_sequence(uint(twig / primary_count), fixed(index).y);
        const int node = forks / 4 + int(place * float(forks / 2));
        const float remain = 1.0F - float(node) / float(forks);
        return {
            bolt_vertex<bolt_limit_forks>(parameters, int2(node, parent), base.start, base.direction, base.reach),
            rotation(turned(index)) * base.direction,
            halved * remain * base.reach * varied_by(index, 2),
            halved * remain * remain * base.scale,
            true
        };
    };
    const auto grown = [&](const int id) { return fixed(id).x < parameters.chance; };
    return grown(index) && (primary || grown(parent)) ? primary ? trunk_branch(index) : twig_branch() : Bolt_subfork{};
}

static inline auto bolt_nearer(const Shape_sample<float> first, const Shape_sample<float> second) -> Shape_sample<float> {
    return second.distance < first.distance || (second.distance == first.distance && second.width > first.width) ? second : first;
}

static inline auto bolt_corona(const Shape_sample<float> stroke, const float reach) -> float {
    const float away = metal::max(stroke.distance, 0.0F);
    return stroke.width > 0.0F && reach > 0.0F ? stroke.width / (stroke.width + away) * metal::fast::exp(-away / reach) : 0.0F;
}

[[gnu::always_inline]] static inline auto shape_coverages(const Shape_layer style, const Shape_sample<float> shape, const float growth) -> float2 {
    const auto coverage = [&](const float offset) { return shape_coverage(shape, offset + growth, style.band); };
    const float fill = coverage(0.0F);
    const float inner = style.outline_offset == 0.0F ? fill : coverage(style.outline_offset);
    return float2(fill, style.outline_width > 0.0F ? coverage(style.outline_offset + style.outline_width) - inner : 0.0F);
}

[[gnu::always_inline]] static inline auto shape_banded(const Shape_layer style, const Shape_sample<float> shape) -> bool {
    const float margin = metal::abs(style.roughness) + style.band * 0.5F;
    const float outer = style.outline_offset + style.outline_width;
    return style.roughness != 0.0F && shape.distance >= metal::min(style.outline_offset, 0.0F) - margin && shape.distance <= metal::max(outer, 0.0F) + margin;
}

[[gnu::always_inline]] static inline auto shape_coverages(const Shape_layer style, const Shape_sample<float> field, const float2 point, const uint key, const float pixel = 0.0F) -> float2 {
    const Shape_sample<float> shape = style.inverted != 0U ? shape_inverted(field) : field;
    const auto gated = [&] {
        const float frequency = style.roughness_frequency;
        return metal::saturate(basis_sample<float>(style.gate, float4(frequency * point, 0.0F, 0.0F), key, metal::abs(frequency) * pixel));
    };
    return shape_coverages(style, shape, shape_banded(style, shape) ? -style.roughness * (2.0F * gated() - 1.0F) : 0.0F);
}

static inline auto shape_paint(const float2 coverage, const float4 fill, const float4 ink) -> float4 { return source_over(premultiply(fill, coverage.x), premultiply(ink, coverage.y)); }
#endif
