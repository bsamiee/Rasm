#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"

#ifndef __METAL_VERSION__
#include <stdint.h>
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_film_layer_limit = 4, imaging_film_dye_count = 3, imaging_film_population_count = 3, imaging_film_spectrum_limit = 81 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_film_image_crystals : uint32_t {
    imaging_film_image_crystals_published,
    imaging_film_image_crystals_exposed,
    imaging_film_image_crystals_unexposed
} imaging_film_image_crystals;

typedef enum __attribute__((enum_extensibility(closed))) imaging_film_provenance : uint32_t {
    imaging_film_provenance_chosen,
    imaging_film_provenance_estimated,
    imaging_film_provenance_fitted,
    imaging_film_provenance_measured
} imaging_film_provenance;

typedef struct SUBJECT(tone) UNUSED_WHEN_ZERO imaging_film_spectrum {
    float shortest PARAMETER(parameter_unit_micrometer, 0.3F, 1.0F, "Wavelength of the first value");
    float interval PARAMETER(parameter_unit_micrometer, 0.0F, 1.0F, "Step between values");
    uint32_t count COUNTS("values");
    float values PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Quantity at each wavelength, evenly spaced from the first")[imaging_film_spectrum_limit];
} imaging_film_spectrum;

typedef struct SUBJECT(tone) imaging_film_characteristic {
    float toe PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Log exposure in lux seconds where the straight line starts");
    float shoulder PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Log exposure in lux seconds where it ends");
    float contrast PARAMETER(parameter_unit_one, 0.0F, 15.0F, "Image formed for a tenfold exposure on the straight line, 0 for a layer the stock lacks");
    float toe_width PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Log exposure over which the toe bends");
    float shoulder_width PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Log exposure over which the shoulder bends");
} imaging_film_characteristic;

typedef struct SUBJECT(pattern) imaging_film_population {
    float mass PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Image one crystal forms times its area in um2");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the layer's image these crystals form against its other populations, at most half for the fast and for the slow ones");
} imaging_film_population;

typedef struct SUBJECT(tone) imaging_film_layer {
    imaging_film_spectrum sensitivity MEANING("Sensitivity to energy, 1 at its peak, and none outside the values");
    imaging_film_characteristic curve MEANING("Image the exposed crystals form, which rises with exposure in every stock");
    packed_float3 dyes PARAMETER(parameter_unit_one, 0.0F, 4.0F, "First, second and third dye a unit of this image forms, all 0 for a layer that only holds others back");
    packed_float4 inhibition PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Log exposure the first to the fourth layer lose for a unit of image developed here");
    float depth PARAMETER(parameter_unit_micrometer, 0.0F, 200.0F, "Depth of its underside below the surface");
    float scatter PARAMETER(parameter_unit_micrometer, 0.0F, 100.0F, "Deviation of the light spread inside the layer");
    float completion PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Published development against the time in which contrast comes within 1/e of its end, 0 where contrast grows evenly with time");
    float reciprocity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Exponent by which an exposure past one second loses effect");
} imaging_film_layer;

typedef struct SUBJECT(pattern) imaging_film_layer_crystals {
    imaging_film_population speeds MEANING("Fast, medium and slow crystals, which develop in that order")[imaging_film_population_count];
    float fog PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Variance of the clear layer times its area in um2, which fades as the layer fills");
} imaging_film_layer_crystals;

typedef struct SUBJECT(pattern) imaging_film_granularity {
    imaging_film_layer_crystals layers MEANING("Crystals of each layer")[imaging_film_layer_limit];
    float size_spread PARAMETER(parameter_unit_one, 0.0F, 1.5F, "Deviation of the logarithm of crystal area among crystals of one speed");
    float cloud_density PARAMETER(parameter_unit_one, 0.0005F, 4.0F, "Density at the center of one dye cloud, which sets its radius. Copies leave wide and thin ones") USUAL(0.02F, 1.0F);
    float cloud_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Variance of dye cloud area divided by the squared mean for each speed. 0 gives one size, 1 an exponential distribution");
} imaging_film_granularity;

typedef struct SUBJECT(light) imaging_film_halation {
    packed_float4 shares PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its light that a clear base returns to the first to the fourth layer");
    float thickness PARAMETER(parameter_unit_micrometer, 10.0F, 500.0F, "Thickness of the base");
    float index PARAMETER(parameter_unit_one, 1.0F, 2.0F, "Refractive index of the base");
    float antihalation PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Density of the backing that light crosses before it returns");
} imaging_film_halation;

typedef struct SUBJECT(light) imaging_film_support {
    float reflectance PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light a white base such as paper returns without an image, 0 for a clear one");
    imaging_film_spectrum density MEANING("Density of the base with its tint, its fog and the colored couplers of clear film");
} imaging_film_support;

typedef struct SUBJECT(tone) imaging_film_developer {
    float seconds PARAMETER(parameter_unit_second, 1.0F, 1.0e+5F, "Published time in the developer that sets the contrast");
    float temperature PARAMETER(parameter_unit_kelvin, 250.0F, 400.0F, "Published temperature of that developer");
    float activation PARAMETER(parameter_unit_kelvin, 0.0F, 2.0e+4F, "Activation energy per mole divided by the gas constant");
    float still PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Rate of development in a bath nothing stirs against the published agitation");
    float push_step PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Doublings of the time that push the film by a stop");
    float speed_gain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Log exposure of speed gained for a doubling of the time");
    float exhaustion PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Log exposure a layer loses to its own by-products for a unit of image in a bath nothing stirs");
} imaging_film_developer;

typedef struct imaging_film_evidence {
    imaging_film_provenance sensitivity;
    imaging_film_provenance dyes MEANING("Dyes and base");
    imaging_film_provenance curve;
    imaging_film_provenance grain;
    imaging_film_provenance inhibition;
    imaging_film_provenance optics MEANING("Depths, scatter, halation, backing and base");
    imaging_film_provenance developer;
    imaging_film_provenance reciprocity;
} imaging_film_evidence;

typedef struct SUBJECT(tone) imaging_film_stock {
    imaging_film_layer layers MEANING("Layers that record light. The first three stand for red, green and blue where a control names those")[imaging_film_layer_limit];
    imaging_film_spectrum dyes MEANING("Density of a unit of each dye, cyan, magenta and yellow in most stocks and silver alone in a black and white one")[imaging_film_dye_count];
    imaging_film_support support;
    imaging_film_granularity grain MEANING("Crystals of the layers. Those of another stock can stand here");
    imaging_film_halation halation MEANING("Light the base returns. That of another stock can stand here");
    float inhibitor_reach PARAMETER(parameter_unit_micrometer, 0.0F, 100.0F, "Deviation of the inhibitor that spreads from developing crystals");
    imaging_film_developer developer;
    float middle_exposure PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Log exposure in lux seconds a meter gives an 18 percent gray");
    float middle_image PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Image in which a print on this stock holds a middle gray, 0 for a density of 1");
    float balance PARAMETER(parameter_unit_kelvin, 2000.0F, 25000.0F, "Light under which the layers record gray alike");
    imaging_film_image_crystals image MEANING("Crystals that take the dye in the stock's own process, the exposed ones in a negative and the rest in a slide or an instant print");
    uint32_t separate PARAMETER(parameter_unit_one, 0, 1, "Whether each layer is a record on a strip of its own that prints through its own image alone");
    imaging_film_evidence evidence MEANING("How each group of numbers came to be known");
} imaging_film_stock;

static_assert(sizeof(imaging_film_spectrum) == 336U && sizeof(imaging_film_characteristic) == 20U && sizeof(imaging_film_population) == 8U && sizeof(imaging_film_layer) == 400U);
static_assert(sizeof(imaging_film_granularity) == 124U && sizeof(imaging_film_halation) == 28U && sizeof(imaging_film_support) == 340U && sizeof(imaging_film_developer) == 28U
              && sizeof(imaging_film_evidence) == 32U);
static_assert(sizeof(imaging_film_stock) == 3184U && alignof(imaging_film_stock) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] static inline float imaging_film_dye_depth(const imaging_film_stock stock, const packed_float4 formed) {
    const float whole = formed.x + formed.y + formed.z + formed.w;
    const float summed = formed.x * stock.layers[0].depth + formed.y * stock.layers[1].depth + formed.z * stock.layers[2].depth + formed.w * stock.layers[3].depth;
    return whole > 0.0F ? summed / whole : stock.layers[0].depth;
}

MEANING("Depth in um of the underside of the layers that form each dye, as a scratch meets them") [[gnu::always_inline]] static inline packed_float3 imaging_film_dye_depths(
    const imaging_film_stock stock) {
    const packed_float4 first = {stock.layers[0].dyes.x, stock.layers[1].dyes.x, stock.layers[2].dyes.x, stock.layers[3].dyes.x};
    const packed_float4 second = {stock.layers[0].dyes.y, stock.layers[1].dyes.y, stock.layers[2].dyes.y, stock.layers[3].dyes.y};
    const packed_float4 third = {stock.layers[0].dyes.z, stock.layers[1].dyes.z, stock.layers[2].dyes.z, stock.layers[3].dyes.z};
    const packed_float3 depths = {imaging_film_dye_depth(stock, first), imaging_film_dye_depth(stock, second), imaging_film_dye_depth(stock, third)};
    return depths;
}
