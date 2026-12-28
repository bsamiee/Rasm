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

typedef enum __attribute__((enum_extensibility(closed))) simulation_branch_meeting : uint32_t {
    simulation_branch_meeting_apart MEANING("A tip that would cross another branch stops before it, as a root does"),
    simulation_branch_meeting_joined MEANING("Tips stay apart while they grow. Each then reaches over to the nearest other branch, as the veins of a leaf close into loops"),
    simulation_branch_meeting_stopped MEANING("A tip ends on the branch it runs into, as a crack ends on an older one")
} simulation_branch_meeting;

typedef struct SUBJECT(pattern) simulation_branch_parameters {
    float spacing PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Distance between the places that draw the finest branches");
    float reach PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Distance from which a tip feels such a place");
    float clearance PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Distance at which a place is reached and draws no more. It keeps branches this far apart");
    float step PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Length of one piece");
    float speed PARAMETER(parameter_unit_meter_per_second, 0.0F, __FLT_MAX__, "Speed of a tip");
    float duration PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time it grows. Infinite until no open ground is left");
    float persistence PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Way over which a tip forgets its heading. 0 turns at once, a long one runs nearly straight");
    float wander PARAMETER(parameter_unit_radian, 0.0F, 1.5F, "Most a tip turns aside by chance along one persistence") USUAL(0.0F, 0.8F);
    float forking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the stations behind a tip that can put out a side branch. 0 leaves the starts alone, as with cracks");
    packed_float3 pull MEANING("Direction growth leans to, as down for a root, its length the strength against that of the places");
    simulation_branch_meeting meeting;
    uint32_t generations PARAMETER(
        parameter_unit_one, 1U, 8U, "Sizes of branch grown one after another, from the widest apart down to the spacing, each half as far apart as the one before. 1 grows the finest alone")
        USUAL(1.0F, 5.0F);
    uint32_t most PARAMETER(parameter_unit_one, 1U, 1U << 22U, "Stations growth stops at");
    metal_seed_parameters seed;
    simulation_growth_girth girth;
} simulation_branch_parameters;

typedef struct simulation_branch_scene {
    simulation_growth_ground ground;
    const simulation_growth_tip* _Nullable tips;
    size_t tip_count;
    simulation_branch_parameters parameters;
} simulation_branch_scene;

static_assert(sizeof(simulation_branch_parameters) == 88U && alignof(simulation_branch_parameters) == 4U && __builtin_offsetof(simulation_branch_parameters, seed) == 60U);

// --- [PRESETS]

PRESET simulation_branch_parameters simulation_branch_parameters_fibrous_root = {
    .spacing = 0.004F,
    .reach = 0.03F,
    .clearance = 0.0025F,
    .step = 0.001F,
    .speed = 1.2e-7F,
    .duration = INFINITY,
    .persistence = 0.004F,
    .wander = 0.7F,
    .forking = 0.5F,
    .pull = {0.0F, 0.25F, 0.0F},
    .meeting = simulation_branch_meeting_apart,
    .generations = 1U,
    .most = 1U << 16U,
    .seed = {.seed = 1},
    .girth = {.tip = 0.00015F, .widest = 0.004F, .power = 2.0F, .thickening = 0.001F}
};
PRESET simulation_branch_parameters simulation_branch_parameters_tree_root = {
    .spacing = 0.012F,
    .reach = 0.06F,
    .clearance = 0.006F,
    .step = 0.001F,
    .speed = 1.2e-7F,
    .duration = INFINITY,
    .persistence = 0.12F,
    .wander = 0.6F,
    .forking = 0.35F,
    .pull = {0.0F, 1.5F, 0.0F},
    .meeting = simulation_branch_meeting_apart,
    .generations = 3U,
    .most = 1U << 16U,
    .seed = {.seed = 1},
    .girth = {.tip = 0.00015F, .widest = 0.01F, .power = 2.0F, .thickening = 0.004F}
};
PRESET simulation_branch_parameters simulation_branch_parameters_leaf_vein = {
    .spacing = 0.0012F,
    .reach = 0.012F,
    .clearance = 0.0009F,
    .step = 0.0003F,
    .speed = 1.2e-7F,
    .duration = INFINITY,
    .persistence = 0.0008F,
    .wander = 0.15F,
    .forking = 1.0F,
    .meeting = simulation_branch_meeting_joined,
    .generations = 4U,
    .most = 1U << 16U,
    .seed = {.seed = 1},
    .girth = {.tip = 3.0e-5F, .widest = 0.0009F, .power = 3.0F}
};
PRESET simulation_branch_parameters simulation_branch_parameters_coral = {
    .spacing = 0.02F,
    .reach = 0.09F,
    .clearance = 0.014F,
    .step = 0.004F,
    .speed = 3.0e-9F,
    .duration = INFINITY,
    .persistence = 0.012F,
    .wander = 0.4F,
    .forking = 0.8F,
    .pull = {0.0F, -0.4F, 0.0F},
    .meeting = simulation_branch_meeting_apart,
    .generations = 1U,
    .most = 1U << 16U,
    .seed = {.seed = 1},
    .girth = {.tip = 0.005F, .widest = 0.03F, .power = 2.6F, .thickening = 0.01F}
};
PRESET simulation_branch_parameters simulation_branch_parameters_crack = {
    .spacing = 0.05F,
    .reach = 0.25F,
    .clearance = 0.035F,
    .step = 0.004F,
    .speed = 0.05F,
    .duration = INFINITY,
    .persistence = 0.1F,
    .wander = 0.7F,
    .forking = 0.06F,
    .meeting = simulation_branch_meeting_stopped,
    .generations = 3U,
    .most = 1U << 16U,
    .seed = {.seed = 1},
    .girth = {.tip = 0.0001F, .widest = 0.0015F, .power = 4.0F}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __cplusplus
extern "C" {
#endif

[[gnu::nothrow]]
MEANING("Grows trees from their tips toward open ground, after Runions. Gives the stations that takes, and writes them where capacity holds that many. The same scene gives the same rows")
size_t simulation_branches_grow(const simulation_branch_scene* scene, field_branch_station* _Nullable stations, size_t capacity, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif

#pragma clang assume_nonnull end
