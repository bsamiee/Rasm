#pragma once

#include "graphics/shading/fields/field.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_most_dapples = 256, imaging_highlight_set_areas = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [LIGHTS]

typedef struct MEANING("Color a lamp takes from the gel before it") SUBJECT(color) imaging_gel {
    packed_float3 color TINT("Light it lets through");
} imaging_gel;

ROWS(imaging_gel);

typedef struct MEANING("Glow of one lamp") SUBJECT(light) imaging_highlight {
    packed_float2 center PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Middle of the glow, from -1 at the left and lower edges to 1 at the right and upper") LANES("across", "up") USUAL(-1.0F, 1.0F);
    float sharpness PARAMETER(parameter_unit_one, 0.0F, 1024.0F, "How fast the glow falls away from its middle, 0 for even light over the frame") USUAL(0.5F, 4.0F);
    float intensity PARAMETER(parameter_unit_one, 0.0F, 65536.0F, "Light in the middle") USUAL(0.0F, 1.5F);
    imaging_gel gel;
} imaging_highlight;

ROWS(imaging_highlight);

typedef struct MEANING("Spots of light through leaves or off water") SUBJECT(light) imaging_dapples {
    uint32_t count PARAMETER(parameter_unit_one, 0, imaging_most_dapples, "Spots over the frame") USUAL(0, 32);
    uint32_t seed SEED("Draw of the places, sharpness and light of the spots");
    float sharpness PARAMETER(parameter_unit_one, 0.0F, 1024.0F, "How fast the widest spot falls away") USUAL(2.0F, 32.0F);
    float sharpness_spread PARAMETER(parameter_unit_one, 0.0F, 1024.0F, "What the smallest spot has over that") USUAL(0.0F, 32.0F);
    float intensity PARAMETER(parameter_unit_one, 0.0F, 65536.0F, "Light of the faintest spot") USUAL(0.0F, 1.0F);
    float intensity_spread PARAMETER(parameter_unit_one, 0.0F, 65536.0F, "What the brightest spot has over that") USUAL(0.0F, 1.0F);
} imaging_dapples;

ROWS(imaging_dapples);

typedef struct MEANING("Shadows of the slats of a blind") SUBJECT(light) imaging_blinds {
    float slats PARAMETER(parameter_unit_one, 0.0F, 1024.0F, "Slats over the height of the frame, 0 for no blind") USUAL(0.0F, 12.0F);
    float shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light left behind a slat");
} imaging_blinds;

ROWS(imaging_blinds);

typedef struct MEANING("Glow that rises toward the edges of the frame") SUBJECT(light) imaging_rim {
    float amount PARAMETER(parameter_unit_one, 0.0F, 65536.0F, "Light it reaches one half height outside its radius") USUAL(0.0F, 1.2F);
    float radius PARAMETER(parameter_unit_one, 0.0F, 1.5F, "Distance from the middle at which it starts, 1 at the nearest edge");
    float falloff PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Power by which it rises from there") USUAL(0.5F, 4.0F);
    imaging_gel gel;
} imaging_rim;

// --- [SETUPS]

typedef struct MEANING("Light of a scene as a picture without a subject") SUBJECT(light) imaging_reference_lighting {
    imaging_gel tint MEANING("Color of the even light, the slope and the dapples");
    float level PARAMETER(parameter_unit_one, 0.0F, 65536.0F, "Even light over the frame") USUAL(0.0F, 0.7F);
    packed_float2 gradient PARAMETER(parameter_unit_one, -65536.0F, 65536.0F, "Light it gains from the left edge to the right and from the lower to the upper") LANES("across", "up")
        USUAL(-1.0F, 1.0F);
    float vignette PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light lost at the edges");
    imaging_rim rim;
    imaging_blinds blinds;
    imaging_dapples dapples;
    imaging_highlight_rows highlights MEANING("Lamps");
} imaging_reference_lighting;

// --- [DRAWS]

typedef struct MEANING("Part of the frame a lamp falls in") SUBJECT(light) imaging_highlight_area {
    packed_float2 across PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Its reach from left to right") LANES("least", "most") USUAL(-1.0F, 1.0F);
    packed_float2 up PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Its reach from below upward") LANES("least", "most") USUAL(-1.0F, 1.0F);
    imaging_gel_rows gels MEANING("Gels, one as likely as another");
} imaging_highlight_area;

ROWS(imaging_highlight_area);

typedef struct MEANING("Areas that hold a lamp in one picture") SUBJECT(light) imaging_highlight_set {
    float share SHARE("Chance of this set against the others");
    uint32_t areas PARAMETER(parameter_unit_one, 0, 1024, "Places in the list of areas, counted from 1, 0 for none. An area named twice holds two lamps")[imaging_highlight_set_areas];
} imaging_highlight_set;

ROWS(imaging_highlight_set);

typedef struct MEANING("Ranges a seed draws a setup from") SUBJECT(light) imaging_reference_distribution {
    imaging_highlight_area_rows areas;
    imaging_highlight_set_rows sets;
    imaging_gel_rows tints MEANING("Colors of the even light, one as likely as another");
    imaging_blinds_rows blinds MEANING("Blinds, one as likely as another");
    imaging_dapples_rows dapples MEANING("Dapples, one as likely as another");
    packed_float2 sharpness PARAMETER(parameter_unit_one, 0.0F, 1024.0F, "Sharpness of a lamp") LANES("least", "most") USUAL(0.5F, 4.0F);
    packed_float2 intensity PARAMETER(parameter_unit_one, 0.0F, 65536.0F, "Light of a lamp") LANES("least", "most") USUAL(0.0F, 1.5F);
    packed_float2 level PARAMETER(parameter_unit_one, 0.0F, 65536.0F, "Even light") LANES("least", "most") USUAL(0.0F, 0.7F);
    packed_float2 gradient PARAMETER(parameter_unit_one, -65536.0F, 65536.0F, "Slope across and up, each drawn alone") LANES("least", "most") USUAL(-1.0F, 1.0F);
    packed_float2 rim PARAMETER(parameter_unit_one, 0.0F, 65536.0F, "Light of the rim") LANES("least", "most") USUAL(0.0F, 1.2F);
    packed_float2 vignette PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light lost at the edges") LANES("least", "most");
    float rim_chance PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of setups with a rim");
    float vignette_chance PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of setups with a vignette");
    float blinds_chance PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of setups with blinds");
    float dapples_chance PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of setups with dapples");
} imaging_reference_distribution;

static_assert(sizeof(imaging_gel) == 12U && sizeof(imaging_highlight) == 28U && sizeof(imaging_dapples) == 24U && sizeof(imaging_blinds) == 8U && sizeof(imaging_rim) == 24U);
static_assert(sizeof(imaging_reference_lighting) == 104U && alignof(imaging_reference_lighting) == 8U);
static_assert(__builtin_offsetof(imaging_reference_lighting, rim) == 28U && __builtin_offsetof(imaging_reference_lighting, dapples) == 60U);
