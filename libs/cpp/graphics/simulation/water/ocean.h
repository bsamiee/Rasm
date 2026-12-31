#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/effects/water/surface.h"
#include "graphics/shading/numerics/fourier.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/weather.h"
#include "graphics/simulation/domain.h"

#ifndef __METAL_VERSION__
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/queue.h"
#include "graphics/simulation/world.h"

#include "liquid.h"
#include "shallow_water.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { simulation_ocean_radix = shading_fourier_radix, simulation_ocean_longest_side = shading_fourier_longest, simulation_ocean_most_swells = 4, simulation_ocean_most_gains = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [OCEAN]

typedef enum __attribute__((enum_extensibility(closed))) simulation_ocean_role : uint32_t {
    simulation_ocean_role_waves MEANING("Two planes for each band. Displacement in meters and the stretch x and z share, then slope along x and z and stretch along x and z"),
    simulation_ocean_role_motion MEANING("A plane for each band. Velocity of the surface in m/s, then its upward acceleration in m/s2"),
    simulation_ocean_role_spectrum MEANING("A plane for each band. Amplitude of every wave as a complex number in meters, its frequency in rad/s and how far it moves water aside over how far up")
} simulation_ocean_role;

typedef struct SUBJECT(motion) simulation_ocean_swell {
    float height PARAMETER(parameter_unit_meter, 0.0F, 30.0F, "Mean height of the highest third of its waves") USUAL(0.2F, 5.0F);
    float period PARAMETER(parameter_unit_second, 0.5F, 60.0F, "Time between its crests") USUAL(6.0F, 18.0F);
    float heading PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Way it runs, from x toward z") USUAL(-3.1415927F, 3.1415927F);
    float spread PARAMETER(parameter_unit_radian, 0.01F, 3.1416F, "Deviation of its directions") USUAL(0.05F, 0.4F);
    float irregularity PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Deviation of its periods over their mean. Little of it gives long even sets") USUAL(0.03F, 0.15F);
} simulation_ocean_swell;

typedef struct SUBJECT(motion) simulation_ocean_gain {
    float wavelength PARAMETER(parameter_unit_meter, 0.001F, 10000.0F, "Length of a wave from crest to crest");
    float factor PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Height of such waves over what the sea gives them") USUAL(0.0F, 2.0F);
} simulation_ocean_gain;

typedef struct SUBJECT(motion) simulation_ocean_sea {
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
    float tile PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Side of a square the whole sea repeats over, as a texture on a model does, 0 for never. Waves longer than it are left out");
    uint32_t seed SEED("Draw of the waves. The same draw grows and turns with the wind");
    uint32_t swell_count COUNTS("swells");
    uint32_t gain_count COUNTS("gains");
    simulation_ocean_swell swells[simulation_ocean_most_swells];
    simulation_ocean_gain gains MEANING("Points by growing wavelength, straight between them over its logarithm and level past the ends")[simulation_ocean_most_gains];
} simulation_ocean_sea;

typedef struct simulation_ocean_pulse {
    float omega MEANING("Angular frequency of a wave, in rad/s");
    float group MEANING("Speed at which its energy travels, in m/s");
    float shallow MEANING("Hyperbolic tangent of depth over wavelength, 1 in deep water");
} simulation_ocean_pulse;

static_assert(sizeof(simulation_ocean_sea) == 228U && alignof(simulation_ocean_sea) == 4U && __builtin_offsetof(simulation_ocean_sea, swells) == 84U);

#ifndef __METAL_VERSION__

typedef struct SUBJECT(motion) simulation_ocean_frame {
    simulation_ocean_sea sea;
    uint32_t side PARAMETER(parameter_unit_one, 16, 1024, "Waves along a side of each band, a power of 2") USUAL(128, 512);
    double time PARAMETER(parameter_unit_second, -1.0e9, 1.0e9, "Moment of the waves. Any one is as exact as any other");
} simulation_ocean_frame;

#pragma clang assume_nonnull begin

typedef struct REFERENCE simulation_ocean simulation_ocean;

typedef struct SUBJECT(motion) simulation_ocean_planes {
    METAL_OBJECT(MTLTexture) waves MEANING("Planes of simulation_ocean_role_waves, two for each band");
    METAL_OBJECT(MTLTexture) motion MEANING("Planes of simulation_ocean_role_motion, one for each band");
    effect_water_bands bands MEANING("Side and slopes of each band, longest first, and the slopes of ripples too short for them");
    double time PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Moment the waves belong to");
} simulation_ocean_planes;

#pragma clang assume_nonnull end

#endif

// --- [FOAM]

typedef enum __attribute__((enum_extensibility(closed))) simulation_foam_role : uint32_t {
    simulation_foam_role_age MEANING("A plane for each ring of the window. Age of the foam where each place of the water rests, which effect_water_foam_share turns into the share it covers"),
    simulation_foam_role_waves MEANING("Planes of simulation_ocean_role_waves at the end of the frame"),
    simulation_foam_role_motion,
    simulation_foam_role_shallow,
    simulation_foam_role_liquid,
    simulation_foam_role_current,
    simulation_foam_role_release,
    simulation_foam_role_particles,
    simulation_foam_role_contacts
} simulation_foam_role;

typedef struct SUBJECT(light) simulation_foam {
    effect_water_window window MEANING("Region it is kept on, which can follow an eye. Waves shorter than a cell of a ring whiten nothing there. A sea that repeats keeps it on its tile");
    packed_float2 breaking PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Squeeze of the surface at which foam starts and is full. 1 is a fold") USUAL(0.2F, 1.0F);
    packed_float2 drift PARAMETER(parameter_unit_meter_per_second, -100.0F, 100.0F, "Way it travels over the water, across x and z") USUAL(-1.0F, 1.0F);
    float half_life PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "Time in which half of it is gone. 0 keeps it on breaking crests alone") USUAL(1.0F, 20.0F);
    packed_float2 fall PARAMETER(parameter_unit_one, 0, __FLT_MAX__, "Downward acceleration in units of gravity, from none to full. Equal ends omit it");
    packed_float2 curl PARAMETER(parameter_unit_per_second, 0, __FLT_MAX__, "Spin drawing in air, from none to full. Equal ends omit it");
    packed_float2 impact PARAMETER(parameter_unit_meter_per_second, 0, __FLT_MAX__, "Closing speed at a collision, from none to full. Equal ends omit it");
    packed_float2 curvature PARAMETER(parameter_unit_per_meter, 0, __FLT_MAX__, "Sharpness of a crest, from none to full. Equal ends omit it");
    packed_float2 speed PARAMETER(parameter_unit_meter_per_second, 0, __FLT_MAX__, "Speeds between which the other sources count, from none to full. Equal ends omit it");
    float rate PARAMETER(parameter_unit_per_second, 0, __FLT_MAX__, "Share of cover formed each second at full strength. Zero takes the full crest at once");
    float spreading PARAMETER(parameter_unit_square_meter_per_second, 0, __FLT_MAX__, "Diffusivity of a patch");
    float streaking PARAMETER(parameter_unit_one, 0, 1.0F, "Share of the spread that follows the drift");
    float spray PARAMETER(parameter_unit_per_square_meter, 0, __FLT_MAX__, "Drops per square meter of new cover");
    float bubbles PARAMETER(parameter_unit_per_square_meter, 0, __FLT_MAX__, "Bubbles per square meter of new cover");
    float bubble PARAMETER(parameter_unit_meter, 0, __FLT_MAX__, "Median diameter of a bubble or drop");
    uint32_t capacity PARAMETER(parameter_unit_one, 0, INT32_MAX, "Most drops and bubbles over the innermost window");
} simulation_foam;

static_assert(sizeof(simulation_foam) == 104U);

#ifndef __METAL_VERSION__

typedef struct SUBJECT(motion) simulation_foam_frame {
    simulation_foam foam;
    effect_water_window before MEANING("Region the foam before it lay on, as simulation_foam_window answered it then");
    effect_water_bands bands MEANING("Bands of the waves given");
    uint32_t side PARAMETER(parameter_unit_one, 1, 4096, "Cells along a side of each ring") USUAL(256, 1024);
    float interval PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "Time since the foam before it");
    double time PARAMETER(parameter_unit_second, -1.0e9, 1.0e9, "Moment the frame ends at");
    simulation_domain domain MEANING("Extent of the supplied shallow water or liquid grid");
} simulation_foam_frame;

#pragma clang assume_nonnull begin

typedef struct REFERENCE simulation_foams simulation_foams;

typedef struct simulation_foam_scene {
    const simulation_ocean* _Nullable ocean;
    const simulation_shallow* _Nullable shallow;
    const simulation_liquid* _Nullable liquid;
    simulation_foam foam;
} simulation_foam_scene;

typedef struct simulation_foam_planes {
    METAL_OBJECT(MTLTexture) age MEANING("Planes of simulation_foam_role_age, one for each ring");
    effect_water_window window MEANING("Region they lie on");
    METAL_OBJECT(MTLTexture) current MEANING("Surface velocity then elevation over the innermost ring");
    METAL_OBJECT(MTLTexture) release MEANING("Drops and bubbles formed per square meter, then diameter and fresh cover");
    METAL_OBJECT(MTLTexture) _Nullable contacts MEANING("Pressure in Pa where drops land, then ring height, fresh cover and number of contacts");
    METAL_OBJECT(MTLBuffer) _Nullable particles RECORD(simulation_particle) MEANING("Parcels of spray and bubbles. A life of zero leaves a slot free");
} simulation_foam_planes;

#pragma clang assume_nonnull end

#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OCEAN]

static inline simulation_ocean_pulse simulation_ocean_pulse_of(const float wave, const float depth, const float tension) {
    const float twice = 2.0F * wave * depth;
    const float shallow = PRECISE(tanh)(wave * depth);
    const float stiff = tension * wave * wave;
    const float omega = __builtin_sqrtf((shading_standard_gravity + stiff) * wave * shallow);
    const float bottomed = twice < 40.0F ? twice / PRECISE(sinh)(twice) : 0.0F;
    const simulation_ocean_pulse pulse = {omega, 0.5F * omega / wave * ((shading_standard_gravity + 3.0F * stiff) / (shading_standard_gravity + stiff) + bottomed), shallow};
    return pulse;
}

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
    uint32_t side PARAMETER(parameter_unit_one, simulation_ocean_radix, simulation_ocean_longest_side, "Waves along a side of each band, a power of 2") USUAL(128, 512),
    simulation_ocean* _Nullable* _Nonnull ocean,
    void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Holds from the next frame the world solves. The same draw grows and turns with the wind, and can change how many bands the sea has") scheduling_status simulation_ocean_edit(
    simulation_ocean* ocean, const simulation_ocean_sea* sea, void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Names the planes of a frame, which the frame keeps") scheduling_status simulation_ocean_planes_read(
    const simulation_ocean* ocean, const simulation_frame* frame, simulation_ocean_planes* planes, void* _Nullable* _Nullable error);

[[gnu::nothrow]] void simulation_ocean_destroy(simulation_ocean* _Nullable ocean);

// --- [FOAM]

[[gnu::nothrow]]
MEANING("Region the foam of a moment lies on: the one asked for, moved by up to half a cell of its widest ring so that drifting foam stays whole in its cells, or the tile of a sea that "
        "repeats") effect_water_window
simulation_foam_window(const simulation_foam* foam, const effect_water_bands* bands, uint32_t side, double time);

[[gnu::nothrow]] MEANING("One frame of foam. It keeps its age as pair 0 from one frame to the next, and starts from none without it") size_t simulation_foam_plan(
    const simulation_foam_frame* frame, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Side counts the cells along each ring. Eight half lives before a moment decide what it shows") scheduling_status simulation_foams_create(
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
