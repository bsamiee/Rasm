#pragma once

#include <stddef.h>
#include <stdint.h>

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/scheduling/plan.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/random/hash.h"
#include "graphics/simulation/domain.h"

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SCENE]

typedef struct SUBJECT(pattern) simulation_growth_tip {
    packed_float3 position PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Where it starts in the scene");
    packed_float3 heading MEANING("Direction it sets out in. 0 leaves that to what draws it");
    float time PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "When it starts");
} simulation_growth_tip;

static_assert(sizeof(simulation_growth_tip) == 28U && alignof(simulation_growth_tip) == 4U);

typedef struct simulation_growth_scene {
    simulation_domain domain MEANING("Box growth stays in. One axis shorter than a step leaves a flat sheet with one cell on that axis, and an axis periodic at both ends repeats");
    uint32_t cells MEANING("Cells of the lists along each axis")[3];
    const float* _Nullable openness MEANING("Share of open ground in each cell, along x, then y, then z. More of it draws more growth, and 0 is a wall. Null leaves the whole box open");
    const float* _Nullable opening MEANING("Seconds at which each cell opens to growth, as the arrival of another growth does. Null opens all at the start");
    const simulation_growth_tip* _Nullable COUNTED_BY(tip_count) tips
        MEANING("Where growth starts. The draws of a tip follow its place, so its branches stay as they were while others come, move or go");
    size_t tip_count;
    const packed_float3* _Nullable COUNTED_BY(target_count) targets
        MEANING("Places growth is after. A branch turns to one within its reach. A discharge ends on them, as on the earth under a cloud, and spreads until its stations run out where there are none");
    size_t target_count;
} simulation_growth_scene;

// --- [BRANCHES]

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
    float persistence PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Way over which a tip forgets its heading. 0 turns at once, a long one runs nearly straight");
    float wander PARAMETER(parameter_unit_radian, 0.0F, 1.5F, "Most a tip turns aside by chance along one persistence") USUAL(0.0F, 0.8F);
    float forking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the stations behind a tip that can put out a side branch. 0 leaves the starts alone, as with cracks");
    packed_float3 pull MEANING("Direction growth leans to, as down for a root, its length the strength against that of the places");
    simulation_branch_meeting meeting;
    uint32_t generations PARAMETER(
        parameter_unit_one, 1U, 8U, "Sizes of branch grown one after another, from the widest apart down to the spacing, each half as far apart as the one before. 1 grows the finest alone")
        USUAL(1.0F, 5.0F);
    uint32_t most PARAMETER(parameter_unit_one, 1U, 1U << 22U, "Stations growth stops at");
    shading_random_seed seed;
    field_branch_girth girth;
    float leader PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Length of the main stem along the heading of the tip, or along the pull when the heading is zero. The crown grows from it");
    packed_float2 angles PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Least and greatest angles of a side branch to its parent. Two zeros let the open ground decide");
} simulation_branch_parameters;

static_assert(sizeof(simulation_branch_parameters) == 96U && alignof(simulation_branch_parameters) == 4U && __builtin_offsetof(simulation_branch_parameters, seed) == 56U);

// --- [DISCHARGE]

typedef struct SUBJECT(pattern) simulation_discharge_parameters {
    float step PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Length of one piece. Finer bends are put in afterwards");
    float speed PARAMETER(parameter_unit_meter_per_second, 0.0F, __FLT_MAX__, "Speed of its tips");
    float exponent PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Power of the field a tip follows. 0 fills the ground evenly, 1 gives a mineral dendrite, 2 to 3 a bolt that forks, and more a taut arc")
        USUAL(0.5F, 8.0F);
    float pull PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Pull of the nearest target through open ground, against the push of the channel on itself") USUAL(0.0F, 4.0F);
    float least PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Shortest fork kept");
    uint32_t strikes PARAMETER(parameter_unit_one, 1U, 1U << 16U, "Targets it reaches before it stops");
    uint32_t most PARAMETER(parameter_unit_one, 1U, 1U << 18U, "Stations growth stops at");
    shading_random_seed seed;
    field_branch_girth girth;
} simulation_discharge_parameters;

static_assert(sizeof(simulation_discharge_parameters) == 56U && alignof(simulation_discharge_parameters) == 4U && __builtin_offsetof(simulation_discharge_parameters, seed) == 28U);

// --- [VALUES] --------------------------------------------------------------------------

PRESET(simulation_branch_parameters, fibrous_root) = {
    .spacing = 0.004F,
    .reach = 0.03F,
    .clearance = 0.0025F,
    .step = 0.001F,
    .speed = 1.2e-7F,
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

PRESET(simulation_branch_parameters, tree) = {
    .spacing = 0.18F,
    .reach = 1.2F,
    .clearance = 0.12F,
    .step = 0.08F,
    .speed = 3.2e-8F,
    .persistence = 0.38F,
    .wander = 0.22F,
    .forking = 0.42F,
    .pull = {0.0F, -0.18F, 0.0F},
    .meeting = simulation_branch_meeting_apart,
    .generations = 3U,
    .most = 1U << 16U,
    .seed = {.seed = 1},
    .girth = {.tip = 0.004F, .widest = 0.24F, .power = 2.2F, .thickening = 0.1F},
    .leader = 4.0F,
    .angles = {0.52F, 1.22F}
};

PRESET(simulation_branch_parameters, tree_root) = {
    .spacing = 0.012F,
    .reach = 0.06F,
    .clearance = 0.006F,
    .step = 0.001F,
    .speed = 1.2e-7F,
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

PRESET(simulation_branch_parameters, leaf_vein) = {
    .spacing = 0.0012F,
    .reach = 0.012F,
    .clearance = 0.0009F,
    .step = 0.0003F,
    .speed = 1.2e-7F,
    .persistence = 0.0008F,
    .wander = 0.15F,
    .forking = 1.0F,
    .meeting = simulation_branch_meeting_joined,
    .generations = 4U,
    .most = 1U << 16U,
    .seed = {.seed = 1},
    .girth = {.tip = 3.0e-5F, .widest = 0.0009F, .power = 3.0F}
};

PRESET(simulation_branch_parameters, coral) = {
    .spacing = 0.02F,
    .reach = 0.09F,
    .clearance = 0.014F,
    .step = 0.004F,
    .speed = 3.0e-9F,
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

PRESET(simulation_branch_parameters, crack) = {
    .spacing = 0.05F,
    .reach = 0.25F,
    .clearance = 0.035F,
    .step = 0.004F,
    .speed = 0.05F,
    .persistence = 0.1F,
    .wander = 0.7F,
    .forking = 0.06F,
    .meeting = simulation_branch_meeting_stopped,
    .generations = 3U,
    .most = 1U << 16U,
    .seed = {.seed = 1},
    .girth = {.tip = 0.0001F, .widest = 0.0015F, .power = 4.0F}
};

PRESET(simulation_discharge_parameters, lightning) = {
    .step = 40.0F, .speed = 2.0e5F, .exponent = 2.5F, .pull = 0.6F, .least = 180.0F, .strikes = 1U, .most = 1U << 13U, .seed = {.seed = 3}, .girth = {.tip = 0.006F, .widest = 0.08F, .power = 2.0F}
};

PRESET(simulation_discharge_parameters, crawler) = {
    .step = 40.0F, .speed = 2.0e5F, .exponent = 1.6F, .pull = 0.25F, .least = 120.0F, .strikes = 3U, .most = 1U << 13U, .seed = {.seed = 3}, .girth = {.tip = 0.006F, .widest = 0.08F, .power = 2.0F}
};

PRESET(simulation_discharge_parameters, arc) = {
    .step = 0.006F, .speed = 80.0F, .exponent = 7.0F, .pull = 3.0F, .least = 0.024F, .strikes = 1U, .most = 1U << 13U, .seed = {.seed = 3}, .girth = {.tip = 0.00015F, .widest = 0.0012F, .power = 2.0F}
};

PRESET(simulation_discharge_parameters, lichtenberg_figure) = {
    .step = 0.004F, .speed = 1.0e5F, .exponent = 1.6F, .least = 0.008F, .strikes = 1U, .most = 1U << 13U, .seed = {.seed = 3}, .girth = {.tip = 0.0001F, .widest = 0.003F, .power = 2.2F}
};

PRESET(simulation_discharge_parameters, mineral_dendrite) = {
    .step = 0.0004F, .speed = 1.0e-10F, .exponent = 0.8F, .strikes = 1U, .most = 1U << 13U, .seed = {.seed = 3}, .girth = {.tip = 0.0002F, .widest = 0.0009F, .power = 3.0F}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __cplusplus
extern "C" {
#endif

[[gnu::nothrow]]
MEANING("Grows trees from their tips toward open ground, after Runions. Gives the stations that takes, and writes them where capacity holds that many. The same scene gives the same rows, and "
        "field_branches_trim shows them at any moment") size_t simulation_branches_grow(const simulation_growth_scene* scene,
    const simulation_branch_parameters* parameters,
    field_branch_station* _Nullable COUNTED_BY(capacity) stations,
    size_t capacity,
    scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Grows channels where the field is strongest, after Niemeyer, Pietronero and Wiesmann, around what stands in the way. The way to a target has order 0. Writes its stations as "
                         "simulation_branches_grow does") size_t
simulation_discharge_grow(const simulation_growth_scene* scene,
    const simulation_discharge_parameters* parameters,
    field_branch_station* _Nullable COUNTED_BY(capacity) stations,
    size_t capacity,
    scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif

#pragma clang assume_nonnull end
