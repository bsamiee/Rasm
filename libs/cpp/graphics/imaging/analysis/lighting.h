#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/imaging/color/measures.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/light/rigs.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/primitives.h"

#ifndef __METAL_VERSION__
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_light_longest_side = 128, imaging_light_facing_side = 16 };

CONSTANT float imaging_light_slope_side = 96.0F;

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(light) imaging_lighting {
    imaging_light_weights light;
    packed_float3x3 to_xyz MEANING("Columns are the primaries of the picture as XYZ, by which the warmth of the light is found");
    shading_camera_view view MEANING("Camera the picture was taken with, for normals or a depth in the world. Left at 0, normals already count right, up and toward the viewer");
    float likeness PARAMETER(parameter_unit_one, 0.001F, 1.0F, "Difference of hue and chroma over lightness at which two places stop counting as one substance") USUAL(0.03F, 0.12F);
    float height PARAMETER(parameter_unit_radian, 0.0F, 1.5707964F, "Angle of the light toward the viewer, assumed where only the picture is given, as that does not tell it") USUAL(0.35F, 1.05F);
    float elapsed MEANING("Seconds since the last frame of the clip, 0 to begin again, as after a cut");
    float settling PARAMETER(parameter_unit_second, 0.0F, 60.0F, "Time in which a reading covers 63% of a change, 0 for a picture by itself") USUAL(0.2F, 2.0F);
    shading_sample_region region MEANING("Pixels of the scene that are read, all 0 for the whole. Each picture still covers the whole scene");
} imaging_lighting;

static_assert(sizeof(imaging_lighting) == 240U && alignof(imaging_lighting) == 4U);

#ifndef __METAL_VERSION__

typedef enum __attribute__((enum_extensibility(closed))) imaging_light_role : uint32_t {
    imaging_light_role_scene MEANING("Linear light, premultiplied by its coverage"),
    imaging_light_role_subject MEANING("Share of each pixel that belongs to the subject, in red. Only the subject is read then, and its outline stands in for its shape"),
    imaging_light_role_normals MEANING("Unit vectors of the surfaces"),
    imaging_light_role_depth MEANING("Distance of each pixel, in the coding of the view"),
    imaging_light_role_present
    MEANING("Light on the scene as a share of the full light, where the caller knows it, as from a render or a lamp taken out of the scene. The way the light comes is read from it then. Leave it out "
            "where the only source is imaging_present_light, whose estimate flattens the shading the way is read from"),
    imaging_light_role_readings MEANING("Table for imaging_light_read, 7 texels wide and a row for each imaging_light_row"),
    imaging_light_role_facings
    MEANING("Light on surfaces that face each way: a ball lit as the scene is, 16 texels a side. A facing right by x, up by y and toward the viewer by z lies at (x, y) / (1 + z) from the middle, "
            "the edge being 1. It takes a subject, normals or a depth")
} imaging_light_role;

typedef enum __attribute__((enum_extensibility(closed))) imaging_light_row : uint32_t {
    imaging_light_row_whole MEANING("Color of all of it"),
    imaging_light_row_key MEANING("Color of its brightest 15 percent"),
    imaging_light_row_fill MEANING("Color from its 35th to its 60th percent"),
    imaging_light_row_ambient MEANING("Color of its darkest 15 percent"),
    imaging_light_row_span MEANING("Color from its 5th to its 95th percent, whose ends say how far the light ranges"),
    imaging_light_row_middle MEANING("Color of all of it, half of the weight left to what lies outside the middle half across and down"),
    imaging_light_row_middle_key MEANING("Color of the brightest 15 percent, weighed the same way"),
    imaging_light_row_stops MEANING("Light in stops"),
    imaging_light_row_present MEANING("Light the way is read from, each pixel alike"),
    imaging_light_row_place MEANING("The same, each pixel weighed by its light, for the place of the light"),
    imaging_light_row_slopes MEANING("Rise of light in stops to the right and up within one substance, then its steepness, over a 96th of the longer side"),
    imaging_light_row_count
} imaging_light_row;

typedef enum __attribute__((enum_extensibility(closed))) imaging_light_style : uint32_t {
    imaging_light_style_low_key MEANING("Dark, or with deep shadow against the light"),
    imaging_light_style_middle_key,
    imaging_light_style_high_key MEANING("Bright, with shadows filled to within two stops")
} imaging_light_style;

typedef struct imaging_light {
    packed_float3 direction MEANING("Unit vector toward the light: right, up and toward the viewer. Below 0 the last one is a light from behind");
    float turn_spread MEANING("Angle around the picture within which the light lay in two of three scenes the estimate was measured on, pi where nothing tells");
    float height_spread MEANING("The same angle toward or away from the viewer");
    float angular_radius MEANING("Half the angle the light fills");
    float size_spread MEANING("Angle within which that half angle lay in two of three scenes, half pi where only the picture is given, as nothing in it tells the size");
    packed_float3 lamp MEANING("What a surface of the scene that faces the light shows of it. Times pi and over its albedo, the light that falls there");
    packed_float3 surround MEANING("What every surface shows of the light from everywhere else");
    packed_float3 key MEANING("Mean color of the brightest 15 percent");
    packed_float3 fill MEANING("Mean color from the 35th to the 60th percent");
    packed_float3 ambient MEANING("Mean color of the darkest 15 percent");
    packed_float3 rim MEANING("Mean color of the brightest part outside the middle, 0 where there is none");
    float temperature MEANING("Correlated color temperature of the key in kelvin, held within 1000 and 15000, 0 where the key is no color of a glowing body");
    float tint MEANING("Distance of the key in uv from the colors of glowing bodies, above 0 toward green and below 0 toward magenta");
    float color_gap MEANING("Distance in u'v' between the key and the mean of all, which are the two answers for the color of the light. Paint decides it where they lie apart");
    float ratio MEANING("Stops from fill to key");
    float range MEANING("Stops from the 5th to the 95th percent");
    float exposure MEANING("Stops that bring the mean to middle gray");
    float mean MEANING("Mean light");
    float split MEANING("Difference of light between the two sides, over their sum");
    float backlight MEANING("Stops by which what surrounds the middle outshines it");
    float steepest MEANING("Steepest change of light within one substance, in stops over a 96th of the longer side");
    imaging_light_style style;
    uint32_t found MEANING("1 where the picture held anything to read");
} imaging_light;

typedef struct imaging_light_accent {
    packed_float2 place MEANING("Where the color lies in the picture, from its left and upper edges to 1 at the right and lower. 0.5 twice where nothing tells");
    packed_float3 color;
} imaging_light_accent;

static_assert(sizeof(imaging_light) == 148U && alignof(imaging_light) == 4U && sizeof(imaging_light_accent) == 20U);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline shading_light imaging_light_lamp(const imaging_light light, const shading_camera_pose camera, const float albedo) {
    const packed_float3 way = light.direction;
    const packed_float4 right = camera.view_to_world.rows[0];
    const packed_float4 above = camera.view_to_world.rows[1];
    const packed_float4 behind = camera.view_to_world.rows[2];
    const float returned = albedo / 3.14159265F;
    const packed_float3 toward = {right.x * way.x + above.x * way.y + behind.x * way.z, right.y * way.x + above.y * way.y + behind.y * way.z, right.z * way.x + above.z * way.y + behind.z * way.z};
    const packed_float3 irradiance = {light.lamp.x / returned, light.lamp.y / returned, light.lamp.z / returned};
    return shading_light_facing(shading_light_shape_distant, toward, light.angular_radius, irradiance);
}

#ifdef __cplusplus
extern "C" {
#endif

[[gnu::nothrow]] MEANING("Passes that read where the light of a picture comes from, from the picture alone or with a subject, normals or a depth. imaging_light_read turns the readings into the "
                         "answer") RECORD(imaging_light_role) size_t
    imaging_lighting_plan(const imaging_lighting* _Nonnull lighting, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Light the readings speak of. Facings are null where none were asked for") void imaging_light_read(
    const imaging_lighting* _Nonnull lighting, const float* _Nonnull readings, const float* _Nullable facings, imaging_light* _Nonnull light);

[[gnu::nothrow]]
MEANING("The rig with its lamps where the lights of a picture stood, in their colors and as bright beside each other. The rig says what no picture tells: which roles have a lamp, how wide "
        "each is and how far away. Its key, fill and rim follow, the sun of a clear day as its key where no lamp is one, and one from above stays. Then comes a lamp for each accent, up to most, 3 "
        "as a rule. Colors are linear Rec.709. What a day is exposed for is written as its illuminance. Lamps take room for most and cards for all of the rig, which turn with the key. Either is null "
        "for no room, and neither lies on the inputs. The rig returned borrows both, with as many lamps as were written") shading_light_rig
imaging_rig_follow(const shading_light_rig* _Nonnull rig,
    const shading_light_daylight* _Nonnull daylight,
    const imaging_light* _Nonnull light,
    const imaging_light_accent* _Nullable accents,
    size_t accent_count,
    uint32_t most,
    shading_light_rig_lamp* _Nullable lamps,
    shading_light_rig_card* _Nullable cards);

#ifdef __cplusplus
}
#endif
#endif
