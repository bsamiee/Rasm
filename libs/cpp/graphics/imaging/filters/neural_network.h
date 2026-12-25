#pragma once

#include "../../shading/neural_network.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { neural_pictures = 16 };
enum { feature_inputs = 16, feature_width = 8, feature_height = 4, feature_channels = 32, feature_simdgroups = 4, feature_kernel = 3, feature_banks = 1 << 12 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Neural_pass {
    metal_neural_network network;
    uint32_t pictures MEANING("Pictures read, at most 16 of four numbers a pixel. The numbers a neighborhood holds come first among the inputs, zeros fill the rest");
    uint32_t targets MEANING("Pictures written, four numbers a pixel each");
    uint32_t side MEANING("Taps along each edge of the neighborhood, odd, with no more taps than the width of the network when they are weighed");
    uint32_t spacing MEANING("Pixels between taps");
    float narrowing MEANING("Gain under the logarithm the first picture is read through, 0 to read it as it is");
    float widening MEANING("Gain under the logarithm the first target is taken out of, 0 to write it as it is");
    float kept MEANING("Share of the first picture in the first target, 1 to return a weighed picture as it came");
    uint32_t reserved;
} Neural_pass;

static_assert(sizeof(Neural_pass) == 48U && alignof(Neural_pass) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
static inline uint32_t neural_overlap(const Neural_pass* const passes, const uint32_t count) {
    return count == 0U ? 0U : passes[count - 1U].spacing * (passes[count - 1U].side / 2U) + neural_overlap(passes, count - 1U);
}

static inline uint32_t neural_feature_bytes(const Neural_pass pass) { return pass.network.inputs * neural_block * neural_half_bits / 8U; }
#endif
