#pragma once

#include "../../shading/hash.h"
#include "../../shading/noise.h"
#include "../../shading/primitives.h"
#include "../../shading/scatter.h"

#ifdef __METAL_VERSION__
#include "../../shading/fields.h"
#endif

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Mark_parameters {
    float likelihood;
    float white;
    metal_seed_parameters seed;
} Mark_parameters;

typedef struct Spot_parameters {
    metal_scatter_parameters elements;
    Mark_parameters mark;
    float softness;
} Spot_parameters;

typedef struct Damage_marks {
    Spot_parameters specks;
    Spot_parameters dirt;
    Spot_parameters blotches;
    Mark_parameters scratches;
    float scratch_count;
    float scratch_width;
    float scratch_drift;
    Mark_parameters hairs;
    float hair_count;
    float hair_width;
    float hair_length;
    float hair_curl;
    float hair_drift;
    metal_octaves_parameters strand_octaves;
    float wander;
    float scratch_run;
    float opacity;
    float gate;
    packed_float4 window;
} Damage_marks;

typedef struct Flicker_gain {
    float depth;
    float position;
    metal_octaves_parameters octaves;
    metal_seed_parameters seed;
} Flicker_gain;

static_assert(sizeof(Mark_parameters) == 20U && alignof(Mark_parameters) == 4U);
static_assert(sizeof(Spot_parameters) == 144U && alignof(Spot_parameters) == 8U);
static_assert(sizeof(Damage_marks) == 552U && alignof(Damage_marks) == 8U);
static_assert(sizeof(Flicker_gain) == 32U && alignof(Flicker_gain) == 4U);
#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MARKS]

static inline auto mark_fields(const Mark_parameters mark, const uint index) -> uint2 {
    const auto fields = [&] {
        const uint held = branch(seeded(mark.seed), index);
        const bool exposed = mark.likelihood >= 1.0F || unit_draws(int4(0), held).x < mark.likelihood;
        return uint2(uint(exposed), exposed && mark.seed.period != 0U ? branch(seeded({mark.seed.seed, 0U, mark.seed.stream}), index) : held);
    };
    return metal::simd_broadcast_first(metal::simd_is_first() ? fields() : uint2(0U));
}

static inline auto stained(const float2 under, const float2 over) -> float2 { return under * (1.0F - over.x) + over; }

// --- [FIELDS]

static inline auto scratches(const Damage_marks marks, const uint field, const float2 offset, const float2 extent) -> float2 {
    const float count = metal::ceil(marks.scratch_count);
    const float pitch = extent.x / count;
    const float across = offset.x + extent.x * 0.5F;
    const float along = offset.y / extent.y + 0.5F;
    const float reach = marks.wander + 0.75F * marks.scratch_width + 0.5F;
    const uint2 columns = uint2(metal::clamp(metal::floor((across + float2(-reach, reach)) / pitch) + float2(0.0F, 1.0F), 0.0F, count));
    const float cycle = metal::floor(marks.scratch_run);
    const float time = marks.scratch_run - cycle;
    return fold(columns.x, columns.y, 1U, float2(0.0F), [&](const uint column, const float2 held) {
        const float phase = time + unit_draws(int4(int(column), 0, 0, -1), field).x;
        const float age = metal::fract(phase);
        const int4 key = int4(int(column), int(cycle) + int(phase), 0, 0);
        const float4 draw = unit_draws(key, field);
        const float width = marks.scratch_width * (0.5F + draw.z);
        const float margin = metal::min(0.5F * pitch, marks.wander + 0.5F * (width + 1.0F));
        const float distance = metal::fma(-float(column), pitch, across) - metal::mix(margin, pitch - margin, draw.x);
        const auto stroke = [&] {
            const uint4 seed = hashed(key, field);
            const float2 shape = unit_draws(key, branch(field, 1U)).xy;
            const float span = metal::mix(0.35F, 0.9F, shape.x);
            const float midpoint = metal::mix(shape.y, age, 0.5F) * (1.0F - span) + 0.5F * span;
            const float tip = 1.0F - metal::abs(along - midpoint) / (0.5F * span);
            const float taper = metal::smoothstep(0.0F, 0.35F, tip);
            const float bend = 0.8F * gradient_noise(marks.scratch_drift + along * 2.5F, seed.y) + 0.2F * gradient_noise(marks.scratch_drift * 3.0F + along * 11.0F, seed.z);
            const float pinch = 0.75F + 0.25F * gradient_noise(along * 7.0F, seed.w);
            const float alpha = field_stroke(distance - marks.wander * bend, width * taper * pinch, 1.0F) * marks.opacity * metal::sinpi(age);
            return stained(held, float2(alpha, draw.y < marks.scratches.white ? alpha : 0.0F));
        };
        return draw.w < marks.scratch_count - float(column) && metal::abs(distance) < reach ? stroke() : held;
    });
}

static inline auto hairs(const Damage_marks marks, const uint field, const float2 offset, const float edge, const float area) -> float2 {
    const float2 strand = offset / marks.hair_length;
    const float2 curl = marks.hair_curl * float2(fbm(strand, marks.strand_octaves, branch(field, 0U)), fbm(strand, marks.strand_octaves, branch(field, 1U)));
    const metal_octaves_parameters plain_octaves{0.0F, 0.5F, 2.0F};
    const metal_voronoi_parameters cells{metal_voronoi_feature_code_distance_to_edge, 2.0F, 1.0F, 0.0F};
    const Noise_sample border = voronoi_sample(float3(strand + curl, marks.hair_drift), plain_octaves, cells, branch(field, 2U));
    const float2 draw = unit_draws(int4(metal::floor(border.site)), branch(field, 3U)).xy;
    const auto coverage = [&] {
        const float stroke = field_stroke(border.value * marks.hair_length, marks.hair_width, 1.0F);
        const float fade = marks.gate > 0.0F ? metal::saturate(1.0F - edge / marks.gate) : 1.0F;
        return stroke > 0.0F ? fade * stroke * metal::smoothstep(-0.1F, 0.1F, fbm(strand, marks.strand_octaves, branch(field, 4U))) : 0.0F;
    };
    const float alpha = draw.x < marks.hair_count * marks.hair_length * marks.hair_length / area ? coverage() : 0.0F;
    return float2(alpha, draw.y < marks.hairs.white ? alpha : 0.0F);
}

template <typename Read>
static inline auto spots(const Spot_parameters spot, const metal_scatter_parameters elements, const float2 offset, const float2 extent, const Read read) -> float2 {
    const float pixel = 1.0F / metal::min(extent.x, extent.y);
    const auto reach = [](const float size, const float, const Scatter_lattice) { return size; };
    const auto deposited = [&](const float2 held, const Scattered element, const float2 apart, const Scatter_lattice) {
        const float distance = metal::length(apart);
        const float2 direction = safe_div(apart, float2(distance), float2(1.0F, 0.0F));
        const float2 twice = float2(direction.x * direction.x - direction.y * direction.y, 2.0F * direction.x * direction.y);
        const float2 thrice = rotation(direction) * twice;
        const float wobble = 0.74F - 0.16F * (rotation(element.draw.y * math_tau) * twice).x - 0.10F * (rotation(element.draw.z * math_tau) * thrice).y;
        const float radius = element.size * wobble;
        const float width = metal::max(spot.softness * radius, pixel);
        const float shape = metal::min(field_coverage(distance - radius, width), metal::saturate(M_PI_F * radius * radius / (pixel * pixel)));
        const float weight = metal::saturate(shape * element.gain * element.share);
        return stained(held, float2(weight, element.draw.x < spot.mark.white ? weight : 0.0F));
    };
    return scatter_fold(elements, offset * pixel, reach, pixel, read, float2(0.0F), deposited);
}

template <typename Paint>
static inline auto film_damage(const float4 color, const float2 offset, const float2 extent, const Damage_marks marks, const Paint paint) -> float4 {
    const auto scratched = [&] {
        const uint2 scratch = mark_fields(marks.scratches, 3U);
        return scratch.x != 0U ? scratches(marks, scratch.y, offset, extent) : float2(0.0F);
    };
    const auto haired = [&] {
        const uint2 hair = mark_fields(marks.hairs, 4U);
        const float2 edges = extent * 0.5F - metal::abs(offset);
        const float edge = metal::min(edges.x, edges.y);
        const float2 inner = marks.gate > 0.0F ? metal::max(extent - 2.0F * marks.gate, 0.0F) : float2(0.0F);
        const float area = extent.x * extent.y - inner.x * inner.y;
        return hair.x != 0U && (marks.gate <= 0.0F || edge < marks.gate) ? hairs(marks, hair.y, offset, edge, area) : float2(0.0F);
    };
    const float2 speckled = paint(marks.specks, 0U, offset);
    const float2 dirty = stained(speckled, paint(marks.dirt, 1U, offset));
    const float2 spotted = stained(dirty, paint(marks.blotches, 2U, offset));
    const float2 with_scratches = marks.scratch_count > 0.0F && marks.scratch_width > 0.0F && marks.opacity > 0.0F ? stained(spotted, scratched()) : spotted;
    const float2 mark = marks.hair_count > 0.0F && marks.hair_length > 0.0F ? stained(with_scratches, haired()) : with_scratches;
    return metal::all(mark == 0.0F) ? color : float4(color.rgb * (1.0F - mark.x) + color.a * mark.y, color.a);
}

static inline auto flicker(const float4 color, const Flicker_gain parameters) -> float4 {
    const auto exposure = [&] {
        const uint field = seeded({parameters.seed.seed, 0U, parameters.seed.stream});
        const float phase = unit_draws(int4(0), field).x;
        return metal::fast::exp2(parameters.depth * fbm(parameters.position + phase, parameters.octaves, field));
    };
    const float gain = parameters.depth != 0.0F ? metal::simd_broadcast_first(metal::simd_is_first() ? exposure() : 0.0F) : 1.0F;
    return float4(color.rgb * gain, color.a);
}
#endif
