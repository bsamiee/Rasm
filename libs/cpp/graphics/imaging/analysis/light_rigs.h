#pragma once

#include "graphics/shading/fields/field.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "reference_lighting.h"

// --- [TYPES] ---------------------------------------------------------------------------

// --- [LAMPS]

typedef enum __attribute__((enum_extensibility(closed))) imaging_studio_role : uint32_t {
    imaging_studio_role_key MEANING("Main light on the subject"),
    imaging_studio_role_fill MEANING("Light into the shadows the key leaves"),
    imaging_studio_role_rim MEANING("Light from behind, along the edge of the subject"),
    imaging_studio_role_top MEANING("Light from above"),
    imaging_studio_role_accent MEANING("Light in a further color")
} imaging_studio_role;

typedef enum __attribute__((enum_extensibility(closed))) imaging_studio_emitter : uint32_t {
    imaging_studio_emitter_disc MEANING("Round softbox that faces the subject"),
    imaging_studio_emitter_rectangle MEANING("Rectangular softbox that faces the subject"),
    imaging_studio_emitter_bulb MEANING("Ball that shines every way"),
    imaging_studio_emitter_sun MEANING("So far away that its light comes from one direction")
} imaging_studio_emitter;

typedef struct MEANING("A lamp by the angles at which it stands around a subject") SUBJECT(light) imaging_studio_lamp {
    imaging_studio_role role;
    imaging_studio_emitter emitter;
    float azimuth PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "From the camera toward its right") USUAL(-3.1415927F, 3.1415927F);
    float elevation PARAMETER(parameter_unit_radian, -1.5707964F, 1.5707964F, "Above the level of the subject");
    float size PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Angle it covers, seen from the subject") USUAL(0.0F, 1.2217305F);
    float aspect PARAMETER(parameter_unit_one, 0.01F, 100.0F, "Width of a softbox over its height") USUAL(0.25F, 4.0F);
    float edge PARAMETER(parameter_unit_one, 0.01F, 100.0F, "Light at the rim of a softbox over that in its middle") USUAL(0.25F, 1.0F);
    float fade PARAMETER(parameter_unit_one, 0.01F, 100.0F, "Light at the upper end of the longer side of a softbox, or at its own right, over that at the other end") USUAL(0.25F, 4.0F);
    float beam PARAMETER(parameter_unit_radian, 0.0174533F, 6.2831853F, "Angle of the cone its light stays within, a whole turn for no cone") USUAL(0.1745329F, 3.1415927F);
    float blend PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the cone over which its light fades out");
    float stops PARAMETER(parameter_unit_stop, -32.0F, 32.0F, "Light on a card that faces it, over the illuminance of the rig") USUAL(-6.0F, 2.0F);
    float temperature PARAMETER(parameter_unit_kelvin, 0.0F, 40000.0F, "Glowing body whose color its light has, 0 for white") USUAL(2000.0F, 10000.0F);
    imaging_gel gel MEANING("Gel before it, which changes its color and not how bright it is");
} imaging_studio_lamp;

ROWS(imaging_studio_lamp);

typedef struct MEANING("A card that faces the subject, black to hold light back and lighter to return it") SUBJECT(light) imaging_studio_card {
    float azimuth PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "From the camera toward its right") USUAL(-3.1415927F, 3.1415927F);
    float elevation PARAMETER(parameter_unit_radian, -1.5707964F, 1.5707964F, "Above the level of the subject");
    float size PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Angle its width covers, seen from the subject") USUAL(0.0F, 1.2217305F);
    float aspect PARAMETER(parameter_unit_one, 0.01F, 100.0F, "Its width over its height") USUAL(0.25F, 4.0F);
    float distance PARAMETER(parameter_unit_one, 1.0F, 1000.0F, "From the middle of the subject, in radii of the subject") USUAL(1.0F, 4.0F);
    packed_float3 color COLOR("Light it returns");
} imaging_studio_card;

ROWS(imaging_studio_card);

typedef struct MEANING("Light from every side") SUBJECT(light) imaging_studio_sky {
    float level PARAMETER(parameter_unit_one, 0.0F, 1024.0F, "Light on a level card over the illuminance of the rig, 0 for no sky") USUAL(0.0F, 1.0F);
    float horizon PARAMETER(parameter_unit_one, 0.01F, 100.0F, "Light at the horizon over that overhead, 0.49 under an overcast sky. At a height g it is h + (1 - h) exp(0.54 (1 - 1 / sin g))")
        USUAL(0.25F, 4.0F);
    float temperature PARAMETER(parameter_unit_kelvin, 0.0F, 40000.0F, "Glowing body whose color its light has, 0 for white") USUAL(2000.0F, 20000.0F);
    imaging_gel gel MEANING("Color of its light");
} imaging_studio_sky;

// --- [RIGS]

typedef struct MEANING("Lamps and cards around a subject of any size") SUBJECT(light) imaging_studio_rig {
    float illuminance PARAMETER(parameter_unit_lux, 0.01F, 1000000.0F, "Light on a card that faces a lamp of 0 stops. Exposed for it, a white card there shows as 1") USUAL(500.0F, 50000.0F);
    float distance PARAMETER(parameter_unit_one, 1.0F, 1000.0F, "From the middle of the subject to every lamp, in radii of the subject") USUAL(2.0F, 4.0F);
    imaging_studio_sky sky MEANING("Even light beside the lamps");
    imaging_studio_lamp_rows lamps;
    imaging_studio_card_rows cards;
} imaging_studio_rig;

// --- [DAYS]

typedef struct MEANING("Sun with the sky that comes with it, for a subject outdoors") SUBJECT(light) imaging_studio_day {
    float azimuth PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "The sun from the camera toward its right") USUAL(-3.1415927F, 3.1415927F);
    float elevation PARAMETER(parameter_unit_radian, 0.0017453F, 1.5707964F, "The sun above the horizon. A low one is dimmer and redder") USUAL(0.0349066F, 1.5707964F);
    float haze PARAMETER(parameter_unit_one, 0.0F, 1.5F, "Optical depth of the dust and mist straight up, 0.084 on a clear day. It takes light from the sun and gives most of it to the sky")
        USUAL(0.02F, 0.5F);
    float altitude PARAMETER(parameter_unit_meter, -430.0F, 9000.0F, "Height above the sea. Thinner air takes less from the sun and gives less to the sky") USUAL(0.0F, 3000.0F);
} imaging_studio_day;

typedef struct MEANING("Light of a clear day at one height of the sun, through air of one depth") SUBJECT(light) imaging_studio_sunlight {
    float elevation PARAMETER(parameter_unit_radian, 0.0F, 1.5707964F, "The sun above the horizon");
    float depth PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Optical depth of all the air straight up at 0.555 um, its haze included");
    packed_float3 sun PARAMETER(parameter_unit_lux, 0.0F, 200000.0F, "Light on a card that faces the sun, whose luminance is the lux, linear Rec.709") LANES("red", "green", "blue");
    packed_float3 sky PARAMETER(parameter_unit_lux, 0.0F, 200000.0F, "Light of the sky alone on a level card") LANES("red", "green", "blue");
} imaging_studio_sunlight;

ROWS(imaging_studio_sunlight);

typedef struct MEANING("Light of the sun and the sky by the height of the sun and the depth of the air, which every host reads a day from") SUBJECT(light) imaging_studio_daylight {
    float clear PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Optical depth of the air over the sea without any haze. The depth to read a day at is this, its haze and what its altitude takes away");
    float thinning PARAMETER(parameter_unit_per_meter, 0.0F, 0.001F, "Optical depth each meter of altitude takes away");
    imaging_studio_sunlight_rows rows
        MEANING("By elevation and then by depth, every elevation at the same depths. Between two rows the logarithms of the light change evenly, and past the last they stay");
} imaging_studio_daylight;

// --- [MATCHES]

typedef struct MEANING("Rig that follows a picture, which tells where its lights stood, their color and how bright they were beside each other") SUBJECT(light) imaging_rig_match {
    imaging_studio_rig rig MEANING("What no picture tells: the lamp that stands in each role, how wide it is and how far away. Its stops and the level of its sky are over those of the picture");
    uint32_t count PARAMETER(parameter_unit_one, 0, 64, "Most lamps it sets, in the order the rig states them") USUAL(1, 6);
    uint32_t keeps_fill PARAMETER(parameter_unit_one, 0, 1, "The fill stays at its own stops over the key, whatever the contrast of the picture");
    float color_strength PARAMETER(parameter_unit_one, 0.0F, 2.0F, "How far each gel goes from white to the color in the picture") USUAL(0.0F, 1.0F);
    packed_float3 tint TINT("Multiplies every color of the picture");
} imaging_rig_match;

static_assert(sizeof(imaging_studio_lamp) == 60U && sizeof(imaging_studio_card) == 32U && sizeof(imaging_studio_sky) == 24U && sizeof(imaging_studio_day) == 16U);
static_assert(sizeof(imaging_studio_sunlight) == 32U && sizeof(imaging_studio_daylight) == 24U && alignof(imaging_studio_daylight) == 8U);
static_assert(sizeof(imaging_studio_rig) == 64U && alignof(imaging_studio_rig) == 8U && sizeof(imaging_rig_match) == 88U);
