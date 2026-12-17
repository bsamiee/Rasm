#pragma once

#include "../../shading/fields.h"
#include "../../shading/hash.h"
#include "../../shading/noise.h"
#include "../../shading/primitives.h"
#include "../../shading/scatter.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Bolt_limit { bolt_limit_forks = 4, bolt_limit_levels = 6 } Bolt_limit;

static_assert(bolt_limit_forks <= bolt_limit_levels);

// --- [MODELS] --------------------------------------------------------------------------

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
} Shape_copies;

static_assert(sizeof(Bolt_path) == 52U && alignof(Bolt_path) == 4U);
static_assert(sizeof(Bolt_field) == 32U && alignof(Bolt_field) == 4U);
static_assert(sizeof(Shape_layer) == 164U && alignof(Shape_layer) == 4U);
static_assert(sizeof(Shape_copies) == 304U && alignof(Shape_copies) == 8U);
static_assert(__builtin_offsetof(Bolt_path, depth) == 28U && __builtin_offsetof(Bolt_path, seed) == 32U);
static_assert(__builtin_offsetof(Shape_layer, gate) == 24U && __builtin_offsetof(Shape_layer, band) == 140U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

struct Bolt_fork {
    float2 direction;
    int anchor;
    float reach;
};

struct Bolt_subfork {
    float2 start;
    float2 direction;
    float reach;
    float scale;
    bool active;
};

static inline auto bolt_draw(const Bolt_path parameters, const int3 cell) -> float {
    return 0.5F + 0.5F * gradient_noise(float4(2.0F * float3(cell) + 0.5F, parameters.clock), seeded(parameters.seed));
}

template <int Levels>
static inline auto bolt_vertex(const Bolt_path parameters, const int2 at, const float2 start, const float2 direction, const float length) -> float2 {
    constexpr int segments = 1 << Levels;
    const auto displaced = [&](const auto& self, const float offset, const int level) __attribute__((always_inline)) -> float {
        const int step = segments >> level;
        const int middle = (at.x & -2 * step) + step;
        const float tent = 1.0F - float(metal::abs(at.x - middle) << level) / float(segments);
        const float persistence = level == 1 ? 1.0F : parameters.roughness > 0.0F ? metal::fast::powr(parameters.roughness, float(level - 1)) : 0.0F;
        return level <= metal::min(Levels, parameters.depth)
                   ? self(self, offset + tent * parameters.displacement * length * persistence * (2.0F * bolt_draw(parameters, int3(middle, at.y, 0)) - 1.0F), level + 1)
                   : offset;
    };
    return start + float(at.x) * length / float(segments) * direction + displaced(displaced, 0.0F, 1) * float2(-direction.y, direction.x);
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

static inline auto bolt_fork(const Bolt_path parameters, const int index) -> Bolt_fork {
    const int level = 31 - metal::clz(index);
    const int anchor = (2 * (index - (1 << level)) + 1) * (1 << bolt_limit_levels) >> (level + 1);
    const float2 turn = bearing(metal::select(-1.0F, 1.0F, index % 2 == 0) * parameters.spread * (0.5F + bolt_draw(parameters, int3(index, 0, 1))));
    return {float2(turn.y, -turn.x), anchor, parameters.reach * 2.0F * parameters.length * (0.5F + bolt_draw(parameters, int3(index, 0, 2)))};
}

static inline auto bolt_subfork(const Bolt_path parameters, const int index) -> Bolt_subfork {
    constexpr int channel = 1 << bolt_limit_levels;
    constexpr int forks = 1 << bolt_limit_forks;
    const uint seed = seeded(parameters.seed);
    const bool primary = index < 8;
    const bool own_active = unit_draws(int4(index, 0, 0, 3), seed).x < parameters.chance * (primary ? 1.0F : 0.82F);
    const auto trunk_branch = [&]() -> Bolt_subfork {
        const Bolt_fork fork = bolt_fork(parameters, index);
        const float height = float(fork.anchor) / float(channel);
        return {bolt_channel(parameters, fork.anchor), fork.direction, fork.reach * (1.0F - 0.30F * height), 1.0F - 0.25F * height, own_active};
    };
    const auto twig_branch = [&]() -> Bolt_subfork {
        const int parent = 1 + ((index - 8) % 7);
        const int slot = (index - 8) / 7;
        const bool parent_active = unit_draws(int4(parent, 0, 0, 3), seed).x < parameters.chance;
        const Bolt_fork base = bolt_fork(parameters, parent);
        const float base_height = float(base.anchor) / float(channel);
        const float base_reach = base.reach * (1.0F - 0.30F * base_height);
        const float2 base_start = bolt_channel(parameters, base.anchor);
        const int parent_node = metal::clamp(3 + ((slot * 5 + int(4.0F * bolt_draw(parameters, int3(index, 0, 5)))) % 9), 2, forks - 4);
        const float parent_u = float(parent_node) / float(forks);
        const float2 start = bolt_vertex<bolt_limit_forks>(parameters, int2(parent_node, parent), base_start, base.direction, base_reach);
        const float sign = metal::select(-1.0F, 1.0F, index % 2 == 0);
        const float2 turn = bearing(sign * parameters.spread * (0.55F + 0.75F * bolt_draw(parameters, int3(index, 0, 1))));
        const float2 rotated(base.direction.x * turn.x - base.direction.y * turn.y, base.direction.x * turn.y + base.direction.y * turn.x);
        const float2 direction = metal::normalize(rotated + float2(0.0F, -0.25F));
        const float reach = base_reach * (0.36F + 0.34F * bolt_draw(parameters, int3(index, 0, 2))) * (1.0F - 0.50F * parent_u);
        return {start, direction, reach, 0.56F * (1.0F - parent_u), parent_active && own_active};
    };
    return primary ? trunk_branch() : twig_branch();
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

static inline auto shape_coverages(const Shape_layer style, const Field_sample field, const float2 point, const uint key) -> float2 {
    const Field_sample shape = style.inverted != 0U ? field_inverted(field) : field;
    const float margin = style.roughness + style.band * 0.5F;
    const float outer = style.outline_offset + style.outline_width;
    const bool banded = shape.distance >= metal::min(style.outline_offset, 0.0F) - margin && shape.distance <= metal::max(outer, 0.0F) + margin;
    const auto gated = [&] { return metal::saturate(basis_sample(style.gate, float4(style.roughness_frequency * point, 0.0F, 0.0F), key).value); };
    const float growth = style.roughness == 0.0F || !banded ? 0.0F : -style.roughness * (2.0F * gated() - 1.0F);
    const auto coverage = [&](const float offset) { return field_coverage(shape, offset + growth, style.band); };
    const float fill = coverage(0.0F);
    const float inner = style.outline_offset == 0.0F ? fill : coverage(style.outline_offset);
    return float2(fill, style.outline_width > 0.0F ? coverage(outer) - inner : 0.0F);
}

static inline auto shape_paint(const float2 coverage, const float4 fill, const float4 ink) -> float4 {
    const float4 stroke = coverage.y * premultiply(ink);
    return coverage.x * premultiply(fill) * (1.0F - stroke.a) + stroke;
}
#endif
