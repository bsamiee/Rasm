#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { equalization_bins = 256U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Equalization {
    packed_float3 luminance MEANING("Share of each channel in luminance");
    float darkest MEANING("Stops where the histogram starts, as the logarithm of luminance");
    float range MEANING("Stops the histogram spans");
    float limit MEANING("Greatest gain in contrast");
    float amount MEANING("Share of the equalized level taken, where 0 leaves the picture alone");
    uint32_t columns MEANING("Tiles across");
    uint32_t rows MEANING("Tiles down");
} Equalization;

static_assert(sizeof(Equalization) == 36U && alignof(Equalization) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
static inline auto equalization_place(const float3 rgb, const Equalization settings) -> float {
    return metal::saturate((metal::log2(metal::max(metal::dot(rgb, float3(settings.luminance)), FLT_MIN)) - settings.darkest) / settings.range);
}
#endif
