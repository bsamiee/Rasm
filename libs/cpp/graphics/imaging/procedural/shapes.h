#pragma once

#include "../../shading/blend.h"
#include "../../shading/color.h"
#include "../../shading/fields.h"
#include "../../shading/hash.h"
#include "../../shading/noise.h"
#include "../../shading/primitives.h"
#include "../../shading/scatter.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Bolt_limit : uint32_t { bolt_limit_forks = 4, bolt_limit_levels = 6 } Bolt_limit;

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
    metal_packed_float3x2 frame;
    float reach;
    float gain;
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
static_assert(sizeof(Shape_layer) == 164U && alignof(Shape_layer) == 4U);
static_assert(sizeof(Shape_copies) == 496U && alignof(Shape_copies) == 8U);
static_assert(__builtin_offsetof(Bolt_path, depth) == 28U && __builtin_offsetof(Bolt_path, seed) == 32U);
static_assert(__builtin_offsetof(Shape_layer, gate) == 24U && __builtin_offsetof(Shape_layer, band) == 140U);

#ifdef __METAL_VERSION__

struct Bolt_subfork {
    float2 start;
    float2 direction;
    float reach;
    float scale;
    bool active;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto bolt_draw(const Bolt_path parameters, const int3 cell) -> float {
    return 0.5F + 0.5F * gradient_noise(float4(2.0F * float3(cell) + 0.5F, parameters.clock), seeded(parameters.seed));
}

template <int Levels>
static inline auto bolt_vertex(const Bolt_path parameters, const int2 at, const float2 start, const float2 direction, const float length) -> float2 {
    constexpr int segments = 1 << Levels;
    const auto displaced = [&](const uint order, const float offset) -> float {
        const uint level = order + 1U;
        const int step = segments >> level;
        const int middle = (at.x / (2 * step)) * (2 * step) + step;
        const float tent = 1.0F - float(metal::abs(at.x - middle) << level) / float(segments);
        const float persistence = level == 1 ? 1.0F : parameters.roughness > 0.0F ? metal::fast::powr(parameters.roughness, float(level - 1)) : 0.0F;
        return offset + tent * parameters.displacement * length * persistence * (2.0F * bolt_draw(parameters, int3(middle, at.y, 0)) - 1.0F);
    };
    const int vertex_depth = Levels - metal::ctz(at.x | segments);
    const int detail = metal::min(vertex_depth, parameters.roughness > 0.0F ? Levels : 1);
    const uint depth = parameters.displacement != 0.0F && length != 0.0F ? uint(metal::clamp(parameters.depth, 0, detail)) : 0U;
    return start + float(at.x) * length / float(segments) * direction + fold(Steps<bolt_limit_levels>(depth), 0.0F, displaced) * float2(-direction.y, direction.x);
}

static inline auto bolt_channel(const Bolt_path parameters, const int node) -> float2 {
    return bolt_vertex<bolt_limit_levels>(parameters, int2(node, 0), float2(0.0F, parameters.length), float2(0.0F, -1.0F), 2.0F * parameters.length);
}

static inline auto bolt_trunk_radius(const Bolt_path parameters, const int node) -> float {
    constexpr int channel = 1 << bolt_limit_levels;
    const float pulse = 0.78F + 0.44F * bolt_draw(parameters, int3(node, 0, 4));
    return 0.5F * parameters.thickness * pulse * (1.0F - 0.22F * float(node) / float(channel));
}

static inline auto bolt_branch_radius(const Bolt_path parameters, const float scale, const int node) -> float {
    constexpr int forks = 1 << bolt_limit_forks;
    const float remain = metal::max(1.0F - float(node) / float(forks), 0.0F);
    return 0.44F * parameters.taper * parameters.thickness * scale * remain * remain;
}

static inline auto bolt_subfork(const Bolt_path parameters, const int index) -> Bolt_subfork {
    constexpr int channel = 1 << bolt_limit_levels;
    constexpr int forks = 1 << bolt_limit_forks;
    constexpr int primary_count = (1 << 3) - 1;
    const bool primary = index <= primary_count;
    const int twig = index - primary_count - 1;
    const int parent = 1 + twig % primary_count;
    const uint seed = seeded(parameters.seed);
    const auto active = [&](const int id, const float chance) { return unit_draws(int4(id, 0, 0, 3), seed).x < parameters.chance * chance; };
    const auto turned = [&](const int id, const float base, const float spread) {
        const float sign = metal::select(-1.0F, 1.0F, id % 2 == 0);
        return bearing(sign * parameters.spread * metal::fma(spread, bolt_draw(parameters, int3(id, 0, 1)), base));
    };
    const auto trunk_branch = [&](const int id) -> Bolt_subfork {
        const int level = int(sizeof(id) * CHAR_BIT) - 1 - metal::clz(id);
        const int anchor = (2 * (id - (1 << level)) + 1) * channel >> (level + 1);
        const float height = float(anchor) / float(channel);
        const float2 turn = turned(id, 0.5F, 1.0F);
        const float reach = parameters.reach * 2.0F * parameters.length * (0.5F + bolt_draw(parameters, int3(id, 0, 2)));
        return {bolt_channel(parameters, anchor), float2(turn.y, -turn.x), reach * (1.0F - 0.30F * height), 1.0F - 0.25F * height, true};
    };
    const auto twig_branch = [&]() -> Bolt_subfork {
        const Bolt_subfork base = trunk_branch(parent);
        const int slot = twig / primary_count;
        const int parent_node = metal::clamp(3 + ((slot * 5 + int(4.0F * bolt_draw(parameters, int3(index, 0, 5)))) % 9), 2, forks - 4);
        const float parent_u = float(parent_node) / float(forks);
        const float2 start = bolt_vertex<bolt_limit_forks>(parameters, int2(parent_node, parent), base.start, base.direction, base.reach);
        const float2 direction = metal::normalize(rotation(turned(index, 0.55F, 0.75F)) * base.direction + float2(0.0F, -0.25F));
        const float reach = base.reach * (0.36F + 0.34F * bolt_draw(parameters, int3(index, 0, 2))) * (1.0F - 0.50F * parent_u);
        return {start, direction, reach, 0.56F * (1.0F - parent_u), true};
    };
    return active(index, primary ? 1.0F : 0.82F) && (primary || active(parent, 1.0F)) ? primary ? trunk_branch(index) : twig_branch() : Bolt_subfork{};
}

static inline auto bolt_nearer(const Field_sample first, const Field_sample second) -> Field_sample {
    return second.distance < first.distance || (second.distance == first.distance && second.width > first.width) ? second : first;
}

static inline auto bolt_halo(const float distance, const float width, const float reach, const float gain, const float falloff = 1.0F) -> float {
    const float away = metal::max(0.0F, distance);
    const float radius = metal::max(width / reach, 1e-4F);
    const float fall = away / reach;
    const float tight = metal::fast::exp(-fall * 18.0F * falloff) * radius / (radius + 0.75F * fall * fall);
    const float inner = 0.32F * metal::fast::exp(-fall * 6.0F * falloff) * metal::fast::sqrt(radius) / (0.04F + fall);
    const float outer = 0.055F * metal::fast::exp(-fall * 1.4F * falloff) * metal::fast::sqrt(radius) / (0.16F + fall);
    return gain * (tight + inner + outer);
}

static inline auto bolt_sheath(const float distance, const float width, const float reach, const float gain, const float falloff = 1.0F) -> float {
    const float away = metal::max(0.0F, distance);
    const float radius = metal::max(width / reach, 1e-4F);
    const float fall = away / reach;
    const float thickness_scale = metal::smoothstep(0.0F, 0.0020F, radius);
    const float gain_scale = metal::smoothstep(0.0F, 0.30F, gain);
    const float sheath = metal::fast::exp(-fall * 10.5F * falloff) * (0.52F * radius / (radius + 0.12F * fall) + 0.38F * metal::fast::exp(-fall * 14.0F * falloff));
    return metal::saturate(thickness_scale * gain_scale * sheath);
}

static inline auto shape_coverages(const Shape_layer style, const Field_sample field, const float2 point, const uint key, const float pixel = 0.0F) -> float2 {
    const Field_sample shape = style.inverted != 0U ? field_inverted(field) : field;
    const float margin = metal::abs(style.roughness) + style.band * 0.5F;
    const float outer = style.outline_offset + style.outline_width;
    const bool banded = shape.distance >= metal::min(style.outline_offset, 0.0F) - margin && shape.distance <= metal::max(outer, 0.0F) + margin;
    const auto gated = [&] {
        const float frequency = style.roughness_frequency;
        return metal::saturate(basis_sample(style.gate, float4(frequency * point, 0.0F, 0.0F), key, metal::abs(frequency) * pixel).value);
    };
    const float growth = style.roughness == 0.0F || !banded ? 0.0F : -style.roughness * (2.0F * gated() - 1.0F);
    const auto coverage = [&](const float offset) { return field_coverage(shape, offset + growth, style.band); };
    const float fill = coverage(0.0F);
    const float inner = style.outline_offset == 0.0F ? fill : coverage(style.outline_offset);
    return float2(fill, style.outline_width > 0.0F ? coverage(outer) - inner : 0.0F);
}

static inline auto shape_paint(const float2 coverage, const float4 fill, const float4 ink) -> float4 {
    return blend_normal_premul(premultiply(fill, coverage.x), premultiply(ink, coverage.y));
}
#endif
