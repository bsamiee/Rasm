#pragma once

#include "graphics/shading/kernel.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifndef __METAL_VERSION__
#include "bake.h"
#include "design.h"
#include "library.h"
#include "materials.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_threshold {
    float color PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Least distance in Oklab a person sees between two colors, of the body or of any layer by its share, 0 for the usual one")
        USUAL(0.01F, 0.05F);
    float gloss PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Least change a person sees in a perceptual roughness or in its direction, 0 for the usual one") USUAL(0.02F, 0.1F);
    float slope PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Least change a person sees in the rise of the outermost surface, a step in height counted over one texel, 0 for the usual one")
        USUAL(0.01F, 0.1F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Least change a person sees in the share matter covers, or in the depth of a layer as a share of it, 0 for the usual one") USUAL(0.01F, 0.1F);
    float gain PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Times a change is taken. A control moved by a twentieth of its range takes 20 to stand for the whole range, 0 for once")
        USUAL(1.0F, 100.0F);
} material_threshold;

typedef struct material_difference {
    float greatest MEANING("Greatest difference, in steps a person just sees");
    uint32_t marked MEANING("Texels that differ by such a step or more");
    uint32_t covered MEANING("Texels the surface covers");
    metal_grid_origin low MEANING("First column and row of the marked texels");
    metal_grid_origin high MEANING("Column and row past the last of them, 0 where none is marked");
} material_difference;

static_assert(sizeof(material_threshold) == 20U && sizeof(material_difference) == 28U);

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_threshold material_threshold_seen = {.color = 0.02F, .gloss = 0.05F, .slope = 0.02F, .share = 0.02F, .gain = 1.0F};

PRESET material_difference material_difference_none = {.low = {~0U, ~0U}};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline material_threshold material_threshold_resolved(const material_threshold stated) {
    const material_threshold usual = material_threshold_seen;
    material_threshold held = stated;
    held.color = stated.color > 0.0F ? stated.color : usual.color;
    held.gloss = stated.gloss > 0.0F ? stated.gloss : usual.gloss;
    held.slope = stated.slope > 0.0F ? stated.slope : usual.slope;
    held.share = stated.share > 0.0F ? stated.share : usual.share;
    held.gain = stated.gain > 0.0F ? stated.gain : usual.gain;
    return held;
}

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

#define MATERIAL_COMPARISON_OPERATIONS(OPERATION) \
    OPERATION(bake_compare, \
        material_status, \
        (material_bake * bake, \
            material_program * other MEANING("Program of the same library to form beside that of the bake"), \
            const material_instance* _Nullable instance MEANING("Pictures, fields and numbers of the other surface alone, null for those of its program"), \
            const material_threshold* _Nullable least MEANING("Null for the usual one"), \
            void* difference MEANING("Texture of the size of the domain, in any floating point format compute shaders write. Its first channel takes the change in steps a person just sees"), \
            const uint32_t* _Nullable cancelled MEANING("Another thread sets it to 1 to stop the call after the command in flight"), \
            double* _Nullable share MEANING("Share done, written as it advances"), \
            material_difference* found, \
            const material_error* _Nullable* _Nullable error), \
        MEANING("Forms the domain with two programs and finds where a person sees them differ. Both are closed along the cuts of the bake, so a repeating tile differs only where its material does. " \
                "The bake goes on with its own program. An unfinished window ends, and a call that was stopped starts over"))

#ifdef __cplusplus
extern "C" {
#endif

MATERIAL_COMPARISON_OPERATIONS(MATERIAL_DECLARATION)

#ifdef __cplusplus
}
#endif

#pragma clang assume_nonnull end

#endif
