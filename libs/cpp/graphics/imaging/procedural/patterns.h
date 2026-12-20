#pragma once

#include "../../shading/hash.h"
#include "../../shading/noise.h"
#include "../../shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Gradient_kind_code : uint32_t { gradient_kind_code_linear, gradient_kind_code_radial, gradient_kind_code_angular, gradient_kind_code_box } Gradient_kind_code;

typedef enum Grid_pattern_code : uint32_t {
    grid_pattern_code_lines,
    grid_pattern_code_checker,
    grid_pattern_code_brick,
    grid_pattern_code_dots,
    grid_pattern_code_hexagon,
    grid_pattern_code_triangle
} Grid_pattern_code;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Ramp_bins {
    metal_wave_profile_code profile;
    float offset;
    float duty;
} Ramp_bins;

typedef struct Ramp_gradient {
    metal_packed_float3x2 frame;
    packed_float2 extent;
    Gradient_kind_code kind;
} Ramp_gradient;

typedef struct Stripe_layer {
    metal_packed_float3x2 frame;
    packed_float2 bend;
    float wavelength;
    float start;
    float radial;
} Stripe_layer;

typedef struct Grid_layer {
    metal_packed_float3x2 frame;
    metal_seed_parameters seed;
    Grid_pattern_code pattern;
    float row_height;
    float brick_width;
    float offset;
    int32_t offset_frequency;
    float squash;
    int32_t squash_frequency;
    float mortar_size;
    float band;
    float color_spread;
} Grid_layer;

typedef struct Color_field_layer {
    float falloff;
    float grain;
    float hue;
    metal_seed_parameters seed;
} Color_field_layer;

static_assert(sizeof(Ramp_bins) == 12U && alignof(Ramp_bins) == 4U);
static_assert(sizeof(Ramp_gradient) == 36U && alignof(Ramp_gradient) == 4U);
static_assert(sizeof(Stripe_layer) == 44U && alignof(Stripe_layer) == 4U);
static_assert(sizeof(Grid_layer) == 76U && alignof(Grid_layer) == 4U);
static_assert(sizeof(Color_field_layer) == 24U && alignof(Color_field_layer) == 4U);
static_assert(__builtin_offsetof(Ramp_gradient, kind) == 32U && __builtin_offsetof(Stripe_layer, wavelength) == 32U);
static_assert(__builtin_offsetof(Grid_layer, pattern) == 36U && __builtin_offsetof(Grid_layer, band) == 68U);

#ifdef __METAL_VERSION__
#include "../../shading/color.h"
#include "../../shading/fields.h"
#include "../../shading/perceptual.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Site, typename Color>
static inline auto color_field_shade(const float2 uv, const float2 aspect, const float falloff, const float hue, const float grain, const uint count, const Site site, const Color color) -> float4 {
    const auto sum = [=](const uint index, const metal::float2x4 held) {
        const float4 polar = color(index);
        const float distance = metal::length_squared((uv - site(index)) * aspect);
        const float closest = metal::min(held[1].y, distance);
        const float2 weight = metal::fast::exp(-falloff * (float2(held[1].y, distance) - closest));
        const float opacity = weight.y * polar.w;
        return metal::float2x4(held[0] * weight.x + opacity * float4(polar.x, polar.y * bearing(polar.z), 1.0F), float4(held[1].x * weight.x + weight.y, closest, 0.0F, 0.0F));
    };
    const auto held = fold(0U, count, 1U, metal::float2x4(float4(0.0F), float4(0.0F, MAXFLOAT, 0.0F, 0.0F)), sum);
    const float4 moments = held[0];
    return moments.w > 0.0F ? float4(metal::max(oklab_to_rgb(float3(moments.x, rotation(hue) * moments.yz) / moments.w) + grain, 0.0F), moments.w / held[1].x) : float4(0.0F);
}

static inline auto grid_stroke(const float phase, const float pitch, const float width, const float band) -> float {
    const float duty = metal::saturate(width / pitch);
    const float span = band / pitch;
    const float local = metal::fract(phase);
    const auto integrated = [&] {
        const float remainder = metal::fract(span);
        const float start = metal::fract(local + 0.5F * duty - metal::fract(0.5F * span));
        const float end = start + remainder;
        const float residual = metal::clamp(end, start, metal::max(duty, start)) - start + metal::clamp(end - 1.0F, 0.0F, duty);
        return metal::saturate(duty + (residual - remainder * duty) / span);
    };
    return metal::isinf(span) ? duty : span > 0.0F && duty + span > 1.0F ? integrated() : field_stroke(metal::min(local, 1.0F - local) * pitch, width, band);
}

static inline auto grid_shade(const Grid_layer parameters, const float4 line, const float4 primary, const float4 alternate, const float2 point) -> float4 {
    const auto course = [&](const int row) {
        const int2 frequency = int2(parameters.squash_frequency, parameters.offset_frequency);
        const bool2 altered = frequency > 0 && row % metal::max(frequency, 1) == 0;
        const float span = parameters.brick_width * metal::select(1.0F, parameters.squash, altered.x);
        return float2(point.x / span + metal::select(0.0F, parameters.offset, altered.y), span);
    };
    const float down = point.y / parameters.row_height;
    const int course_index = int(metal::floor(down));
    const float2 layout = course(course_index);
    const float along = layout.x;
    const float span = layout.y;
    const float4 ink = premultiply(line);
    const float4 base = premultiply(primary);
    const float4 variation = premultiply(alternate) - base;
    const auto stroke = [&](const float distance) { return field_stroke(distance, parameters.mortar_size, parameters.band); };
    const auto shaded = [&](const float coverage, const float draw) { return metal::mix(metal::fma(variation, float4(draw), base), ink, coverage); };
    const uint seed = seeded(parameters.seed);
    const auto random = [&](const int2 index, const int side_index) { return unit_draws(int4(index, side_index, 0), seed).x * parameters.color_spread; };
    const auto polygon = [&] {
        constexpr float root = 1.7320508075688772F;
        const float2 at = point / parameters.row_height;
        const bool hexagonal = parameters.pattern == grid_pattern_code_hexagon;
        const float2 lattice = hexagonal ? float2(at.x * (2.0F / 3.0F), at.y / root - at.x / 3.0F) : float2(at.x - at.y / root, 2.0F * at.y / root);
        const float2 id = hexagonal ? hexagon_rounded(lattice) : metal::floor(lattice);
        const float2 fraction = lattice - id;
        const bool flip = !hexagonal && fraction.x + fraction.y > 1.0F;
        const float2 p = hexagonal ? float2(1.5F * fraction.x, root * (fraction.y + 0.5F * fraction.x)) : metal::select(fraction, 1.0F - fraction, bool2(flip));
        const float3 hex_axes = float3(p.y, 0.5F * root * p.x + 0.5F * p.y, 0.5F * root * p.x - 0.5F * p.y);
        const float3 hex_abs = metal::abs(hex_axes);
        const int2 hex_step = hex_abs.x >= metal::max(hex_abs.y, hex_abs.z) ? int2(0, hex_axes.x >= 0.0F ? 1 : -1)
                              : hex_abs.y >= hex_abs.z                      ? (hex_axes.y >= 0.0F ? int2(1, 0) : int2(-1, 0))
                                                                            : (hex_axes.z >= 0.0F ? int2(1, -1) : int2(-1, 1));
        const float diag = 1.0F - p.x - p.y;
        const int tri_sign = flip ? 1 : -1;
        const int2 tri_step = p.x <= metal::min(p.y, diag) ? int2(tri_sign, 0) : p.y <= diag ? int2(0, tri_sign) : int2(0);
        const float distance = (hexagonal ? 0.5F * root - metal::max3(hex_abs.x, hex_abs.y, hex_abs.z) : 0.5F * root * metal::min3(p.x, p.y, diag)) * parameters.row_height;
        const float own = random(int2(id), int(flip));
        const float neighbor = random(int2(id) + (hexagonal ? hex_step : tri_step), hexagonal ? 0 : int(!flip));
        return shaded(stroke(distance), metal::mix(neighbor, own, 1.0F - field_coverage(distance, parameters.band)));
    };
    const float across = grid_stroke(along, span, parameters.mortar_size, parameters.band);
    const float mortar = metal::fma(1.0F - across, grid_stroke(down, parameters.row_height, parameters.mortar_size, parameters.band), across);
    const auto tiles = [&](const auto draw) {
        const float height = metal::fract(down);
        const auto row = [&](const float x, const float pitch, const int y) {
            const int column = int(metal::floor(x));
            const float fraction = metal::fract(x);
            const float blend = field_coverage(metal::min(fraction, 1.0F - fraction) * pitch, parameters.band);
            return metal::mix(draw(int2(column, y)), draw(int2(column + (fraction <= 0.5F ? -1 : 1), y)), blend);
        };
        const float vertical = field_coverage(metal::min(height, 1.0F - height) * parameters.row_height, parameters.band);
        const float here = row(along, span, course_index);
        const int y = course_index + (height <= 0.5F ? -1 : 1);
        const auto [x, pitch] = course(y);
        return shaded(mortar, vertical > 0.0F ? metal::mix(here, row(x, pitch, y), vertical) : here);
    };
    switch (parameters.pattern) {
    case grid_pattern_code_lines:
        return ink * mortar;
    case grid_pattern_code_checker: {
        const auto periodic = [&] {
            const float2 widths = parameters.band / (2.0F * float2(span, parameters.row_height));
            const float x = wave_level(metal_wave_profile_code_square, 0.5F * along, widths.x);
            const float y = wave_level(metal_wave_profile_code_square, 0.5F * down, widths.y);
            return shaded(mortar, metal::mix(x, 1.0F - x, y));
        };
        return parameters.offset_frequency <= 0 && parameters.squash_frequency <= 0 ? periodic() : tiles([](const int2 index) { return float((index.x ^ index.y) & 1); });
    }
    case grid_pattern_code_brick:
        return tiles([&](const int2 index) { return random(index, 0); });
    case grid_pattern_code_dots:
        return ink * field_coverage(metal::length((metal::fract(float2(along, down)) - 0.5F) * float2(span, parameters.row_height)) - parameters.mortar_size, parameters.band);
    case grid_pattern_code_hexagon:
    case grid_pattern_code_triangle:
        return polygon();
    }
}
#endif
