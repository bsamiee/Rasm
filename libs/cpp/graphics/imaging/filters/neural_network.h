#pragma once

#include "graphics/imaging/color/luminance.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { neural_rows = 32, neural_products = 16, neural_inputs = 448, neural_alignment = 128, neural_weight_size = 2 };

enum { neural_pictures = 16, neural_group_width = 8, neural_group_height = neural_rows / neural_group_width };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum neural_constant : uint32_t { neural_constant_width, neural_constant_weighs } neural_constant;

typedef struct imaging_neural_network {
    uint32_t inputs MEANING("Numbers the first product reads, a multiple of the width up to 448");
    uint32_t width MEANING("Numbers every product returns, 32 or 64");
    uint32_t hidden MEANING("Products after the first, at most 15");
    float slope MEANING("Share of a negative sum that passes between products");
} imaging_neural_network;

typedef struct Neural_pass {
    imaging_neural_network network;
    uint32_t pictures
        MEANING("Pictures read, at most 16 of four numbers a pixel. A neighborhood of each comes first among the inputs, then the place in the picture from 0 to 1 across and down, then zeros");
    uint32_t targets MEANING("Pictures written, four numbers a pixel each");
    uint32_t side MEANING("Taps along each edge of the neighborhood, odd, with no more taps than the width of the network when they are weighed");
    float spacing MEANING("Pixels of the target between taps. Pictures of another size are read at the same place");
    float narrowing MEANING("Gain under the logarithm the first picture is read through, 0 to read it as it is");
    float widening MEANING("Gain under the logarithm the first target is taken out of, 0 to write it as it is");
    float kept MEANING("Share of the first picture in the first target, 1 to return a weighed picture as it came");
} Neural_pass;

typedef struct Affine_grid {
    Light_weights light MEANING("Shares of the channels in the light that picks a slice");
    packed_float2 range MEANING("Light at the first and the last slice");
    packed_float2 stops MEANING("Least and greatest gain in stops");
    float strength PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the grid's color in the result");
} Affine_grid;

static_assert(sizeof(imaging_neural_network) == 16U && alignof(imaging_neural_network) == 4U);
static_assert(sizeof(Neural_pass) == 44U && alignof(Neural_pass) == 4U);
static_assert(sizeof(Affine_grid) == 32U && alignof(Affine_grid) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline uint32_t neural_columns(const imaging_neural_network network) { return network.inputs + network.hidden * network.width; }

static inline uint32_t neural_row_weights(const imaging_neural_network network) {
    const uint32_t aligned = neural_alignment / neural_weight_size;
    return (neural_columns(network) + aligned - 1U) / aligned * aligned;
}

#ifndef __METAL_VERSION__
static inline uint32_t neural_weight_count(const imaging_neural_network network) { return (neural_columns(network) + network.hidden + 1U) * network.width; }

static inline uint32_t neural_stored_count(const imaging_neural_network network) { return (neural_row_weights(network) + network.hidden + 1U) * network.width; }

static inline uint32_t neural_input_count(const Neural_pass pass) {
    const uint32_t read = pass.side * pass.side * pass.pictures * 4U + 2U;
    return (read + pass.network.width - 1U) / pass.network.width * pass.network.width;
}

static inline uint32_t neural_scratch_bytes(const Neural_pass pass) { return (pass.network.inputs + pass.network.width) * neural_rows * neural_weight_size; }

static inline uint32_t neural_work(const Neural_pass pass) { return neural_weight_count(pass.network); }
#endif
