#pragma once

#include "../../shading/hash.h"
#include "../../shading/primitives.h"
#include "../../shading/varying.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/noise.h"
#endif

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
static inline auto scanline(const uint row, const int32_t lines, const uint height) -> uint {
    const uint count = uint(metal::max(lines, 1));
    return row * (count / height) + (row * (count % height) + count / 2U) / height;
}

static inline auto pulse_area(const float2 span, const float peak) -> float {
    const float2 rise = metal::clamp(span, 0.0F, peak);
    const float2 fall = metal::clamp(span, peak, 1.0F);
    return 0.5F * (safe_div((rise.y - rise.x) * (rise.x + rise.y), peak) + safe_div((fall.y - fall.x) * ((1.0F - fall.x) + (1.0F - fall.y)), 1.0F - peak));
}

static inline auto phosphor_mask(const uint2 position, const Raster_parameters parameters) -> float3 {
    constexpr float channels = 3.0F;
    const float2 period = parameters.mask.period;
    const float2 span = (1.0F / parameters.pitch) / period;
    const float4 aperture = metal::saturate(float4(float3(1.0F / (channels * period.x)), (1.0F - parameters.mask.gap) / period.y));
    const float4 offset = float4((float3(0.0F, 1.0F, 2.0F) + float3(parameters.misalignment)) / (channels * period.x), 0.0F);
    const float2 cycles(period_product(span.x, float(position.x)), period_product(span.y, float(position.y)));
    const auto triad = [&](const float shift) {
        const float2 at = cycles + shift;
        const float4 start = metal::fract(at.xxxy - offset);
        const float4 tail = metal::max(span.xxxy - (1.0F - start), 0.0F);
        const float4 first = metal::clamp(aperture - start, 0.0F, span.xxxy);
        const float4 area = metal::fma(metal::floor(tail), aperture, first + metal::min(metal::fract(tail), aperture));
        const float4 coverage = area / span.xxxy;
        return coverage.rgb * coverage.a;
    };
    const float mean = 2.0F * aperture.x * aperture.w;
    return mean > 0.0F ? (triad(0.0F) + triad(0.5F)) / mean : float3(1.0F);
}

inline auto raster_applied(const float4 color, const uint2 position, const uint2 extent, const Raster_parameters parameters) -> float4 {
    const float height = float(extent.y);
    const float middle = height / 2.0F;
    const float field = height * float(1U + parameters.interlaced);
    const float turns = float(parameters.lines) / field;
    const float frequency = turns / parameters.beam.y;
    const float span = metal::min(frequency, 0.5F);
    const float phase = middle * turns + float(uint(parameters.count) & parameters.interlaced & 1U) / 2.0F;
    const float resolved = 1.0F - metal::smoothstep(0.25F, 0.5F, frequency);
    const float sinc = span > 0.0F ? metal::sinpi(span) / (0.5F * math_tau * span) : 1.0F;
    const float modulation = parameters.depth * 0.5F * resolved * sinc / (1.0F - parameters.depth / 2.0F);
    const float y = float(position.y) + 0.5F;
    const float lit = 1.0F - modulation * metal::cospi(2.0F * ((y - middle) * span + phase));
    const auto phosphor = [&] {
        const float age = metal::fract(parameters.sweep - y / height);
        const float fall = parameters.fade * M_LN2_F;
        const float pixel = 1.0F / height;
        const float2 wrapped = metal::max(0.5F * pixel - float2(age, 1.0F - age), 0.0F);
        const auto exposure = [&](const float first, const float width) {
            const float decay = fall * width;
            const float area = decay < 0.03125F ? width * (1.0F - decay * (0.5F - decay / 6.0F)) : (1.0F - metal::precise::exp(-decay)) / fall;
            return metal::fast::exp(-fall * first) * area;
        };
        const float center = exposure(metal::max(age - 0.5F * pixel, 0.0F), pixel - wrapped.x - wrapped.y);
        const float overlap = wrapped.x > 0.0F ? exposure(1.0F - wrapped.x, wrapped.x) : wrapped.y > 0.0F ? exposure(0.0F, wrapped.y) : 0.0F;
        return (center + overlap) / (pixel * exposure(0.0F, 1.0F));
    };
    const float3 mask = parameters.strength != 0.0F ? metal::mix(float3(1.0F), phosphor_mask(position, parameters), parameters.strength) : float3(1.0F);
    const float gain = parameters.fade > 0.0F ? phosphor() : 1.0F;
    return float4(color.rgb * (gain * lit * mask / (parameters.beam.x * parameters.beam.y)), color.a);
}

inline auto snow_applied(const float4 color, const uint2 position, const uint2 extent, const Snow_parameters parameters) -> float4 {
    const float2 point = float2(position) + 0.5F;
    const float2 size = float2(extent);
    const float2 uv = point / size;
    const auto streaked = [&] {
        const float length = metal::max(parameters.length, 1.0F);
        const float2 pixel = (float(position.x) + float2(0.0F, 1.0F)) / length;
        const int2 cells = int2(metal::floor(pixel)) - int2(int(parameters.start > 0.0F), 0);
        const int line = int(scanline(position.y, parameters.lines, extent.y));
        const uint field = seeded(parameters.seed);
        const auto area = [&](const float after, const float before) { return pulse_area(float2(pixel.x, metal::clamp(before, pixel.x, pixel.y)) - after, 0.0F); };
        const float2 visible = fold(0U, uint(cells.y - cells.x + 1), 1U, float2(0.0F, pixel.x - 1.0F), [&](const uint index, const float2 held) {
            const int cell = cells.x + int(index);
            const float2 draw = unit_draws(int4(cell, line, 0, 0), field).xy;
            const float start = float(cell) + parameters.start * draw.y;
            const float location = start * length / size.x;
            const float density = varied(parameters.density, float2(location, (float(line) + 0.5F) / float(metal::max(parameters.lines, 1))));
            return draw.x < density ? float2(held.x + area(held.y, start), start) : held;
        });
        return parameters.amount * length * (visible.x + area(visible.y, pixel.y));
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
    const float link = metal::saturate(parameters.link);
    const float4 temporal(1.0F, link, link * link, link * link * link);
    const float tail = temporal.w * temporal.w;
    const float head = metal::length_squared(temporal.xyz);
    const float total = metal::fma(1.0F - link, head, tail);
    const float fixed_weight = metal::sqrt(link * tail / total);
    const float moving_weight = metal::sqrt((1.0F - link) / total);
    const auto row = [&](const int x) {
        const auto sample = [&](const uint back) { return normal_draws(int4(x, line, as_type<int>(parameters.seed.period - back), 0), field).xyz; };
        const auto rolling = [&] { return sample(0U) + temporal.y * sample(1U) + temporal.z * sample(2U) + temporal.w * sample(3U); };
        const float3 fixed = fixed_weight > 0.0F ? fixed_weight * normal_draws(int4(x, line, 0, 1), field).xyz : float3(0.0F);
        return fixed + (link >= 1.0F ? float3(0.0F) : link <= 0.0F ? sample(0U) : moving_weight * rolling());
    };
    const float3 noise = weights.x * row(cell) + weights.y * row(cell + 1);
    return float4(signal.xyz + float2(parameters.level).xyy * noise, signal.w);
}

inline auto cross_color_applied(const float4 color, const uint2 position, const uint2 extent, const Cross_color_parameters parameters) -> float4 {
    const uint line = scanline(position.y, parameters.lines, extent.y);
    const auto modulated = [&] {
        const float carrier = parameters.subcarrier / float(extent.x);
        const float turn = metal::fract(period_product(carrier, float(position.x) + 0.5F) + parameters.phase + period_product(parameters.advance, float(line)));
        const float leak = parameters.amount * (color.x - parameters.lowpass.read(position).x);
        const float swing = 1.0F - 2.0F * float(parameters.alternates & (parameters.odd ^ line) & 1U);
        const float sinc = carrier != 0.0F ? metal::sinpi(carrier) / (M_PI_F * carrier) : 1.0F;
        return float4(color.x, color.yz + leak * sinc * float2(metal::cospi(2.0F * turn), swing * metal::sinpi(2.0F * turn)), color.w);
    };
    return parameters.amount != 0.0F ? modulated() : color;
}
#endif
