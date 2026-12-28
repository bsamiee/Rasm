#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(motion) imaging_shutter {
    float seconds PARAMETER(parameter_unit_second, 0.0F, 1.0e+6F, "Time from the first light to the last") USUAL(1.25e-4F, 30.0F);
    float opening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that time the blades take to open, 0 for an electronic shutter");
    float closing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that time the blades take to close");
    float phase PARAMETER(parameter_unit_one, -1.0e+6F, 1.0e+6F, "Exposures from the pictured moment to the middle of the exposure, -0.5 to end on it") USUAL(-0.5F, 0.5F);
    packed_float2 readout LANES("across", "down") PARAMETER(parameter_unit_second, -60.0F, 60.0F, "Time from the first column and row to the last, 0 where all are read at once") USUAL(0.0F, 0.03F);
} imaging_shutter;

typedef struct SUBJECT(tone) imaging_exposure {
    imaging_shutter shutter;
    float sensitivity PARAMETER(parameter_unit_one, 0.0F, 1.0e+7F, "ISO speed of the sensor or the film") USUAL(50.0F, 25600.0F);
    float transmission PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light the glass passes, by which a T-stop differs from the f-number") USUAL(0.6F, 0.95F);
} imaging_exposure;

static_assert(sizeof(imaging_shutter) == 24U && alignof(imaging_shutter) == 4U && __builtin_offsetof(imaging_shutter, readout) == 16U);
static_assert(sizeof(imaging_exposure) == 32U && alignof(imaging_exposure) == 4U && __builtin_offsetof(imaging_exposure, sensitivity) == 24U);

// --- [PRESETS] -------------------------------------------------------------------------

PRESET imaging_shutter imaging_shutter_focal_plane = {.seconds = 0.004F, .readout = {0.0F, 0.0035F}};

PRESET imaging_shutter imaging_shutter_leaf = {.seconds = 0.004F, .opening = 0.25F, .closing = 0.25F};

PRESET imaging_shutter imaging_shutter_electronic = {.seconds = 0.004F, .readout = {0.0F, 0.064F}};

PRESET imaging_shutter imaging_shutter_cine = {.seconds = 1.0F / 48.0F, .opening = 0.1F, .closing = 0.1F};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [BLADES]

MEANING("Shares of the time the blades take to open and to close, and the share of the light they pass over all of it") static inline packed_float3 imaging_shutter_blades(
    const imaging_shutter shutter) {
    const float moving = shutter.opening + shutter.closing;
    const float held = moving > 1.0F ? 1.0F / moving : 1.0F;
    const packed_float3 blades = {held * shutter.opening, held * shutter.closing, 1.0F - 0.5F * held * moving};
    return blades;
}

static inline float imaging_shutter_open(const imaging_shutter shutter, const float passed) {
    const packed_float3 blades = imaging_shutter_blades(shutter);
    const float left = 1.0F - passed;
    const float opened = passed < blades.x ? passed / blades.x : 1.0F;
    const float closed = left < blades.y ? left / blades.y : 1.0F;
    return opened < closed ? opened : closed;
}

static inline float imaging_shutter_light(const imaging_shutter shutter) { return shutter.seconds * imaging_shutter_blades(shutter).z; }

// --- [MOMENTS]

static inline float imaging_shutter_delay(const imaging_shutter shutter, const packed_float2 place) {
    return shutter.seconds * (shutter.phase - 0.5F) + shutter.readout.x * (place.x - 0.5F) + shutter.readout.y * (place.y - 0.5F);
}

static inline float imaging_shutter_moment(const imaging_shutter shutter, const float light, const packed_float2 place) {
    const packed_float3 blades = imaging_shutter_blades(shutter);
    const float before = blades.z * light;
    const float after = blades.z - before;
    const float passed = before < 0.5F * blades.x ? __builtin_sqrtf(2.0F * blades.x * before) : after < 0.5F * blades.y ? 1.0F - __builtin_sqrtf(2.0F * blades.y * after) : before + 0.5F * blades.x;
    return imaging_shutter_delay(shutter, place) + shutter.seconds * passed;
}

static inline float imaging_shutter_share(const imaging_shutter shutter, const float moment, const packed_float2 place) {
    const packed_float3 blades = imaging_shutter_blades(shutter);
    const float since = moment - imaging_shutter_delay(shutter, place);
    const float passed = since <= 0.0F ? 0.0F : since < shutter.seconds ? since / shutter.seconds : 1.0F;
    const float left = 1.0F - passed;
    const float light = passed < blades.x ? 0.5F * passed * passed / blades.x : left < blades.y ? blades.z - 0.5F * left * left / blades.y : passed - 0.5F * blades.x;
    return light / blades.z;
}

MEANING("First and last second at which any pixel gathers the light between two shares of it, from the pictured moment") static inline packed_float2 imaging_shutter_span(
    const imaging_shutter shutter, const packed_float2 light) {
    const packed_float2 middle = {0.5F, 0.5F};
    const float across = 0.5F * (__builtin_fabsf(shutter.readout.x) + __builtin_fabsf(shutter.readout.y));
    const packed_float2 span = {imaging_shutter_moment(shutter, light.x, middle) - across, imaging_shutter_moment(shutter, light.y, middle) + across};
    return span;
}

static inline float imaging_shutter_reach(const imaging_shutter shutter) {
    const packed_float2 whole = {0.0F, 1.0F};
    const packed_float2 span = imaging_shutter_span(shutter, whole);
    return -span.x > span.y ? -span.x : span.y;
}
