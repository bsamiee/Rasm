#pragma once

#include <stddef.h>

#include "graphics/scheduling/plan.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "ground.h"

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) simulation_discharge_parameters {
    float step PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Length of one piece. Finer bends are put in afterwards");
    float speed PARAMETER(parameter_unit_meter_per_second, 0.0F, __FLT_MAX__, "Speed of its tips");
    float duration PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time it grows. Infinite until it reaches its targets");
    float exponent PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Power of the field a tip follows. 0 fills the ground evenly, 1 gives a mineral dendrite, 2 to 3 a bolt that forks, and more a taut arc")
        USUAL(0.5F, 8.0F);
    float pull PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Pull of the nearest target through open ground, against the push of the channel on itself") USUAL(0.0F, 4.0F);
    float least PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Shortest fork kept");
    uint32_t strikes PARAMETER(parameter_unit_one, 1U, 1U << 16U, "Targets it reaches before it stops");
    uint32_t most PARAMETER(parameter_unit_one, 1U, 1U << 18U, "Stations growth stops at");
    metal_seed_parameters seed;
    simulation_growth_girth girth;
} simulation_discharge_parameters;

typedef struct simulation_discharge_scene {
    simulation_growth_ground ground;
    const simulation_growth_tip* _Nullable tips;
    size_t tip_count;
    const packed_float3* _Nullable targets MEANING("Places it ends on, as the earth under a cloud. None gives a figure that spreads until its time or its stations run out");
    size_t target_count;
    simulation_discharge_parameters parameters;
} simulation_discharge_scene;

static_assert(sizeof(simulation_discharge_parameters) == 60U && alignof(simulation_discharge_parameters) == 4U && __builtin_offsetof(simulation_discharge_parameters, seed) == 32U);

// --- [PRESETS]

PRESET simulation_discharge_parameters simulation_discharge_parameters_lightning = {
    .step = 40.0F,
    .speed = 2.0e5F,
    .duration = INFINITY,
    .exponent = 2.5F,
    .pull = 0.6F,
    .least = 180.0F,
    .strikes = 1U,
    .most = 1U << 13U,
    .seed = {.seed = 3},
    .girth = {.tip = 0.006F, .widest = 0.08F, .power = 2.0F}
};
PRESET simulation_discharge_parameters simulation_discharge_parameters_crawler = {
    .step = 40.0F,
    .speed = 2.0e5F,
    .duration = INFINITY,
    .exponent = 1.6F,
    .pull = 0.25F,
    .least = 120.0F,
    .strikes = 3U,
    .most = 1U << 13U,
    .seed = {.seed = 3},
    .girth = {.tip = 0.006F, .widest = 0.08F, .power = 2.0F}
};
PRESET simulation_discharge_parameters simulation_discharge_parameters_arc = {
    .step = 0.006F,
    .speed = 80.0F,
    .duration = INFINITY,
    .exponent = 7.0F,
    .pull = 3.0F,
    .least = 0.024F,
    .strikes = 1U,
    .most = 1U << 13U,
    .seed = {.seed = 3},
    .girth = {.tip = 0.00015F, .widest = 0.0012F, .power = 2.0F}
};
PRESET simulation_discharge_parameters simulation_discharge_parameters_lichtenberg_figure = {
    .step = 0.004F,
    .speed = 1.0e5F,
    .duration = INFINITY,
    .exponent = 1.6F,
    .least = 0.008F,
    .strikes = 1U,
    .most = 1U << 13U,
    .seed = {.seed = 3},
    .girth = {.tip = 0.0001F, .widest = 0.003F, .power = 2.2F}
};
PRESET simulation_discharge_parameters simulation_discharge_parameters_mineral_dendrite = {
    .step = 0.0004F, .speed = 1.0e-10F, .duration = INFINITY, .exponent = 0.8F, .strikes = 1U, .most = 1U << 13U, .seed = {.seed = 3}, .girth = {.tip = 0.0002F, .widest = 0.0009F, .power = 3.0F}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __cplusplus
extern "C" {
#endif

[[gnu::nothrow]]
MEANING("Grows channels where the field is strongest, after Niemeyer, Pietronero and Wiesmann, around what stands in the way. The way to a target has order 0. Gives the stations that "
        "takes, and writes them where capacity holds that many. The same scene gives the same rows")
size_t simulation_discharge_grow(const simulation_discharge_scene* scene, field_branch_station* _Nullable stations, size_t capacity, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif

#pragma clang assume_nonnull end
