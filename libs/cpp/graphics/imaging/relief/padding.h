#pragma once

#include <stddef.h>
#include <stdint.h>

#include "domain.h"
#include "graphics/scheduling/plan.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "outlines.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_padding_role : uint32_t {
    imaging_padding_role_mask MEANING("Picture whose channel marks the texels a chart covers") = 0U,
    imaging_padding_role_planes MEANING("First of 8 planes laid out as the mask, the others in the roles after it") = 1U,
    imaging_padding_role_continuations MEANING("Rows of imaging_continuation, one for each texel past a chart whose surface goes on in another") = imaging_padding_role_planes + relief_planes,
    imaging_padding_role_far_mask MEANING("Mask of the tile the surface goes on in, laid out as the first one. Without it the surface goes on in the same planes. "
                                          "Where it goes on in several tiles, each further one takes a run over the planes the last one padded, with a reach of 0") = imaging_padding_role_continuations
        + 1U,
    imaging_padding_role_far_planes MEANING("First of the 8 planes of that tile") = imaging_padding_role_far_mask + 1U,
    imaging_padding_role_padded MEANING("First of the 8 padded planes, in the order of their sources") = imaging_padding_role_far_planes + relief_planes,
    imaging_padding_role_count = imaging_padding_role_padded + relief_planes
} imaging_padding_role;

typedef enum __attribute__((enum_extensibility(closed))) imaging_padding_numbers : uint32_t {
    imaging_padding_numbers_real,
    imaging_padding_numbers_signed,
    imaging_padding_numbers_unsigned
} imaging_padding_numbers;

typedef struct imaging_padding {
    float threshold PARAMETER(parameter_unit_one, 0.0F, 1.0F, "A texel is covered where its channel lies above this");
    uint32_t channel PARAMETER(parameter_unit_one, 0, 3, "Channel of the mask");
    uint32_t reach PARAMETER(parameter_unit_pixel, 0, relief_side, "Texels past a chart that take the value of the covered one nearest to them. Farther ones keep their own") USUAL(2, 32);
    imaging_padding_numbers numbers MEANING("Numbers the planes hold. Integers name things and are never blended");
    uint32_t continuations MEANING("Rows of continuations, 0 for none. A texel takes its value from where the surface goes on, turned with it, and only the others from the nearest texel");
    metal_grid_origin first MEANING("Texel of the planes under the first padded one, where the planes reach past the picture asked for");
    uint32_t width MEANING("Texels across the mask and the planes, 0 for those of the padded ones");
    uint32_t height;
    metal_grid_origin corner MEANING("Texel of the raster under the first one of the planes. Continuations count from the corner of the raster");
    packed_float2 beyond MEANING("Column and row of the raster under the corner of the far planes, -4096 and 0 for the tile to the left of one 4,096 wide");
    imaging_carried_lane lanes MEANING("What each channel holds, four to a plane, which says how it turns or that it stays as it is")[4 * relief_planes];
} imaging_padding;

static_assert(sizeof(imaging_padding) == 692U && alignof(imaging_padding) == 4U);
static_assert(__builtin_offsetof(imaging_padding, first) == 20U && __builtin_offsetof(imaging_padding, corner) == 36U && __builtin_offsetof(imaging_padding, lanes) == 52U);

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Passes that carry planes past the edges of their charts, so a filter or a mip level across an edge reads no gap") size_t
    imaging_padding_plan(const imaging_padding* padding, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
