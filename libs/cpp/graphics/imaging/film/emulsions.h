#pragma once

#include "frame.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { film_layer_limit = 4, film_dye_count = 3, film_population_count = 3, film_spectrum_limit = 81, film_wavelengths = 109 };

enum { film_table_rows = 5, film_lattice_points = 32, film_table_width = film_lattice_points * film_lattice_points, film_table_height = film_table_rows + 3 * film_lattice_points };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) film_stock_code : uint32_t {
    film_stock_code_none,
    film_stock_code_vision3_500t,
    film_stock_code_vision3_250d,
    film_stock_code_ektachrome_100d,
    film_stock_code_portra_400,
    film_stock_code_ektar_100,
    film_stock_code_tri_x_400,
    film_stock_code_vision_2383,
    film_stock_code_measured,
    film_stock_code_kodachrome_64,
    film_stock_code_three_strip,
    film_stock_code_dye_transfer,
    film_stock_code_color_infrared,
    film_stock_code_instant,
    film_stock_code_color_paper,
    film_stock_code_silver_paper,
    film_stock_code_scanner
} film_stock_code;

typedef enum __attribute__((enum_extensibility(closed))) film_spread_code : uint32_t { film_spread_code_light, film_spread_code_inhibitor, film_spread_code_lens } film_spread_code;

typedef enum __attribute__((enum_extensibility(closed))) film_image_code : uint32_t { film_image_code_published, film_image_code_exposed, film_image_code_unexposed } film_image_code;

typedef enum __attribute__((enum_extensibility(closed))) film_light_code : uint32_t {
    film_light_code_color,
    film_light_code_layers,
    film_light_code_reflectance,
    film_light_code_radiance
} film_light_code;

typedef enum __attribute__((enum_extensibility(closed))) film_evidence_code : uint32_t {
    film_evidence_code_chosen,
    film_evidence_code_estimated,
    film_evidence_code_fitted,
    film_evidence_code_measured
} film_evidence_code;

// --- [STOCKS]

typedef struct Film_spectrum {
    float shortest PARAMETER(parameter_unit_micrometer, 0.3F, 1.0F, "Wavelength of the first value");
    float interval PARAMETER(parameter_unit_micrometer, 0.0F, 0.05F, "Step between values");
    uint32_t count PARAMETER(parameter_unit_one, 0, film_spectrum_limit, "Values in use, 0 where nothing was measured");
    float values MEANING("Quantity at each wavelength, evenly spaced from the first")[film_spectrum_limit];
} Film_spectrum;

typedef struct Film_characteristic {
    float toe MEANING("Log exposure in lux seconds where the straight line starts");
    float shoulder MEANING("Log exposure in lux seconds where it ends");
    float contrast PARAMETER(parameter_unit_one, 0.0F, 15.0F, "Image formed for a tenfold exposure on the straight line, 0 for a layer the stock lacks");
    float toe_width PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Log exposure over which the toe bends");
    float shoulder_width PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Log exposure over which the shoulder bends");
} Film_characteristic;

typedef struct Film_population {
    float mass MEANING("Image one crystal forms times its area in um2");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the layer's image these crystals form against its other populations, at most half for the fast and for the slow ones");
} Film_population;

typedef struct Film_layer {
    Film_spectrum sensitivity MEANING("Sensitivity to energy, 1 at its peak, and none outside the values");
    Film_characteristic curve MEANING("Image the exposed crystals form, which rises with exposure in every stock");
    packed_float3 dyes PARAMETER(parameter_unit_one, 0.0F, 4.0F, "First, second and third dye a unit of this image forms, all 0 for a layer that only holds others back");
    packed_float4 inhibition PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Log exposure the first to the fourth layer lose for a unit of image developed here");
    Film_population crystals MEANING("Fast, medium and slow crystals, which develop in that order")[film_population_count];
    float fog MEANING("Variance of the clear layer times its area in um2, which fades as the layer fills");
    float depth PARAMETER(parameter_unit_micrometer, 0.0F, 200.0F, "Depth of its underside below the surface");
    float scatter PARAMETER(parameter_unit_micrometer, 0.0F, 100.0F, "Deviation of the light spread inside the layer");
    float halation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its light that a clear base returns to it");
    float completion PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Published development against the time in which contrast comes within 1/e of its end, 0 where contrast grows evenly with time");
    float reciprocity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Exponent by which an exposure past one second loses effect");
} Film_layer;

typedef struct Film_support {
    float thickness PARAMETER(parameter_unit_micrometer, 10.0F, 500.0F, "Thickness of the base");
    float index PARAMETER(parameter_unit_one, 1.0F, 2.0F, "Refractive index of the base");
    float reflectance PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light a white base such as paper returns without an image, 0 for a clear one");
    float antihalation PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Density of the backing that light crosses before it returns");
} Film_support;

typedef struct Film_gelatin {
    float size_spread PARAMETER(parameter_unit_one, 0.0F, 1.5F, "Deviation of the logarithm of crystal area among crystals of one speed");
    float cloud_density PARAMETER(parameter_unit_one, 0.01F, 4.0F, "Density at the center of one dye cloud, which sets its radius");
    float inhibitor_reach PARAMETER(parameter_unit_micrometer, 0.0F, 100.0F, "Deviation of the inhibitor that spreads from developing crystals");
} Film_gelatin;

typedef struct Film_development {
    float seconds PARAMETER(parameter_unit_second, 1.0F, 1.0e+5F, "Published time in the developer that sets the contrast");
    float temperature PARAMETER(parameter_unit_kelvin, 250.0F, 400.0F, "Published temperature of that developer");
    float activation PARAMETER(parameter_unit_kelvin, 0.0F, 2.0e+4F, "Activation energy per mole divided by the gas constant");
    float still PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Rate of development in a bath nothing stirs against the published agitation");
    float push_step PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Doublings of the time that push the film by a stop");
    float speed_gain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Log exposure of speed gained for a doubling of the time");
    float exhaustion PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Log exposure a layer loses to its own by-products for a unit of image in a bath nothing stirs");
} Film_development;

typedef struct Film_evidence {
    film_evidence_code sensitivity;
    film_evidence_code dyes MEANING("Dyes and base");
    film_evidence_code curve;
    film_evidence_code grain;
    film_evidence_code inhibition;
    film_evidence_code optics MEANING("Depths, scatter, halation, backing and base");
    film_evidence_code development;
    film_evidence_code reciprocity;
} Film_evidence;

typedef struct Film_stock {
    Film_layer layers MEANING("Layers that record light. The first three stand for red, green and blue where a control names those")[film_layer_limit];
    Film_spectrum dyes MEANING("Density of a unit of each dye, cyan, magenta and yellow in most stocks and silver alone in a black and white one")[film_dye_count];
    Film_spectrum base MEANING("Density of the base with its tint, its fog and the colored couplers of clear film");
    Film_support support;
    Film_gelatin gelatin;
    Film_development development;
    float middle_exposure MEANING("Log exposure in lux seconds a meter gives an 18 percent gray");
    float middle_image PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Image in which a print on this stock holds a middle gray, 0 for a density of 1");
    float balance PARAMETER(parameter_unit_kelvin, 2000.0F, 25000.0F, "Light under which the layers record gray alike");
    film_image_code image MEANING("Crystals that take the dye in the stock's own process, the exposed ones in a negative and the rest in a slide or an instant print");
    uint32_t separate MEANING("1 where each layer is a record on a strip of its own that prints through its own image alone");
    Film_evidence evidence MEANING("How each group of numbers came to be known");
} Film_stock;

// --- [PROCESSING]

typedef struct Film_process {
    film_image_code image MEANING("Crystals that take the dye. The other choice than the stock's own is a cross process");
    float push PARAMETER(parameter_unit_one, -2.0F, 4.0F, "Longer development, shorter below 0, in stops") USUAL(-1.0F, 2.0F);
    float seconds PARAMETER(parameter_unit_second, 0.0F, 1.0e+5F, "Time in the developer, 0 for the published one");
    float temperature PARAMETER(parameter_unit_kelvin, 0.0F, 400.0F, "Temperature of the developer, 0 for the published one") USUAL(283.0F, 318.0F);
    float agitation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Agitation against the published one, 0 for a bath nothing stirs");
    float inhibition PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Separation of colors by inhibitors between layers against the published stock, whose gray scale holds") USUAL(0.0F, 1.5F);
    float retained_silver PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Silver left beside the dye when the bleach is skipped");
    packed_float3 tint COLOR("Light a dyed base passes, 1 for a clear one");
    packed_float3 tone COLOR("Light a unit of image passes beyond its own color, 1 for an image that was not toned");
} Film_process;

typedef struct Film_lamp {
    float temperature PARAMETER(parameter_unit_kelvin, 0.0F, 25000.0F, "Color temperature, 0 for the light the stock is balanced for") USUAL(2000.0F, 10000.0F);
    Film_spectrum spectrum MEANING("Measured relative power, used in place of the temperature where it holds values");
} Film_lamp;

typedef struct Film_stage {
    film_stock_code stock MEANING("Stock exposed here, none to leave the stage out. Measured stocks follow the record");
    film_stock_code crystals MEANING("Stock whose crystals form the image, none for the stage's own");
    film_stock_code halation MEANING("Stock whose base and backing return light, none for the stage's own");
    float crystal_size PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Size of the crystals against their stock's, as a narrower gauge shows them larger") USUAL(0.5F, 3.0F);
    float halation_size PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Size of the halo against its stock's") USUAL(0.5F, 3.0F);
    Film_lamp lamp MEANING("Light the stock is exposed by");
    float stops PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Exposure over the metered or timed one") USUAL(-2.0F, 4.0F);
    float seconds PARAMETER(parameter_unit_second, 0.0F, 1.0e+5F, "Duration of the exposure. Film loses effect past one second");
    float flash PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Even light given beside the picture as a share of the exposure for middle gray") USUAL(0.0F, 0.1F);
    float backing PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Antihalation backing against the published stock, 0 once it is removed");
    Film_process process;
} Film_stage;

typedef struct Film_printing {
    packed_float3 points PARAMETER(parameter_unit_one, -25.0F, 25.0F, "Red, green and blue printer lights over the timed ones, 12 points to a stop");
    float timing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the exposure and color error of a gray card that the printer lights correct");
    float tracking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the drift from gray between shadows and highlights that the printer or scanner corrects");
    float grade PARAMETER(parameter_unit_one, 0.2F, 5.0F, "Contrast of the paper against its published grade, about the exposure that prints a middle gray") USUAL(0.6F, 2.8F);
    float enlargement PARAMETER(parameter_unit_one, 0.1F, 100.0F, "Size of the print over the film it is made from, by which the frame of the print is larger") USUAL(1.0F, 20.0F);
} Film_printing;

typedef struct Film_projection {
    Film_lamp lamp MEANING("Light the last stage is seen by");
    float adaptation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the lamp's color the eye takes for white");
    float stops PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Light over the one that shows a clear base as white");
    float flare PARAMETER(parameter_unit_one, 0.0F, 0.1F, "Stray light as a share of white") USUAL(0.0F, 0.01F);
    float lens PARAMETER(parameter_unit_micrometer, 0.0F, 100.0F, "Deviation of the core of the spot the projector or scanner lens draws on the film") USUAL(2.0F, 12.0F);
    packed_float2 center PARAMETER(parameter_unit_micrometer, -1.0e+5F, 1.0e+5F, "Brightest place of the lamp from the middle of the frame");
    float falloff PARAMETER(parameter_unit_micrometer, 0.0F, 1.0e+6F, "Deviation of the lamp's light over the frame, 0 for an even light") USUAL(0.0F, 1.0e+5F);
} Film_projection;

typedef struct Film_tables {
    Film_stage camera;
    Film_stage print MEANING("Print film, paper or a scanner that inverts, none to look at the camera film itself");
    Film_printing printing;
    Film_projection projection;
    metal_working_gamut working MEANING("Primaries of the picture");
} Film_tables;

// --- [PASSES]

typedef struct Film_format {
    float pixel PARAMETER(parameter_unit_micrometer, 0.05F, 500.0F, "Width of a pixel on the camera film, the width of the frame over the pixels across it") USUAL(1.0F, 25.0F);
    film_stage_code stage;
} Film_format;

typedef struct Film_spread {
    Film_frame frame;
    film_spread_code cause;
    uint32_t vertical;
} Film_spread;

typedef struct Film_exposure {
    film_light_code light MEANING("What the picture holds: a color, the exposure of each layer, or a slice for each wavelength with the reflectance or the radiant exposure in J/(m2 um)");
    float shortest PARAMETER(parameter_unit_micrometer, 0.3F, 1.0F, "Wavelength of the first slice");
    float interval PARAMETER(parameter_unit_micrometer, 0.0F, 0.1F, "Step between slices");
    float flicker PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Exposure of this frame over the others, in stops") USUAL(-0.1F, 0.1F);
} Film_exposure;

typedef struct Film_finish {
    float color PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the film's own color and tone, 0 keeps the color of the picture and takes the texture of the film alone");
} Film_finish;

typedef struct Film_parameters {
    metal_table_texture table MEANING("Output of imaging_film_table");
} Film_parameters;

static_assert(sizeof(Film_spectrum) == 336U && sizeof(Film_characteristic) == 20U && sizeof(Film_population) == 8U && sizeof(Film_layer) == 432U);
static_assert(sizeof(Film_support) == 16U && sizeof(Film_gelatin) == 12U && sizeof(Film_development) == 28U && sizeof(Film_evidence) == 32U);
static_assert(sizeof(Film_stock) == 3180U && alignof(Film_stock) == 4U);
static_assert(sizeof(Film_process) == 52U && sizeof(Film_lamp) == 340U && sizeof(Film_stage) == 428U && sizeof(Film_printing) == 28U && sizeof(Film_projection) == 368U);
static_assert(sizeof(Film_tables) == 1324U && alignof(Film_tables) == 4U);
static_assert(sizeof(Film_format) == 8U && sizeof(Film_spread) == 52U && sizeof(Film_exposure) == 16U && sizeof(Film_finish) == 4U && sizeof(Film_parameters) == 8U);

// --- [DEFAULTS]

PRESET Film_process film_process_published = {.image = film_image_code_published, .agitation = 1.0F, .inhibition = 1.0F, .tint = {1.0F, 1.0F, 1.0F}, .tone = {1.0F, 1.0F, 1.0F}};
PRESET Film_stage film_stage_metered = {.crystal_size = 1.0F, .halation_size = 1.0F, .backing = 1.0F, .process = film_process_published};
PRESET Film_printing film_printing_timed = {.timing = 1.0F, .tracking = 0.8F, .grade = 1.0F, .enlargement = 1.0F};
PRESET Film_projection film_projection_xenon = {.lamp = {.temperature = 5400.0F}, .adaptation = 1.0F, .flare = 0.002F, .lens = 3.7F};

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

// --- [SPREAD]

constexpr constant uint spread_taps = 64U;

struct Film_spread_profile {
    float4 deviation;
    float halo_fraction;

    auto stride() const -> float { return metal::max(metal::ceil(reach() / float(spread_taps)), 1.0F); }

    auto reach() const -> float {
        constexpr float extent = 3.0F;
        return metal::ceil(extent * (halo_fraction > 0.0F ? halo_width_scale : 1.0F) * metal::max(metal::max3(deviation.x, deviation.y, deviation.z), deviation.w));
    }

    auto operator()(const uint tap) const -> float4 {
        const float apart = stride() * float(tap + 1U);
        const auto bell = [&](const float4 width) { return metal::exp(-0.5F * apart * apart / (width * width + texel_variance)); };
        return metal::select(float4(0.0F), metal::mix(bell(deviation), bell(halo_width_scale * deviation), halo_fraction), deviation > 0.0F);
    }

    static constexpr constant float halo_width_scale = 2.3F;
    static constexpr constant float texel_variance = 1.0F / 12.0F;
};

template <typename Read, typename Weights>
static inline auto convolve_film_line(const Read read, const Film_spread_profile spot, const Weights weights) -> float4 {
    const float stride = spot.stride();
    const metal::float2x4 held = fold(Steps<spread_taps>(spot.reach() / stride), metal::float2x4(read(0), float4(1.0F)), [&](const uint tap, const metal::float2x4 sum) {
        const float4 weight = weights[tap];
        const int apart = int(stride) * int(tap + 1U);
        return sum + metal::float2x4(weight * (read(apart) + read(-apart)), 2.0F * weight);
    });
    return held[0] / held[1];
}

// --- [SPECTRA]

static inline auto spectral_value(const constant Film_spectrum& held, const float wavelength) -> float {
    return held.count > 1U ? spectral_values(&held.values[0], int(held.count), {held.shortest, held.interval}, Wavelengths{wavelength, 0.0F}).x : 0.0F;
}

static inline auto covered_value(const constant Film_spectrum& held, const float wavelength) -> float {
    const float place = (wavelength - held.shortest) / held.interval;
    return place > -0.5F && place < float(held.count) - 0.5F ? spectral_value(held, wavelength) : 0.0F;
}

static inline auto colored_density(const float3 color, const float wavelength) -> float {
    constexpr float darkest = 1.0e-4F;
    const float3 share = spectral_rows(primary_spectra, primary_grid, Wavelengths{wavelength, 0.0F})[0];
    return -metal::log10(metal::max(metal::dot(share, color), darkest));
}

struct Film_response {
    float4 light;
    float4 density;
};

// --- [SENSITOMETRY]

template <typename Read>
static inline auto layered(const Read read) -> float3 {
    return lanes_of<3, float>(read);
}

template <typename Below>
static inline auto bisect_exposure(const float4 low, const float4 high, const Below below) -> float4 {
    const metal::float2x4 found = fold(Steps<24U>(), metal::float2x4(low, high), [&](const uint, const metal::float2x4 held) {
        const float4 middle = 0.5F * (held[0] + held[1]);
        const bool4 under = below(middle);
        return metal::float2x4(metal::select(held[0], middle, under), metal::select(middle, held[1], under));
    });
    return 0.5F * (found[0] + found[1]);
}

struct Film_curve {
    const constant Film_stock* stock;
    Film_process process;
    float grade = 1.0F;
    float4 pivot = 0.0F;

    // --- [LAYERS]

    template <auto Member>
    auto term() const -> float4 {
        return lanes_of<film_layer_limit, float>([&](const int layer) { return stock->layers[layer].*Member; });
    }

    template <auto Member>
    auto knee() const -> float4 {
        return lanes_of<film_layer_limit, float>([&](const int layer) { return stock->layers[layer].curve.*Member; });
    }

    auto forming() const -> metal::float4x3 {
        const auto formed = [&](const int layer) { return float3(stock->layers[layer].dyes) * float(stock->layers[layer].curve.contrast > 0.0F); };
        return {formed(0), formed(1), formed(2), formed(3)};
    }

    auto recording() const -> float4 { return float4(float3(1.0F) * forming() > 0.0F); }

    auto dyes(const float4 image) const -> float3 { return forming() * image; }

    auto depths() const -> float3 {
        const metal::float4x3 formed = forming();
        return safe_div(formed * term<&Film_layer::depth>(), formed * float4(1.0F), float3(stock->layers[0].depth));
    }

    auto mean(const float4 image) const -> float { return safe_div(metal::dot(image, recording()), metal::dot(recording(), float4(1.0F))); }

    // --- [DEVELOPMENT]

    auto image() const -> film_image_code { return process.image == film_image_code_published ? stock->image : process.image; }

    auto unexposed() const -> bool { return image() == film_image_code_unexposed; }

    auto dose() const -> float {
        const Film_development published = stock->development;
        const float seconds = process.seconds > 0.0F ? process.seconds / published.seconds : 1.0F;
        const float temperature = process.temperature > 0.0F ? process.temperature : published.temperature;
        const float thermal = metal::exp(published.activation * (1.0F / published.temperature - 1.0F / temperature));
        return metal::max(seconds * thermal * metal::mix(published.still, 1.0F, process.agitation) * metal::exp2(process.push * published.push_step), 0x1p-8F);
    }

    auto vigor() const -> float4 {
        const float4 completion = term<&Film_layer::completion>();
        const float given = dose();
        return safe_div(expm1(-completion * given), expm1(-completion), float4(given));
    }

    auto speed() const -> float { return stock->development.speed_gain * metal::log2(dose()); }

    auto contrast() const -> float4 { return vigor() * knee<&Film_characteristic::contrast>(); }

    auto shoulder() const -> float4 {
        const float4 toe = knee<&Film_characteristic::toe>();
        const float4 published = knee<&Film_characteristic::shoulder>();
        return unexposed() ? toe + (published - toe) / vigor() : published;
    }

    auto ceiling() const -> float4 { return contrast() * (shoulder() - knee<&Film_characteristic::toe>()); }

    auto developed(const float4 exposure) const -> float4 {
        const float4 seen = pivot + grade * (exposure - pivot) + speed();
        const auto bend = [&](const float4 from, const float4 width) {
            const float4 past = seen - from;
            return metal::max(past, 0.0F) + width * metal::log(1.0F + metal::exp(-safe_div(metal::abs(past), width)));
        };
        const float4 rising = bend(knee<&Film_characteristic::toe>(), knee<&Film_characteristic::toe_width>());
        return contrast() * metal::max(rising - bend(shoulder(), knee<&Film_characteristic::shoulder_width>()), 0.0F);
    }

    auto operator()(const float4 exposure) const -> float4 {
        const float4 exposed = developed(exposure);
        return unexposed() ? metal::max(ceiling() - exposed, 0.0F) : exposed;
    }

    auto span() const -> float2 {
        constexpr float tails = 8.0F;
        const bool4 held = knee<&Film_characteristic::contrast>() > 0.0F;
        const auto given = [&](const float4 seen) { return pivot + (seen - speed() - pivot) / grade; };
        const float4 low = metal::select(float4(INFINITY), given(knee<&Film_characteristic::toe>() - tails * knee<&Film_characteristic::toe_width>()), held);
        const float4 high = metal::select(float4(-INFINITY), given(shoulder() + tails * knee<&Film_characteristic::shoulder_width>()), held);
        return float2(metal::min(metal::min3(low.x, low.y, low.z), low.w), metal::max(metal::max3(high.x, high.y, high.z), high.w));
    }

    auto inverse(const float4 image) const -> float4 {
        const float2 range = span();
        const float rising = unexposed() ? -1.0F : 1.0F;
        return bisect_exposure(float4(range.x), float4(range.y), [&](const float4 exposure) { return rising * ((*this)(exposure)-image) < 0.0F; });
    }

    // --- [INHIBITION]

    auto inhibition() const -> metal::float4x4 {
        const auto lost = [&](const int layer) { return process.inhibition * float4(stock->layers[layer].inhibition); };
        return {lost(0), lost(1), lost(2), lost(3)};
    }

    auto released() const -> metal::float4x4 { return inhibition() + metal::float4x4((1.0F - process.agitation) * stock->development.exhaustion); }

    auto inhibitor_reach() const -> float {
        constexpr float stagnant = 3.0F;
        return stock->gelatin.inhibitor_reach * (1.0F + stagnant * (1.0F - process.agitation));
    }

    auto compensated(const float4 target) const -> float4 {
        const metal::float4x4 lost = inhibition();
        const float4 most = lost * ceiling();
        const auto left = [&](const float4 exposure) {
            return lanes_of<film_layer_limit, float>([&](const int layer) { return exposure[layer] - (lost * developed(float4(exposure[layer])))[layer]; });
        };
        const float widest = metal::max(metal::max3(most.x, most.y, most.z), most.w);
        return (*this)(widest > 0.0F ? bisect_exposure(target, target + widest, [&](const float4 exposure) { return left(exposure) < target; }) : target);
    }

    // --- [LIGHT]

    auto sensitivity(const float wavelength) const -> float4 {
        return lanes_of<film_layer_limit, float>([&](const int layer) { return covered_value(stock->layers[layer].sensitivity, wavelength); });
    }

    auto response(const float wavelength, const float4 light) const -> Film_response {
        const float toned = colored_density(process.tone, wavelength);
        const float3 absorbed = lanes_of<film_dye_count, float>([&](const int dye) { return spectral_value(stock->dyes[dye], wavelength); });
        return {light, float4(absorbed + toned, spectral_value(stock->base, wavelength) + colored_density(process.tint, wavelength))};
    }

    auto passed(const float4 density) const -> float4 {
        constexpr float returned = 0.6F;
        constexpr float straight = 2.13F;
        constexpr float diffuse = 3.4F;
        const float white = stock->support.reflectance;
        const float body = white / (1.0F - returned + returned * white);
        const auto reflected = [&] { return (1.0F - returned) * body * metal::exp10(-straight * density) / (1.0F - returned * body * metal::exp10(-diffuse * density)); };
        return white > 0.0F ? reflected() : metal::exp10(-density);
    }

    auto silver(const float3 dye) const -> float {
        const float3 taken = float3(forming() * float4(1.0F) > 0.0F);
        const float3 left = unexposed() ? dyes(ceiling()) : dye;
        return process.retained_silver * safe_div(metal::dot(left, taken), metal::dot(taken, float3(1.0F)));
    }
};

// --- [CRYSTALS]

struct Film_crystals {
    metal::float3x4 mass;
    metal::float3x4 share;
    float4 ceiling;
    float4 fog;
    float size_spread;
    float cloud_density;
    bool unexposed;

    [[gnu::always_inline]] static auto of(const Film_curve film) -> Film_crystals {
        const constant Film_layer* const layers = film.stock->layers;
        const float4 gain = film.unexposed() ? float4(1.0F) : film.vigor();
        const auto mass = [&](const int speed) { return gain * lanes_of<film_layer_limit, float>([&](const int layer) { return layers[layer].crystals[speed].mass; }); };
        const auto part = [&](const int speed) { return lanes_of<film_layer_limit, float>([&](const int layer) { return layers[layer].crystals[speed].share; }); };
        const float4 whole = part(0) + part(1) + part(2);
        const auto share = [&](const int speed) { return safe_div(part(speed), whole); };
        return {
            {mass(0), mass(1), mass(2)},
            {share(0), share(1), share(2)},
            film.ceiling(),
            gain * gain * film.term<&Film_layer::fog>(),
            film.stock->gelatin.size_spread,
            film.stock->gelatin.cloud_density,
            film.unexposed()
        };
    }

    [[gnu::always_inline]] auto formed(const float4 image) const -> metal::float3x4 {
        const float4 filled = metal::saturate(safe_div(image, ceiling));
        const float4 developed = unexposed ? 1.0F - filled : filled;
        const float4 waiting = 1.0F - metal::saturate(safe_div(developed, 2.0F * share[0], float4(1.0F)));
        const float4 late = metal::saturate(safe_div(developed - 1.0F + 2.0F * share[2], 2.0F * share[2]));
        const float4 fast = 1.0F - waiting * waiting;
        const float4 slow = late * late;
        const float4 medium = metal::saturate(safe_div(developed - share[0] * fast - share[2] * slow, share[1]));
        const auto taken = [&](const float4 exposed) { return unexposed ? 1.0F - exposed : exposed; };
        return {taken(fast), taken(medium), taken(slow)};
    }

    [[gnu::always_inline]] auto size_variance() const -> float { return metal::exp(size_spread * size_spread) - 1.0F; }

    [[gnu::always_inline]] auto clear(const float4 image) const -> float4 { return fog * (1.0F - metal::saturate(safe_div(image, ceiling))); }

    [[gnu::always_inline]] auto cloud(const int speed) const -> float4 { return metal::sqrt(mass[speed] / (math_tau * cloud_density)); }
};

// --- [LOOKUP_TABLES]

enum Film_entry : uint {
    film_entry_exposing = 0U,
    film_entry_transmitting = 3U,
    film_entry_casting = 6U,
    film_entry_lamp = 9U,
    film_entry_aim = 10U,
    film_entry_reciprocity = 11U,
    film_entry_stages = 12U
};

enum Film_stage_entry : uint {
    film_stage_entry_span = 0U,
    film_stage_entry_ceiling = 1U,
    film_stage_entry_mass = 2U,
    film_stage_entry_share = 5U,
    film_stage_entry_fog = 8U,
    film_stage_entry_inhibition = 9U,
    film_stage_entry_spread = 13U,
    film_stage_entry_halation = 16U,
    film_stage_entry_depth = 17U,
    film_stage_entry_support = 18U,
    film_stage_entry_dyes = 19U,
    film_stage_entry_flash = 23U,
    film_stage_entry_fullest = 24U,
    film_stage_entry_count = 25U
};

enum Film_curve_row : uint { film_curve_row_developed = 0U, film_curve_row_image = 1U, film_curve_row_count = 2U };

constexpr constant uint film_entry_row = 3U;
constexpr constant uint film_response_row = 4U;
constexpr constant uint film_curve_width = 960U;
constexpr constant float film_lattice_margin = 0.15F;
constexpr constant float decades_per_stop = 0.30103F;

template <typename Texels>
struct Film_table {
    Texels texels;

    // --- [ENTRIES]

    auto entry(const uint at) const -> float4 { return texels.read(uint2(film_curve_width + at, film_entry_row)); }

    auto entry(const film_stage_code stage, const uint at) const -> float4 { return entry(film_entry_stages + film_stage_entry_count * uint(stage) + at); }

    auto columns(const film_stage_code stage, const uint at) const -> metal::float3x4 { return {entry(stage, at), entry(stage, at + 1U), entry(stage, at + 2U)}; }

    [[gnu::always_inline]] auto crystals(const film_stage_code stage) const -> Film_crystals {
        const float2 law = entry(stage, film_stage_entry_span).zw;
        return {
            columns(stage, film_stage_entry_mass),
            columns(stage, film_stage_entry_share),
            entry(stage, film_stage_entry_ceiling),
            entry(stage, film_stage_entry_fog),
            law.y,
            law.x,
            entry(stage, film_stage_entry_support).z > 0.0F
        };
    }

    auto spread(const film_stage_code stage, const film_spread_code cause) const -> Film_spread_profile {
        constexpr float lens_halo_fraction = 0.25F;
        return {entry(stage, film_stage_entry_spread + uint(cause)), cause == film_spread_code_lens ? lens_halo_fraction : 0.0F};
    }

    auto returned(const film_stage_code stage) const -> float4 { return entry(stage, film_stage_entry_halation); }

    auto support(const film_stage_code stage) const -> float2 { return entry(stage, film_stage_entry_support).xy; }

    auto depths(const film_stage_code stage) const -> float3 { return entry(stage, film_stage_entry_depth).xyz; }

    auto dyes(const film_stage_code stage, const float4 image) const -> float3 {
        const auto formed = [&](const uint layer) { return entry(stage, film_stage_entry_dyes + layer).xyz; };
        return metal::float4x3(formed(0U), formed(1U), formed(2U), formed(3U)) * image;
    }

    // --- [EXPOSURE]

    auto exposed(const float3 color) const -> float4 {
        constexpr float most = float(HALF_MAX);
        const metal::float3x4 layers{entry(film_entry_exposing), entry(film_entry_exposing + 1U), entry(film_entry_exposing + 2U)};
        return metal::max(layers * metal::clamp(color, -most, most), 0.0F);
    }

    auto spectral(const film_light_code light, const float wavelength) const -> float4 {
        const float place = (wavelength - cie_1931_observer.shortest) / cie_1931_observer.interval;
        const float low = metal::clamp(metal::floor(place), 0.0F, float(film_wavelengths - 2));
        const uint first = uint(low) + (light == film_light_code_radiance ? uint(film_wavelengths) : 0U);
        const auto read = [&](const uint at) { return texels.read(uint2(at, film_response_row)); };
        return place > -0.5F && place < float(film_wavelengths) - 0.5F ? metal::mix(read(first), read(first + 1U), metal::saturate(place - low)) : float4(0.0F);
    }

    auto recorded(const float4 exposure, const float flicker = 0.0F, const float4 held = 0.0F) const -> float4 {
        const float4 taken = metal::max(exposure, 0.0F) * metal::exp2(flicker) * entry(film_entry_reciprocity) + metal::max(held, 0.0F);
        return metal::min(taken, float(HALF_MAX));
    }

    // --- [CURVES]

    auto along(const film_stage_code stage, const Film_curve_row kind, const float4 exposure) const -> float4 {
        const uint row = film_curve_row_count * uint(stage) + kind;
        const float2 range = entry(stage, film_stage_entry_span).xy;
        const float4 place = metal::saturate((metal::log10(metal::max(exposure, FLT_MIN)) - range.x) / (range.y - range.x)) * float(film_curve_width - 1U);
        const uint4 low = uint4(place);
        const uint4 high = metal::min(low + 1U, film_curve_width - 1U);
        const auto read = [&](const uint4 at) { return lanes_of<film_layer_limit, float>([&](const int layer) { return texels.read(uint2(at[layer], row))[layer]; }); };
        return metal::mix(read(low), read(high), place - float4(low));
    }

    auto flashed(const film_stage_code stage, const float4 exposure) const -> float4 { return exposure + entry(stage, film_stage_entry_flash); }

    auto inhibitor(const film_stage_code stage, const float4 exposure) const -> float4 {
        const auto lost = [&](const uint layer) { return entry(stage, film_stage_entry_inhibition + layer); };
        return metal::float4x4(lost(0U), lost(1U), lost(2U), lost(3U)) * along(stage, film_curve_row_developed, flashed(stage, exposure));
    }

    auto developed(const film_stage_code stage, const float4 exposure, const float4 inhibitor) const -> float4 {
        return along(stage, film_curve_row_image, flashed(stage, exposure) * metal::exp10(-inhibitor));
    }

    // --- [LATTICES]

    auto lattice(const uint first, const float3 at) const -> float4 {
        const float3 place = metal::saturate(at) * float(film_lattice_points - 1);
        const uint3 low = metal::min(uint3(place), uint(film_lattice_points - 2));
        const float3 part = place - float3(low);
        const float3 rank = float3(part.yzx < part) + float3(part.zxy <= part);
        const auto read = [&](const uint3 node) { return texels.read(uint2(node.x + node.z * uint(film_lattice_points), uint(film_table_rows) + first * uint(film_lattice_points) + node.y)); };
        const float most = metal::max3(part.x, part.y, part.z);
        const float least = metal::min3(part.x, part.y, part.z);
        const float middle = part.x + part.y + part.z - most - least;
        return (1.0F - most) * read(low) + (most - middle) * read(low + uint3(rank > 1.5F)) + (middle - least) * read(low + uint3(rank > 0.5F)) + least * read(low + 1U);
    }

    auto interpolated(const uint first, const film_stage_code stage, const float3 dye) const -> float4 {
        const float3 filled = safe_div(dye, entry(stage, film_stage_entry_fullest).xyz);
        return lattice(first, (filled + film_lattice_margin) / (1.0F + 2.0F * film_lattice_margin));
    }

    auto printed(const float4 dye, const float4 burn = 0.0F) const -> float4 {
        const float4 aim = entry(film_entry_aim);
        const float4 light = interpolated(0U, film_stage_code_camera, dye.xyz) - dye.w + decades_per_stop * float4(burn.xyz, metal::dot(burn.xyz, float3(1.0F / 3.0F)));
        return metal::min(metal::exp10(aim + metal::exp2(burn.w) * (light - aim)), float(HALF_MAX));
    }

    auto primaries(const uint first) const -> metal::float3x3 { return {entry(first).xyz, entry(first + 1U).xyz, entry(first + 2U).xyz}; }

    auto transmitted(const film_stage_code stage, const float4 dye) const -> float3 { return primaries(film_entry_transmitting) * metal::exp10(interpolated(1U, stage, dye.xyz).xyz - dye.w); }

    auto projected(const float3 light, const float2 place) const -> float3 {
        const float4 lamp = entry(film_entry_lamp);
        const float2 apart = place - lamp.xy;
        const float share = lamp.z > 0.0F ? metal::exp(-0.5F * metal::length_squared(apart) / (lamp.z * lamp.z)) : 1.0F;
        return share * (primaries(film_entry_casting) * light) * (1.0F - lamp.w) + lamp.w;
    }

    auto operator()(const float3 color) const -> float3 {
        const float4 light = recorded(exposed(color));
        const float4 image = developed(film_stage_code_camera, light, inhibitor(film_stage_code_camera, light));
        const float3 root = interpolated(2U, film_stage_code_camera, dyes(film_stage_code_camera, image)).xyz;
        return root * root * root;
    }
};

template <typename Texels>
Film_table(Texels) -> Film_table<Texels>;

#endif
