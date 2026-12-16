#pragma once

#include "../../shading/hash.h"
#include "../../shading/primitives.h"
#include "../../shading/varying.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Phosphor_mask_parameters {
    float gap;
    packed_float2 period;
} Phosphor_mask_parameters;

typedef struct Raster_parameters {
    int32_t lines;
    uint32_t interlaced;
    int64_t count;
    packed_float2 beam;
    Phosphor_mask_parameters mask;
    float pitch;
    float strength;
    float depth;
    packed_float3 misalignment;
    float fade;
    float sweep;
} Raster_parameters;

typedef struct Snow_parameters {
    metal_varying_parameters density;
    int32_t lines;
    float length;
    float amount;
    float hum;
    float hum_phase;
    packed_float3 luma;
    metal_seed_parameters seed;
    float start;
} Snow_parameters;

typedef struct Video_noise_parameters {
    packed_float2 level;
    float length;
    float link;
    int32_t lines;
    metal_seed_parameters seed;
} Video_noise_parameters;

typedef struct Cross_color_parameters {
    metal_table_texture lowpass;
    float subcarrier;
    float phase;
    float advance;
    int32_t lines;
    uint32_t alternates;
    uint32_t odd;
    float amount;
} Cross_color_parameters;

typedef struct Video_sync {
    float interlace;
    float jitter;
    float wrinkle;
    float wrinkle_band;
    float switching;
    float switch_band;
    float crest;
    float bounce;
    int32_t lines;
    metal_seed_parameters seed;
    float head_peak;
} Video_sync;

static_assert(sizeof(Phosphor_mask_parameters) == 12U && alignof(Phosphor_mask_parameters) == 4U);
static_assert(sizeof(Raster_parameters) == 72U && alignof(Raster_parameters) == 8U);
static_assert(sizeof(Snow_parameters) == 64U && alignof(Snow_parameters) == 8U);
static_assert(sizeof(Video_noise_parameters) == 32U && alignof(Video_noise_parameters) == 4U);
static_assert(sizeof(Cross_color_parameters) == 40U && alignof(Cross_color_parameters) == 8U);
static_assert(sizeof(Video_sync) == 52U && alignof(Video_sync) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto scanline(const uint row, const int32_t lines, const uint height) -> uint { return row * (uint(lines) / height) + row * (uint(lines) % height) / height; }

inline auto raster_applied(const float4 color, const uint2 position, const uint2 extent, const Raster_parameters parameters) -> float4 {
    const float height = float(extent.y);
    const float middle = height / 2.0F;
    const float field = height * float(1U + parameters.interlaced);
    const float turns = float(parameters.lines) / field;
    const float frequency = turns / parameters.beam.y;
    const float span = metal::min(frequency, 0.5F);
    const float phase = middle * turns + float(uint(parameters.count) & parameters.interlaced) / 2.0F;
    const float resolved = 1.0F - metal::smoothstep(0.25F, 0.5F, frequency);
    const float sinc = span > 0.0F ? metal::sinpi(span) / (0.5F * math_tau * span) : 1.0F;
    const float modulation = parameters.depth * 0.5F * resolved * sinc / (1.0F - parameters.depth / 2.0F);
    const float y = float(position.y) + 0.5F;
    const float lit = 1.0F - modulation * metal::cospi(2.0F * ((y - middle) * span + phase));
    const auto phosphor = [&] {
        const float age = metal::fract(parameters.sweep - y / height);
        const float fall = parameters.fade * M_LN2_F;
        const float mean_inverse = fall < 0.0625F ? 1.0F + fall * (0.5F + fall / 12.0F) : fall / (1.0F - metal::precise::exp(-fall));
        return metal::fast::exp(-fall * age) * mean_inverse;
    };
    const float footprint = 1.0F / metal::max(2.0F, parameters.pitch);
    const float mask_resolved = 1.0F - metal::smoothstep(0.25F, 0.5F, footprint);
    const auto coverage = [&] {
        constexpr float channels = 3.0F;
        const float2 period = float2(parameters.mask.period);
        const float4 offset = float4((float3(0.0F, 1.0F, 2.0F) + float3(parameters.misalignment)) / channels, 0.0F);
        const float4 open = float4(float3(1.0F / channels), 1.0F - parameters.mask.gap);
        const auto opened = [&](const float4 point) {
            const float4 span4 = period.xxxy;
            const float4 cell = metal::floor(point / span4);
            return cell * open + metal::clamp(point - cell * span4, float4(0.0F), open);
        };
        const auto triads = [&](const float2 shift) {
            const float2 at = float2(position) * footprint + shift;
            const float4 start = at.xxxy - offset;
            const float4 area = opened(start + footprint) - opened(start);
            return area.xyz * area.w;
        };
        return (triads(float2(0.0F)) + triads(period / 2.0F)) * (channels / (footprint * footprint * open.w));
    };
    const float3 mask = parameters.strength == 0.0F || mask_resolved == 0.0F ? float3(1.0F) : metal::mix(float3(1.0F), coverage(), parameters.strength * mask_resolved);
    const float gain = parameters.fade > 0.0F ? phosphor() : 1.0F;
    return float4(color.rgb * (gain * lit * mask / (parameters.beam.x * parameters.beam.y)), color.a);
}

inline auto snow_applied(const float4 color, const uint2 position, const uint2 extent, const Snow_parameters parameters) -> float4 {
    const float2 point = float2(position) + 0.5F;
    const float2 size = float2(extent);
    const float2 uv = point / size;
    const auto streaked = [&] {
        const float length = metal::max(parameters.length, 1.0F);
        const float along = point.x / length;
        const int cell = int(metal::floor(along));
        const int line = int(scanline(position.y, parameters.lines, extent.y));
        const uint field = seeded(parameters.seed);
        const auto faded = [&](const int x) {
            const float2 draw = unit_draws(int4(x, line, 0, 0), field).xy;
            const float start = float(x) + parameters.start * draw.y;
            const float age = along - start;
            const float location = start * length / size.x;
            const float density = varied(parameters.density, float2(location, (float(line) + 0.5F) / float(parameters.lines)));
            return age >= 0.0F && age < 1.0F && draw.x < density ? 1.0F - age : 0.0F;
        };
        return parameters.amount * (parameters.start > 0.0F ? metal::max(faded(cell), faded(cell - 1)) : faded(cell));
    };
    const float streak = parameters.amount != 0.0F && parameters.density.value > 0.0F ? streaked() : 0.0F;
    const float dimming = parameters.hum * (1.0F + metal::cospi(2.0F * (uv.y + parameters.hum_phase))) / 2.0F;
    const float3 lit = metal::mix(color.rgb, float3(color.a), streak);
    return float4(lit - dimming * metal::dot(float3(parameters.luma), lit), color.a);
}

inline auto video_noise_applied(const float4 signal, const uint2 position, const uint2 extent, const Video_noise_parameters parameters) -> float4 {
    const int line = int(scanline(position.y, parameters.lines, extent.y));
    const float along = (float(position.x) + 0.5F) / metal::max(parameters.length, 1.0F);
    const int cell = int(metal::floor(along));
    const float share = metal::smoothstep(0.0F, 1.0F, metal::fract(along));
    const float2 weights = metal::fast::normalize(float2(1.0F - share, share));
    const uint field = seeded(metal_seed_parameters{parameters.seed.seed, 0U, parameters.seed.stream});
    const float decay = metal::fast::sqrt(metal::saturate(parameters.link));
    const float4 temporal = decay > 0.0F ? metal::fast::normalize(float4(1.0F, decay, decay * decay, decay * decay * decay)) : float4(1.0F, 0.0F, 0.0F, 0.0F);
    const auto sample = [&](const int x, const uint back) { return normal_draws(int4(x, line, as_type<int>(parameters.seed.period - back), 0), field).xyz; };
    const auto row = [&](const int x) {
        const auto rolling = [&] { return temporal.x * sample(x, 0U) + temporal.y * sample(x, 1U) + temporal.z * sample(x, 2U) + temporal.w * sample(x, 3U); };
        return parameters.link >= 1.0F ? normal_draws(int4(x, line, 0, 1), field).xyz : parameters.link <= 0.0F ? sample(x, 0U) : rolling();
    };
    const float3 noise = weights.x * row(cell) + weights.y * row(cell + 1);
    return float4(signal.xyz + float2(parameters.level).xyy * noise, signal.w);
}

inline auto cross_color_applied(const float4 color, const uint2 position, const uint2 extent, const Cross_color_parameters parameters) -> float4 {
    const uint line = scanline(position.y, parameters.lines, extent.y);
    const float turn = metal::fract(parameters.subcarrier / float(extent.x) * float(position.x)) + metal::fract(parameters.phase + parameters.advance * float(line));
    const float leak = parameters.amount * (color.x - parameters.lowpass.read(position).x);
    const float swing = 1.0F - 2.0F * float(parameters.alternates & (parameters.odd ^ line));
    return float4(color.x, color.yz + leak * float2(metal::cospi(2.0F * turn), swing * metal::sinpi(2.0F * turn)), color.w);
}
#endif
