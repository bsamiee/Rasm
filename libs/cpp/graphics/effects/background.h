#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "../shading/noise.h"
#include "../shading/parameter.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { shader_most_color_points = 256, shader_most_curtains = 12, shader_most_strands = 64, shader_most_hex_waves = 64, shader_most_ridges = 16, shader_most_tile_sides = 6, shader_most_truchet_bands = 255 };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [COLOR_FIELD]

typedef struct shader_color_point {
    packed_float2 position MEANING("Share of the bounds the color of the same index sits at");
} shader_color_point;

typedef struct shader_color_field {
    float falloff PARAMETER(parameter_unit_one, 0.0F, 64.0F, "How fast a color gives way, per squared height");
    float grain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Noise against banding, in steps of an 8-bit display");
    uint32_t points PARAMETER(parameter_unit_one, 0.0F, shader_most_color_points, "Points read after the record, one color each");
    uint32_t seed;
} shader_color_field;

// --- [ORNAMENT]

typedef struct shader_girih {
    float size PARAMETER(parameter_unit_one, 1.0F, INFINITY, "Points of a tile, from corner to center for hexagons") USUAL(16.0F, 256.0F);
    float contact PARAMETER(parameter_unit_radian, 0.08F, 1.5079645F, "Angle at which a strap meets the side of a tile");
    float width PARAMETER(parameter_unit_one, 0.0F, 0.4F, "Strap as a share of the tile");
    float gap PARAMETER(parameter_unit_one, 0.0F, 0.4F, "Cut beside a strap that passes over, as a share of the tile");
    float weave PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far the strap beneath is cut");
    float relief PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Height of a strap in the relief map") USUAL(0.0F, 1.0F);
    uint32_t sides PARAMETER(parameter_unit_one, 3.0F, shader_most_tile_sides, "Sides of a tile: 3, 4 or 6");
} shader_girih;

typedef struct shader_truchet {
    float cell PARAMETER(parameter_unit_one, 1.0F, INFINITY, "Points of a tile") USUAL(16.0F, 128.0F);
    float width PARAMETER(parameter_unit_one, 0.0F, 0.3F, "Path as a share of the tile");
    float phase PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Turn of the bands along the path");
    float bands PARAMETER(parameter_unit_one, 0.0F, shader_most_truchet_bands, "Whole bands along a tile") USUAL(0.0F, 12.0F);
    float crossings PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of tiles whose paths cross");
    float gap PARAMETER(parameter_unit_one, 0.0F, 0.25F, "Cut beside a path that passes over, as a share of the tile");
    uint32_t seed;
    float contrast PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Depth of the bands");
    float bevel PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light on the edge of a path") USUAL(0.0F, 1.0F);
    float lip PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the path that bright edge takes");
} shader_truchet;

typedef struct shader_hex_wave {
    packed_float2 origin MEANING("Share of the bounds the wave starts at");
    float elapsed MEANING("Seconds since it started");
    float strength PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light of the wave") USUAL(0.0F, 2.0F);
} shader_hex_wave;

typedef struct shader_hex_pulse {
    float size PARAMETER(parameter_unit_one, 1.0F, INFINITY, "Points from the center of a cell to its corner") USUAL(8.0F, 96.0F);
    float speed PARAMETER(parameter_unit_one, 0.0001F, INFINITY, "Rings of cells a wave crosses per second") USUAL(1.0F, 40.0F);
    float decay PARAMETER(parameter_unit_second, 0.0001F, INFINITY, "Time in which a lit cell falls to a third") USUAL(0.05F, 3.0F);
    float gap PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Points between cells") USUAL(0.0F, 6.0F);
    float resting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light of a cell at rest");
    uint32_t waves PARAMETER(parameter_unit_one, 0.0F, shader_most_hex_waves, "Waves read after the record");
    float attack PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time in which a cell lights up") USUAL(0.0F, 1.0F);
} shader_hex_pulse;

// --- [SCENES]

typedef struct shader_studio {
    packed_float2 pool MEANING("Share of the bounds the light on the floor sits at");
    float horizon MEANING("Share of the height at which wall and floor meet");
    float curve PARAMETER(parameter_unit_one, 0.0001F, INFINITY, "Share of the height over which the sweep turns") USUAL(0.02F, 0.5F);
    float radius PARAMETER(parameter_unit_one, 0.0001F, INFINITY, "Radius of that light as a share of the height") USUAL(0.1F, 1.5F);
    float contact PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth of the shadow under the subject");
    float flattening PARAMETER(parameter_unit_one, 0.0001F, INFINITY, "Width of that shadow by its height") USUAL(1.0F, 8.0F);
    float spread PARAMETER(parameter_unit_one, 0.0001F, INFINITY, "Area of that shadow as a share of the light") USUAL(0.01F, 0.5F);
    float blend PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light in the color of the floor");
    float grain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Noise against banding, in steps of an 8-bit display");
} shader_studio;

typedef struct shader_aurora {
    float altitude MEANING("Share of the height at which the first curtain ends");
    float height PARAMETER(parameter_unit_one, 0.0001F, INFINITY, "Share of the height over which a curtain fades upward") USUAL(0.02F, 0.6F);
    float folds PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Folds across the width") USUAL(0.5F, 12.0F);
    float intensity PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light of the curtains") USUAL(0.0F, 2.0F);
    float phase PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a loop of the motion");
    uint32_t seed;
    packed_float2 hem MEANING("Where the lower edge starts and where it is whole, as shares of the height");
    float spacing PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Share of the height between curtains") USUAL(0.0F, 0.3F);
    float noise PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Depth of the folds as a share of the height") USUAL(0.0F, 0.5F);
    float ripple PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Depth of the wave along the lower edge") USUAL(0.0F, 0.1F);
    float ripple_rate PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Those waves across the width") USUAL(0.0F, 6.0F);
    float drift MEANING("How much faster each curtain folds than the one before it");
    float flow PARAMETER(parameter_unit_one, 0.0F, INFINITY, "How far the folds change over a loop") USUAL(0.0F, 3.0F);
    float attenuation PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light each curtain loses to those before it") USUAL(0.0F, 2.0F);
    float rays PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Rays in a fold") USUAL(0.0F, 20.0F);
    float ray_depth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light the gaps between rays lose");
    uint32_t curtains PARAMETER(parameter_unit_one, 1.0F, shader_most_curtains, "Curtains behind each other");
    metal_octaves_parameters octaves;
} shader_aurora;

typedef struct shader_silk {
    packed_float4 lamp MEANING("Direction toward the lamp, and half the angle it covers in radians");
    float scale PARAMETER(parameter_unit_one, 0.0001F, INFINITY, "Radians of folds across the height") USUAL(1.0F, 40.0F);
    float angle PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Direction the threads run");
    float folds PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Depth of the folds") USUAL(0.0F, 1.0F);
    float sheen PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Upright fibers on the cloth");
    float highlight PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light of the lamp") USUAL(0.0F, 2.0F);
    float phase PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a loop of the motion");
    uint32_t seed;
    float wide_depth PARAMETER(parameter_unit_one, 0.0F, INFINITY, "How far the wide bends shift a fold, as a share of the height") USUAL(0.0F, 1.0F);
    float wide_bends PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Wide bends across the height") USUAL(0.5F, 6.0F);
    float wide_drift PARAMETER(parameter_unit_one, 0.0F, INFINITY, "How far they wander over a loop") USUAL(0.0F, 2.0F);
    float narrow_depth PARAMETER(parameter_unit_radian, 0.0F, INFINITY, "How far the narrow bends turn a fold") USUAL(0.0F, 4.0F);
    float narrow_bends PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Narrow bends across the height") USUAL(1.0F, 12.0F);
    float narrow_drift PARAMETER(parameter_unit_one, 0.0F, INFINITY, "How far they wander over a loop") USUAL(0.0F, 2.0F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Perceptual roughness of the cloth");
    float anisotropy PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Stretch of the highlight along the threads, or across them below 0");
    float ambient PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light from all around") USUAL(0.0F, 1.0F);
    float limit PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Most light the highlight adds") USUAL(0.0F, 4.0F);
    float contrast PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the way between shadow and light the folds cover");
} shader_silk;

typedef struct shader_threads {
    float spread PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Share of the height the strands cover") USUAL(0.0F, 1.0F);
    float amplitude MEANING("Share of the height a strand swings");
    float width PARAMETER(parameter_unit_one, 0.0001F, INFINITY, "Share of the height of a strand") USUAL(0.0005F, 0.02F);
    float center MEANING("Share of the height the middle strand sits at");
    float intensity PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light of the strands") USUAL(0.0F, 2.0F);
    float phase PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a loop of the motion");
    uint32_t strands PARAMETER(parameter_unit_one, 1.0F, shader_most_strands, "Strands beside each other");
    uint32_t seed;
    float sway MEANING("Swing of the wave that runs along the strands, as a share of the amplitude");
    float ripple PARAMETER(parameter_unit_radian, 0.0F, INFINITY, "Turn of that wave across the width") USUAL(0.0F, 20.0F);
    float stagger PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Turn of it between neighboring strands") USUAL(0.0F, 3.2F);
    float core PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light inside a strand") USUAL(0.0F, 2.0F);
    float halo PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light around a strand") USUAL(0.0F, 1.0F);
    float halo_width PARAMETER(parameter_unit_one, 0.0001F, INFINITY, "Reach of that light in widths of a strand") USUAL(1.0F, 20.0F);
    float first_bends PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Bends of the first strand across the width") USUAL(0.5F, 8.0F);
    float first_drift PARAMETER(parameter_unit_one, 0.0F, INFINITY, "How far they change over a loop") USUAL(0.0F, 3.0F);
    float last_bends PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Bends of the last strand across the width") USUAL(0.5F, 8.0F);
    float last_drift PARAMETER(parameter_unit_one, 0.0F, INFINITY, "How far they change over a loop") USUAL(0.0F, 3.0F);
} shader_threads;

typedef struct shader_ridges {
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of each octave the next one keeps");
    float haze PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Optical depth of the air to the farthest ridge") USUAL(0.0F, 4.0F);
    float frequency PARAMETER(parameter_unit_one, 0.0001F, INFINITY, "Peaks across the width") USUAL(0.5F, 8.0F);
    float sun PARAMETER(parameter_unit_one, 0.0F, INFINITY, "How fast a slope darkens downward, per height") USUAL(0.0F, 2.0F);
    float travel MEANING("Widths the view has moved. It never repeats, so the host does not wrap it");
    uint32_t layers PARAMETER(parameter_unit_one, 1.0F, shader_most_ridges, "Ridges behind each other");
    uint32_t seed;
    float horizon MEANING("Share of the height the nearest ridge stands at");
    float rise MEANING("Share of the height the farthest ridge stands above it");
    float relief PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Share of the height of a peak") USUAL(0.0F, 0.6F);
    float parallax PARAMETER(parameter_unit_one, 0.0F, INFINITY, "How much slower and finer the farthest ridge is") USUAL(0.0F, 8.0F);
    float shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Darkness at the foot of a slope");
    float crest_width PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Share of the height of the light along a crest") USUAL(0.0F, 0.05F);
    float crest_gain PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light of the sky along a crest") USUAL(0.0F, 1.0F);
} shader_ridges;

static_assert(sizeof(shader_color_point) == 8U && sizeof(shader_color_field) == 16U && alignof(shader_color_field) == 4U);
static_assert(sizeof(shader_girih) == 28U && sizeof(shader_truchet) == 40U && sizeof(shader_hex_wave) == 16U && sizeof(shader_hex_pulse) == 28U);
static_assert(sizeof(shader_studio) == 40U && sizeof(shader_aurora) == 84U && alignof(shader_aurora) == 4U);
static_assert(sizeof(shader_silk) == 88U && alignof(shader_silk) == 4U && sizeof(shader_threads) == 72U && sizeof(shader_ridges) == 56U);
