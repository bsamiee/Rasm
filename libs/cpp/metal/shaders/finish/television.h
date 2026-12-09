#pragma once

#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/shader_types.h"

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

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
// --- [LINES]

inline auto scanline(const uint row, const int32_t lines, const uint height) -> uint { return uint(ulong(row) * ulong(lines) / ulong(height)); }

// --- [PHOSPHORS]

inline auto phosphor_primitive(const float3 point, const float cycle, const float3 offset, const float open) -> float3 {
    const float3 cell = metal::floor(point / cycle);
    return cell * open + metal::clamp(point - cell * cycle - offset, float3(0.0F), float3(open));
}

inline auto phosphor_area(const float3 start, const float span, const float cycle, const float3 offset, const float open) -> float3 {
    const float3 at = metal::fmod(start, float3(cycle));
    return phosphor_primitive(at + span, cycle, offset, open) - phosphor_primitive(at, cycle, offset, open);
}

inline auto phosphor_triads(const Phosphor_mask_parameters mask, const float2 at, const float span) -> float3 {
    return phosphor_area(float3(at.x), span, mask.period.x, float3(0.0F, 1.0F, 2.0F) / 3.0F, 1.0F / 3.0F) * phosphor_area(float3(at.y), span, mask.period.y, float3(0.0F), 1.0F - mask.gap);
}

inline auto phosphor_coverage(const Phosphor_mask_parameters mask, const uint2 position, const float pitch) -> float3 {
    const float span = 1.0F / pitch;
    const float2 at = float2(position) * span;
    return (phosphor_triads(mask, at, span) + phosphor_triads(mask, at + float2(mask.period) / 2.0F, span)) * 3.0F / (span * span * (1.0F - mask.gap));
}

// --- [RASTER]

inline auto raster_gain(const device Raster_parameters& parameters, const uint2 position, const uint height) -> float3 {
    const float middle = float(height) / 2.0F;
    const float field = float(height) * (parameters.interlaced != 0U ? 2.0F : 1.0F);
    const float span = float(parameters.lines) / (field * parameters.beam.y);
    const float phase = middle * float(parameters.lines) / field + (parameters.interlaced != 0U ? float(parameters.count & 1) / 2.0F : 0.0F);
    const float whole = metal::floor(span);
    const float fraction = span - whole;
    const float sinc = ((int(whole) & 1) == 0 ? 1.0F : -1.0F) * metal::sinpi(metal::min(fraction, 1.0F - fraction)) / (2.0F * M_PI_F * span);
    const float lit = (1.0F - parameters.depth * (0.5F + metal::cospi(2.0F * ((float(position.y) + 0.5F - middle) * span + phase)) * sinc))
                      / (parameters.beam.x * parameters.beam.y * (1.0F - parameters.depth / 2.0F));
    return parameters.strength == 0.0F ? float3(lit) : lit * metal::mix(float3(1.0F), phosphor_coverage(parameters.mask, position, parameters.pitch), float3(parameters.strength));
}

// --- [SNOW]

inline auto snow_applied(const float4 color, const uint2 position, const uint2 extent, const device Snow_parameters& parameters) -> float4 {
    const float along = (float(position.x) + 0.5F) / parameters.length;
    const float cell = metal::floor(along);
    const float streak =
        uniforms(int4(int(cell), int(scanline(position.y, parameters.lines, extent.y)), 0, 0), seeded(parameters.seed)).x < parameters.density ? parameters.amount * (1.0F - (along - cell)) : 0.0F;
    const float hum = 1.0F - parameters.hum * (1.0F + metal::cospi(2.0F * ((float(position.y) + 0.5F) / float(extent.y) + parameters.hum_phase))) / 2.0F;
    const float3 lit = metal::mix(color.rgb, float3(color.a), float3(streak));
    return float4(lit + (hum - 1.0F) * metal::dot(float3(parameters.luma), lit), color.a);
}

// --- [CROSS_COLOR]

inline auto cross_color_applied(const float4 color, const uint2 position, const uint2 extent, const device Cross_color_parameters& parameters) -> float4 {
    const uint line = scanline(position.y, parameters.lines, extent.y);
    const float turn = metal::fract(parameters.subcarrier / float(extent.x) * float(position.x)) + metal::fract(parameters.phase + parameters.advance * float(line));
    const float leak = parameters.amount * (color.x - parameters.lowpass.read(position).x);
    const bool inverted = parameters.alternates != 0U && (parameters.odd ^ (line & 1U)) != 0U;
    return float4(color.x, color.y + leak * metal::cospi(2.0F * turn), color.z + (inverted ? -leak : leak) * metal::sinpi(2.0F * turn), color.w);
}
#endif
