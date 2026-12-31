#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/effects/billows.h"
#include "graphics/imaging/patterns/density.h"
#include "graphics/shading/fields/field.h"

#ifndef __METAL_VERSION__
#include <stddef.h>
#include <stdint.h>

#include "graphics/shading/light/sources.h"
#include "graphics/shading/weather.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum {
    effect_cloud_most_decks = 8,
    effect_cloud_most_steps = 256,
    effect_cloud_most_shadow_steps = 64,
    effect_cloud_most_near_steps = 6,
    effect_cloud_most_lamps = 16,
    effect_cloud_most_stations = 256,
    effect_cloud_most_textures = 8,
    effect_cloud_most_cells = 512,
    effect_cloud_most_averaged = 64
};

// --- [TYPES] ---------------------------------------------------------------------------

// --- [BODIES]

typedef enum __attribute__((enum_extensibility(closed))) effect_cloud_body : uint32_t {
    effect_cloud_body_updrafts MEANING("Rising thermals, from fair cumulus to a thunderhead with its anvil"),
    effect_cloud_body_sheet MEANING("A layer of cells, rolls or waves, from stratus to altocumulus"),
    effect_cloud_body_streaks MEANING("Ice or rain that falls from a head through the wind, and trails along a drawn line"),
    effect_cloud_body_volume MEANING("A signed distance or a density in a box, from solved smoke, a mesh, a sculpt or a scan"),
    effect_cloud_body_noise MEANING("Noise that thickens and thins, wound into a vortex where one is asked for")
} effect_cloud_body;

typedef struct SUBJECT(pattern) effect_cloud_updrafts {
    float depth_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the depth the weakest updraft lacks. Weak ones also mix more") USUAL(0.2F, 0.7F);
    float spacing PARAMETER(parameter_unit_meter, 1.0F, __FLT_MAX__, "Mean distance between updrafts") USUAL(300.0F, 40000.0F);
    float radius PARAMETER(parameter_unit_meter, 0x1p-126F, __FLT_MAX__, "Radius of the widest updraft at its base, up to 0.8 of the spacing") USUAL(150.0F, 5000.0F);
    float widening PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Radius an updraft gains by entrainment for each meter it rises") USUAL(0.02F, 0.2F);
    float wander PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Lean of single updrafts for each meter of rise") USUAL(0.0F, 0.2F);
    float succession PARAMETER(parameter_unit_one, 0x1p-126F, __FLT_MAX__, "Distance between the thermals of one updraft in radii") USUAL(2.0F, 4.0F);
    float drift PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Sideways offset between successive thermals in radii") USUAL(0.1F, 0.4F);
    float pulse PARAMETER(parameter_unit_one, 0.0F, 0.4F, "Swelling at each thermal in radii") USUAL(0.05F, 0.2F);
    float anvil PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Radius of the anvil over that of its updraft, 0 for none. It ends at 0.75 of the spacing") USUAL(0.0F, 6.0F);
    float anvil_depth PARAMETER(parameter_unit_meter, 10.0F, 6000.0F, "Thickness of the anvil beside the updraft, a third of it at the rim") USUAL(600.0F, 3000.0F);
    float overshoot PARAMETER(parameter_unit_meter, 0.0F, 4000.0F, "Rise of the dome over the anvil") USUAL(0.0F, 1500.0F);
    float anvil_strand PARAMETER(parameter_unit_one, 1.0F, 100.0F, "Length of a fiber in the anvil over its width, outward from the dome and turned downwind. 1 for none") USUAL(1.0F, 30.0F);
    float cap PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Thickness of the smooth cap that stands clear over a top, where moist air is lifted, 0 for none") USUAL(0.0F, 200.0F);
    float cap_width PARAMETER(parameter_unit_one, 0x1p-126F, __FLT_MAX__, "Width of that cap over its updraft. A wide one lies over the group, and higher tops rise through it") USUAL(1.0F, 6.0F);
} effect_cloud_updrafts;

typedef enum __attribute__((enum_extensibility(closed))) effect_cloud_cells : uint32_t {
    effect_cloud_cells_closed MEANING("Cloud in the middle of each cell"),
    effect_cloud_cells_open MEANING("Cloud in the walls between cells")
} effect_cloud_cells;

typedef struct SUBJECT(pattern) effect_cloud_sheet {
    float cell PARAMETER(parameter_unit_meter, 1.0F, __FLT_MAX__, "Mean width of a cell") USUAL(100.0F, 5000.0F);
    effect_cloud_cells cells;
    float gap PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Share of a cell's width left clear, 0 where neighbors join") USUAL(0.0F, 0.5F);
    float swelling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far a cell thins toward its edge, 0 for an even layer");
    float roll PARAMETER(parameter_unit_one, 0x1p-126F, __FLT_MAX__, "Length of a cell along its heading over its width") USUAL(1.0F, 20.0F);
    float heading PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Heading of long cells from x toward z") USUAL(-3.1415927F, 3.1415927F);
    float wave PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the thickness held by the crests of waves, 1 to clear the troughs");
    float wavelength PARAMETER(parameter_unit_meter, 0x1p-126F, __FLT_MAX__, "Distance from one crest to the next") USUAL(300.0F, 20000.0F);
    float wave_heading PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Heading across the crests from x toward z") USUAL(-3.1415927F, 3.1415927F);
    float breaking PARAMETER(parameter_unit_one, -2.0F, 2.0F, "Wavelengths a crest leans over from base to top, so it curls like surf") USUAL(0.0F, 0.6F);
    float underside PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a wave that the base takes, so a low sun finds its slopes. 0 keeps the base level") USUAL(0.0F, 1.0F);
    float hanging PARAMETER(parameter_unit_meter, 0.0F, 2000.0F, "Depth of the pouches under the base, 0 for none") USUAL(0.0F, 1000.0F);
    float pouch PARAMETER(parameter_unit_meter, 0x1p-126F, __FLT_MAX__, "Mean width of a pouch") USUAL(500.0F, 4000.0F);
} effect_cloud_sheet;

typedef struct SUBJECT(form) effect_cloud_station {
    packed_float3 place PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Place from the origin of the deck, y up from the ground of the site");
    float radius PARAMETER(parameter_unit_meter, -20000.0F, 20000.0F, "Radius of the trail there. Below 0 the line ends at this point, and the next one starts another") USUAL(5.0F, 500.0F);
} effect_cloud_station;

ROWS(effect_cloud_station);

typedef struct SUBJECT(pattern) effect_cloud_streaks {
    effect_cloud_station_rows path MEANING("Points of drawn lines the streaks fall from, as the track of an aircraft. None scatters heads at the top of the deck");
    float spacing PARAMETER(parameter_unit_meter, 1.0F, __FLT_MAX__, "Mean distance between heads") USUAL(500.0F, 10000.0F);
    float radius PARAMETER(parameter_unit_meter, 0x1p-126F, __FLT_MAX__, "Radius of the widest head") USUAL(50.0F, 1500.0F);
    float roll PARAMETER(parameter_unit_one, 0x1p-126F, __FLT_MAX__, "Length of a head along its heading over its width") USUAL(1.0F, 12.0F);
    float heading PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Heading of long heads from x toward z") USUAL(-3.1415927F, 3.1415927F);
    packed_float2 slant PARAMETER(parameter_unit_one, -100.0F, 100.0F, "Meters crossed along x and z for each meter fallen, as the streak leaves its head") USUAL(-5.0F, 5.0F) LANES("x", "z");
    packed_float2 bend PARAMETER(parameter_unit_one, -200.0F, 200.0F, "Change of that slope by the end of the fall, wind change over fall speed") USUAL(-20.0F, 20.0F) LANES("x", "z");
    float thinning PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Width at the end of the fall over that of the head") USUAL(0.2F, 2.0F);
    float fading PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the matter gone by the end of the fall");
    float strand PARAMETER(parameter_unit_one, 0x1p-126F, __FLT_MAX__, "Length of a filament down the fall over its width") USUAL(4.0F, 40.0F);
} effect_cloud_streaks;

typedef enum __attribute__((enum_extensibility(closed))) effect_cloud_grid : uint32_t {
    effect_cloud_grid_distance MEANING("Meters to the surface, below 0 inside"),
    effect_cloud_grid_density MEANING("Any density, whose surface stands at the threshold")
} effect_cloud_grid;

typedef struct SUBJECT(form) effect_cloud_volume {
    uint32_t grid
        MEANING("Number of the texture that holds the cells of the box, x, then height, then z where z_up says nothing else, among those the caller hands over for the clouds, counted from 1");
    packed_float2 size PARAMETER(
        parameter_unit_meter, 0x1p-126F, __FLT_MAX__, "Width of the box along x and z before its turn. It stands about the middle of the deck, from its base through its depth") USUAL(100.0F, 20000.0F)
        LANES("x", "z");
    float turn PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Turn of the box about its middle, from x toward z") USUAL(-3.1415927F, 3.1415927F);
    float threshold PARAMETER(parameter_unit_one, 0x1p-126F, __FLT_MAX__, "Density at the surface, for a grid of densities");
    float softness PARAMETER(parameter_unit_meter, 0.0F, 10000.0F, "Distance over which density rises from nothing to the threshold") USUAL(10.0F, 500.0F);
    effect_cloud_grid kind;
    uint32_t lane PARAMETER(parameter_unit_one, 0, 3, "Lane of a cell that holds the distance or the density") SUPPLIED("Lane of the volume handed over, as solved cells hold several quantities");
    float scale PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "The meters or the density for one stored, 0 for the numbers as they are stored") SUPPLIED("Scale of that volume");
    uint32_t z_up PARAMETER(parameter_unit_one, 0, 1, "1 for cells along x, then against z, then height, as a solver lays them in a world with z up") SUPPLIED("Way that volume was laid");
} effect_cloud_volume;

typedef struct SUBJECT(pattern) effect_cloud_noise {
    imaging_noise_density density MEANING("Noise over places of its own, one place to each scale in meters, with time set by the scene");
    float scale PARAMETER(parameter_unit_meter, 1.0F, __FLT_MAX__, "Meters to one place of the noise") USUAL(500.0F, 200000.0F);
    float softness PARAMETER(parameter_unit_meter, 0x1p-126F, __FLT_MAX__, "Distance over which density rises from half to full") USUAL(50.0F, 1000.0F);
    uint32_t upright PARAMETER(parameter_unit_one, 0, 1, "1 to stand its picture up along height, 0 to lay it over the ground, where a vortex turns like a storm");
} effect_cloud_noise;

// --- [PROPERTIES]

typedef struct SUBJECT(form) effect_cloud_edge {
    effect_billows billows;
    float finest PARAMETER(parameter_unit_meter, 0.0F, 10000.0F, "Size of the smallest billows, so an outline keeps its shape from any distance. 0 for as fine as a pixel shows") USUAL(0.0F, 500.0F);
    float intermittency PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread in how lively the billows on each billow are") USUAL(0.2F, 0.6F);
    float refinement PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift from large to small billows and to crisp edges between base and top") USUAL(0.0F, 0.6F) PER_PIECE;
    float boiling PARAMETER(parameter_unit_meter_per_second, 0.0F, 50.0F, "Speed at which billows climb through the cloud") USUAL(0.0F, 10.0F);
    float mixing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the surface where dry air has mixed in. 0 costs nothing") USUAL(0.2F, 0.8F);
    float mixing_depth PARAMETER(parameter_unit_meter, 0.0F, 2000.0F, "Depth dry air reaches there, and how far scraps stray") USUAL(50.0F, 300.0F);
    float leeward PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far old towers dissolve on the side they lean to while the other side and young ones stay hard, 0 for all sides alike")
        USUAL(0.0F, 0.8F);
    float curl PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Turn of the eddies that wind shreds up") USUAL(0.1F, 0.4F);
    float stretch PARAMETER(parameter_unit_one, 0x1p-126F, __FLT_MAX__, "Length of a shred across the ground over its height") USUAL(1.0F, 12.0F);
} effect_cloud_edge;

typedef struct SUBJECT(light) effect_cloud_matter {
    float condensate PARAMETER(parameter_unit_kilogram_per_meter_to_the_fourth, 0.0F, 1.0F, "Water gained for each meter above the base, up to 2.0e-6 in undiluted air") USUAL(0.5e-6F, 2.0e-6F);
    float water PARAMETER(parameter_unit_kilogram_per_cubic_meter, 0.0F, 5.0e-3F, "Most water and ice the cloud holds") USUAL(0.02e-3F, 2.0e-3F) PER_PIECE;
    float deficit PARAMETER(parameter_unit_kilogram_per_cubic_meter, 0.0F, 5.0e-3F, "Water the surrounding air takes up before it is saturated") USUAL(0.0F, 1.0e-3F);
    float diameter PARAMETER(parameter_unit_meter, 0.5e-6F, 5.0e-3F, "Width of a drop. Large ones narrow the silver rim and turn a fog bow into a rainbow") USUAL(8.0e-6F, 30.0e-6F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of those widths over their mean. Even drops ring the sun with a corona") USUAL(0.05F, 0.4F);
    float freezing PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Height above the ground of the site at which drops begin to turn to ice") USUAL(3000.0F, 9000.0F);
    float glaciation PARAMETER(parameter_unit_meter, 0.0F, 10000.0F, "Rise over which the last of them freeze") USUAL(500.0F, 4000.0F);
    float crystal PARAMETER(parameter_unit_meter, 1.0e-6F, 1.0F, "Width a crystal takes light over") USUAL(20.0e-6F, 200.0e-6F);
    float plates PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of crystals that fall as level plates, which stand sun dogs and pillars beside the halo");
    float columns PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share that fall as level columns, which draw tangent arcs. The rest tumble");
    float tilt PARAMETER(parameter_unit_radian, 0.0F, 1.5F, "Deviation of those from level") USUAL(0.005F, 0.2F);
    float dust PARAMETER(parameter_unit_kilogram_per_cubic_meter, 0.0F, 1.0F, "Ash, dust or smoke it carries from its base up, beside the water") USUAL(0.0F, 0.01F);
    float dust_extinction PARAMETER(parameter_unit_square_meter_per_kilogram, 0.0F, 50000.0F, "Light one kilogram of that takes away. About 300 for ash and 8700 for soot") USUAL(100.0F, 10000.0F);
    packed_float3 dust_color COLOR("Share of that light it sends on. The rest turns to heat");
    float rain PARAMETER(parameter_unit_millimeter_per_hour, 0.0F, 500.0F, "Rain that leaves the base, with a rainbow away from the sun") USUAL(0.0F, 50.0F);
    float rain_reach PARAMETER(parameter_unit_meter, 0.0F, 20000.0F, "Depth under the base at which the last of it has dried") USUAL(300.0F, 4000.0F);
    packed_float2 rain_slant PARAMETER(parameter_unit_one, -20.0F, 20.0F, "Meters the rain crosses along x and z for each meter it falls") USUAL(-2.0F, 2.0F) LANES("x", "z");
} effect_cloud_matter;

typedef struct SUBJECT(motion) effect_cloud_life {
    float begun PARAMETER(parameter_unit_second, -INFINITY, INFINITY, "Time on the clock of the picture at which the first cloud is born");
    float staggered PARAMETER(parameter_unit_second, 0.0F, 1.0e6F, "Time between the first birth and the last") USUAL(0.0F, 7200.0F);
    float growing PARAMETER(parameter_unit_second, 0.0F, 1.0e6F, "Time a cloud takes to its full height, 0 for clouds born whole") USUAL(0.0F, 14400.0F);
    float lasting PARAMETER(parameter_unit_second, 0.0F, 1.0e6F, "Time from its birth to its end, the last two fifths spent breaking up. 0 for one that stays") USUAL(600.0F, 14400.0F);
    uint32_t renewed PARAMETER(parameter_unit_one, 0, 1, "1 where another cloud is born in the place of each that ends");
} effect_cloud_life;

// --- [LOOK]

typedef struct SUBJECT(color) effect_cloud_ink {
    packed_float3 color COLOR("One color, linear");
    float clearness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of what lies behind it that shows through, 0 for solid");
} effect_cloud_ink;

ROWS(effect_cloud_ink);

typedef struct SUBJECT(color) effect_cloud_paint {
    imaging_density_transfer look MEANING("How matter becomes tone. Its step toward the light follows the sun over one billow at 0. Its two textures stay empty, as the colors stand below");
    effect_cloud_ink_rows inks MEANING("Colors from the darkest tone to the lightest, in place of the light the matter scatters. None for matter lit by the sky");
    effect_cloud_ink_rows glow MEANING("Light from the clearest ink to the most solid in place of its color, for matter that shines. None to keep the color");
    uint32_t blended PARAMETER(parameter_unit_one, 0, 1, "1 to run one ink into the next and thin them at the edge of the matter, 0 for flat colors with a solid edge");
    float air PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the air in front drawn over painted matter. 0 keeps every color as it is painted");
    float start PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance from the eye at which the matter starts to show");
    float cutoff PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance from the eye beyond which it is left out, 0 for none");
} effect_cloud_paint;

// --- [DECKS]

typedef struct SUBJECT(form) effect_cloud_deck {
    effect_cloud_body body MEANING("Which of the bodies below the deck holds");
    uint32_t seed SEED("Draw of its clouds");
    float base_height PARAMETER(
        parameter_unit_meter, 0.0F, __FLT_MAX__, "Mean height of the underside above the ground of the site. Rising air turns to cloud about 125 m up per kelvin between temperature and dew point")
        USUAL(100.0F, 9000.0F) PER_PIECE;
    float base_spread PARAMETER(parameter_unit_meter, 0.0F, 2000.0F, "Largest change of that height from cloud to cloud. A volume has none") USUAL(0.0F, 200.0F);
    float depth PARAMETER(parameter_unit_meter, 0x1p-126F, __FLT_MAX__, "Height from the base to the top of the tallest cloud, and the way streaks fall from there") USUAL(50.0F, 12000.0F) PER_PIECE;
    float coverage PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of places, cells or heads that hold cloud. It thins a volume and a noise") PER_PIECE;

#ifdef __METAL_VERSION__
    alignas(effect_cloud_noise) uchar formation[sizeof(effect_cloud_noise)];

    template <typename Body>
    [[gnu::always_inline]] auto formed() const device -> Body {
        Body value;
        __builtin_memcpy(&value, formation, sizeof(Body));
        return value;
    }
#else
    union __attribute__((swift_attr("BitwiseCopyable"))) {
        effect_cloud_updrafts updrafts;
        effect_cloud_sheet sheet;
        effect_cloud_streaks streaks;
        effect_cloud_volume volume;
        effect_cloud_noise noise;
    };
#endif

    effect_cloud_edge edge;
    effect_cloud_matter matter;
    effect_cloud_life life;
    effect_cloud_paint paint;
    packed_float2 lean PARAMETER(parameter_unit_one, -20.0F, 20.0F, "Meters the body crosses along x and z for each meter it rises, wind change over updraft speed") USUAL(-2.0F, 2.0F) LANES("x", "z");
    packed_float2 wind PARAMETER(parameter_unit_meter_per_second, -150.0F, 150.0F, "Velocity that carries the deck over the ground along x and z") USUAL(-20.0F, 20.0F) LANES("x", "z");
    packed_float2 center PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Middle of the group, the box or the vortex, x and z of the scene at time 0") USUAL(-50000.0F, 50000.0F) LANES("x", "z");
    float extent PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance over which the group weakens to 1/e, 0 for clouds everywhere") USUAL(1000.0F, 100000.0F);
    float latitude PARAMETER(parameter_unit_radian, -1.5707964F, 1.5707964F, "Latitude of the scene origin on the planet");
    float longitude PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Longitude east of Greenwich at that origin");
    float north PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Way north lies there, turned from -z toward x");
    uint32_t world SUPPLIED("Number of an equirectangular coverage map among the cloud textures, counted from 1. Red multiplies coverage, Greenwich at the middle and north at the top. 0 for none");
} effect_cloud_deck;

static_assert(
    sizeof(effect_cloud_station) == 16U && sizeof(effect_cloud_ink) == 16U && sizeof(effect_cloud_updrafts) == 56U && sizeof(effect_cloud_sheet) == 52U && sizeof(effect_cloud_streaks) == 64U);
static_assert(sizeof(effect_cloud_volume) == 40U && sizeof(effect_cloud_noise) == sizeof(imaging_noise_density) + 12U && sizeof(effect_cloud_edge) == 52U && sizeof(effect_cloud_matter) == 80U
              && sizeof(effect_cloud_life) == 20U);
static_assert(
    sizeof(effect_cloud_paint) == 120U && alignof(effect_cloud_paint) == 8U && __builtin_offsetof(effect_cloud_paint, inks) == 72U && __builtin_offsetof(effect_cloud_paint, blended) == 104U);
static_assert(sizeof(effect_cloud_deck) == sizeof(effect_cloud_noise) + 344U && alignof(effect_cloud_deck) == 8U && __builtin_offsetof(effect_cloud_deck, edge) == sizeof(effect_cloud_noise) + 24U
              && __builtin_offsetof(effect_cloud_deck, paint) == sizeof(effect_cloud_noise) + 176U);

#ifndef __METAL_VERSION__

// --- [DRAWING]

typedef struct SUBJECT(form) effect_cloud_following {
    const void* _Nullable fields
        MEANING("Chain of what numbers of the deck follow, as field_graph_lower writes it for an effect_cloud_deck, over x to the right and z down in meters of the scene. Each number a "
                "cloud reads once can follow one: base height, depth, coverage, water and refinement. Null for none");
    uint32_t pictures MEANING("Number of the first picture they read among the textures the caller gives, counted from 1. The others follow it");
    uint32_t moving MEANING("1 where another time gives another answer, as field_lowered.moving says");
    uint32_t cells PARAMETER(parameter_unit_one, 16, 4096, "Texels along each side of the picture that holds the answers, finest near the eye") USUAL(128, 1024) SUBJECT(quality);
    uint32_t geographic PARAMETER(parameter_unit_one, 0, 1, "Fields read the planet in equirectangular coordinates, 0 to 1 east and south from the top left. 0 keeps scene meters");
} effect_cloud_following;

typedef struct SUBJECT(form) effect_cloud_drawing {
    const effect_cloud_deck* _Nullable COUNTED_BY(count) decks MEANING("Decks of the sky, in any order");
    const effect_cloud_following* _Nullable following MEANING("What each deck follows, one for each, null where none follows a field");
    const shading_light* _Nullable COUNTED_BY(lamp_count) lamps
        MEANING("Lamps within the clouds or beside them, in the axes and values of the picture, as effect_lightning_lamps_read gives those of a strike. They have no pictures and no masks");
    uint32_t count SUPPLIED("Decks given, up to effect_cloud_most_decks");
    uint32_t lamp_count SUPPLIED("Lamps given, up to effect_cloud_most_lamps. Each costs as much as another sun");
    float reach PARAMETER(parameter_unit_meter, 0.0F, 1.0e7F, "Farthest distance drawn, 0 for as far as the highest deck stands over the horizon") USUAL(20000.0F, 300000.0F);
    uint32_t samples PARAMETER(parameter_unit_one, 1, effect_cloud_most_steps, "Steps along a ray of the view") USUAL(32, 128) SUBJECT(quality);
    uint32_t octaves PARAMETER(parameter_unit_one, 0, 8, "Stages over which scattered light spreads. 0 keeps light scattered once") USUAL(2, 5) SUBJECT(quality);
    uint32_t shadow_steps PARAMETER(parameter_unit_one, 1, effect_cloud_most_shadow_steps, "Steps through a whole deck toward each light, for the volume that holds its shade") USUAL(12, 32)
        SUBJECT(quality);
    uint32_t near_steps PARAMETER(parameter_unit_one, 1, effect_cloud_most_near_steps, "Steps toward a light before that volume takes over") USUAL(3, 6) SUBJECT(quality);
    uint32_t cells PARAMETER(parameter_unit_one, 8, effect_cloud_most_cells, "Cells across that volume, finest near the eye") USUAL(64, 192) SUBJECT(quality);
    uint32_t rays PARAMETER(parameter_unit_one, 0, 1U << 28U, "Rays traced through the ice of each deck for its halos, 0 for a smooth glow") USUAL(0, 1U << 25U) SUBJECT(quality);
    uint32_t frame SUPPLIED("Index that moves every sample, so frames average");
    float share PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Side of the drawn clouds over that of the picture") USUAL(0.25F, 1.0F) SUBJECT(quality);
    float interval SUPPLIED("Seconds since the picture before, 0 for a picture of its own");
    float half_life PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time in which half of an earlier picture is forgotten, 0 for a picture of its own") USUAL(0.0F, 0.2F) SUBJECT(quality);
    float deviations PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Deviations an earlier pixel may lie from its neighbors now") USUAL(1.0F, 2.0F) SUBJECT(quality);
    uint32_t averaged PARAMETER(
        parameter_unit_one, 0, effect_cloud_most_averaged, "Drawings with samples of their own whose mean a picture of its own shows, so a still holds no noise. 0 and 1 for one") USUAL(1, 16)
        SUBJECT(quality);
    uint32_t reserved;
} effect_cloud_drawing;

static_assert(sizeof(effect_cloud_drawing) == 88U && alignof(effect_cloud_drawing) == 8U && sizeof(effect_cloud_following) == 24U);

// --- [SOUNDINGS]

typedef enum __attribute__((flag_enum, enum_extensibility(closed))) effect_cloud_derived_flags : uint32_t {
    effect_cloud_derived_flags_none = 0U,
    effect_cloud_derived_flags_base MEANING("Where rising air turns to cloud, or where a layer is nearest to saturation") = 1U << 0U,
    effect_cloud_derived_flags_depth MEANING("Up to where a rising parcel is no warmer than the air around it, or where the moist layer ends") = 1U << 1U,
    effect_cloud_derived_flags_lean MEANING("Lean of updrafts, bend of streaks and slant of rain, from the change of wind with height") = 1U << 2U,
    effect_cloud_derived_flags_wind MEANING("Wind that carries the deck, as it blows in the middle of it") = 1U << 3U,
    effect_cloud_derived_flags_water MEANING("Water gained by the rise, and what the dry air beside takes up") = 1U << 4U,
    effect_cloud_derived_flags_ice MEANING("Heights at which drops start to freeze and the last has frozen") = 1U << 5U,
    effect_cloud_derived_flags_all = 63U
} effect_cloud_derived_flags;

// --- [OPERATIONS] ----------------------------------------------------------------------

#pragma clang assume_nonnull begin

[[gnu::nothrow]]
MEANING("The deck the air of a sounding forms. Rows rise, and the first stands on the ground, from which a deck counts its heights. Only what derived names is worked out, so every other number stays "
        "the author's") effect_cloud_deck effect_cloud_formed(const effect_cloud_deck* deck, const shading_weather_level* levels, size_t count, effect_cloud_derived_flags derived);

#pragma clang assume_nonnull end

#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif
