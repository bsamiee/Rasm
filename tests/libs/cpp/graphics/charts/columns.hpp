#pragma once

#import <Metal/Metal.h>

#include <cstdint>

extern "C" {
#include "graphics/charts/frame.h"
}

namespace graphics::charts {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto constant(float number) -> chart_column { return {.number = number, .scalar = chart_scalar_constant}; }

inline auto column(id<MTLBuffer> _Nonnull numbers, std::uint32_t place = 0U, std::uint32_t lanes = 1U) -> chart_column {
    return {.values = numbers.gpuAddress + (place * sizeof(float)), .stride = static_cast<std::uint32_t>(lanes * sizeof(float)), .scalar = chart_scalar_float32};
}

}
