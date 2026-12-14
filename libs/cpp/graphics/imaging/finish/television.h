#pragma once

#include "../../shading/hash.h"
#include "../../shading/primitives.h"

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
} Raster_parameters;

typedef struct Snow_parameters {
    int32_t lines;
    float length;
    float amount;
    float density;
    float hum;
    float hum_phase;
    packed_float3 luma;
    rasm_metal_seed_parameters seed;
} Snow_parameters;

typedef struct Cross_color_parameters {
    rasm_metal_table_texture lowpass;
    float subcarrier;
    float phase;
    float advance;
    int32_t lines;
    uint32_t alternates;
    uint32_t odd;
    float amount;
} Cross_color_parameters;

static_assert(sizeof(Phosphor_mask_parameters) == 12U && alignof(Phosphor_mask_parameters) == 4U);
static_assert(sizeof(Raster_parameters) == 48U && alignof(Raster_parameters) == 8U);
static_assert(sizeof(Snow_parameters) == 48U && alignof(Snow_parameters) == 4U);
static_assert(sizeof(Cross_color_parameters) == 40U && alignof(Cross_color_parameters) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto scanline(const uint row, const int32_t lines, const uint height) -> uint { return row * (uint(lines) / height) + row * (uint(lines) % height) / height; }

inline auto raster_applied(const float4 color, const uint2 position, const uint2 extent, const Raster_parameters parameters) -> float4 {
    const float middle = float(extent.y) / 2.0F;
    const float field = float(extent.y) * float(1U + parameters.interlaced);
    const float span = float(parameters.lines) / (field * parameters.beam.y);
    const float phase = middle * float(parameters.lines) / field + float(uint(parameters.count) & parameters.interlaced) / 2.0F;
    const float sinc = metal::sinpi(span) / (math_tau * span);
    const float lit = (1.0F - parameters.depth * (0.5F + metal::cospi(2.0F * ((float(position.y) + 0.5F - middle) * span + phase)) * sinc))
                      / (parameters.beam.x * parameters.beam.y * (1.0F - parameters.depth / 2.0F));
    const auto coverage = [&] {
        const float footprint = 1.0F / parameters.pitch;
        const float2 period = float2(parameters.mask.period);
        const float2 frequency = 1.0F / period;
        const float4 offset = float4(0.0F, 1.0F, 2.0F, 0.0F) / 3.0F;
        const float4 open = float4(float3(1.0F / 3.0F), 1.0F - parameters.mask.gap);
        const auto opened = [&](const float2 point) {
            const float2 cell = metal::floor(point * frequency);
            return cell.xxxy * open + metal::clamp((point - cell * period).xxxy - offset, float4(0.0F), open);
        };
        const auto triads = [&](const float2 shift) {
            const float2 at = metal::fast::fmod(float2(position) * footprint + shift, period);
            const float4 area = opened(at + footprint) - opened(at);
            return area.xyz * area.w;
        };
        return (triads(float2(0.0F)) + triads(period / 2.0F)) * (3.0F / (footprint * footprint * open.w));
    };
    const float3 mask = parameters.strength == 0.0F ? float3(1.0F) : metal::mix(float3(1.0F), coverage(), parameters.strength);
    return float4(color.rgb * (lit * mask), color.a);
}

inline auto snow_applied(const float4 color, const uint2 position, const uint2 extent, const Snow_parameters parameters) -> float4 {
    const float along = (float(position.x) + 0.5F) / parameters.length;
    const float draw = unit_draws(int4(int(along), int(scanline(position.y, parameters.lines, extent.y)), 0, 0), seeded(parameters.seed)).x;
    const float streak = metal::select(0.0F, parameters.amount * (1.0F - metal::fract(along)), draw < parameters.density);
    const float dimming = parameters.hum * (1.0F + metal::cospi(2.0F * ((float(position.y) + 0.5F) / float(extent.y) + parameters.hum_phase))) / 2.0F;
    const float3 lit = metal::mix(color.rgb, float3(color.a), streak);
    return float4(lit - dimming * metal::dot(float3(parameters.luma), lit), color.a);
}

inline auto cross_color_applied(const float4 color, const uint2 position, const uint2 extent, const Cross_color_parameters parameters) -> float4 {
    const uint line = scanline(position.y, parameters.lines, extent.y);
    const float turn = metal::fract(parameters.subcarrier / float(extent.x) * float(position.x)) + metal::fract(parameters.phase + parameters.advance * float(line));
    const float leak = parameters.amount * (color.x - parameters.lowpass.read(position).x);
    const float swing = 1.0F - 2.0F * float(parameters.alternates & (parameters.odd ^ line));
    return float4(color.x, color.yz + leak * float2(metal::cospi(2.0F * turn), swing * metal::sinpi(2.0F * turn)), color.w);
}
#endif
