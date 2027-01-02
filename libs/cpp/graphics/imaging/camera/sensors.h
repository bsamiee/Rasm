#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/random/hash.h"

#include "exposure.h"

#ifndef __METAL_VERSION__
#include <stddef.h>
#include <stdint.h>

#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_sensor_radius = 2 };

enum { imaging_sensor_constant_local_columns MEANING("True where the sensor draws its column means from this window") };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_sensor_role : uint32_t {
    imaging_sensor_role_scene MEANING("Linear light on the sensor, 0.18 where the exposure was metered. For a bolometer, kelvin in red"),
    imaging_sensor_role_infrared MEANING("Infrared light on the sensor, in red"),
    imaging_sensor_role_lamp MEANING("The part of the scene a flashing lamp lights, which alone flickers"),
    imaging_sensor_role_raw MEANING("Share of full scale each sensel reads, below 0 where noise falls under black"),
    imaging_sensor_role_developed MEANING("Linear light at the rows of the raw picture"),
    imaging_sensor_role_picture MEANING("The finished picture"),
    imaging_sensor_role_columns MEANING("Mean light of each column of the whole picture, which a CCD smears over it. One row of any width, so a small copy of the picture gives it for every window")
} imaging_sensor_role;

typedef enum __attribute__((enum_extensibility(closed))) imaging_sensor_filter : uint32_t {
    imaging_sensor_filter_bayer,
    imaging_sensor_filter_quad_bayer MEANING("Bayer with four sensels to each color, as in telephones"),
    imaging_sensor_filter_x_trans MEANING("Six by six, with every color in each row and column"),
    imaging_sensor_filter_layered MEANING("Every sensel records all three, as behind a prism or in three layers of silicon"),
    imaging_sensor_filter_none MEANING("Every sensel records alike, by the green response")
} imaging_sensor_filter;

typedef enum __attribute__((enum_extensibility(closed))) imaging_sensor_quantity : uint32_t {
    imaging_sensor_quantity_light,
    imaging_sensor_quantity_heat MEANING("Glow of the scene between 8 and 14 um, as a bolometer takes it. Efficiency is then the share of the well filled at 300 K")
} imaging_sensor_quantity;

typedef struct SUBJECT(tone) imaging_sensor {
    packed_float4 response PARAMETER(
        parameter_unit_one, -1.0F, 1.0F, "What red, green and blue sensels record of linear Rec.709 red, green and blue and of infrared, white being 1 for the most sensitive")[3];
    packed_float3 assumed_infrared PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Infrared light taken for a unit of red, green and blue where no picture states it");
    imaging_sensor_filter filter;
    imaging_sensor_quantity quantity;
    float pitch PARAMETER(parameter_unit_micrometer, 0x1p-126F, __FLT_MAX__, "Distance between sensels") USUAL(0.8F, 12.0F);
    float efficiency PARAMETER(parameter_unit_one, 0x1p-126F, 1.0F, "Electrons the most sensitive sensel frees for each visible photon that reaches the sensor, filter included") USUAL(0.05F, 0.4F);
    float well PARAMETER(parameter_unit_one, 0x1p-126F, __FLT_MAX__, "Electrons a sensel holds") USUAL(2000.0F, 1.0e+5F);
    float speed PARAMETER(parameter_unit_one, 0x1p-126F, __FLT_MAX__, "ISO speed at which a full well reaches full scale") USUAL(50.0F, 800.0F);
    float read PARAMETER(parameter_unit_one, 0.0F, 1.0e+7F, "Electrons by which a reading departs, from noise before the amplifier") USUAL(0.5F, 10.0F);
    float conversion PARAMETER(parameter_unit_one, 0.0F, 1.0e+7F, "Electrons by which it departs at that speed from noise after the amplifier, which a higher one hides") USUAL(0.0F, 30.0F);
    float bits PARAMETER(parameter_unit_one, 1.0F, 24.0F, "Bits of a reading") USUAL(8.0F, 16.0F);
    float excess PARAMETER(parameter_unit_one, 1.0F, 10.0F, "Factor on the variance of photons where each is multiplied before it is read, 2 for a multiplying register") USUAL(1.0F, 3.0F);
    float dark PARAMETER(parameter_unit_per_second, 0.0F, 1.0e+6F, "Electrons a sensel frees with no light at 293 K") USUAL(0.01F, 10.0F);
    float doubling PARAMETER(parameter_unit_kelvin_difference, 1.0F, 100.0F, "Warmth that doubles them") USUAL(5.0F, 10.0F);
    float warm PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of sensels that leak far more, which show as colored points in a long exposure") USUAL(0.0F, 0.001F);
    float leak PARAMETER(parameter_unit_per_second, 0.0F, 1.0e+6F, "Mean of the electrons those free at 293 K") USUAL(1.0F, 1000.0F);
    float unequal PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which sensels differ in what they make of light") USUAL(0.0F, 0.02F);
    float offset PARAMETER(parameter_unit_one, 0.0F, 1.0e+7F, "Electrons by which their readings of black differ, the same in every frame") USUAL(0.0F, 5.0F);
    float columns PARAMETER(parameter_unit_one, 0.0F, 1.0e+7F, "Electrons by which whole columns differ, the same in every frame") USUAL(0.0F, 2.0F);
    float rows PARAMETER(parameter_unit_one, 0.0F, 1.0e+7F, "Electrons by which whole rows depart, new in every frame") USUAL(0.0F, 2.0F);
    float eclipse PARAMETER(parameter_unit_one, 0.0F, 1.0e+9F, "Light over that of a full well past which a sensel reads dark, as the middle of the sun does, 0 for never") USUAL(0.0F, 1.0e+4F);
    float smear PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the mean light of its column every sensel gains as a CCD shifts its charge") USUAL(0.0F, 0.01F);
} imaging_sensor;

typedef struct SUBJECT(motion) imaging_sensor_flicker {
    packed_float3 depth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the red, green and blue light that rises and falls, as phosphors of each color fade at their own rate");
    float frequency PARAMETER(parameter_unit_hertz, 0.0F, 1.0e+6F, "Cycles of the light, twice the frequency of the mains for a lamp that hangs on it") USUAL(50.0F, 2000.0F);
    float duty PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a cycle a dimmed lamp or a flash is on, 0 for a smooth rise and fall") USUAL(0.0F, 1.0F);
    float start PARAMETER(parameter_unit_second, -1.0e+6F, 1.0e+6F, "Time from the start of a cycle to the pictured moment");
} imaging_sensor_flicker;

typedef struct SUBJECT(tone) imaging_sensor_development {
    float detail PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Share of what a sensel records beyond its neighbors that its two other colors take. 1 is sharp and leaves noise gray, 0 is soft and leaves it colored");
    float highlights PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light kept past the level at which the first color clips, which tints a clipped lamp");
    packed_float3 screen TINT("Color that shows a single response, white for a camera and green for the phosphor of an intensifier");
    packed_float2 span LANES("black", "white") PARAMETER(parameter_unit_kelvin, 0.0F, 1.0e+4F, "Temperatures shown as black and as white") USUAL(253.0F, 423.0F);
} imaging_sensor_development;

typedef struct SUBJECT(tone) imaging_sensor_capture {
    imaging_sensor sensor;
    imaging_sensor_flicker flicker;
    imaging_sensor_development development;
    imaging_exposure exposure;
    float height PARAMETER(parameter_unit_meter, 0x1p-126F, __FLT_MAX__, "Height of the whole picture on the sensor") USUAL(0.005F, 0.056F);
    float bias PARAMETER(parameter_unit_stop, -16.0F, 16.0F, "Light given over the metered") USUAL(-3.0F, 3.0F);
    float temperature PARAMETER(parameter_unit_kelvin, 77.0F, 400.0F, "Warmth of the sensor") USUAL(253.0F, 323.0F);
    uint32_t rows PARAMETER(
        parameter_unit_one, 0, 16384, "Rows of the whole raw picture, 0 for those of the sensor or of the picture, whichever are fewer. Fewer than the sensor holds are read together");
    shading_random_seed seed MEANING("The sensor by its seed, whose flaws stay, and the frame by its draw");
    shading_kernel_origin origin SUPPLIED("First pixel of the picture in the whole one, for a part of it");
    shading_kernel_origin whole SUPPLIED("Pixels of the whole picture, 0 where the picture is all of it");
    shading_color_gamut working SUPPLIED("Primaries of the picture");
} imaging_sensor_capture;

static_assert(sizeof(imaging_sensor) == 140U && alignof(imaging_sensor) == 4U);
static_assert(sizeof(imaging_sensor_flicker) == 24U && alignof(imaging_sensor_flicker) == 4U && sizeof(imaging_sensor_development) == 28U && alignof(imaging_sensor_development) == 4U);
static_assert(sizeof(imaging_sensor_capture) == 340U && alignof(imaging_sensor_capture) == 4U);
static_assert(__builtin_offsetof(imaging_sensor, assumed_infrared) == 48U && __builtin_offsetof(imaging_sensor, pitch) == 68U);
static_assert(__builtin_offsetof(imaging_sensor_capture, flicker) == 140U && __builtin_offsetof(imaging_sensor_capture, exposure) == 192U && __builtin_offsetof(imaging_sensor_capture, seed) == 240U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

[[gnu::nothrow]] size_t imaging_sensor_plan(const imaging_sensor_capture* _Nonnull capture, SCHEDULING_OUTPUT);

#ifdef __cplusplus
}
#endif
#endif
