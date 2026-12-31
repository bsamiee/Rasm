#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"

#ifndef __METAL_VERSION__
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_echo_most_pictures = 62 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(open))) imaging_echo_role : uint32_t {
    imaging_echo_role_shown,
    imaging_echo_role_returned MEANING("The stream keeps the result at the chosen size and precision for its next turn"),
    imaging_echo_role_picture MEANING("The present picture in premultiplied linear light. In a stack the pictures before it take the roles after this one, newest first, one spacing apart")
} imaging_echo_role;

typedef enum __attribute__((enum_extensibility(closed))) imaging_echo_blend : uint32_t {
    imaging_echo_blend_lightest,
    imaging_echo_blend_darkest,
    imaging_echo_blend_sum MEANING("Adds light past white"),
    imaging_echo_blend_nearest MEANING("The most recent copy covers the others, and the present picture shows through them")
} imaging_echo_blend;

typedef enum __attribute__((enum_extensibility(closed))) imaging_echo_key : uint32_t {
    imaging_echo_key_all,
    imaging_echo_key_light,
    imaging_echo_key_hue MEANING("Hue in turns, red at one sixth. An interval that crosses zero wraps around"),
    imaging_echo_key_color MEANING("Distance from the chosen color in linear RGB")
} imaging_echo_key;

typedef enum __attribute__((enum_extensibility(closed))) imaging_echo_format : uint32_t {
    imaging_echo_format_byte MEANING("Eight bits per channel along the sRGB curve, clipped to black and white"),
    imaging_echo_format_half_float MEANING("Sixteen bits per channel, with light past white"),
    imaging_echo_format_float32 MEANING("Thirty-two bits per channel")
} imaging_echo_format;

typedef struct SUBJECT(motion) imaging_echo {
    uint32_t count PARAMETER(
        parameter_unit_one, 1, imaging_echo_most_pictures, "Pictures in a stack, including the present. 1 leaves the picture alone. Feedback takes one earlier result on each turn") USUAL(1, 12);
    float spacing PARAMETER(parameter_unit_second, 0.0F, 3600.0F, "Time between copies of the source. At the start of a shot the first picture stands for any earlier one") USUAL(0.0F, 1.0F);
    float decay PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share left at each copy or turn, multiplied again at the next");
    packed_float2 shift PARAMETER(parameter_unit_short_side, -16.0F, 16.0F, "Step to the right and down after turning and scaling") LANES("right", "down") USUAL(-0.25F, 0.25F);
    packed_float2 center PARAMETER(parameter_unit_one, -16.0F, 16.0F, "Center of the turn and scale in shares of width and height") LANES("across", "down") USUAL(0.0F, 1.0F);
    float rotation PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Clockwise turn at each step") USUAL(-0.5F, 0.5F);
    float scale PARAMETER(parameter_unit_one, 0.5F, 2.0F, "Size at each step as a share of the one before") USUAL(0.9F, 1.1F);
    imaging_echo_blend blend;
    imaging_echo_key key MEANING("What lets an earlier picture through");
    packed_float3 color TINT("Color the key measures from, in the linear primaries of the picture");
    float low PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Least light, hue or distance the key keeps") USUAL(0.0F, 1.0F);
    float high PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Greatest light, hue or distance the key keeps") USUAL(0.0F, 1.0F);
    float softness PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Half the width of each edge of the key") USUAL(0.0F, 0.1F);
    uint32_t outside PARAMETER(parameter_unit_one, 0, 1, "Keep what lies outside the key");
    uint32_t delay PARAMETER(parameter_unit_one, 0, 60, "Frames back to take the finished picture from. 0 takes copies of the source instead");
    uint32_t halvings PARAMETER(parameter_unit_one, 0, 6, "Times to halve each side of a picture the stream keeps. The present picture stays at full size");
    imaging_echo_format format;
    uint32_t memory PARAMETER(parameter_unit_one, 1, 1048576, "MiB for feedback texels, including the next picture of each pair") USUAL(64, 8192);
    packed_float3 light SUPPLIED("Shares of red, green and blue in luminance");
    uint32_t frame SUPPLIED("Frame number since the start of this stream. Start a new stream at a cut or a change in delay, size or format");
} imaging_echo;

static_assert(sizeof(imaging_echo) == 104U && alignof(imaging_echo) == 4U && __builtin_offsetof(imaging_echo, delay) == 72U);

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Lays distinct moments over the present, or feeds back a keyed result from a stream. A delay refusal gives the longest delay that fits in memory") size_t imaging_echo_plan(
    const imaging_echo* _Nonnull echo, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif
