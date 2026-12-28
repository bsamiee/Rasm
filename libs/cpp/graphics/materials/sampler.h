#pragma once

#include <stddef.h>

#include "bake.h"
#include "design.h"
#include "graphics/scheduling/pace.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "library.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_sampler material_sampler;

typedef struct material_sampled_object {
    uint32_t slot MEANING("Number of the surface in slots");
    uint32_t object MEANING("Numbers its pieces are drawn by, as in material_instance, so the surface looks the same in a bake");
    uint32_t instance;
    uint32_t face;
} material_sampled_object;

typedef struct material_points {
    void* places MEANING("RGBA32Float. Point of the material in meters, with coverage above 0 in the last lane where a surface is seen");
    void* steps MEANING("RGBA16Float or RGBA32Float. Meters that point moves to the right and down on the material's plane from one pixel to the next, toward the right of the view in the first two "
                        "lanes and down it in the last two");
    void* _Nullable slots MEANING("R32Uint naming the surface of each point, null where all belong to the first object");
    const material_sampled_object* _Nullable objects
        MEANING("Surfaces to form, each with relief of its own. The planes keep what they hold at the points of any other, so several samplers fill one picture");
    size_t object_count MEANING("0 for every covered point, with the numbers of the instance");
    float spacing PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Pixels from one point to the next, all of which a point covers. 0 for 1") USUAL(1.0F, 4.0F);
    uint32_t reserved;
    uint64_t contents MEANING("Number the caller gives these points and changes with them. The same number as in the last call leaves them as they were read, 0 reads them anew");
} material_points;

typedef enum __attribute__((enum_extensibility(closed))) material_preparation : uint32_t {
    material_preparation_prepared MEANING("Found once over the whole surface, at a pitch that can be coarser than the points"),
    material_preparation_omitted MEANING("Left out, so the surface before it shows")
} material_preparation;

typedef struct material_sampled_stage {
    uint32_t node MEANING("Stage of the program's graph, counted from 0. The number of stages for a pass of the environment");
    material_preparation preparation;
    float pitch PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Pitch it was found at, 0 before the first call and where it is left out");
    uint32_t reserved;
} material_sampled_stage;

// --- [OPERATIONS] ----------------------------------------------------------------------

#define MATERIAL_SAMPLER_OPERATIONS(OPERATION) \
    OPERATION(sampler_create, \
        material_status, \
        (material_program * program, \
            const material_instance* _Nullable instance MEANING("Pictures, fields and numbers of these surfaces alone, null for those of the program"), \
            const material_domain* domain MEANING("Part of the material's plane the surface can show, as a wall 30 m long or one repeat, with the finest pitch worth preparing. It takes no " \
                                                  "positions, and a repeat is closed along the cut a bake makes"), \
            const material_environment* _Nullable environment MEANING("As in a bake, but every texture spans the domain at a size of its own. It takes no outline"), \
            uint64_t memory MEANING("Bytes it may hold beside the program and the planes, 0 for 256 MiB. Less memory prepares coarser relief"), \
            scheduling_pace pace, \
            material_sampler* _Nullable* _Nonnull sampler, \
            const material_error* _Nullable* _Nullable error), \
        MEANING("Lays a program on one surface, or on many alike that share a domain, and forms nothing yet. The sampler retains the program and every texture it was given and copies the rest. Its " \
                "calls can come from any thread, one at a time")) \
    OPERATION(sampler_edit, \
        material_status, \
        (material_sampler * sampler, \
            material_program * program, \
            const material_instance* _Nullable instance, \
            const material_environment* _Nullable environment MEANING("Null keeps the surroundings it has"), \
            const material_error* _Nullable* _Nullable error), \
        MEANING("Goes on with an edited program or another one, or with surroundings measured in the meantime. What was prepared before the first stage that changed stays. New surroundings leave " \
                "the " \
                "relief a maker formed, up to the first stage of wear. An unfinished call ends")) \
    OPERATION(sampler_write, \
        material_status, \
        (material_sampler * sampler, \
            const material_points* points, \
            const material_plane* _Nullable planes MEANING("As in a bake, each the size of the points. Directions run along the material's right and down, not those of the view"), \
            size_t plane_count, \
            void* _Nullable rows MEANING("Array texture receiving rows of material_texel, one slice for each bit set in row_mask"), \
            uint64_t row_mask, \
            uint32_t parts MEANING("Most parts to form before returning, 0 for all. A part takes about one command of the pace"), \
            const uint32_t* _Nullable cancelled MEANING("Another thread sets it to 1 to stop the call after the command in flight"), \
            double* _Nullable share MEANING("Share done, written as it advances, 1 once the planes are whole"), \
            material_measure* _Nullable measure MEANING("Which rows of a texel vary over the points formed, asked for or not, and between which values, written once the share is 1"), \
            material_texel* _Nullable mean MEANING("Their mean, weighed as a bake reduces an area, written with it"), \
            const material_error* _Nullable* _Nullable error), \
        MEANING("Forms the points, after the relief, sky and weather around them that no earlier call prepared. Goes on with the last call where it states the same points and " \
                "outputs, or starts another. A call that was stopped has let go of every texture")) \
    OPERATION(sampler_stages_read, \
        size_t, \
        (const material_sampler* sampler, const material_sampled_stage* _Nullable* _Nonnull stages), \
        MEANING("Stages that look across the whole surface, which no point can form by itself, and what the planes show for each. Every other stage is formed at each point. Valid until the next " \
                "call")) \
    OPERATION(sampler_destroy, void, (material_sampler* _Nullable sampler))

MATERIAL_SAMPLER_OPERATIONS(MATERIAL_DECLARATION)

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
