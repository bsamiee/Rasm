#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#ifdef __METAL_VERSION__
#include "graphics/imaging/analysis/structure_tensor.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/sequences.h"
#else
#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { kuwahara_reach = 64, imaging_kuwahara_pairs = 64, brush_trace_steps = 64 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Canvas_weave_parameters {
    float rotation;
    float pitch_ratio;
    float raised_yarn;
    float recessed_yarn;
    float slub;
    float tooth;
    int32_t seed;
} Canvas_weave_parameters;

typedef struct Kuwahara_finish_parameters {
    float hold;
    float low;
    float high;
    float relief;
    float pitch;
    Canvas_weave_parameters weave;
} Kuwahara_finish_parameters;

typedef struct SUBJECT(pattern) Kuwahara_sectors_parameters {
    metal_varying_parameters radius MEANING("Pixels from the middle of a brush to its rim");
    float sharpness PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Power by which the calmest sector outweighs the others. High values cut the picture into flat patches") USUAL(1.0F, 16.0F);
    float eccentricity PARAMETER(parameter_unit_one, -0.9F, 4.0F, "How far a brush stretches along the form. 0 keeps it round and reads no structure, below 0 it lies across") USUAL(0.0F, 1.0F);
    Kuwahara_finish_parameters finish;
} Kuwahara_sectors_parameters;

typedef struct Brush_resolve_parameters {
    Kuwahara_finish_parameters finish;
    float impasto MEANING("Stops between the ridges and grooves of the paint");
    float length MEANING("Texels one hair of the brush runs each way");
    float bristle MEANING("Texels between hairs");
} Brush_resolve_parameters;

typedef struct SUBJECT(pattern) imaging_kuwahara {
    float radius PARAMETER(parameter_unit_short_side, 0.0F, 1.0F, "Distance from the middle of a brush to its rim") USUAL(0.002F, 0.03F);
    float least PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that radius where the picture of radii is black");
    float sharpness PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Power by which the calmest side of the brush outweighs the others. High values cut the picture into flat patches") USUAL(1.0F, 16.0F);
    float eccentricity PARAMETER(parameter_unit_one, -0.9F, 4.0F, "How far a brush stretches along the form. 0 keeps it round and reads no form, below 0 it lies across") USUAL(0.0F, 1.0F);
    float uniformity PARAMETER(parameter_unit_short_side, 0.0F, 1.0F, "Distance over which the direction of form is averaged") USUAL(0.0F, 0.01F);
    float hold PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the picture kept where it changes most");
    float faintest PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Change of light between neighbors from which the picture is kept") USUAL(0.0F, 0.1F);
    float strongest PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Change at which the whole share is kept") USUAL(0.05F, 0.5F);
    uint32_t labeled SUPPLIED("1 where the picture of regions holds integers, 0 where it holds numbers");
} imaging_kuwahara;

typedef enum __attribute__((enum_extensibility(closed))) imaging_kuwahara_role : uint32_t {
    imaging_kuwahara_role_finished,
    imaging_kuwahara_role_picture,
    imaging_kuwahara_role_radii MEANING("Share of the radius each place takes, in red"),
    imaging_kuwahara_role_regions MEANING("A number for each region. A brush reads its own alone"),
    imaging_kuwahara_role_form MEANING("Direction of form as a structure tensor, for brushes that lie along another form than that of the picture")
} imaging_kuwahara_role;

static_assert(sizeof(imaging_kuwahara) == 36U && alignof(imaging_kuwahara) == 4U);
static_assert(sizeof(Canvas_weave_parameters) == 28U && alignof(Canvas_weave_parameters) == 4U);
static_assert(sizeof(Kuwahara_finish_parameters) == 48U && alignof(Kuwahara_finish_parameters) == 4U);
static_assert(sizeof(Kuwahara_sectors_parameters) == 72U && alignof(Kuwahara_sectors_parameters) == 8U);
static_assert(sizeof(Brush_resolve_parameters) == 60U && alignof(Brush_resolve_parameters) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
[[gnu::nothrow]] size_t imaging_kuwahara_plan(
    const imaging_kuwahara* _Nonnull kuwahara, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#else
struct Brush_taps {
    metal::float2x3 light;
    float2 share;
};

struct Brush_sectors {
    metal::float4x4 near = metal::float4x4(0.0F);
    metal::float4x4 far = metal::float4x4(0.0F);
    metal::float2x4 weight = metal::float2x4(0.0F);

    static auto weights(const float2 disk) -> metal::float2x4 {
        constexpr float overlap = 0.33F;
        constexpr float cosine = 0.831469612F;
        constexpr float envelope = (overlap + cosine) / (1.0F - cosine * cosine);
        const float4 projections(disk.x, (disk.x - disk.y) * M_SQRT1_2_F, disk.y, (disk.x + disk.y) * M_SQRT1_2_F);
        const float4 bend = overlap - envelope * projections * projections;
        const float4 swing(projections.zw, -projections.xy);
        const float4 low = metal::max(bend + swing, 0.0F);
        const float4 high = metal::max(bend - swing, 0.0F);
        const float norm = metal::max(metal::length_squared(low) + metal::length_squared(high), FLT_MIN);
        return metal::fast::exp(-2.0F * metal::length_squared(disk)) / norm * metal::float2x4(low * low, high * high);
    }

    [[gnu::always_inline]] auto with(const metal::float2x4 sectors, const Brush_taps taps) const -> Brush_sectors {
        const auto moments =
            metal::transpose(metal::float2x4(taps.share.x * float4(taps.light[0], metal::length_squared(taps.light[0])), taps.share.y * float4(taps.light[1], metal::length_squared(taps.light[1]))));
        const metal::float2x4 opposite(sectors[1], sectors[0]);
        return {near + sectors * moments, far + opposite * moments, {weight[0] + sectors * taps.share, weight[1] + opposite * taps.share}};
    }

    auto flattened(const float4 pixel, const float3 straight, const float sharpness) const -> float4 {
        constexpr float darkest_tone = 0.25F;
        constexpr float deviation_gain = 28.0F;
        const float center = metal::dot(straight, float3(1.0F / 3.0F));
        const auto calm = [&](const metal::float4x4 moments, const float4 held) {
            const float4 share = 1.0F / metal::max(held, FLT_MIN);
            const metal::float4x4 mean(moments[0] * share, moments[1] * share, moments[2] * share, moments[3] * share);
            const float4 variance = metal::max(metal::fma(-mean[0], mean[0], metal::fma(-mean[1], mean[1], metal::fma(-mean[2], mean[2], mean[3]))), 0.0F);
            const float4 tone = darkest_tone + metal::max(center + (mean[0] + mean[1] + mean[2]) * (1.0F / 3.0F), 0.0F);
            const float4 response = sharpness * metal::log2(metal::max(deviation_gain * metal::sqrt(variance) / tone, FLT_MIN));
            return share * metal::exp2(-metal::max(response, 0.0F)) / (1.0F + metal::exp2(-metal::abs(response)));
        };
        const float4 toward = calm(near, weight[0]);
        const float4 behind = calm(far, weight[1]);
        const float total = metal::dot(toward, weight[0]) + metal::dot(behind, weight[1]);
        return total > 0.0F ? float4(metal::fma((toward * near + behind * far).rgb, float3(pixel.a / total), pixel.rgb), pixel.a) : pixel;
    }
};

template <typename Tap>
struct Brush_reader {
    Tap tap;
    float4 pixel;
    float3 straight;

    auto operator()(const float2 offset) const -> Brush_taps {
        const metal::float2x4 pair(tap(offset), tap(-offset));
        return {metal::float2x3(unpremultiply(pair[0]).rgb - straight, unpremultiply(pair[1]).rgb - straight), metal::saturate(float2(pair[0].a, pair[1].a) / pixel.a)};
    }

    auto start() const -> Brush_sectors { return Brush_sectors{}.with(0.5F * Brush_sectors::weights(float2(0.0F)), {metal::float2x3(0.0F), float2(1.0F)}); }
};

template <typename Tap>
Brush_reader(Tap, float4, float3) -> Brush_reader<Tap>;

template <uint Most, typename Tap>
static inline auto brushed(const Steps<Most> pairs, const Tap tap, const float4 pixel, const metal::float2x2 reach, const float sharpness) -> float4 {
    const float3 straight = unpremultiply(pixel).rgb;
    const Brush_reader read{tap, pixel, straight};
    return fold(pairs, read.start(), [&](const uint index, const Brush_sectors held) {
        const float2 disk = fibonacci_point(index, pairs.count).disc();
        return held.with(Brush_sectors::weights(disk), read(reach * disk));
    }).flattened(pixel, straight, sharpness);
}

struct Kuwahara_brush {
    float radius;
    float sharpness;
    float eccentricity;
    float uniformity;

    auto reach(const Orientation flow) const -> float2 {
        const float stretch = 1.0F + eccentricity * flow.coherence;
        return float2(radius * stretch, radius / stretch);
    }
};

template <typename Tap>
[[gnu::always_inline]] static inline auto kuwahara(const Kuwahara_brush brush, const float pixel, const Tap tap) -> float4 {
    const float4 center = tap(float2(0.0F));
    const auto painted = [&] {
        const auto tensor = [&](const float2 point) {
            const auto slope = [&](const float2 step) { return tap(point + step).rgb - tap(point - step).rgb; };
            return structure_tensor(slope(float2(pixel, 0.0F)), slope(float2(0.0F, pixel)));
        };
        const auto averaged = [&] {
            const float3 local = tensor(float2(0.0F));
            const float2 aside(metal::sqrt(3.0F) * brush.uniformity, 0.0F);
            return brush.uniformity > 0.0F ? 2.0F * local + tensor(aside) + tensor(-aside) + tensor(aside.yx) + tensor(-aside.yx) : local;
        };
        const Orientation flow = Orientation::of(brush.eccentricity != 0.0F ? averaged() : float3(0.0F));
        const float2 reach = brush.reach(flow);
        const metal::float2x2 spread(reach.x * flow.along, reach.y * float2(-flow.along.y, flow.along.x));
        const float covered = 0.5F * M_PI_F * brush.radius * brush.radius / (pixel * pixel);
        return brushed(Steps<imaging_kuwahara_pairs>(metal::max(covered, 1.0F)), tap, center, spread, brush.sharpness);
    };
    return brush.radius >= 0.75F * pixel && center.a > 0.0F ? painted() : center;
}
#endif
