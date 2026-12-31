#pragma once

#include "data/parameters/parameter.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

#include "resizing.h"

#ifndef __METAL_VERSION__
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#endif

// --- [VALUES] --------------------------------------------------------------------------

CONSTANT uint32_t resizing_constant_filter = 0U;
CONSTANT uint32_t resizing_constant_reads_color = 1U;
CONSTANT uint32_t resizing_constant_writes_color = 2U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Resized_axis {
    imaging_resampling shape;
    shading_color_pixel pixels;
    shading_texture_wrap beyond;
    uint32_t upright MEANING("1 to go down the columns, 0 along the rows");
    uint32_t origin MEANING("First pixel drawn in the whole result");
    uint32_t whole MEANING("Pixels of the whole result");
    int32_t first MEANING("Texel of the picture given on which the region starts");
    uint32_t texels MEANING("Texels of the region");
    uint32_t mirrored MEANING("1 to start from the last pixel of the whole result");
    uint32_t transposed MEANING("1 where the picture read lies with its rows and columns exchanged");
};

static_assert(sizeof(Resized_axis) == 56U);

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Texels to each side of its place that a pixel reads, where it spans so many of them") inline auto resampling_reach(const imaging_resampling shape, const float breadth) -> float {
    const float wide = breadth > 1.0F ? breadth : 1.0F;
    switch (shape.filter) {
    case imaging_resampling_filter_box:
        return 0.5F * breadth;
    case imaging_resampling_filter_nearest:
        return 0.0F;
    case imaging_resampling_filter_linear:
        return wide;
    case imaging_resampling_filter_cubic:
        return 2.0F * wide;
    case imaging_resampling_filter_lanczos:
        return static_cast<float>(shape.lobes) * wide;
    }
}

#ifndef __METAL_VERSION__
#pragma clang assume_nonnull begin

namespace graphics::imaging {

auto resized(scheduling::Plan& plan, scheduling::Resource picture, const imaging_resizing& resizing, const scheduling_resource& output) -> scheduling::Resource;

inline auto resized(
    scheduling::Plan& plan, scheduling::Resource picture, const scheduling_resource& content, const scheduling_resource& output, shading_kernel_origin origin = {}, shading_kernel_origin whole = {})
    -> scheduling::Resource {
    return resized(plan,
        picture,
        imaging_resizing{
            .columns = content.extent[0],
            .rows = content.extent[1],
            .origin = origin,
            .whole = whole,
            .growing = {.filter = imaging_resampling_filter_cubic, .softness = 1.0F},
            .across = shading_texture_wrap_clamp,
            .down = shading_texture_wrap_clamp
        },
        output);
}

}

#pragma clang assume_nonnull end
#endif
