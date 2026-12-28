#pragma once

#include <stddef.h>
#include <stdint.h>

#include "domain.h"
#include "graphics/scheduling/plan.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum imaging_padding_role : uint32_t {
    imaging_padding_role_mask MEANING("Picture whose channel marks the texels a chart covers"),
    imaging_padding_role_planes MEANING("First of 8 planes laid out as the mask, the others in the roles after it"),
    imaging_padding_role_padded MEANING("First of the 8 padded planes, in the order of their sources") = imaging_padding_role_planes + relief_planes,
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
    uint32_t kept MEANING("Channels that stay as they are, as coverage does, a bit each and four to a plane");
    metal_grid_origin first MEANING("Texel of the planes under the first padded one, where the planes reach past the picture asked for");
    uint32_t width MEANING("Texels across the mask and the planes, 0 for those of the padded ones");
    uint32_t height;
} imaging_padding;

static_assert(sizeof(imaging_padding) == 36U && alignof(imaging_padding) == 4U);
static_assert(__builtin_offsetof(imaging_padding, first) == 20U && __builtin_offsetof(imaging_padding, width) == 28U);

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Passes that carry planes past the edges of their charts, so a filter or a mip level across an edge reads no gap") size_t
    imaging_padding_plan(const imaging_padding* padding, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
