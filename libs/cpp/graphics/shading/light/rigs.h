#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/primitives.h"

#include "sources.h"

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { shading_light_daylight_heights = 9, shading_light_daylight_depths = 6, shading_light_most_dapples = 256, shading_light_rig_added_lamps = 3, shading_light_rig_set_areas = 8 };

CONSTANT float shading_light_matte = 1.2337006F;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [LAMPS]

typedef struct MEANING("Color a lamp takes from the gel before it") SUBJECT(color) shading_light_gel {
    packed_float3 color TINT("Light it lets through. It changes the color of a lamp and not how bright it is");
} shading_light_gel;

ROWS(shading_light_gel);

typedef enum __attribute__((enum_extensibility(closed))) shading_light_rig_role : uint32_t {
    shading_light_rig_role_key MEANING("Main light on the subject"),
    shading_light_rig_role_fill MEANING("Light into the shadows the key leaves"),
    shading_light_rig_role_rim MEANING("Light from behind, along the edge of the subject"),
    shading_light_rig_role_top MEANING("Light from above"),
    shading_light_rig_role_accent MEANING("Light in a further color")
} shading_light_rig_role;

typedef struct MEANING("A lamp by the angles at which it stands around a subject") SUBJECT(light) shading_light_rig_lamp {
    shading_light_rig_role role;
    shading_light_shape shape MEANING("Softbox that faces the subject, ball that shines every way, tube, or a light so far away that it comes from one direction");
    float azimuth PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "From the camera toward its right") USUAL(-3.1415927F, 3.1415927F);
    float elevation PARAMETER(parameter_unit_radian, -1.5707964F, 1.5707964F, "Above the level of the subject");
    float distance PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "From the middle of the subject, in radii of the subject. 0 for the distance of the rig") USUAL(0.0F, 5.0F);
    float size PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Angle its width covers, seen from the subject") USUAL(0.0F, 1.2217305F);
    float aspect PARAMETER(parameter_unit_one, 0.01F, 100.0F, "Its width over its height") USUAL(0.25F, 4.0F);
    float edge PARAMETER(parameter_unit_one, 0.01F, 100.0F, "Light at the rim of a softbox over that in its middle") USUAL(0.25F, 1.0F);
    float fade PARAMETER(parameter_unit_one, 0.01F, 100.0F, "Light at the upper end of the longer side of a softbox, or at its own right, over that at the other end") USUAL(0.25F, 4.0F);
    float focus PARAMETER(parameter_unit_one,
        -1.0F,
        1024.0F,
        "Power of the cosine by which its light falls off its axis, 0 for the even light of a softbox. Below 0 its glow in a picture wraps farther than its size tells") USUAL(0.0F, 4.0F);
    float beam PARAMETER(parameter_unit_radian, 0.0174533F, 6.2831853F, "Whole angle of the cone its light stays within, a whole turn for no cone") USUAL(0.1745329F, 3.1415927F);
    float blend PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the cone over which its light fades out");
    float stops PARAMETER(parameter_unit_stop, -INFINITY, 32.0F, "Light on a card that faces it, over the illuminance of the rig") USUAL(-6.0F, 2.0F);
    float temperature PARAMETER(parameter_unit_kelvin, 0.0F, 40000.0F, "Glowing body whose color its light has, 0 for white") USUAL(2000.0F, 10000.0F);
    shading_light_gel gel MEANING("Gel before it");
} shading_light_rig_lamp;

ROWS(shading_light_rig_lamp);

typedef struct MEANING("A card that faces the subject, black to hold light back and lighter to return it") SUBJECT(light) shading_light_rig_card {
    float azimuth PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "From the camera toward its right") USUAL(-3.1415927F, 3.1415927F);
    float elevation PARAMETER(parameter_unit_radian, -1.5707964F, 1.5707964F, "Above the level of the subject");
    float size PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Angle its width covers, seen from the subject") USUAL(0.0F, 1.2217305F);
    float aspect PARAMETER(parameter_unit_one, 0.01F, 100.0F, "Its width over its height") USUAL(0.25F, 4.0F);
    float distance PARAMETER(parameter_unit_one, 1.0F, 1000.0F, "From the middle of the subject, in radii of the subject") USUAL(1.0F, 4.0F);
    packed_float3 color COLOR("Light it returns");
} shading_light_rig_card;

ROWS(shading_light_rig_card);

static_assert(sizeof(shading_light_gel) == 12U && sizeof(shading_light_rig_lamp) == 68U && sizeof(shading_light_rig_card) == 32U);

// --- [SKIES]

typedef enum __attribute__((enum_extensibility(closed))) shading_light_sky_kind : uint32_t {
    shading_light_sky_kind_overcast MEANING("Light from every side, graded from the horizon up"),
    shading_light_sky_kind_clear MEANING("Sky of a clear day, with its sun")
} shading_light_sky_kind;

typedef struct MEANING("Light from every side, and the sun of a clear day") SUBJECT(light) shading_light_sky {
    shading_light_sky_kind kind;
    float level PARAMETER(parameter_unit_one, 0.0F, 1024.0F, "Light on a level card over the illuminance of the rig, or over what a clear day gives. 0 for no sky") USUAL(0.0F, 1.0F);
    float horizon PARAMETER(parameter_unit_one,
        0.01F,
        100.0F,
        "Light at the horizon over that overhead, 0.49 under an overcast sky and 1 for even light. At a height g it is h + (1 - h) exp(0.54 (1 - 1 / sin g)). A clear sky has its own")
        USUAL(0.25F, 4.0F);
    float ground PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light on level ground that comes back from below");
    float azimuth PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "The sun of a clear day from the camera toward its right") USUAL(-3.1415927F, 3.1415927F);
    float elevation PARAMETER(parameter_unit_radian, -1.5707964F, 1.5707964F, "That sun above the horizon. A low one is dimmer and redder, and one below it leaves dusk")
        USUAL(-0.1047198F, 1.5707964F);
    float haze PARAMETER(parameter_unit_one, 0.0F, 1.5F, "Optical depth of the dust and mist straight up, 0.084 on a clear day. It takes light from the sun and gives most of it to the sky")
        USUAL(0.02F, 0.5F);
    float altitude PARAMETER(parameter_unit_meter, -430.0F, 9000.0F, "Height above the sea. Thinner air takes less from the sun and gives less to the sky") USUAL(0.0F, 3000.0F);
    float sun PARAMETER(parameter_unit_one, 0.0F, 1024.0F, "Share of the light of that sun that arrives, 0 behind a cloud or a roof") USUAL(0.0F, 1.0F);
    float temperature PARAMETER(parameter_unit_kelvin, 0.0F, 40000.0F, "Glowing body whose color the sky takes, 0 for white") USUAL(2000.0F, 20000.0F);
    shading_light_gel gel MEANING("Color of its light");
} shading_light_sky;

typedef struct MEANING("Light of the sun and the sky by the height of the sun and the depth of the air. Every sky of an elevation follows the last, each at the same depths. Between two the "
                       "logarithms of the light change evenly, and past the last they stay")
SUBJECT(light) shading_light_daylight {
    float clear PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Optical depth of the air over the sea without any haze. The depth to read a day at is this, its haze and what its altitude takes away");
    float thinning PARAMETER(parameter_unit_per_meter, 0.0F, 0.001F, "Optical depth each meter of altitude takes away");
    float elevations PARAMETER(parameter_unit_radian, 0.0F, 1.5707964F, "Heights of the sun, from the horizon up")[shading_light_daylight_heights];
    float depths PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Optical depths of all the air straight up at 0.555 um, its haze included")[shading_light_daylight_depths];
    packed_float3 sun PARAMETER(
        parameter_unit_lux, 0.0F, 200000.0F, "Light on a card that faces the sun, whose luminance is the lux, linear Rec.709")[shading_light_daylight_heights * shading_light_daylight_depths];
    packed_float3 sky PARAMETER(parameter_unit_lux, 0.0F, 200000.0F, "Light of the sky alone on a level card")[shading_light_daylight_heights * shading_light_daylight_depths];
} shading_light_daylight;

typedef struct shading_light_day {
    packed_float3 sun MEANING("Light on a card that faces the sun, whose luminance is the lux, linear Rec.709");
    packed_float3 sky MEANING("Light of the sky alone on a level card");
} shading_light_day;

static_assert(sizeof(shading_light_sky) == 52U && sizeof(shading_light_daylight) == 68U + sizeof(packed_float3) * 2U * shading_light_daylight_heights * shading_light_daylight_depths
              && sizeof(shading_light_day) == 24U);

// --- [PICTURES]

typedef struct MEANING("Glow that rises toward the edges of a picture, from a lamp behind the subject") SUBJECT(light) shading_light_rim {
    float amount PARAMETER(parameter_unit_one, 0.0F, 65536.0F, "Light it reaches one half height outside its radius") USUAL(0.0F, 1.2F);
    float radius PARAMETER(parameter_unit_one, 0.0F, 1.5F, "Distance from the middle at which it starts, 1 at the nearest edge");
    float falloff PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Power by which it rises from there") USUAL(0.5F, 4.0F);
    shading_light_gel gel;
} shading_light_rim;

typedef struct MEANING("Shadows of the slats of a blind") SUBJECT(light) shading_light_blinds {
    float slats PARAMETER(parameter_unit_one, 0.0F, 1024.0F, "Slats over the height of the frame, 0 for no blind") USUAL(0.0F, 12.0F);
    float shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light left behind a slat");
} shading_light_blinds;

ROWS(shading_light_blinds);

typedef struct MEANING("Spots of light through leaves or off water, in the color of the sky") SUBJECT(light) shading_light_dapples {
    uint32_t count PARAMETER(parameter_unit_one, 0, shading_light_most_dapples, "Spots over the frame") USUAL(0, 32);
    uint32_t seed SEED("Draw of the places, sharpness and light of the spots");
    float sharpness PARAMETER(parameter_unit_one, 0.0F, 1024.0F, "How fast the widest spot falls away") USUAL(2.0F, 32.0F);
    float sharpness_spread PARAMETER(parameter_unit_one, 0.0F, 1024.0F, "What the smallest spot has over that") USUAL(0.0F, 32.0F);
    float intensity PARAMETER(parameter_unit_one, 0.0F, 65536.0F, "Light of the faintest spot") USUAL(0.0F, 1.0F);
    float intensity_spread PARAMETER(parameter_unit_one, 0.0F, 65536.0F, "What the brightest spot has over that") USUAL(0.0F, 1.0F);
} shading_light_dapples;

ROWS(shading_light_dapples);

static_assert(sizeof(shading_light_rim) == 24U && sizeof(shading_light_blinds) == 8U && sizeof(shading_light_dapples) == 24U);

// --- [RIGS]

typedef struct MEANING("Lamps, cards and a sky around a subject of any size. What it leaves out gives no light") SUBJECT(light) shading_light_rig {
    float illuminance PARAMETER(parameter_unit_lux,
        0.0F,
        1000000.0F,
        "Light on a card that faces a lamp of 0 stops. Exposed for it, a white card there shows as 1. 0 exposes a clear day for a card that faces its sun, or for a level one where the sky gives more "
        "light than a low sun") USUAL(500.0F, 100000.0F);
    float distance PARAMETER(parameter_unit_one, 1.0F, 1000.0F, "From the middle of the subject to its lamps, in radii of the subject") USUAL(2.0F, 4.0F);
    uint32_t mirrored PARAMETER(parameter_unit_one, 0, 1, "1 to stand the sun and every lamp and card on the other side of the subject");
    shading_light_sky sky MEANING("Light beside the lamps");
    shading_light_studio room MEANING("What a subject mirrors where the rig has no sky. Left out, it stands in the dark");
    shading_light_rig_lamp_rows lamps;
    shading_light_rig_card_rows cards;
    packed_float2 gradient PARAMETER(
        parameter_unit_one, -65536.0F, 65536.0F, "Light in the color of the sky a picture gains from the left edge to the right and from the lower to the upper. A scene has a wide lamp on that side")
        LANES("across", "up") USUAL(-1.0F, 1.0F);
    shading_light_rim rim MEANING("Glow at the edges of a picture. A scene has a lamp from behind");
    float vignette PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light a picture loses at its edges");
    shading_light_blinds blinds MEANING("Shadows over a picture");
    shading_light_dapples dapples MEANING("Spots of light over a picture");
    packed_float3 tint TINT("Multiplies every color of a photograph the rig follows, all 0 for none");
    float keeps_color PARAMETER(parameter_unit_one, -1.0F, 1.0F, "How far its gels stay white beside the colors of a photograph it follows. Below 0 they go past them");
    float keeps_fill PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far its fill stays at its own stops under the key, whatever the contrast of a photograph it follows");
} shading_light_rig;

typedef struct shading_light_rig_exposure {
    float illuminance MEANING("Lux on a white card that shows as 1");
    shading_light_day day MEANING("Light of a clear day over that, 0 without one");
} shading_light_rig_exposure;

typedef struct shading_light_rig_placed {
    shading_light_studio surroundings MEANING("Sky and ground, or the room, with up as z of the scene");
    float illuminance MEANING("Lux on a white card that shows as 1");
    uint32_t lamps MEANING("Lamps written");
    uint32_t cards MEANING("Cards written");
} shading_light_rig_placed;

static_assert(sizeof(shading_light_rig) == 248U && alignof(shading_light_rig) == 8U && __builtin_offsetof(shading_light_rig, lamps) == 128U && __builtin_offsetof(shading_light_rig, tint) == 228U);

// --- [DRAWS]

typedef struct MEANING("Part of a picture a lamp falls in") SUBJECT(light) shading_light_rig_area {
    packed_float2 across PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Its reach from left to right, the edges being -1 and 1") LANES("least", "most") USUAL(-1.0F, 1.0F);
    packed_float2 up PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Its reach from below upward") LANES("least", "most") USUAL(-1.0F, 1.0F);
    shading_light_gel_rows gels MEANING("Gels, one as likely as another");
} shading_light_rig_area;

ROWS(shading_light_rig_area);

typedef struct MEANING("Areas that hold a lamp in one rig") SUBJECT(light) shading_light_rig_set {
    float share SHARE("Chance of this set against the others");
    uint32_t areas PARAMETER(parameter_unit_one, 0, 1024, "Places in the list of areas, counted from 1, 0 for none. An area named twice holds two lamps")[shading_light_rig_set_areas];
} shading_light_rig_set;

ROWS(shading_light_rig_set);

typedef struct MEANING("Ranges a seed draws a rig from. Its light counts before its gel, which dims it by what the gel holds back") SUBJECT(light) shading_light_rig_distribution {
    shading_light_rig_area_rows areas;
    shading_light_rig_set_rows sets;
    shading_light_gel_rows tints MEANING("Colors of the sky, one as likely as another");
    shading_light_blinds_rows blinds MEANING("Blinds, one as likely as another");
    shading_light_dapples_rows dapples MEANING("Dapples, one as likely as another");
    packed_float2 sharpness PARAMETER(parameter_unit_one, 0.0F, 1024.0F, "Sharpness of the glow of a lamp") LANES("least", "most") USUAL(0.5F, 4.0F);
    packed_float2 intensity PARAMETER(parameter_unit_one, 0.0F, 65536.0F, "Light of a lamp") LANES("least", "most") USUAL(0.0F, 1.5F);
    packed_float2 level PARAMETER(parameter_unit_one, 0.0F, 65536.0F, "Light of an even sky") LANES("least", "most") USUAL(0.0F, 0.7F);
    packed_float2 gradient PARAMETER(parameter_unit_one, -65536.0F, 65536.0F, "Slope across and up, each drawn alone") LANES("least", "most") USUAL(-1.0F, 1.0F);
    packed_float2 rim PARAMETER(parameter_unit_one, 0.0F, 65536.0F, "Light of the rim") LANES("least", "most") USUAL(0.0F, 1.2F);
    packed_float2 vignette PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light lost at the edges") LANES("least", "most");
    float rim_chance PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of rigs with a rim");
    float vignette_chance PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of rigs with a vignette");
    float blinds_chance PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of rigs with blinds");
    float dapples_chance PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of rigs with dapples");
} shading_light_rig_distribution;

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin
#pragma clang unsafe_buffer_usage begin

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DAYS]

static inline float shading_light_daylight_place(const float* COUNTED_BY(count) places __attribute__((noescape)), const uint32_t count, const float at) {
    float place = 0.0F;
    for (uint32_t index = 1U; index < count; ++index) {
        const float start = places[index - 1U];
        const float end = places[index];
        place += at <= start ? 0.0F : at >= end ? 1.0F : (at - start) / (end - start);
    }
    return place;
}

static inline packed_float3 shading_light_daylight_color(
    const packed_float3* COUNTED_BY(shading_light_daylight_heights* shading_light_daylight_depths) colors __attribute__((noescape)), const float height, const float depth, const float fall) {
    const float level = __builtin_fminf(__builtin_fmaxf(height, 0.0F), shading_light_daylight_heights - 1);
    const float haze = __builtin_fminf(__builtin_fmaxf(depth, 0.0F), shading_light_daylight_depths - 1);
    const uint32_t low = STATIC_CAST(uint32_t, __builtin_fminf(level, shading_light_daylight_heights - 2));
    const uint32_t thin = STATIC_CAST(uint32_t, __builtin_fminf(haze, shading_light_daylight_depths - 2));
    packed_float3 sum = {-fall, -fall, -fall};
    for (uint32_t corner = 0U; corner < 4U; ++corner) {
        const uint32_t row = low + corner / 2U;
        const uint32_t column = thin + corner % 2U;
        const float share = (1.0F - __builtin_fabsf(level - STATIC_CAST(float, row))) * (1.0F - __builtin_fabsf(haze - STATIC_CAST(float, column)));
        const packed_float3 white = {1.0F, 1.0F, 1.0F};
        const packed_float3 color = share > 0.0F ? colors[row * shading_light_daylight_depths + column] : white;
        sum.x += share * __builtin_logf(color.x);
        sum.y += share * __builtin_logf(color.y);
        sum.z += share * __builtin_logf(color.z);
    }
    const packed_float3 light = {__builtin_expf(sum.x), __builtin_expf(sum.y), __builtin_expf(sum.z)};
    return light;
}

MEANING("Light of a clear day by the elevation of its sun, its haze and altitude. Below the horizon the sky falls to dusk, within 0.3 stops of an almanac down to 6 "
        "degrees") static inline shading_light_day
shading_light_daylight_read(const shading_light_daylight* days, const float elevation, const float haze, const float altitude) {
    const float* const elevations = &days->elevations[0];
    const float* const depths = &days->depths[0];
    const packed_float3* const suns = &days->sun[0];
    const packed_float3* const skies = &days->sky[0];
    const float height = shading_light_daylight_place(elevations, shading_light_daylight_heights, elevation);
    const float depth = shading_light_daylight_place(depths, shading_light_daylight_depths, days->clear + haze - days->thinning * altitude);
    const float dusk = elevation < 0.0F ? 0.6F * __builtin_powf(-57.29578F * elevation, 1.2F) : 0.0F;
    const shading_light_day day = {shading_light_daylight_color(suns, height, depth, 0.0F), shading_light_daylight_color(skies, height, depth, dusk)};
    return day;
}

// --- [LAMPS]

MEANING("Gel no brighter than white that lets a light through, white for none") static inline shading_light_gel shading_light_gel_of(const packed_float3 light) {
    const float most = __builtin_fmaxf(__builtin_fmaxf(light.x, light.y), light.z);
    const float share = most > 0.0F ? 1.0F / most : 0.0F;
    const float none = most > 0.0F ? 0.0F : 1.0F;
    const shading_light_gel gel = {{share * light.x + none, share * light.y + none, share * light.z + none}};
    return gel;
}

MEANING("Lamp whose glow in a picture has this middle, sharpness and light, linear Rec.709. A middle is 0 where a surface faces the camera, 1 at an edge and 2 straight "
        "behind") static inline shading_light_rig_lamp
shading_light_lamp_of(const packed_float2 center, const float sharpness, const packed_float3 light) {
    const float half_turn = 0.5F * math_tau;
    const float least = 0.0092502F;
    const float widest = 1.2217305F;
    const float length = __builtin_sqrtf(center.x * center.x + center.y * center.y);
    const float turn = 0.5F * half_turn * __builtin_fminf(length, 2.0F);
    const float side = length > 0.0F ? __builtin_sinf(turn) / length : 0.0F;
    const float spread = sharpness > 0.0F ? 2.0F / sharpness - 2.0F / shading_light_matte : 1.0F;
    const float size = __builtin_fminf(__builtin_fmaxf(spread > 0.0F ? half_turn * __builtin_sqrtf(spread) : 0.0F, least), widest);
    const shading_light_rig_lamp lamp = {
        .role = shading_light_rig_role_accent,
        .shape = shading_light_shape_ellipse,
        .azimuth = __builtin_atan2f(side * center.x, __builtin_cosf(turn)),
        .elevation = __builtin_asinf(__builtin_fminf(__builtin_fmaxf(side * center.y, -1.0F), 1.0F)),
        .size = size,
        .aspect = 1.0F,
        .edge = 1.0F,
        .fade = 1.0F,
        .focus = sharpness / shading_light_matte - 1.0F / (1.0F + 0.5F * shading_light_matte * size * size / (half_turn * half_turn)),
        .beam = math_tau,
        .blend = 0.15F,
        .stops = __builtin_log2f(shading_luminance(light)),
        .gel = shading_light_gel_of(light)
    };
    return lamp;
}

// --- [RIGS]

MEANING("What a rig is exposed for, and what the sun and the sky of a clear day give over that") static inline shading_light_rig_exposure shading_light_rig_exposed(
    const shading_light_rig* rig, const shading_light_daylight* days) {
    const shading_light_sky sky = rig->sky;
    const shading_light_day dark = {{0.0F, 0.0F, 0.0F}, {0.0F, 0.0F, 0.0F}};
    const shading_light_day day = sky.kind == shading_light_sky_kind_clear ? shading_light_daylight_read(days, sky.elevation, sky.haze, sky.altitude) : dark;
    const float sun = sky.elevation >= 0.0F ? sky.sun : 0.0F;
    const float whole = rig->illuminance > 0.0F ? rig->illuminance : __builtin_fmaxf(sun * shading_luminance(day.sun), sky.level * shading_luminance(day.sky));
    const float shone = whole > 0.0F ? sun / whole : 0.0F;
    const float open = whole > 0.0F ? sky.level / whole : 0.0F;
    const shading_light_rig_exposure exposure = {whole, {{shone * day.sun.x, shone * day.sun.y, shone * day.sun.z}, {open * day.sky.x, open * day.sky.y, open * day.sky.z}}};
    return exposure;
}

MEANING("Sky of a rig over its exposure, that of a clear day as even light in its color") static inline shading_light_sky shading_light_rig_sky(
    const shading_light_rig* rig, const shading_light_daylight* days) {
    const packed_float3 light = shading_light_rig_exposed(rig, days).day.sky;
    const packed_float3 through = {light.x * rig->sky.gel.color.x, light.y * rig->sky.gel.color.y, light.z * rig->sky.gel.color.z};
    shading_light_sky even = rig->sky;
    even.kind = shading_light_sky_kind_overcast;
    even.level = shading_luminance(light);
    even.horizon = 1.0F;
    even.gel = shading_light_gel_of(through);
    return rig->sky.kind == shading_light_sky_kind_clear ? even : rig->sky;
}

MEANING("Lamp of a rig around the subject: its own in their order, then the sun of a clear sky, the slope and the rim, whose stops are minus infinity where it has "
        "none") static inline shading_light_rig_lamp
shading_light_rig_lamp_at(const shading_light_rig* rig, const shading_light_daylight* days, const uint32_t index) {
    const uint32_t own = rig->lamps.count;
    const packed_float2 behind = {0.0F, 1.55F};
    shading_light_rig_lamp lamp;
    if (index < own) {
        lamp = rig->lamps.first[index];
    } else if (index == own) {
        lamp = shading_light_lamp_of(behind, 0.0F, shading_light_rig_exposed(rig, days).day.sun);
        lamp.role = shading_light_rig_role_key;
        lamp.shape = shading_light_shape_distant;
        lamp.azimuth = rig->sky.azimuth;
        lamp.elevation = rig->sky.elevation;
        lamp.size = 0.0092502F;
        lamp.focus = 0.0F;
    } else if (index == own + 1U) {
        const shading_light_sky sky = shading_light_rig_sky(rig, days);
        const float steepness = __builtin_sqrtf(rig->gradient.x * rig->gradient.x + rig->gradient.y * rig->gradient.y);
        const float share = steepness > 0.0F ? 1.0F / steepness : 0.0F;
        const packed_float2 edge = {share * rig->gradient.x, share * rig->gradient.y};
        lamp = shading_light_lamp_of(edge, 0.0F, sky.gel.color);
        lamp.stops = __builtin_log2f(steepness);
        lamp.temperature = sky.temperature;
    } else {
        lamp = shading_light_lamp_of(behind, shading_light_matte, rig->rim.gel.color);
        lamp.role = shading_light_rig_role_rim;
        lamp.stops = __builtin_log2f(rig->rim.amount);
    }
    lamp.azimuth = rig->mirrored != 0U ? -lamp.azimuth : lamp.azimuth;
    lamp.distance = lamp.distance > 0.0F ? lamp.distance : rig->distance;
    return lamp;
}

#pragma clang unsafe_buffer_usage end

// --- [INTERFACE]

[[gnu::nothrow]] MEANING("Color a lamp or a sky has through its gel, linear Rec.709 at a luminance of 1") packed_float3 shading_gel_color(float temperature, shading_light_gel gel);

[[gnu::nothrow]]
MEANING("A rig as renderers read it, its light over what a white card shows as 1. It stands by the directions to the right, up and toward the camera, each as long as the radius of the "
        "subject, and the middle of the subject, the rows of the view_to_world of a camera. Lamps and spectra take room for the rig lamps, shading_light_rig_added_lamps and one per card, "
        "a number uint32_t holds. Cards take room for those of the rig. A null card buffer omits both their masks and their reflected light") shading_light_rig_placed
shading_rig_place(const shading_light_rig* rig, const shading_light_daylight* days, packed_float4x4 stand, shading_light* lamps, shading_lamp* emitters, shading_light_mask* _Nullable cards);

#pragma clang assume_nonnull end

#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}

namespace graphics::shading {

auto card_light(const shading_light_rig& rig, const shading_light_daylight& days, const shading_light_rig_card& card) -> packed_float3;

}
#endif
