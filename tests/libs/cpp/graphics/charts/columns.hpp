#pragma once

#import <Metal/Metal.h>

#include <cstdint>

#include "metal/image.hpp"

extern "C" {
#include "graphics/charts/columns.h"
#include "graphics/shading/value_scale.h"
}

namespace imaging {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto constant(float number) -> chart_column { return {.number = number, .scalar = chart_scalar_constant}; }

inline auto column(id<MTLBuffer> _Nonnull numbers, std::uint32_t place, std::uint32_t lanes) -> chart_column {
    return {.values = numbers.gpuAddress + (place * sizeof(float)), .stride = static_cast<std::uint32_t>(lanes * sizeof(float)), .scalar = chart_scalar_float32};
}

inline auto channel(chart_column column) -> chart_channel { return {.column = column, .scale = value_scale_between(0, 1)}; }

}
