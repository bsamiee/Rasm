#pragma once

#include "graphics/imaging/patterns/density.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/light/transport.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "graphics/shading/weather.h"
#ifdef __METAL_VERSION__
#include "air.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/light/media.h"
#include "graphics/shading/numerics/special_functions.h"
#include "halos.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum {
    effect_cloud_most_steps = 256,
    effect_cloud_most_shadow_steps = 64,
    effect_cloud_most_near_steps = 6,
    effect_cloud_most_decks = 8,
    effect_cloud_most_stations = 256,
    effect_cloud_most_shades = 32
};

// --- [TYPES] ---------------------------------------------------------------------------

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [BODIES]

typedef enum __attribute__((enum_extensibility(closed))) effect_cloud_body : uint32_t {
    effect_cloud_body_updrafts MEANING("Rising thermals, from fair cumulus to a thunderhead with its anvil"),
    effect_cloud_body_sheet MEANING("A layer of cells, rolls or waves, from stratus to altocumulus"),
    effect_cloud_body_streaks MEANING("Ice or rain that falls from a head through the wind, and trails along a drawn line"),
    effect_cloud_body_volume MEANING("A signed distance or a density in a box, from solved smoke, a mesh, a sculpt or a scan"),
    effect_cloud_body_noise MEANING("Noise that thickens and thins, wound into a vortex where one is asked for")
} effect_cloud_body;

typedef struct effect_cloud_updrafts {
    float condensation PARAMETER(parameter_unit_meter, 0.0F, 20000.0F, "Mean height where rising air turns to cloud, about 125 m per kelvin between temperature and dew point") USUAL(300.0F, 2500.0F);
    float condensation_spread PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Largest change of that height with the moisture of an updraft") USUAL(30.0F, 200.0F);
    float growth PARAMETER(parameter_unit_meter, 10.0F, 20000.0F, "Rise of the tallest updraft above its base") USUAL(200.0F, 12000.0F);
    float growth_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the rise the weakest updraft lacks. Weak ones also mix more") USUAL(0.2F, 0.7F);
    float spacing PARAMETER(parameter_unit_meter, 10.0F, 100000.0F, "Mean distance between updrafts") USUAL(300.0F, 40000.0F);
    float radius PARAMETER(parameter_unit_meter, 5.0F, 25000.0F, "Radius of the widest updraft at its base, up to 0.8 of the spacing") USUAL(150.0F, 5000.0F);
    float widening PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Radius an updraft gains by entrainment for each meter it rises") USUAL(0.02F, 0.2F);
    float coverage PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of places holding an updraft");
    float wander PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Lean of single updrafts for each meter of rise") USUAL(0.0F, 0.2F);
    float succession PARAMETER(parameter_unit_one, 1.0F, 10.0F, "Distance between the thermals of one updraft in radii") USUAL(2.0F, 4.0F);
    float drift PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Sideways offset between successive thermals in radii") USUAL(0.1F, 0.4F);
    float pulse PARAMETER(parameter_unit_one, 0.0F, 0.4F, "Swelling at each thermal in radii") USUAL(0.05F, 0.2F);
    float anvil PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Radius of the anvil over that of its updraft, 0 for none. It ends at 0.75 of the spacing") USUAL(0.0F, 6.0F);
    float anvil_depth PARAMETER(parameter_unit_meter, 10.0F, 6000.0F, "Thickness of the anvil beside the updraft, a third of it at the rim") USUAL(600.0F, 3000.0F);
    float overshoot PARAMETER(parameter_unit_meter, 0.0F, 4000.0F, "Rise of the dome over the anvil") USUAL(0.0F, 1500.0F);
    float cap PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Thickness of the smooth cap in the air lifted over a top, 0 for none") USUAL(0.0F, 200.0F);
} effect_cloud_updrafts;

typedef enum __attribute__((enum_extensibility(closed))) effect_cloud_cells : uint32_t {
    effect_cloud_cells_closed MEANING("Cloud in the middle of each cell"),
    effect_cloud_cells_open MEANING("Cloud in the walls between cells")
} effect_cloud_cells;

typedef struct effect_cloud_sheet {
    float base PARAMETER(parameter_unit_meter, 0.0F, 20000.0F, "Mean height of the underside") USUAL(100.0F, 9000.0F);
    float base_spread PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Largest rise and fall of the underside") USUAL(0.0F, 100.0F);
    float depth PARAMETER(parameter_unit_meter, 1.0F, 8000.0F, "Thickness in the middle of a cell") USUAL(50.0F, 3000.0F);
    float cell PARAMETER(parameter_unit_meter, 10.0F, 100000.0F, "Mean width of a cell") USUAL(100.0F, 5000.0F);
    effect_cloud_cells cells;
    float gap PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Share of a cell's width left clear, 0 where neighbors join") USUAL(0.0F, 0.5F);
    float swelling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far a cell thins toward its edge, 0 for an even layer");
    float coverage PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of cells holding cloud");
    float roll PARAMETER(parameter_unit_one, 1.0F, 100.0F, "Length of a cell along its heading over its width") USUAL(1.0F, 20.0F);
    float heading PARAMETER(parameter_unit_radian, -6.2832F, 6.2832F, "Heading of long cells from x toward z");
    float wave PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the thickness held by the crests of waves, 1 to clear the troughs");
    float wavelength PARAMETER(parameter_unit_meter, 10.0F, 100000.0F, "Distance from one crest to the next") USUAL(300.0F, 20000.0F);
    float wave_heading PARAMETER(parameter_unit_radian, -6.2832F, 6.2832F, "Heading across the crests from x toward z");
    float breaking PARAMETER(parameter_unit_one, -2.0F, 2.0F, "Wavelengths a crest leans over from base to top, so it curls like surf") USUAL(0.0F, 0.6F);
    float hanging PARAMETER(parameter_unit_meter, 0.0F, 2000.0F, "Depth of the pouches under the base, 0 for none") USUAL(0.0F, 400.0F);
    float pouch PARAMETER(parameter_unit_meter, 10.0F, 10000.0F, "Mean width of a pouch") USUAL(200.0F, 1500.0F);
} effect_cloud_sheet;

typedef struct effect_cloud_streaks {
    metal_table_texture path MEANING("Points of drawn lines, x, y, z and radius in meters, one a texel. A radius below 0 lifts the pen after its point. None scatters heads");
    float head PARAMETER(parameter_unit_meter, 0.0F, 20000.0F, "Mean height the streaks fall from") USUAL(1500.0F, 12000.0F);
    float head_spread PARAMETER(parameter_unit_meter, 0.0F, 2000.0F, "Largest change of that height") USUAL(50.0F, 500.0F);
    float fall PARAMETER(parameter_unit_meter, 1.0F, 12000.0F, "Depth fallen before the last of it dries") USUAL(200.0F, 4000.0F);
    float spacing PARAMETER(parameter_unit_meter, 10.0F, 100000.0F, "Mean distance between heads") USUAL(500.0F, 10000.0F);
    float radius PARAMETER(parameter_unit_meter, 1.0F, 20000.0F, "Radius of the widest head") USUAL(50.0F, 1500.0F);
    float coverage PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of places holding a head");
    float roll PARAMETER(parameter_unit_one, 1.0F, 100.0F, "Length of a head along its heading over its width") USUAL(1.0F, 12.0F);
    float heading PARAMETER(parameter_unit_radian, -6.2832F, 6.2832F, "Heading of long heads from x toward z");
    packed_float2 lean PARAMETER(parameter_unit_one, -100.0F, 100.0F, "Meters crossed along x and z for each meter fallen, as the streak leaves its head") USUAL(-5.0F, 5.0F);
    packed_float2 bend PARAMETER(parameter_unit_one, -200.0F, 200.0F, "Change of that slope by the end of the fall, wind change over fall speed") USUAL(-20.0F, 20.0F);
    float thinning PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Width at the end of the fall over that of the head") USUAL(0.2F, 2.0F);
    float fading PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the matter gone by the end of the fall");
    float strand PARAMETER(parameter_unit_one, 1.0F, 100.0F, "Length of a filament down the fall over its width") USUAL(4.0F, 40.0F);
} effect_cloud_streaks;

typedef enum __attribute__((enum_extensibility(closed))) effect_cloud_grid : uint32_t {
    effect_cloud_grid_distance MEANING("Meters to the surface, below 0 inside"),
    effect_cloud_grid_density MEANING("Any density, whose surface stands at the threshold")
} effect_cloud_grid;

typedef struct effect_cloud_volume {
    metal_table_texture_3d grid MEANING("Cells of the box, x, then height, then z");
    packed_float3 lower MEANING("Lowest corner of the box in meters, before its turn");
    packed_float3 upper MEANING("Highest corner of the box in meters");
    float turn PARAMETER(parameter_unit_radian, -6.2832F, 6.2832F, "Turn of the box about its middle, from x toward z");
    float threshold PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Density at the surface, for a grid of densities");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 10000.0F, "Distance over which density rises from nothing to the threshold") USUAL(10.0F, 500.0F);
    effect_cloud_grid kind;
} effect_cloud_volume;

typedef struct effect_cloud_noise {
    imaging_noise_density density MEANING("Noise over places of its own, one place to each scale in meters");
    float base PARAMETER(parameter_unit_meter, 0.0F, 20000.0F, "Height of the underside") USUAL(100.0F, 9000.0F);
    float depth PARAMETER(parameter_unit_meter, 1.0F, 12000.0F, "Thickness of the layer the noise fills") USUAL(100.0F, 4000.0F);
    float scale PARAMETER(parameter_unit_meter, 1.0F, 1.0e6F, "Meters to one place of the noise") USUAL(500.0F, 200000.0F);
    float softness PARAMETER(parameter_unit_meter, 1.0F, 10000.0F, "Distance over which density rises from half to full") USUAL(50.0F, 1000.0F);
    uint32_t upright MEANING("1 to stand its picture up along height, 0 to lay it over the ground, where a vortex turns like a storm");
} effect_cloud_noise;

// --- [EDGE_AND_MATTER]

typedef struct effect_cloud_edge {
    float turbulence PARAMETER(parameter_unit_meter, 1.0F, 10000.0F, "Size of the largest billows") USUAL(150.0F, 2500.0F);
    float protrusion PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height of a billow over its size") USUAL(0.0F, 0.7F);
    float roughness PARAMETER(parameter_unit_one, 0.5F, 2.0F, "Power of size that billow height follows. The surface dimension is 3 less this") USUAL(0.65F, 1.2F);
    float intermittency PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread in how lively the billows on each billow are") USUAL(0.2F, 0.6F);
    float refinement PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift from large to small billows and to crisp edges between base and top") USUAL(0.0F, 0.6F);
    float mixing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the surface where dry air has mixed in. 0 costs nothing") USUAL(0.2F, 0.8F);
    float mixing_depth PARAMETER(parameter_unit_meter, 0.0F, 2000.0F, "Depth dry air reaches there") USUAL(50.0F, 300.0F);
    float interface PARAMETER(parameter_unit_meter, 0.1F, 1000.0F, "Depth over which water rises from the edge of a billow to 63 % of what the parcel holds") USUAL(10.0F, 50.0F);
    float curl PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Turn of the eddies that wind shreds up") USUAL(0.1F, 0.4F);
    float stretch PARAMETER(parameter_unit_one, 1.0F, 40.0F, "Length of a shred across the ground over its height") USUAL(1.0F, 12.0F);
} effect_cloud_edge;

typedef struct effect_cloud_matter {
    float condensate PARAMETER(parameter_unit_kilogram_per_meter_to_the_fourth, 0.0F, 1.0F, "Water gained for each meter above the base, up to 2.0e-6 in undiluted air") USUAL(0.5e-6F, 2.0e-6F);
    float water PARAMETER(parameter_unit_kilogram_per_cubic_meter, 0.0F, 5.0e-3F, "Most water and ice the cloud holds") USUAL(0.02e-3F, 2.0e-3F);
    float deficit PARAMETER(parameter_unit_kilogram_per_cubic_meter, 0.0F, 5.0e-3F, "Water the surrounding air takes up before it is saturated") USUAL(0.0F, 1.0e-3F);
    float diameter PARAMETER(parameter_unit_meter, 1.5e-6F, 3.0e-3F, "Width of a drop. Large ones narrow the silver rim and turn a fog bow into a rainbow") USUAL(8.0e-6F, 30.0e-6F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of those widths over their mean. Even drops ring the sun with a corona") USUAL(0.05F, 0.4F);
    float freezing PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Height at which drops begin to turn to ice") USUAL(3000.0F, 9000.0F);
    float glaciation PARAMETER(parameter_unit_meter, 0.0F, 10000.0F, "Rise over which the last of them freeze") USUAL(500.0F, 4000.0F);
    float crystal PARAMETER(parameter_unit_meter, 5.0e-6F, 5.0e-3F, "Width a crystal takes light over") USUAL(20.0e-6F, 200.0e-6F);
    float plates PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of crystals that fall as level plates, which stand sun dogs and pillars beside the halo");
    float columns PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share that fall as level columns, which draw tangent arcs. The rest tumble");
    float tilt PARAMETER(parameter_unit_radian, 0.0F, 1.5F, "Deviation of those from level") USUAL(0.005F, 0.2F);
    float rain PARAMETER(parameter_unit_millimeter_per_hour, 0.0F, 500.0F, "Rain that leaves the base") USUAL(0.0F, 50.0F);
    float rain_reach PARAMETER(parameter_unit_meter, 0.0F, 20000.0F, "Depth under the base at which the last of it has dried") USUAL(300.0F, 4000.0F);
    packed_float2 rain_slant PARAMETER(parameter_unit_one, -20.0F, 20.0F, "Meters the rain crosses along x and z for each meter it falls") USUAL(-2.0F, 2.0F);
} effect_cloud_matter;

// --- [TIME_AND_PLACE]

typedef struct effect_cloud_life {
    float time MEANING("Seconds since the clock of the deck started");
    float begun PARAMETER(parameter_unit_second, -INFINITY, INFINITY, "Time the first cloud is born");
    float staggered PARAMETER(parameter_unit_second, 0.0F, 1.0e6F, "Time between the first birth and the last") USUAL(0.0F, 7200.0F);
    float growing PARAMETER(parameter_unit_second, 0.0F, 1.0e6F, "Time a cloud takes to its full height, 0 for clouds born whole") USUAL(0.0F, 14400.0F);
    float lasting PARAMETER(parameter_unit_second, 0.0F, 1.0e6F, "Time from its birth to its end, the last two fifths spent breaking up. 0 for one that stays") USUAL(600.0F, 14400.0F);
    uint32_t renewed MEANING("1 where another cloud is born in the place of each that ends");
} effect_cloud_life;

typedef struct effect_cloud_site {
    float cover PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the coverage");
    float growth PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Height or thickness over the stated one") USUAL(0.0F, 1.0F);
    float lift PARAMETER(parameter_unit_meter, -10000.0F, 10000.0F, "Rise of the base") USUAL(-500.0F, 500.0F);
    float water PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Water over the stated one") USUAL(0.0F, 1.0F);
    float refinement PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Refinement over the stated one") USUAL(0.0F, 1.0F);
} effect_cloud_site;

typedef struct effect_cloud_places {
    metal_table_texture answered MEANING("Cover, growth, lift and water over the ground, as effect_cloud_placing writes them, none for the numbers of the site");
    metal_table_texture refined MEANING("Refinement over the ground");
    effect_cloud_site site MEANING("Numbers over all the ground, each of which can follow a field through its curve");
    packed_float2 lower MEANING("Corner of the ground those pictures cover, in meters of the deck along x and z");
    packed_float2 upper MEANING("Its far corner");
    packed_float2 lifts MEANING("Least and greatest lift, where the site follows a field");
    float tallest PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Greatest growth, where the site follows a field");
    packed_float2 center PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Middle of the group on the ground, x and z");
    float extent PARAMETER(parameter_unit_meter, 10.0F, INFINITY, "Distance over which the group weakens to 1/e") USUAL(1000.0F, 1.0e9F);
} effect_cloud_places;

// --- [LOOK]

typedef struct effect_cloud_paint {
    imaging_density_transfer look MEANING("Ramps in place of the light the matter scatters, none to keep it. Its step toward the light follows the sun over one billow at 0");
    float air PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the air in front drawn over painted matter. 0 keeps every color as it is painted");
    float start PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance from the eye at which the matter starts to show");
    float cutoff PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance from the eye beyond which it is left out, 0 for none");
} effect_cloud_paint;

// --- [DECKS]

typedef struct effect_cloud_deck {
    effect_cloud_places places;

    union {
        effect_cloud_updrafts updrafts;
        effect_cloud_sheet sheet;
        effect_cloud_streaks streaks;
        effect_cloud_volume volume;
        effect_cloud_noise noise;
    };

    effect_cloud_edge edge;
    effect_cloud_matter matter;
    effect_cloud_life life;
    effect_cloud_body body MEANING("Which of the bodies above the deck holds");
    uint32_t seed MEANING("Draw of the population");
    packed_float2 travel MEANING("Meters from the eye to the origin of the deck along x and z, which wind and a moving camera change");
    packed_float2 lean PARAMETER(parameter_unit_one, -20.0F, 20.0F, "Meters the body crosses along x and z for each meter it rises, wind change over updraft speed") USUAL(-2.0F, 2.0F);
    effect_cloud_paint paint;
} effect_cloud_deck;

typedef struct effect_cloud_march {
    metal_march_parameters march;
    float reach PARAMETER(parameter_unit_meter, 1.0F, 1.0e6F, "Farthest distance drawn") USUAL(20000.0F, 300000.0F);
    uint32_t decks PARAMETER(parameter_unit_one, 0, effect_cloud_most_decks, "Decks given, in any order");
    uint32_t shadow_steps PARAMETER(parameter_unit_one, 1, effect_cloud_most_shadow_steps, "Steps through a whole deck toward the light, for the stored depths") USUAL(12, 32);
    uint32_t near_steps PARAMETER(parameter_unit_one, 1, effect_cloud_most_near_steps, "Steps toward the light before the stored depths take over") USUAL(3, 6);
    float shadow_growth PARAMETER(parameter_unit_one, 0.125F, 8.0F, "Exponent of distance over the steps toward a light") USUAL(1.0F, 3.0F);
    uint32_t rays PARAMETER(parameter_unit_one, 0, 1U << 28U, "Rays traced through the ice of each deck for its halos, 0 for a smooth glow") USUAL(0, 1U << 25U);
    uint32_t frame MEANING("Index that moves every sample, so frames average");
    metal_seed_parameters seed;
} effect_cloud_march;

#ifndef __METAL_VERSION__
typedef struct effect_cloud_following {
    const void* _Nullable chain MEANING("Fields that numbers of the deck's site follow, as field_graph_lower writes them, over x to the right and z down in meters. Null for none");
    uint64_t bytes MEANING("Length of the chain");
    const uint64_t* _Nullable pictures MEANING("Resource IDs of the pictures it reads, in the order of their numbers");
    uint32_t picture_count;
    uint32_t cells PARAMETER(parameter_unit_one, 16, 4096, "Texels along each side of the ground it covers") USUAL(128, 1024);
    float time PARAMETER(parameter_unit_second, -INFINITY, INFINITY, "Time the fields are read at");
    uint32_t reserved;
} effect_cloud_following;

typedef struct effect_cloud_drawing {
    const effect_cloud_deck* _Nullable decks MEANING("Decks of the sky, as many as the march counts, null for none");
    const effect_cloud_following* _Nullable following MEANING("What the site of each deck follows, one for each deck, null where none follows a field");
    effect_cloud_march march;
    uint32_t cells PARAMETER(parameter_unit_one, 8, 512, "Cells across the volume that holds the shade of a deck") USUAL(64, 192);
    float share PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Side of the drawn clouds over that of the picture") USUAL(0.25F, 1.0F);
    float half_life PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time in which half of an earlier picture is forgotten, 0 for a picture of its own") USUAL(0.0F, 0.2F);
    float deviations PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Deviations an earlier pixel may lie from its neighbors now") USUAL(1.0F, 2.0F);
} effect_cloud_drawing;
#endif

typedef struct effect_cloud_shade {
    packed_float3 toward MEANING("Unit direction toward the light, y up");
    float ground MEANING("Radius of the planet");
    float reach;
    uint32_t steps;
    float growth;
} effect_cloud_shade;

typedef struct effect_cloud_frame {
    shading_camera_view view MEANING("Camera over the ground under the eye, in meters. Its lens states the whole picture");
    packed_float2 corner MEANING("Pixel of the whole picture at the corner of this one");
    packed_float2 pitch MEANING("Pixels of the whole picture along one of this one");
    packed_float2 travel MEANING("Travel of each deck")[effect_cloud_most_decks];
    float time MEANING("Seconds on the clock of the picture");
    float ground;
} effect_cloud_frame;

static_assert(
    sizeof(effect_cloud_updrafts) == 64U && sizeof(effect_cloud_sheet) == 64U && sizeof(effect_cloud_streaks) == 72U && sizeof(effect_cloud_volume) == 48U && sizeof(effect_cloud_noise) == 344U);
static_assert(sizeof(effect_cloud_edge) == 40U && sizeof(effect_cloud_matter) == 60U && sizeof(effect_cloud_life) == 24U && sizeof(effect_cloud_places) == 80U);
static_assert(sizeof(effect_cloud_paint) == 88U && alignof(effect_cloud_paint) == 8U && __builtin_offsetof(effect_cloud_paint, air) == 72U);
static_assert(sizeof(effect_cloud_deck) == 664U && alignof(effect_cloud_deck) == 8U && __builtin_offsetof(effect_cloud_deck, edge) == 424U && __builtin_offsetof(effect_cloud_deck, paint) == 576U);
static_assert(sizeof(effect_cloud_march) == 56U && sizeof(effect_cloud_shade) == 28U && sizeof(effect_cloud_frame) == sizeof(shading_camera_view) + 88U);

#ifndef __METAL_VERSION__
static_assert(sizeof(effect_cloud_drawing) == 88U && alignof(effect_cloud_drawing) == 8U && __builtin_offsetof(effect_cloud_drawing, cells) == 72U && sizeof(effect_cloud_following) == 40U);
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

struct Cloud_sample {
    float water;
    float clearance;
    float height;
    float rain;
};

struct Cloud_traits {
    metal::float3x4 held;

    static auto of(const float base, const float top, const float weakness, const float ragged, const float billowing, const float water, const float refinement, const float3 at) -> Cloud_traits {
        return {metal::float3x4(float4(base, top, weakness, ragged), float4(billowing, water, refinement, 0.0F), float4(at, 0.0F))};
    }

    auto base() const -> float { return held[0].x; }

    auto top() const -> float { return held[0].y; }

    auto weakness() const -> float { return held[0].z; }

    auto ragged() const -> float { return held[0].w; }

    auto billowing() const -> float { return held[1].x; }

    auto water() const -> float { return held[1].y; }

    auto refinement() const -> float { return held[1].z; }

    auto at() const -> float3 { return held[2].xyz; }

    auto textured(const float weakness, const float billowing) const -> Cloud_traits { return of(base(), top(), weakness, 0.0F, billowing, water(), refinement(), at()); }

    friend auto operator*(const float share, const Cloud_traits traits) -> Cloud_traits { return {share * traits.held}; }

    friend auto operator+(const Cloud_traits first, const Cloud_traits second) -> Cloud_traits { return {first.held + second.held}; }
};

struct Cloud_surface {
    float distance;
    Cloud_traits traits;

    static auto of(const Shape_join<Cloud_traits> join) -> Cloud_surface { return {join.contour().distance, join.mixed()}; }
};

struct Cloud_age {
    float fullness;
    float ended;
    uint cycle;

    static auto of(const effect_cloud_life life, const float draw) -> Cloud_age {
        constexpr float ripe = 0.6F;
        const float since = life.time - life.begun - life.staggered * draw;
        const bool renewed = life.renewed != 0U && life.lasting > 0.0F;
        const float cycle = renewed ? metal::floor(since / life.lasting) : 0.0F;
        const float age = since - cycle * life.lasting;
        const float risen = life.growing > 0.0F ? metal::saturate(age / life.growing) : 1.0F;
        const float broken = life.lasting > 0.0F ? metal::smoothstep(ripe, 1.0F, age / life.lasting) : 0.0F;
        const bool alive = (renewed || since >= 0.0F) && broken < 1.0F;
        return {alive ? risen * (2.0F - risen) : 0.0F, broken, as_type<uint>(int(cycle))};
    }

    auto field(const uint seed) const -> uint { return cycle == 0U ? seed : branch(seed, cycle); }
};

struct Cloud_place {
    float share;
    float cover;
    float growth;
    float lift;
    float water;
    float refinement;

    [[gnu::always_inline]] static auto of(const device effect_cloud_deck& deck, const float2 place) -> Cloud_place {
        const effect_cloud_places places = deck.places;
        const float share = metal::exp(-metal::length_squared((place - float2(places.center)) / places.extent));
        const auto read = [&](const metal_table_texture answers) {
            const float2 across = metal::saturate((place - float2(places.lower)) / (float2(places.upper) - float2(places.lower)));
            return bilinear(answers, across * float2(texture_extent(answers)));
        };
        const auto stated = [&] { return Cloud_place{share, places.site.cover, places.site.growth, places.site.lift, places.site.water, places.site.refinement}; };
        const auto followed = [&] {
            const float4 answers = read(places.answered);
            return Cloud_place{share, answers.x, answers.y, answers.z, answers.w, read(places.refined).x};
        };
        return metal::is_null_texture(places.answered) ? stated() : followed();
    }
};

struct Lobe {
    float height;
    float vigor;
};

struct Lobe_family {
    float least_radius;
    float most_radius;
    float datum;
};

struct Population_family {
    float least_place;
    float place_range;
    float least_share;
    float least_radius;
};

struct Updraft_family {
    float crown;
    float widest;
    float shortest;
    float joint;
    float widest_anvil;
    float anvil_drag;
    float anvil_reach;
    float anvil_rim;
    float anvil_billowing;
    float anvil_weakness;
    float cap_height;
    float cap_billowing;
};

struct Mixing_law {
    float patch_size;
    float draw_reach;
    float calm;
    float detached;
    float torn;
    float dilution;
    float air_size;
    float air_height;
    float air_gain;
    float torn_depth;
    float clear_depth;
    float dense_depth;
    float ragged;
};

struct Refinement_law {
    float flattening;
    float gain;
    float crispness;
    float pixel_edge;
};

struct Stride_law {
    float clear;
    float inside;
    float edge;
    float depth;
    float buried;
    float seen;
    float raining;
};

constexpr constant uint cloud_facing_octaves = 5U;
constexpr constant uint cloud_neighbors = 9U;
constexpr constant float cloud_clear_step = 0.25F;
constexpr constant Stride_law cloud_strides{.clear = 0.28F, .inside = 0.35F, .edge = 0.3F, .depth = 0.8F, .buried = 0.25F, .seen = 0.5F, .raining = 0.1F};
constexpr constant metal_medium_droplets cloud_drops{.diameter = 20.0e-6F, .content = 1.0F, .liquid_density = 1000.0F, .liquid_ior = 1.333F, .liquid_absorption = {0.264F, 0.0565F, 0.0101F}};
constexpr constant metal_medium_droplets cloud_crystals{.diameter = 50.0e-6F, .content = 1.0F, .liquid_density = 917.0F, .liquid_ior = 1.31F, .liquid_absorption = {0.2F, 0.06F, 0.015F}};
constexpr constant metal_phase_parameters cloud_crystal_lobes{.first = {.asymmetry = 0.88F, .alpha = 0.0F}, .second = {.asymmetry = 0.0F, .alpha = 0.0F}, .share = 0.13F};
constexpr constant float cloud_undiffracted = 0.5F;
constexpr constant Lobe_family cloud_lobes{.least_radius = 0.45F, .most_radius = 0.85F, .datum = 0.25F};
constexpr constant Population_family cloud_population{.least_place = 0.25F, .place_range = 0.5F, .least_share = 0.05F, .least_radius = 0.55F};
constexpr constant Updraft_family cloud_towers{
    .crown = 0.6F,
    .widest = 0.8F,
    .shortest = 0.3F,
    .joint = 0.3F,
    .widest_anvil = 0.75F,
    .anvil_drag = 0.35F,
    .anvil_reach = 1.3F,
    .anvil_rim = 0.35F,
    .anvil_billowing = 0.3F,
    .anvil_weakness = 0.6F,
    .cap_height = 1.15F,
    .cap_billowing = 0.05F
};
constexpr constant Mixing_law cloud_mixing{
    .patch_size = 1.7F,
    .draw_reach = 3.0F,
    .calm = 0.5F,
    .detached = 0.30F,
    .torn = 0.55F,
    .dilution = 0.72F,
    .air_size = 0.45F,
    .air_height = 1.24F,
    .air_gain = 0.62F,
    .torn_depth = 2.5F,
    .clear_depth = 1.6F,
    .dense_depth = 3.0F,
    .ragged = 0.6F
};
constexpr constant Refinement_law cloud_refinement{.flattening = 0.5F, .gain = 0.4F, .crispness = 0.5F, .pixel_edge = 0.7F};
constexpr constant metal::float3x3 cloud_octave_turn(float3(0.80F, 0.36F, -0.48F), float3(0.0F, 0.80F, 0.60F), float3(0.60F, -0.48F, 0.64F));

enum class Cloud_stream : uint { patches = 11U, moisture = 13U, billows = 20U, eddies = 41U, shreds = 50U, cells = 60U, pouches = 61U, crests = 62U, heads = 63U, births = 64U };

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [POPULATION]

template <typename T>
static inline auto signed_draw(const T draw) -> T {
    return 2.0F * draw - 1.0F;
}

static inline auto lobes(const float3 point, const uint field) -> Lobe {
    const Lattice<3> lattice = lattice_at(point);
    constexpr uint4 x(0U, 1U, 0U, 1U);
    constexpr uint4 y(0U, 0U, 1U, 1U);
    const uint3 cell = as_type<uint3>(lattice.cell);
    const uint4 columns = mixed_word(mixed_word(cell_root(field) + cell.x + x) + cell.y + y);
    const auto plane = [&](const uint z) {
        const uint4 words = mixed_word(columns + cell.z + z);
        const auto draw = [&](const int lane) { return unit_draws(cell_word(words, lane)); };
        const float4 radius = metal::mix(float4(cloud_lobes.least_radius), float4(cloud_lobes.most_radius), draw(3));
        const float4 up = draw(1);
        const auto squared = [&](const float4 offset, const float4 direction) {
            const float4 away = offset - (1.0F - radius) * signed_draw(direction);
            return away * away;
        };
        const float4 reach = squared(lattice.local.x - float4(x), draw(0)) + squared(lattice.local.y - float4(y), up) + squared(float4(lattice.local.z - float(z)), draw(2));
        const float4 height = radius * metal::saturate(1.0F - reach / (radius * radius));
        const float4 square = height * height;
        const float4 share = square * square * square;
        const float2 peaks = metal::max(height.xy, height.zw);
        return float3(metal::max(peaks.x, peaks.y), metal::dot(share, up), metal::dot(share, float4(1.0F)));
    };
    const float3 low = plane(0U);
    const float3 high = plane(1U);
    const float2 energy = low.yz + high.yz + float2(0.5F, 1.0F) * FLT_EPSILON;
    return {metal::max(low.x, high.x), energy.x / energy.y};
}

static inline auto cloud_stream(const uint seed, const Cloud_stream stream) -> uint { return seed + uint(stream); }

static inline auto cloud_neighbor(const int2 home, const uint index) -> int2 { return home + int2(int(index % 3U), int(index / 3U)) - 1; }

static inline auto cloud_site(const int2 cell, const float2 draw) -> float2 { return float2(cell) + cloud_population.least_place + cloud_population.place_range * draw; }

static inline auto cloud_age(const effect_cloud_life life, const int2 cell, const uint seed) -> Cloud_age {
    return Cloud_age::of(life, life.staggered > 0.0F ? unit_draws(int3(cell, 0), cloud_stream(seed, Cloud_stream::births)).x : 0.0F);
}

static inline auto cloud_level_noise(const float2 at, const uint seed, const Cloud_stream stream) -> float { return gradient_noise(at, branch(0U, cloud_stream(seed, stream))) / noise_deviation; }

static inline auto box_distance(const float2 beyond) -> float { return metal::min(metal::max(beyond.x, beyond.y), 0.0F) + metal::length(metal::max(beyond, 0.0F)); }

static inline auto turned_onto(const float2 place, const float2 heading) -> float2 { return float2(metal::dot(place, heading), wedge(heading, place)); }

[[gnu::always_inline]] static inline auto updrafts(const float3 point, const device effect_cloud_deck& deck) -> Cloud_surface {
    constexpr Updraft_family family = cloud_towers;
    const effect_cloud_updrafts body = deck.updrafts;
    const effect_cloud_life life = deck.life;
    const float2 slant(deck.lean);
    const float2 downwind = safe_normalize(slant);
    const float2 place = point.xz - slant * (point.y - body.condensation);
    const int2 home = int2(metal::floor(place / body.spacing));
    const Shape_join<Cloud_traits> none{family.joint * body.radius, {}};
    return Cloud_surface::of(fold(Steps<cloud_neighbors>(), none, [&](const uint index, const Shape_join<Cloud_traits> held) {
        const int2 cell = cloud_neighbor(home, index);
        const Cloud_age age = cloud_age(life, cell, deck.seed);
        const uint field = age.field(deck.seed);
        const float4 draw = unit_draws(int3(cell, 0), field);
        const float2 site = cloud_site(cell, draw.xy) * body.spacing;
        const Cloud_place here = Cloud_place::of(deck, site);
        const auto risen = [&] {
            const float4 rise = unit_draws(int3(cell, 1), field);
            const float tallest = body.growth * here.growth;
            const float top = tallest * here.share * age.fullness * (1.0F - body.growth_spread * rise.x);
            const float low = body.radius * metal::mix(cloud_population.least_radius, 1.0F, draw.w) * metal::sqrt(here.share * age.fullness) * (1.0F - 0.4F * age.ended);
            const float high = metal::min(family.crown * low + body.widening * top, family.widest * body.spacing);
            const float level = body.condensation + signed_draw(rise.w) * body.condensation_spread + here.lift + family.shortest * age.ended * top;
            const float up = point.y - level;
            const float3 turn = math_tau * (up / (body.succession * low) + float3(rise.yz, draw.w));
            const float2 phase = math_tau * rise.yz;
            const float2 bent = body.wander * signed_draw(rise.yz) * metal::max(up, 0.0F);
            const float2 sway = body.drift * low * float2(metal::sin(turn.x) - metal::sin(phase.x), metal::cos(turn.y) - metal::cos(phase.y));
            const float2 away = place - site - bent + sway;
            const float across = metal::length(away);
            const float swelled = capsule(float2(0.0F), float2(0.0F, metal::max(top - high, family.shortest * low)), low, high)(across, up).distance - body.pulse * low * metal::cos(turn.z);
            const Cloud_traits tower =
                Cloud_traits::of(level, level + tallest, metal::mix(rise.x, 1.0F, age.ended), body.condensation_spread, 1.0F, here.water * (1.0F - age.ended), here.refinement, point);
            const auto shed = [&](const Shape_join<Cloud_traits> under) {
                const float reach = metal::min(body.anvil * low * metal::smoothstep(0.5F, 0.9F, top / tallest), family.widest_anvil * body.spacing);
                const float2 beside = away - (family.anvil_drag * reach) * downwind;
                const float out = metal::length(beside - (metal::dot(beside, downwind) * (1.0F - 1.0F / family.anvil_reach)) * downwind);
                const float half_depth = 0.5F * body.anvil_depth * metal::mix(1.0F, family.anvil_rim, metal::saturate(out / metal::max(reach, FLT_MIN)));
                const float anvil = box_distance(float2(out - reach, metal::abs(up - top + body.overshoot + half_depth) - half_depth));
                return reach > low ? under.joined({anvil, float2(0.0F)}, tower.textured(family.anvil_weakness, family.anvil_billowing)) : under;
            };
            const auto veiled = [&](const Shape_join<Cloud_traits> under) {
                const float crown = up - top + high;
                const float shell = metal::abs(metal::length(float2(across, crown)) - family.cap_height * high) - 0.5F * body.cap;
                return under.joined({metal::max(shell, 0.4F * high - crown), float2(0.0F)}, tower.textured(0.0F, family.cap_billowing));
            };
            const auto grown = held.joined({swelled, float2(0.0F)}, tower);
            const auto spread = body.anvil > 0.0F ? shed(grown) : grown;
            return body.cap > 0.0F ? veiled(spread) : spread;
        };
        return draw.z < body.coverage * here.cover && here.share > cloud_population.least_share && age.fullness > 0.0F ? risen() : held;
    }));
}

[[gnu::always_inline]] static inline auto sheet(const float3 point, const device effect_cloud_deck& deck) -> Cloud_surface {
    struct Cell {
        float2 offset;
        int2 index;
        float chance;
    };

    struct Layer {
        float side;
        float swell;
        int2 cell;
    };

    const effect_cloud_sheet body = deck.sheet;
    const uint field = cloud_stream(deck.seed, Cloud_stream::cells);
    const float2 place = point.xz - float2(deck.lean) * (point.y - body.base);
    const Cloud_place here = Cloud_place::of(deck, place);
    const float2 along = bearing(body.heading);
    const float2 local = turned_onto(place, along) / (body.cell * float2(body.roll, 1.0F));
    const int2 home = int2(metal::floor(local));
    const auto celled = [&] {
        const auto cell_at = [&](const uint index) {
            const int2 cell = cloud_neighbor(home, index);
            const float4 draw = unit_draws(int3(cell, 0), field);
            return Cell{cloud_site(cell, draw.xy) - local, cell, draw.z};
        };
        const auto clouded = [&](const Cell cell) {
            const float2 middle = (local + cell.offset) * body.cell * float2(body.roll, 1.0F);
            const Cloud_place there = Cloud_place::of(deck, middle.x * along + middle.y * float2(-along.y, along.x));
            return cell.chance < body.coverage * there.cover * there.share;
        };
        const Cell nearest = fold(Steps<cloud_neighbors>(), Cell{float2(FLT_MAX, 0.0F), home, 1.0F}, [&](const uint index, const Cell held) {
            const Cell next = cell_at(index);
            return metal::length_squared(next.offset) < metal::length_squared(held.offset) ? next : held;
        });
        const bool filled = clouded(nearest);
        const float2 edges = fold(Steps<cloud_neighbors>(), float2(1.0F), [&](const uint index, const float2 held) {
            const Cell next = cell_at(index);
            const float2 across = next.offset - nearest.offset;
            const auto measured = [&] {
                const float reach = 0.5F * metal::dot(nearest.offset + next.offset, metal::normalize(across));
                const bool bounding = filled ? body.gap > 0.0F || !clouded(next) : clouded(next);
                return float2(metal::min(held.x, reach), bounding ? metal::min(held.y, reach) : held.y);
            };
            return metal::any(next.index != nearest.index) ? measured() : held;
        });
        const auto rounded = [&](const float share) { return metal::mix(1.0F, metal::sqrt(share * (2.0F - share)), body.swelling); };
        const auto closed = [&] {
            const float clear = 0.5F * body.gap;
            return Layer{(filled ? clear - edges.y : clear + edges.y) * body.cell, rounded(metal::saturate((edges.x - clear) / (0.5F - clear))), nearest.index};
        };
        const auto open = [&] {
            const float wall = 0.5F * (1.0F - body.gap);
            return Layer{(filled ? edges.x - wall : edges.x + wall) * body.cell, rounded(metal::saturate(1.0F - edges.x / wall)), nearest.index};
        };
        return body.cells == effect_cloud_cells_open ? open() : closed();
    };
    const metal_table_texture answered = deck.places.answered;
    const bool whole =
        body.cells == effect_cloud_cells_closed && body.gap <= 0.0F && body.swelling <= 0.0F && body.coverage * here.cover >= 1.0F && here.share > 0.99F && metal::is_null_texture(answered);
    const Layer layer = whole ? Layer{-body.cell, 1.0F, int2(0)} : celled();
    const Cloud_age age = cloud_age(deck.life, layer.cell, deck.seed);
    const float rise = (point.y - body.base) / body.depth;
    const auto crested = [&] {
        const float wander = 0.2F * cloud_level_noise(place / (4.0F * body.wavelength), deck.seed, Cloud_stream::crests);
        const float crest = 0.5F + 0.5F * metal::cospi(2.0F * (metal::dot(place, bearing(body.wave_heading)) / body.wavelength + wander - body.breaking * rise));
        return metal::mix(1.0F, metal::smoothstep(0.1F, 0.9F, crest), body.wave);
    };
    const float crest = body.wave > 0.0F ? crested() : 1.0F;
    const float side = metal::max(layer.side, body.wave > 0.0F ? M_1_PI_F * (0.5F - crest) * body.wavelength : -FLT_MAX);
    const auto pouches = [&] { return body.hanging * lobes(float3(place.x, 0.5F * body.pouch, place.y) / body.pouch, cloud_stream(deck.seed, Cloud_stream::pouches)).height; };
    const float uneven = body.base_spread > 0.0F ? body.base_spread * cloud_level_noise(place / (3.0F * body.cell), deck.seed, Cloud_stream::moisture) : 0.0F;
    const float low = body.base + here.lift + uneven - (body.hanging > 0.0F ? pouches() : 0.0F);
    const float half_depth = 0.5F * body.depth * here.growth * age.fullness * layer.swell * crest;
    const float distance = box_distance(float2(side, metal::abs(point.y - low - half_depth) - half_depth));
    const Cloud_traits traits = Cloud_traits::of(low - body.base_spread, low + body.depth, age.ended, body.base_spread, 1.0F, here.water * (1.0F - age.ended), here.refinement, point);
    return {age.fullness > 0.0F && here.cover > 0.0F ? distance : INFINITY, traits};
}

[[gnu::always_inline]] static inline auto streaks(const float3 point, const device effect_cloud_deck& deck) -> Cloud_surface {
    const effect_cloud_streaks body = deck.streaks;
    const float2 lean(body.lean);
    const float2 bend(body.bend);
    const auto trailed = [&](const float drop) { return point.xz - drop * (lean + (0.5F * drop / body.fall) * bend); };
    const auto strand = [&](const float2 offset, const float level, const float radius, const Cloud_place here, const Cloud_age age) {
        const float drop = metal::max(level - point.y, 0.0F);
        const float fallen = metal::saturate(drop / body.fall);
        const float size = radius * metal::mix(1.0F, body.thinning, fallen);
        const float upright = metal::rsqrt(1.0F + metal::length_squared(lean + fallen * bend));
        const float round = metal::length(float2(metal::length(offset), metal::max(point.y - level, 0.0F))) - size;
        const float distance = metal::max(drop > 0.0F ? round * upright : round, drop - body.fall);
        const float2 beside = trailed(drop);
        const float kept = here.water * (1.0F - body.fading * fallen) * (1.0F - age.ended);
        return Cloud_surface{
            distance,
            Cloud_traits::of(level - body.fall,
                level + radius,
                metal::mix(0.3F, 1.0F, metal::max(fallen, age.ended)),
                0.0F,
                1.0F - 0.7F * fallen,
                kept,
                here.refinement,
                float3(beside.x, point.y / body.strand, beside.y))
        };
    };
    const auto laid = [](const Shape_join<Cloud_traits> held, const Cloud_surface next) { return held.joined({next.distance, float2(0.0F)}, next.traits); };
    const Shape_join<Cloud_traits> none{0.5F * body.radius, {}};
    const auto scattered = [&] {
        const uint field = cloud_stream(deck.seed, Cloud_stream::heads);
        const float2 along = bearing(body.heading);
        const int2 home = int2(metal::floor(trailed(metal::max(body.head - point.y, 0.0F)) / body.spacing));
        return fold(Steps<cloud_neighbors>(), none, [&](const uint index, const Shape_join<Cloud_traits> held) {
            const int2 cell = cloud_neighbor(home, index);
            const Cloud_age age = cloud_age(deck.life, cell, deck.seed);
            const float4 draw = unit_draws(int3(cell, 0), age.field(field));
            const float2 site = cloud_site(cell, draw.xy) * body.spacing;
            const Cloud_place here = Cloud_place::of(deck, site);
            const auto headed = [&] {
                const float level = body.head + signed_draw(unit_draws(int3(cell, 1), age.field(field)).x) * body.head_spread + here.lift;
                const float radius = body.radius * metal::mix(cloud_population.least_radius, 1.0F, draw.w) * metal::sqrt(here.share * here.growth * age.fullness);
                const float2 offset = turned_onto(trailed(metal::max(level - point.y, 0.0F)) - site, along) / float2(body.roll, 1.0F);
                return laid(held, strand(offset, level, radius, here, age));
            };
            return draw.z < body.coverage * here.cover && here.share > cloud_population.least_share && age.fullness > 0.0F ? headed() : held;
        });
    };
    const auto drawn = [&] {
        const metal_table_texture path = body.path;
        return fold(Steps<effect_cloud_most_stations>(metal::subsat(path.get_width(), 1U)), none, [&](const uint index, const Shape_join<Cloud_traits> held) {
            const float4 from = path.read(uint2(index, 0U));
            const float4 to = path.read(uint2(index + 1U, 0U));
            const float2 run = to.xz - from.xz;
            const float share = metal::saturate(safe_div(metal::dot(trailed(metal::max(from.y - point.y, 0.0F)) - from.xz, run), metal::length_squared(run)));
            const float3 nearest = metal::mix(from.xyz, to.xyz, share);
            const float radius = metal::mix(from.w, metal::abs(to.w), share);
            const Cloud_place here = Cloud_place::of(deck, nearest.xz);
            const Cloud_age age = Cloud_age::of(deck.life, (float(index) + share) / float(path.get_width()));
            const float2 offset = trailed(metal::max(nearest.y - point.y, 0.0F)) - nearest.xz;
            return from.w > 0.0F && here.cover > 0.0F && age.fullness > 0.0F ? laid(held, strand(offset, nearest.y, radius * metal::sqrt(age.fullness), here, age)) : held;
        });
    };
    return Cloud_surface::of(metal::is_null_texture(body.path) ? scattered() : drawn());
}

[[gnu::always_inline]] static inline auto gridded(const float3 point, const device effect_cloud_deck& deck) -> Cloud_surface {
    constexpr metal::sampler bounded(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const effect_cloud_volume body = deck.volume;
    const Cloud_place here = Cloud_place::of(deck, point.xz);
    const Cloud_age age = Cloud_age::of(deck.life, 0.0F);
    const float3 lower(body.lower);
    const float3 upper(body.upper);
    const float2 middle = 0.5F * (lower.xz + upper.xz);
    const float2 across = turned_onto(point.xz - middle, bearing(body.turn)) + middle;
    const float3 local(across.x, point.y - here.lift, across.y);
    const float held = body.grid.sample(bounded, (local - lower) / (upper - lower), metal::level(0.0F)).r;
    const float inside = body.kind == effect_cloud_grid_distance ? held : body.depth * (1.0F - held / body.threshold);
    const float outside = metal::length(metal::max(metal::max(lower - local, local - upper), 0.0F));
    const float distance = outside > 0.0F ? outside + metal::max(inside, 0.0F) : inside;
    const Cloud_traits traits = Cloud_traits::of(lower.y + here.lift, upper.y + here.lift, age.ended, 0.0F, 1.0F, here.cover * here.water * (1.0F - age.ended), here.refinement, point);
    return {age.fullness > 0.0F && here.cover > 0.0F ? distance : INFINITY, traits};
}

[[gnu::always_inline]] static inline auto clouded(const float3 point, const float width, const device effect_cloud_deck& deck) -> Cloud_surface {
    const effect_cloud_noise body = deck.noise;
    const Cloud_place here = Cloud_place::of(deck, point.xz);
    const Cloud_age age = Cloud_age::of(deck.life, 0.0F);
    const float low = body.base + here.lift;
    const float half_depth = 0.5F * body.depth * here.growth * age.fullness;
    const float2 carried = float2(deck.lean) * (point.y - low) + float2(deck.places.center);
    const float3 place = (point - float3(carried.x, low, carried.y)) / body.scale;
    const Density_sample found = body.density(float4(body.upright != 0U ? place : place.xzy, 0.0F), metal::float2x2(width / body.scale));
    const float level = found.density * found.kept * metal::saturate(here.cover * here.share);
    const float distance = metal::max(body.softness * (1.0F - 2.0F * level), metal::abs(point.y - low - half_depth) - half_depth);
    const Cloud_traits traits = Cloud_traits::of(low, low + body.depth, age.ended, 0.0F, 1.0F, metal::saturate(2.0F * level) * here.water * (1.0F - age.ended), here.refinement, point);
    return {level > 0.0F && age.fullness > 0.0F ? distance : INFINITY, traits};
}

[[gnu::always_inline]] static inline auto cloud_surface(const float3 point, const float width, const device effect_cloud_deck& deck) -> Cloud_surface {
    switch (deck.body) {
    case effect_cloud_body_updrafts:
        return updrafts(point, deck);
    case effect_cloud_body_sheet:
        return sheet(point, deck);
    case effect_cloud_body_streaks:
        return streaks(point, deck);
    case effect_cloud_body_volume:
        return gridded(point, deck);
    case effect_cloud_body_noise:
        return clouded(point, width, deck);
    }
}

static inline auto cloud_gain(const effect_cloud_edge edge) -> float { return metal::exp2(-edge.roughness); }

static inline auto cloud_reach(const effect_cloud_edge edge) -> float {
    return edge.turbulence * edge.protrusion * (cloud_lobes.most_radius - cloud_lobes.datum) / (1.0F - cloud_gain(edge)) + edge.mixing_depth;
}

static inline auto cloud_spacing(const device effect_cloud_deck& deck) -> float {
    switch (deck.body) {
    case effect_cloud_body_updrafts:
        return deck.updrafts.spacing;
    case effect_cloud_body_sheet:
        return deck.sheet.cell;
    case effect_cloud_body_streaks:
        return deck.streaks.spacing;
    case effect_cloud_body_volume:
        return 0.25F * metal::max(deck.volume.upper.x - deck.volume.lower.x, deck.volume.upper.z - deck.volume.lower.z);
    case effect_cloud_body_noise:
        return deck.noise.scale;
    }
}

static inline auto cloud_heights(const device effect_cloud_deck& deck) -> float2 {
    const auto stood = [&]() -> float2 {
        switch (deck.body) {
        case effect_cloud_body_updrafts: {
            const effect_cloud_updrafts body = deck.updrafts;
            return body.condensation + float2(-2.0F * body.condensation_spread, body.condensation_spread + deck.places.tallest * body.growth * (1.0F + cloud_towers.shortest) + body.cap);
        }
        case effect_cloud_body_sheet: {
            const effect_cloud_sheet body = deck.sheet;
            return body.base + float2(-2.0F * body.base_spread - body.hanging, 2.0F * body.base_spread + deck.places.tallest * body.depth);
        }
        case effect_cloud_body_streaks: {
            const effect_cloud_streaks body = deck.streaks;
            return body.head + float2(-body.head_spread - body.fall, body.head_spread + body.radius);
        }
        case effect_cloud_body_volume:
            return float2(deck.volume.lower.y, deck.volume.upper.y);
        case effect_cloud_body_noise:
            return deck.noise.base + float2(0.0F, deck.places.tallest * deck.noise.depth);
        }
    }();
    const float2 lifts(deck.places.lifts);
    const float reach = cloud_reach(deck.edge);
    const float rained = deck.matter.rain > 0.0F ? deck.matter.rain_reach : 0.0F;
    return stood + float2(lifts.x - metal::max(reach, rained), lifts.y + reach);
}

// --- [BILLOWS]

template <uint Octaves>
[[gnu::always_inline]] static inline auto billowed(
    const float width, const thread effect_cloud_edge& edge, const uint seed, const Cloud_surface body, const float mixed, const float refined, const float layer) -> float {
    const float gain = cloud_gain(edge) * (1.0F + cloud_refinement.gain * refined);
    const float buried = cloud_lobes.datum / (1.0F - gain);

    struct Octave {
        float3 at;
        float size;
        float height;
        float distance;
    };

    const float height = edge.turbulence * edge.protrusion * body.traits.billowing() * metal::mix(1.0F, cloud_mixing.calm, mixed) * (1.0F - cloud_refinement.flattening * refined);
    return fold(
        Steps<Octaves>(),
        Octave{body.traits.at(), edge.turbulence, height, body.distance},
        [&](const uint index, const Octave held) {
            const float3 at = cloud_octave_turn * held.at;
            const Lobe lobe = lobes(at / held.size, cloud_stream(seed, Cloud_stream::billows) + index);
            const float risen = frequency_clamp(2.0F * width / held.size) * held.height * (lobe.height - cloud_lobes.datum);
            return Octave{at, 0.5F * held.size, held.height * gain * (1.0F + edge.intermittency * signed_draw(lobe.vigor)), held.distance - risen};
        },
        [&](const Octave held) { return held.size > 2.0F * width && held.distance < held.height + edge.mixing_depth && held.distance > -buried * held.height - cloud_mixing.dense_depth * layer; })
        .distance;
}

// --- [MIXING]

template <uint Octaves>
[[gnu::always_inline]] static inline auto shredded(const float3 point, const float width, const thread effect_cloud_edge& edge, const uint seed) -> float {
    const float size = cloud_mixing.air_size * edge.turbulence;
    const float3 at = point / (size * float3(edge.stretch, 1.0F, edge.stretch));
    const float kept = frequency_clamp(2.0F * width / size);
    const auto eddy = [&](const uint index) { return kept * gradient_noise<float4>(at, branch(0U, cloud_stream(seed, Cloud_stream::eddies) + index)).xyz; };
    const float3 carried = edge.curl * kept != 0.0F ? at + edge.curl * metal::cross(eddy(0U), eddy(1U)) : at;

    struct Octave {
        float frequency;
        float height;
        float level;
    };

    const auto stirred = [&](const uint index, const Octave held) {
        const float visible = frequency_clamp(2.0F * width * held.frequency / size);
        const float air = lobes(carried * held.frequency, cloud_stream(seed, Cloud_stream::shreds) + index).height - cloud_lobes.datum;
        return Octave{2.0F * held.frequency, cloud_mixing.air_gain * held.height, held.level + visible * held.height * air};
    };
    return fold(Steps<Octaves - 1U>(), Octave{1.0F, cloud_mixing.air_height, 0.0F}, stirred, [&](const Octave held) { return 2.0F * width * held.frequency < size; }).level;
}

// --- [WATER]

template <uint Octaves = 8U>
[[gnu::always_inline]] static inline auto cloud_sample(const float3 point, const float width, const device effect_cloud_deck& deck) -> Cloud_sample {
    constexpr Mixing_law law = cloud_mixing;
    const effect_cloud_edge edge = deck.edge;
    const effect_cloud_matter matter = deck.matter;
    const uint seed = deck.seed;
    const auto wave = [&](const Cloud_stream stream, const float size) { return gradient_noise(point / size, branch(0U, cloud_stream(seed, stream))) / noise_deviation; };
    const Cloud_surface body = cloud_surface(point, width, deck);
    const float risen = metal::saturate(safe_div(point.y - body.traits.base(), body.traits.top() - body.traits.base()));
    const float outside = body.distance - cloud_reach(edge);

    const auto formed = [&] {
        const float billow = edge.turbulence * edge.protrusion * body.traits.billowing();
        const auto patch = [&] {
            return metal::smoothstep(-1.0F, 1.0F, wave(Cloud_stream::patches, law.patch_size * edge.turbulence) + law.draw_reach * signed_draw(edge.mixing) + body.traits.weakness() - 0.5F);
        };
        const float detached = billow > 0.0F ? metal::smoothstep(law.detached, law.torn, body.distance / billow) : 0.0F;
        const float mixed = metal::max(edge.mixing > 0.0F ? patch() : 0.0F, detached);
        const float refined = edge.refinement * body.traits.refinement() * risen;
        const float layer = metal::max(edge.interface * (1.0F - cloud_refinement.crispness * refined), cloud_refinement.pixel_edge * width) + mixed * edge.mixing_depth;
        const float distance = billow > 0.0F ? billowed<Octaves>(width, edge, seed, body, mixed, refined, layer) : body.distance;

        const auto condensed = [&] {
            const bool torn = mixed * edge.mixing_depth > 0.0F && distance > -law.torn_depth * layer;
            const float surface = distance + (torn ? mixed * edge.mixing_depth * shredded<Octaves>(body.traits.at(), width, edge, seed) : 0.0F);
            const float dry = law.dilution * mixed * metal::smoothstep(-law.torn_depth * layer, 0.0F, surface);
            const float buried = metal::max(layer - surface, 0.0F);
            const float share = -expm1(-buried / layer) * (1.0F - dry);
            const float height = point.y - body.traits.base();
            const float spread = body.traits.ragged();
            const float ragged = height < law.draw_reach * spread ? law.ragged * spread * wave(Cloud_stream::moisture, cloud_clear_step * cloud_spacing(deck)) : 0.0F;
            const float held = metal::clamp(matter.condensate * (height + ragged), 0.0F, matter.water) * body.traits.water();
            return Cloud_sample{metal::max(metal::mix(-matter.deficit, held, share), 0.0F), surface - layer, risen, 0.0F};
        };
        return distance > law.clear_depth * layer ? Cloud_sample{0.0F, distance - layer, risen, 0.0F} : condensed();
    };
    return outside > 0.0F ? Cloud_sample{0.0F, metal::min(outside, cloud_clear_step * cloud_spacing(deck)), risen, 0.0F} : formed();
}

[[gnu::always_inline]] static inline auto cloud_rain(const float3 point, const device effect_cloud_deck& deck, const float floor) -> float {
    const effect_cloud_matter matter = deck.matter;
    const float drop = floor - point.y;
    const float fallen = drop / matter.rain_reach;
    const auto falling = [&] {
        const float above = drop + 0.25F * deck.edge.turbulence;
        const float2 across = above * float2(matter.rain_slant);
        const float distance = cloud_surface(point + float3(-across.x, above, -across.y), 0.0F, deck).distance;
        const float inside = metal::saturate(-distance / (0.5F * deck.edge.turbulence));
        return inside > 0.0F ? shading_weather_extinction({matter.rain * inside * (1.0F - fallen) * (1.0F - fallen), 0.0F, 0.0F, 0.0F, 0U}) : 0.0F;
    };
    return drop > 0.0F && fallen < 1.0F ? falling() : 0.0F;
}

static inline auto cloud_base(const device effect_cloud_deck& deck) -> float {
    switch (deck.body) {
    case effect_cloud_body_updrafts:
        return deck.updrafts.condensation;
    case effect_cloud_body_sheet:
        return deck.sheet.base;
    case effect_cloud_body_streaks:
        return deck.streaks.head - deck.streaks.fall;
    case effect_cloud_body_volume:
        return deck.volume.lower.y;
    case effect_cloud_body_noise:
        return deck.noise.base;
    }
}

// --- [MATTER]

static inline auto cloud_ice(const effect_cloud_matter matter, const float height) -> float { return smootherstep(matter.freezing, matter.freezing + matter.glaciation, height); }

static inline auto cloud_medium(const effect_cloud_matter matter, const float ice) -> shading::Medium<> {
    const auto held = [](const metal_medium_droplets grains, const float diameter) {
        return shading::medium_of({.code = metal_medium_code_droplets, .droplets = with<&metal_medium_droplets::diameter>(metal_medium_droplets(grains), diameter)});
    };
    const shading::Medium<> drops = held(cloud_drops, matter.diameter);
    const shading::Medium<> crystals = held(cloud_crystals, matter.crystal);
    return {metal::mix(drops.absorption, crystals.absorption, ice), metal::mix(drops.scattering, cloud_undiffracted * crystals.scattering, ice), float3(0.0F)};
}

struct Cloud_phase {
    float3 toward;
    float3 lean;

    auto operator()(const float) const -> float3 { return toward; }

    auto asymmetry() const -> float3 { return lean; }

    auto mixed(const Cloud_phase next, const float share) const -> Cloud_phase { return {metal::mix(toward, next.toward, share), metal::mix(lean, next.lean, share)}; }

    static auto lobed(const metal_phase_parameters lobes, const float cosine) -> Cloud_phase { return {float3(lobes(cosine)), float3(lobes.asymmetry())}; }

    static auto of(const effect_cloud_matter matter, const float ice, const float cosine) -> Cloud_phase {
        return lobed(shading::droplet_phase(matter.diameter), cosine).mixed(lobed(metal_phase_parameters(cloud_crystal_lobes), cosine), ice);
    }
};

static inline auto cloud_transport(const device effect_cloud_deck& deck) -> float {
    const effect_cloud_matter matter = deck.matter;
    const float ice = cloud_ice(matter, metal::dot(cloud_heights(deck), 0.5F));
    return shading::channel_mean(shading::diffusion_of(cloud_medium(matter, ice), Cloud_phase::of(matter, ice, 0.0F).asymmetry()).transport);
}

// --- [SHELL]

struct Shade_grid {
    float2 heights;
    float scale;
    float span;

    [[gnu::always_inline]] static auto covering(const device effect_cloud_deck& deck, const float reach, const float width) -> Shade_grid {
        const float scale = metal::clamp(cloud_spacing(deck), reach / width, reach);
        return {cloud_heights(deck), scale, metal::log2(1.0F + reach / scale)};
    }

    auto point(const float3 uv) const -> float3 {
        const float2 centered = 2.0F * uv.xz - 1.0F;
        const float2 across = metal::copysign(scale * (metal::exp2(metal::abs(centered) * span) - 1.0F), centered);
        return float3(across.x, metal::mix(heights.x, heights.y, uv.y), across.y);
    }

    auto coordinate(const float3 flat) const -> float3 {
        const float2 across = metal::copysign(metal::log2(1.0F + metal::abs(flat.xz) / scale) / span, flat.xz);
        return float3(0.5F + 0.5F * across.x, (flat.y - heights.x) / (heights.y - heights.x), 0.5F + 0.5F * across.y);
    }

    auto spacing(const float3 flat, const float2 size) const -> float {
        const float level = (2.0F * M_LN2_F * span) * (scale + metal::max(metal::abs(flat.x), metal::abs(flat.z))) / size.x;
        return metal::max(level, (heights.y - heights.x) / size.y);
    }
};

struct Cloud_decks {
    const device effect_cloud_deck* decks;
    effect_cloud_march march;
    float ground;
    float3 sight;
    float3 sun;
    float2 pixel;
    float2 heights;

    struct Strode {
        shading::Medium<> medium;
        float stride;
        float extinction;
        float ice;
        uint deck;
    };

    [[gnu::always_inline]] static auto around(
        const device effect_cloud_deck* const decks, const effect_cloud_march march, const float ground, const float3 sun, const float3 sight = float3(0.0F), const float2 pixel = float2(0.0F))
        -> Cloud_decks {
        const float2 heights = fold(Steps<effect_cloud_most_decks>(march.decks), float2(FLT_MAX, -FLT_MAX), [&](const uint index, const float2 held) {
            const float2 next = cloud_heights(decks[index]);
            return float2(metal::min(held.x, next.x), metal::max(held.y, next.y));
        });
        return {decks, march, ground, sight, sun, pixel, heights};
    }

    static auto flat(const float3 point, const float ground) -> float3 {
        const float2 across = safe_normalize(point.xz) * (ground * metal::precise::atan2(metal::length(point.xz), ground + point.y));
        return float3(across.x, Air_level::of(point, float3(0.0F), ground).altitude, across.y);
    }

    static auto round(const float3 flat, const float ground) -> float3 {
        const float arc = metal::length(flat.xz);
        const float2 turn = bearing(arc / ground);
        const float half_turn = metal::sin(0.5F * arc / ground);
        const float2 across = safe_normalize(flat.xz) * ((ground + flat.y) * turn.y);
        return float3(across.x, flat.y * turn.x - 2.0F * ground * half_turn * half_turn, across.y);
    }

    auto path(const float2 shell, const float3 point, const float3 toward, const float farthest) const -> shading::Ray_path {
        const Air_level level = Air_level::of(point, toward, ground);
        const auto crossing = [&](const float height) { return level.crossing(height * metal::fma(2.0F, ground, height)); };
        const shading::Ray_interval outer = crossing(shell.y);
        const shading::Ray_interval inner = crossing(shell.x);
        const float first = metal::max(0.0F, outer.first);
        const float last = metal::min3(outer.last, farthest, level.landing());
        const float nearest = metal::max(first, inner.last);
        return inner.first <= inner.last ? shading::Ray_path{{first, metal::min(last, inner.first)}, {nearest, last}} : shading::Ray_path{{first, last}};
    }

    auto path(const float3 point, const float3 toward, const float farthest) const -> shading::Ray_path { return path(heights, point, toward, farthest); }

    static auto within(const device effect_cloud_deck& deck, const float3 level) -> float3 { return level - float3(deck.travel.x, 0.0F, deck.travel.y); }

    template <uint Octaves = 8U>
    [[gnu::always_inline]] auto sampled(const uint index, const float3 level, const float width) const -> Cloud_sample {
        const device effect_cloud_deck& deck = decks[index];
        const float3 point = within(deck, level);
        const Cloud_sample here = cloud_sample<Octaves>(point, width, deck);
        const auto wet = [&] { return with<&Cloud_sample::rain>(here, cloud_rain(point, deck, cloud_base(deck))); };
        return deck.matter.rain > 0.0F && deck.matter.rain_reach > 0.0F && here.water == 0.0F ? wet() : here;
    }

    auto footprint(const float place) const -> float { return metal::fma(place, pixel.y, pixel.x); }

    auto apart(const uint index, const float height) const -> float {
        const float2 interval = cloud_heights(decks[index]);
        return metal::max(interval.x - height, height - interval.y);
    }

    auto matter(const uint index, const Cloud_sample here, const float height) const -> shading::Medium<> {
        const shading::Medium<> medium = cloud_medium(decks[index].matter, cloud_ice(decks[index].matter, height)) * here.water;
        return {medium.absorption, medium.scattering + here.rain, medium.emission};
    }

    auto operator()(const float3 point, const float width) const -> shading::Medium<> {
        const float3 level = flat(point, ground);
        return fold(Steps<effect_cloud_most_decks>(march.decks), shading::Medium<>{float3(0.0F), float3(0.0F), float3(0.0F)}, [&](const uint index, const shading::Medium<> held) {
            const auto added = [&] {
                const shading::Medium<> next = matter(index, sampled(index, level, width), level.y);
                return shading::Medium<>{held.absorption + next.absorption, held.scattering + next.scattering, float3(0.0F)};
            };
            return apart(index, level.y) < 0.0F ? added() : held;
        });
    }

    auto facing(const uint index, const float3 level, const float3 toward, const float reach) const -> float {
        const auto clearance = [&](const float3 at) { return sampled<cloud_facing_octaves>(index, at, reach).clearance; };
        return metal::clamp((clearance(level + reach * toward) - clearance(level)) / reach, -1.0F, 1.0F);
    }

    auto painted(const uint index, const float3 level, const Cloud_sample here) const -> Density_light {
        const imaging_density_transfer look = decks[index].paint.look;
        const float3 stated(look.toward);
        const float3 toward = metal::any(stated != 0.0F) ? stated : sun * decks[index].edge.turbulence;
        const float reach = metal::length(toward);
        const float share = metal::saturate(here.water / metal::max(decks[index].matter.water, FLT_MIN));
        const float shaded = look.lit > 0.0F || look.shadow != 0.0F ? -facing(index, level, toward / reach, reach) : 0.0F;
        return look(Density_tone{.density = share, .shaded = shaded, .height = here.height, .cosine = metal::dot(sight, sun)}, look.colors, look.glow, share);
    }

    auto shows(const uint index, const float place) const -> bool {
        const float cutoff = decks[index].paint.cutoff;
        return place >= decks[index].paint.start && (cutoff <= 0.0F || place <= cutoff);
    }

    auto paints(const uint index) const -> bool {
        const metal_table_texture colors = decks[index].paint.look.colors;
        return !metal::is_null_texture(colors);
    }

    auto strode(const float3 point, const float place, const float depth) const -> Strode {
        constexpr Stride_law law = cloud_strides;
        const float width = footprint(place);
        const float3 level = flat(point, ground);
        const Air_level along = Air_level::of(point, sight, ground);
        const auto crossing = [&](const uint index) {
            const float2 interval = cloud_heights(decks[index]);
            const auto met = [&](const float height) { return along.crossing(height * metal::fma(2.0F, ground, height)); };
            const float entry = level.y < interval.x ? met(interval.x).last : met(interval.y).first;
            return entry > 0.0F ? metal::min(entry, march.reach) : march.reach;
        };
        const Strode clear{{float3(0.0F), float3(0.0F), float3(0.0F)}, march.reach, 0.0F, 0.0F, 0U};
        return fold(Steps<effect_cloud_most_decks>(march.decks), clear, [&](const uint index, const Strode held) {
            const float gap = apart(index, level.y);
            const auto entered = [&] {
                const float edge = law.edge * decks[index].edge.interface;
                const Cloud_sample here = sampled(index, level, width);
                const auto lit = [&] { return painted(index, level, here).medium(decks[index].edge.interface, decks[index].paint.look.absorbed); };
                const shading::Medium<> medium = here.water > 0.0F && paints(index) ? lit() : matter(index, here, level.y);
                const float extinction = metal::max(shading::channel_mean(medium.extinction()), shading::channel_mean(medium.emission) > 0.0F ? FLT_MIN : 0.0F);
                const float rained = here.rain > 0.0F ? law.raining * decks[index].matter.rain_reach : INFINITY;
                const float outside = metal::min(metal::max(law.clear * here.clearance, edge), rained);
                const float inside = metal::min(metal::fma(law.inside, metal::max(-here.clearance, 0.0F), edge), safe_div(metal::fma(law.buried, depth, law.depth), extinction, INFINITY));
                const bool denser = extinction > held.extinction;
                const shading::Medium<> sum{held.medium.absorption + medium.absorption, held.medium.scattering + medium.scattering, held.medium.emission + medium.emission};
                const float stride = metal::min(held.stride, metal::max(here.water > 0.0F ? inside : outside, law.seen * width));
                return Strode{sum, stride, denser ? extinction : held.extinction, denser ? cloud_ice(decks[index].matter, level.y) : held.ice, denser ? index : held.deck};
            };
            return gap < 0.0F && shows(index, place) ? entered() : with<&Strode::stride>(held, metal::min(held.stride, gap < 0.0F ? march.reach : metal::max(crossing(index), law.seen * width)));
        });
    }

    auto foremost(const float3 point, const float width) const -> uint {
        struct Nearest {
            float clearance;
            uint deck;
        };

        const float3 level = flat(point, ground);
        return fold(Steps<effect_cloud_most_decks>(march.decks), Nearest{INFINITY, 0U}, [&](const uint index, const Nearest held) {
            const float gap = apart(index, level.y);
            const float clearance = march.decks == 1U || gap >= 0.0F ? gap : sampled<cloud_facing_octaves>(index, level, width).clearance;
            return clearance < held.clearance ? Nearest{clearance, index} : held;
        }).deck;
    }
};

// --- [SHADE]

template <typename Volumes>
struct Cloud_shades {
    Cloud_decks clouds;
    Volumes volumes;

    auto stored(const uint deck, const uint body, const float3 level) const -> float4 {
        constexpr metal::sampler bounded(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        const auto volume = volumes(deck, body);
        return volume.sample(bounded, Shade_grid::covering(clouds.decks[deck], clouds.march.reach, float(volume.get_width())).coordinate(level), metal::level(0.0F));
    }

    auto entered(const uint deck, const uint body, const float3 point, const float3 toward) const -> float {
        const shading::Ray_path path = clouds.path(cloud_heights(clouds.decks[deck]), point, toward, clouds.march.reach);
        return path.length() > 0.0F ? stored(deck, body, Cloud_decks::flat(point + toward * path.at(0.0F), clouds.ground)).x : 0.0F;
    }

    auto around(const uint home, const uint body, const float3 point, const float3 toward) const -> float4 {
        const float3 level = Cloud_decks::flat(point, clouds.ground);
        return fold(Steps<effect_cloud_most_decks>(clouds.march.decks), stored(home, body, level), [&](const uint index, const float4 held) {
            const auto beside = [&] {
                const float2 heights = cloud_heights(clouds.decks[index]);
                const float4 near = stored(index, body, float3(level.x, metal::clamp(level.y, heights.x, heights.y), level.z));
                return float4(entered(index, body, point, toward), 0.0F, level.y < heights.y ? near.z : 0.0F, level.y > heights.x ? near.w : 0.0F);
            };
            return index == home ? held : held + beside();
        });
    }

    auto passed(const float3 point, const float3 toward, const uint body = 0U) const -> float {
        const float depth = fold(Steps<effect_cloud_most_decks>(clouds.march.decks), 0.0F, [&](const uint index, const float held) {
            const auto shaded = [&] { return held + cloud_transport(clouds.decks[index]) * entered(index, body, point, toward); };
            return metal::is_null_texture(volumes(index, body)) ? held : shaded();
        });
        return metal::exp(-depth);
    }
};

template <typename Volumes>
Cloud_shades(Cloud_decks, Volumes) -> Cloud_shades<Volumes>;

#endif
