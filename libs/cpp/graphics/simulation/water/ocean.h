#pragma once

#include "graphics/effects/environment/water.h"
#include "graphics/effects/water/surface.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/weather.h"
#ifndef __METAL_VERSION__
#include "graphics/scheduling/plan.h"
#include "graphics/simulation/world.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { ocean_radix = 16, ocean_longest_side = 1024 };

enum { simulation_ocean_most_swells = 4, simulation_ocean_most_gains = 8 };

typedef enum ocean_constant : uint32_t { ocean_constant_side } ocean_constant;

typedef enum simulation_ocean_constant : uint32_t { simulation_ocean_constant_side, simulation_ocean_constant_moving } simulation_ocean_constant;

typedef enum __attribute__((enum_extensibility(closed))) simulation_ocean_role : uint32_t {
    simulation_ocean_role_waves MEANING("Two planes for each band. Displacement in meters and the stretch x and z share, then slope along x and z and stretch along x and z"),
    simulation_ocean_role_motion MEANING("A plane for each band. Velocity of the surface in m/s, then its upward acceleration in m/s2"),
    simulation_ocean_role_spectrum MEANING("A plane for each band. Amplitude of every wave as a complex number in meters, its frequency in rad/s and how far it moves water aside over how far up")
} simulation_ocean_role;

typedef enum __attribute__((enum_extensibility(closed))) simulation_foam_role : uint32_t {
    simulation_foam_role_cover MEANING("A plane for each ring of the window. Share of the water under foam, from 0 to 1, where each place of the water rests"),
    simulation_foam_role_waves MEANING("Planes of simulation_ocean_role_waves at the end of the frame")
} simulation_foam_role;

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ocean_sea {
    packed_float3 sizes PARAMETER("m", 0.0F, __FLT_MAX__, "Side of the square each band repeats over, from ripples to swell");
    packed_float2 wind PARAMETER("m/s", -100.0F, 100.0F, "Wind 10 m above the water");
    float fetch PARAMETER("m", 1.0F, __FLT_MAX__, "Distance over which the wind has blown") USUAL(1e3F, 1e6F);
    float depth PARAMETER("m", 0.01F, __FLT_MAX__, "Depth of the water");
    float minimum_wind_speed PARAMETER("m/s", 0.01F, 100.0F, "Least wind the waves answer to");
    float peak_enhancement PARAMETER("1", 1.0F, 20.0F, "How much a young sea gathers at its main wavelength") USUAL(1.0F, 7.0F);
    float directional_spread PARAMETER("1", 0.0F, 1000.0F, "Power of the cosine that narrows waves to the wind. 0 sends them everywhere") USUAL(0.0F, 30.0F);
    float isotropic_share PARAMETER("1", 0.0F, 1.0F, "Share of the waves that runs in every direction");
    uint32_t seed MEANING("Draw of the waves");
} ocean_sea;

typedef struct ocean_motion {
    packed_float3 sizes PARAMETER("m", 0.0F, __FLT_MAX__, "Sides the spectrum was drawn for");
    packed_float2 time PARAMETER("s", -__FLT_MAX__, __FLT_MAX__, "Time, and the part of it the first value rounds away");
    float choppiness PARAMETER("1", 0.0F, 2.0F, "How far water moves toward the crests") USUAL(0.0F, 1.2F);
} ocean_motion;

typedef struct ocean_crests {
    packed_float3 sizes PARAMETER("m", 0.0F, __FLT_MAX__, "Sides the spectrum was drawn for");
    packed_float2 displacement PARAMETER("m", -__FLT_MAX__, __FLT_MAX__, "Way the foam drifted since the last frame");
    packed_float2 breaking PARAMETER("1", 0.0F, 10.0F, "Squeeze of the surface at which foam starts and is full");
    float retention PARAMETER("1", 0.0F, 1.0F, "Share of the last foam that is left");
} ocean_crests;

// --- [SEA]

typedef struct simulation_ocean_swell {
    float height PARAMETER(parameter_unit_meter, 0.0F, 30.0F, "Mean height of the highest third of its waves") USUAL(0.2F, 5.0F);
    float period PARAMETER(parameter_unit_second, 0.5F, 60.0F, "Time between its crests") USUAL(6.0F, 18.0F);
    float heading PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Way it runs, from x toward z");
    float spread PARAMETER(parameter_unit_radian, 0.01F, 3.1416F, "Deviation of its directions") USUAL(0.05F, 0.4F);
    float irregularity PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Deviation of its periods over their mean. Little of it gives long even sets") USUAL(0.03F, 0.15F);
} simulation_ocean_swell;

typedef struct simulation_ocean_gain {
    float wavelength PARAMETER(parameter_unit_meter, 0.001F, 10000.0F, "Length of a wave from crest to crest");
    float factor PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Height of such waves over what the sea gives them") USUAL(0.0F, 2.0F);
} simulation_ocean_gain;

typedef struct simulation_ocean_sea {
    shading_weather_wind wind MEANING("Its mean over the water raises the waves. Gusts belong to the picture");
    float fetch PARAMETER(parameter_unit_meter, 1.0F, __FLT_MAX__, "Distance over which the wind has blown. Waves stop growing once they run as fast as the wind") USUAL(1e3F, 1e6F);
    float depth PARAMETER(parameter_unit_meter, 0.01F, __FLT_MAX__, "Depth of the water");
    float peak_enhancement PARAMETER(parameter_unit_one, 1.0F, 20.0F, "How much a young sea gathers at its main wavelength") USUAL(1.0F, 7.0F);
    float narrowness PARAMETER(parameter_unit_one, 0.0F, 10.0F, "How closely waves keep to the wind, 1 as measured and 0 for every direction alike") USUAL(0.5F, 2.0F);
    float opposing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share left of the waves that run against the wind, 1 as measured");
    float tension PARAMETER(parameter_unit_newton_per_meter, 0.0F, 1.0F, "Surface tension, 0.073 for clean water. It speeds ripples up");
    float choppiness PARAMETER(parameter_unit_one, 0.0F, 2.0F, "How far water moves toward the crests, 1 as in real waves") USUAL(0.0F, 1.2F);
    float shortest PARAMETER(parameter_unit_meter, 0.001F, 1000.0F, "Finest wave formed as relief. Finer ones widen the glitter") USUAL(0.02F, 1.0F);
    float repeat PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "Time after which the sea starts again, 0 for never");
    uint32_t seed MEANING("Draw of the waves. The same draw grows and turns with the wind");
    uint32_t swell_count PARAMETER(parameter_unit_one, 0, simulation_ocean_most_swells, "Swells of other winds that arrive");
    uint32_t gain_count PARAMETER(parameter_unit_one, 0, simulation_ocean_most_gains, "Points of the gains, 0 for 1 at every wavelength");
    simulation_ocean_swell swells[simulation_ocean_most_swells];
    simulation_ocean_gain gains MEANING("Points by growing wavelength, straight between them over its logarithm and level past the ends")[simulation_ocean_most_gains];
} simulation_ocean_sea;

#ifndef __METAL_VERSION__

typedef struct simulation_ocean_frame {
    simulation_ocean_sea sea;
    effect_water_bands bands MEANING("What simulation_ocean_bands answers for this sea, or sizes of your own. A count of 0 has the plan ask, at the cost of a sea's integral each time");
    uint32_t side PARAMETER(parameter_unit_one, 16, 1024, "Waves along a side of each band, a power of 2") USUAL(128, 512);
    double time PARAMETER(parameter_unit_second, -1.0e9, 1.0e9, "Moment of the waves. Any one is as exact as any other");
} simulation_ocean_frame;

#endif

// --- [FOAM]

typedef struct simulation_foam {
    effect_water_window window MEANING("Region it is kept on. Waves shorter than a cell of a ring whiten nothing there");
    packed_float2 breaking PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Squeeze of the surface at which foam starts and is full. 1 is a fold") USUAL(0.2F, 1.0F);
    packed_float2 drift PARAMETER(parameter_unit_meter_per_second, -100.0F, 100.0F, "Way it travels over the water, across x and z") USUAL(-1.0F, 1.0F);
    float half_life PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "Time in which half of it is gone. 0 keeps it on breaking crests alone") USUAL(1.0F, 20.0F);
} simulation_foam;

typedef struct simulation_foam_frame {
    simulation_foam foam;
    effect_water_window before MEANING("Region the foam before it was kept on, so a window can follow an eye");
    effect_water_bands bands MEANING("Bands of the waves given");
    float interval PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "Time since the foam before it");
    uint32_t side PARAMETER(parameter_unit_one, 1, 4096, "Cells along a side of each ring") USUAL(256, 1024);
} simulation_foam_frame;

static_assert(sizeof(simulation_foam) == 36U && sizeof(simulation_foam_frame) == 196U && alignof(simulation_foam_frame) == 4U);

// --- [SPECTRUM]

typedef struct simulation_ocean_system {
    packed_float2 heading MEANING("Unit way its waves run");
    float peak MEANING("Angular frequency of its highest waves, in rad/s");
    float level MEANING("Steepness a wind sea saturates at, or the variance of a swell in m2");
    float gathering MEANING("Height of a wind sea's peak over that of a full-grown one, 0 for a swell");
    float deviation MEANING("Deviation of a swell's frequencies, in rad/s");
    float narrowing MEANING("Narrowness of a wind sea, or how fast a swell falls off with angle, in 1/rad");
    float opposing;
} simulation_ocean_system;

typedef struct simulation_ocean_spectra {
    simulation_ocean_system systems MEANING("The wind sea, then the swells")[1 + simulation_ocean_most_swells];
    simulation_ocean_gain gains[simulation_ocean_most_gains];
    float sizes[effect_water_most_bands];
    float depth;
    float tension MEANING("Surface tension over density, in m3/s2");
    float repeat MEANING("Frequency every wave takes a whole multiple of, in rad/s. 0 for none");
    uint32_t count;
    uint32_t gain_count;
    uint32_t seed;
} simulation_ocean_spectra;

typedef struct simulation_ocean_moment {
    float sizes[effect_water_most_bands];
    packed_float2 time MEANING("Time, and the part of it the first value rounds away");
    float choppiness;
} simulation_ocean_moment;

typedef struct simulation_ocean_pulse {
    float omega MEANING("Angular frequency of a wave, in rad/s");
    float group MEANING("Speed at which its energy travels, in m/s");
    float shallow MEANING("Hyperbolic tangent of depth over wavelength, 1 in deep water");
} simulation_ocean_pulse;

static_assert(sizeof(simulation_ocean_sea) == 224U && alignof(simulation_ocean_sea) == 4U && __builtin_offsetof(simulation_ocean_sea, swells) == 80U);
static_assert(sizeof(simulation_ocean_system) == 32U && sizeof(simulation_ocean_spectra) == 272U && sizeof(simulation_ocean_moment) == 36U);

static_assert(sizeof(ocean_sea) == 48U && alignof(ocean_sea) == 4U && __builtin_offsetof(ocean_sea, fetch) == 20U);
static_assert(sizeof(ocean_motion) == 24U && sizeof(ocean_crests) == 32U);

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

typedef struct simulation_ocean simulation_ocean;

typedef struct simulation_ocean_planes {
    METAL_OBJECT(MTLTexture) waves MEANING("Planes of simulation_ocean_role_waves, two for each band");
    METAL_OBJECT(MTLTexture) motion MEANING("Planes of simulation_ocean_role_motion, one for each band");
    effect_water_bands bands MEANING("Side and slopes of each band, longest first, and the slopes of ripples too short for them");
    double time PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Moment the waves belong to");
} simulation_ocean_planes;

typedef struct simulation_foams simulation_foams;

typedef struct simulation_foam_scene {
    const simulation_ocean* ocean MEANING("Sea it lies on, made earlier in the same world");
    simulation_foam foam;
} simulation_foam_scene;

typedef struct simulation_foam_planes {
    METAL_OBJECT(MTLTexture) cover MEANING("Planes of simulation_foam_role_cover, one for each ring");
    effect_water_window window;
} simulation_foam_planes;

#pragma clang assume_nonnull end

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET simulation_ocean_sea simulation_ocean_sea_breeze = {
    .wind = {.velocity = {7.0F, 0.0F, 2.5F}, .roughness = 0.0002F},
    .fetch = 200000.0F,
    .depth = 80.0F,
    .peak_enhancement = 3.3F,
    .narrowness = 1.0F,
    .opposing = 1.0F,
    .tension = 0.073F,
    .choppiness = 0.9F,
    .shortest = 0.05F,
    .seed = 1U
};

PRESET simulation_foam simulation_foam_whitecaps = {.window = {.size = 120.0F, .rings = 4U}, .breaking = {0.35F, 0.9F}, .drift = {0.15F, 0.05F}, .half_life = 4.0F};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LAWS]

static inline simulation_ocean_pulse simulation_ocean_pulse_of(const float wave, const float depth, const float tension) {
    const float gravity = 9.80665F;
    const float twice = 2.0F * wave * depth;
    const float shallow = PRECISE(tanh)(wave * depth);
    const float stiff = tension * wave * wave;
    const float omega = __builtin_sqrtf((gravity + stiff) * wave * shallow);
    const float bottomed = twice < 40.0F ? twice / PRECISE(sinh)(twice) : 0.0F;
    const simulation_ocean_pulse pulse = {omega, 0.5F * omega / wave * ((gravity + 3.0F * stiff) / (gravity + stiff) + bottomed), shallow};
    return pulse;
}

static inline float simulation_ocean_density(const simulation_ocean_system system, const float wave, const simulation_ocean_pulse pulse) {
    const float ratio = system.peak / pulse.omega;
    const float squared = ratio * ratio;
    const float offset = (pulse.omega - system.peak) / (system.gathering > 0.0F ? system.peak * (pulse.omega < system.peak ? 0.07F : 0.09F) : system.deviation);
    const float bell = __builtin_expf(-0.5F * offset * offset);
    const float grown = system.gathering > 0.0F ? __builtin_expf(-1.25F * squared * squared + bell * __builtin_logf(system.gathering)) : 0.0F;
    const float raised = 0.5F * system.level / (wave * wave * wave * wave) * grown;
    const float arrived = system.level * bell / (system.deviation * 2.5066283F) * pulse.group / wave;
    return system.gathering > 0.0F ? raised : arrived;
}

static inline float simulation_ocean_narrowing(const simulation_ocean_system system, const float omega) {
    const float level = __builtin_logf(omega / system.peak);
    const float rising = 2.61F * __builtin_expf(1.3F * level);
    const float falling = 2.28F * __builtin_expf(-1.3F * level);
    const float fanned = __builtin_expf(2.3025851F * (0.8393F * __builtin_expf(-1.134F * level) - 0.4F));
    const float measured = level < -0.051293F ? rising : level < 0.4700036F ? falling : fanned;
    const float kept = system.gathering > 0.0F ? system.narrowing * measured : system.narrowing;
    return kept > 0.001F ? kept : 0.001F;
}

static inline float simulation_ocean_directed(const float narrowing, const float opposing, const float angle) {
    const float half_turn = __builtin_expf(-3.1415927F * narrowing);
    const float whole_turn = half_turn * half_turn;
    const float ahead = (1.0F - half_turn) * (1.0F + whole_turn) / ((1.0F + half_turn) * (1.0F - whole_turn));
    const float aside = __builtin_fabsf(angle);
    const float faded = __builtin_expf(-2.0F * narrowing * aside);
    const float bell = 4.0F * faded / ((1.0F + faded) * (1.0F + faded));
    const float even = 0.5F * narrowing * (1.0F + whole_turn) / (1.0F - whole_turn);
    return even * bell * (aside > 1.5707964F ? opposing : 1.0F) / (ahead + opposing * (1.0F - ahead));
}

static inline float simulation_ocean_gain_between(const simulation_ocean_gain below, const simulation_ocean_gain above, const float wavelength) {
    const float climbed = above.wavelength > below.wavelength ? __builtin_logf(wavelength / below.wavelength) / __builtin_logf(above.wavelength / below.wavelength) : 0.0F;
    const float share = climbed > 0.0F ? (climbed < 1.0F ? climbed : 1.0F) : 0.0F;
    return below.factor + share * (above.factor - below.factor);
}

static inline float simulation_ocean_resolved(const float size, const float side, const float wave) {
    const float reach = wave * size / (3.1415927F * side);
    const float climbed = reach > 0.64F ? (reach < 1.0F ? (reach - 0.64F) / 0.36F : 1.0F) : 0.0F;
    return 1.0F - climbed * climbed * (3.0F - 2.0F * climbed);
}

// --- [ENTRY_POINTS]

#ifndef __METAL_VERSION__

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

[[gnu::nothrow]] MEANING("Bands that hold a sea from its longest swell down to its shortest relief, with the slopes in each and in the ripples past them. Sizes are steps of one ladder, so a wind "
                         "that grows keeps the waves it has") effect_water_bands simulation_ocean_bands(const simulation_ocean_sea* sea, uint32_t side);

[[gnu::nothrow]] MEANING("The waves of one moment, with their motion where it is wanted. The spectrum is drawn anew only when the sea, its bands or its draw change") size_t simulation_ocean_plan(
    const simulation_ocean_frame* frame, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] scheduling_status simulation_ocean_create(simulation_world* world,
    const simulation_ocean_sea* sea,
    uint32_t side PARAMETER(parameter_unit_one, ocean_radix, ocean_longest_side, "Waves along a side of each band, a power of 2") USUAL(128, 512),
    simulation_ocean* _Nullable* _Nonnull ocean,
    void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Holds from the next frame the world solves. The same draw grows and turns with the wind, and can change how many bands the sea has") scheduling_status simulation_ocean_edit(
    simulation_ocean* ocean, const simulation_ocean_sea* sea, void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Names the planes of a frame, which the frame keeps") scheduling_status simulation_ocean_planes_read(
    const simulation_ocean* ocean, const simulation_frame* frame, simulation_ocean_planes* planes, void* _Nullable* _Nullable error);

[[gnu::nothrow]] void simulation_ocean_destroy(simulation_ocean* _Nullable ocean);

[[gnu::nothrow]] MEANING("One frame of foam. It keeps its cover as pair 0 from one frame to the next, and starts from none without it") size_t simulation_foam_plan(
    const simulation_foam_frame* frame, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Side counts the cells along each ring. Twelve half lives before a moment decide what it shows") scheduling_status simulation_foams_create(
    simulation_world* world, const simulation_foam_scene* scene, uint32_t side, simulation_foams* _Nullable* _Nonnull foams, void* _Nullable* _Nullable error);

[[gnu::nothrow]] scheduling_status simulation_foams_edit(simulation_foams* foams, const simulation_foam_scene* scene, void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("The frame keeps the texture") scheduling_status simulation_foams_planes_read(
    const simulation_foams* foams, const simulation_frame* frame, simulation_foam_planes* planes, void* _Nullable* _Nullable error);

[[gnu::nothrow]] void simulation_foams_destroy(simulation_foams* _Nullable foams);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#endif
