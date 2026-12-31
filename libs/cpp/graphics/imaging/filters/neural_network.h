#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/imaging/color/measures.h"
#include "graphics/shading/kernel.h"

#ifndef __METAL_VERSION__
#include <stddef.h>
#include <stdint.h>

#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_neural_rows = 32, imaging_neural_products = 16, imaging_neural_inputs = 448, imaging_neural_alignment = 128, imaging_neural_weight_size = 2 };

enum { imaging_neural_pictures = 16, imaging_neural_group_width = 8, imaging_neural_group_height = imaging_neural_rows / imaging_neural_group_width };

enum : uint32_t { imaging_neural_constant_width, imaging_neural_constant_weighs };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct imaging_neural_layer {
    uint32_t guides MEANING("Pictures of the caller it reads, from the first on. Those the layer before it wrote follow them, 16 in all at most");
    uint32_t targets MEANING("Pictures it writes, four numbers a pixel each, at most a quarter of its width");
    uint32_t weighs MEANING("1 to return the neighborhood of the first picture, weighed by the products, as one picture. 0 to return the products");
    uint32_t width MEANING("Numbers every product returns, 32 or 64");
    uint32_t hidden PARAMETER(parameter_unit_one, 0, imaging_neural_products - 1, "Products after the first") USUAL(0, 3);
    uint32_t side MEANING("Taps along each edge of the neighborhood, odd and at most 9, with no more taps than the width when they are weighed");
    float slope PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Share of a negative sum that passes between products") USUAL(0.0F, 0.2F);
    float spacing PARAMETER(parameter_unit_pixel, 0.0F, __FLT_MAX__, "Pixels of the target between taps. Pictures of another size are read at the same place") USUAL(1.0F, 8.0F);
    float narrowing PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Gain under the logarithm the first picture is read through, 0 to read it as it is");
    float widening PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Gain under the logarithm the first target is taken out of, 0 to write it as it is");
    float kept PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Share of the first picture in the first target, 1 to return a weighed picture as it came") USUAL(0.0F, 1.0F);
} imaging_neural_layer;

typedef struct imaging_neural_pass {
    imaging_neural_layer layer;
    uint32_t inputs MEANING("Numbers the first product reads, a multiple of the width up to 448. A neighborhood of each picture comes first, then the place in the picture from 0 to 1 across and "
                            "down, then zeros");
    uint32_t pictures MEANING("Pictures read, four numbers a pixel each");
} imaging_neural_pass;

typedef struct SUBJECT(quality) imaging_neural_grade {
    imaging_light_weights light MEANING("Shares of the channels in the light that picks a slice");
    packed_float2 range MEANING("Light at the first and the last slice");
    packed_float2 stops PARAMETER(parameter_unit_stop, -__FLT_MAX__, __FLT_MAX__, "Bounds of the gain") LANES("least", "most") USUAL(-4.0F, 4.0F);
    float strength PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the grid's color in the result");
    uint32_t across PARAMETER(parameter_unit_one, 1, shading_grid_longest_side, "Cells of the grid along the width of the picture") USUAL(8, 32);
    uint32_t down PARAMETER(parameter_unit_one, 1, shading_grid_longest_side, "Cells of the grid along its height") USUAL(8, 32);
} imaging_neural_grade;

static_assert(sizeof(imaging_neural_layer) == 44U && alignof(imaging_neural_layer) == 4U);
static_assert(sizeof(imaging_neural_pass) == 52U && alignof(imaging_neural_pass) == 4U);
static_assert(sizeof(imaging_neural_grade) == 40U && alignof(imaging_neural_grade) == 4U);

#ifndef __METAL_VERSION__

typedef enum __attribute__((enum_extensibility(open))) imaging_neural_role : uint32_t {
    imaging_neural_role_picture MEANING("Picture a grid grades") = 0U,
    imaging_neural_role_graded MEANING("That picture, graded") = 1U,
    imaging_neural_role_guide MEANING("First picture the layers read, of any size. The other 15 take the roles after it") = 2U,
    imaging_neural_role_target MEANING("First picture the last layer writes. The other 15 take the roles after it") = imaging_neural_role_guide + imaging_neural_pictures,
    imaging_neural_role_weights MEANING("Weights of the first layer as its passes read them, made once and kept while they stay the same. The other layers take the roles after it") =
            imaging_neural_role_target
        + imaging_neural_pictures
} imaging_neural_role;

typedef struct imaging_neural_network {
    const imaging_neural_layer* _Nonnull layers;
    size_t layer_count;
    const float* _Nonnull weights MEANING("Weights of the layers one after another, each as many as imaging_neural_weight_count states");
    size_t weight_count;
    const imaging_neural_grade* _Nullable grade
        MEANING("Grid of gains and offsets the last layer writes, half of its targets for each slice of light, by which the picture is graded. Null where its targets are the answer");
} imaging_neural_network;

#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline uint32_t imaging_neural_columns(const imaging_neural_pass pass) { return pass.inputs + pass.layer.hidden * pass.layer.width; }

static inline uint32_t imaging_neural_row_weights(const imaging_neural_pass pass) {
    const uint32_t aligned = imaging_neural_alignment / imaging_neural_weight_size;
    return (imaging_neural_columns(pass) + aligned - 1U) / aligned * aligned;
}

#ifndef __METAL_VERSION__

MEANING("Pass of a layer that reads as many pictures of the layer before it") static inline imaging_neural_pass imaging_neural_pass_after(const uint32_t before, const imaging_neural_layer layer) {
    const uint32_t pictures = layer.guides + before;
    const uint32_t read = layer.side * layer.side * pictures * 4U + 2U;
    const imaging_neural_pass pass = {.layer = layer, .inputs = (read + layer.width - 1U) / layer.width * layer.width, .pictures = pictures};
    return pass;
}

MEANING("Weights a layer takes: the rows of its products side by side, then a bias for each number of each product") static inline uint32_t imaging_neural_weight_count(
    const imaging_neural_pass pass) {
    return (imaging_neural_columns(pass) + pass.layer.hidden + 1U) * pass.layer.width;
}

[[gnu::nothrow]] MEANING("Passes that evaluate a small network at every pixel, layer by layer, or over a coarse grid that grades a picture") size_t imaging_neural_plan(
    const imaging_neural_network* _Nonnull network, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif
