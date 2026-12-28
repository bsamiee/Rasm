#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/substances.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { film_layer_limit = 4, film_dye_count = 3, film_population_count = 3, film_spectrum_limit = 81 };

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

typedef enum __attribute__((enum_extensibility(closed))) film_image_code : uint32_t { film_image_code_published, film_image_code_exposed, film_image_code_unexposed } film_image_code;

typedef enum __attribute__((enum_extensibility(closed))) film_evidence_code : uint32_t {
    film_evidence_code_chosen,
    film_evidence_code_estimated,
    film_evidence_code_fitted,
    film_evidence_code_measured
} film_evidence_code;

typedef struct Film_spectrum {
    float shortest PARAMETER(parameter_unit_micrometer, 0.3F, 1.0F, "Wavelength of the first value");
    float interval PARAMETER(parameter_unit_micrometer, 0.0F, 1.0F, "Step between values");
    uint32_t count PARAMETER(parameter_unit_one, 0, film_spectrum_limit, "Values in use, 0 where nothing was measured");
    float values PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Quantity at each wavelength, evenly spaced from the first")[film_spectrum_limit];
} Film_spectrum;

typedef struct Film_characteristic {
    float toe PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Log exposure in lux seconds where the straight line starts");
    float shoulder PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Log exposure in lux seconds where it ends");
    float contrast PARAMETER(parameter_unit_one, 0.0F, 15.0F, "Image formed for a tenfold exposure on the straight line, 0 for a layer the stock lacks");
    float toe_width PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Log exposure over which the toe bends");
    float shoulder_width PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Log exposure over which the shoulder bends");
} Film_characteristic;

typedef struct Film_population {
    float mass PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Image one crystal forms times its area in um2");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the layer's image these crystals form against its other populations, at most half for the fast and for the slow ones");
} Film_population;

typedef struct Film_layer {
    Film_spectrum sensitivity MEANING("Sensitivity to energy, 1 at its peak, and none outside the values");
    Film_characteristic curve MEANING("Image the exposed crystals form, which rises with exposure in every stock");
    packed_float3 dyes PARAMETER(parameter_unit_one, 0.0F, 4.0F, "First, second and third dye a unit of this image forms, all 0 for a layer that only holds others back");
    packed_float4 inhibition PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Log exposure the first to the fourth layer lose for a unit of image developed here");
    Film_population crystals MEANING("Fast, medium and slow crystals, which develop in that order")[film_population_count];
    float fog PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Variance of the clear layer times its area in um2, which fades as the layer fills");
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
    Film_spectrum density MEANING("Density of the base with its tint, its fog and the colored couplers of clear film");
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
    Film_support support;
    Film_gelatin gelatin;
    Film_development development;
    float middle_exposure PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Log exposure in lux seconds a meter gives an 18 percent gray");
    float middle_image PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Image in which a print on this stock holds a middle gray, 0 for a density of 1");
    float balance PARAMETER(parameter_unit_kelvin, 2000.0F, 25000.0F, "Light under which the layers record gray alike");
    film_image_code image MEANING("Crystals that take the dye in the stock's own process, the exposed ones in a negative and the rest in a slide or an instant print");
    uint32_t separate MEANING("1 where each layer is a record on a strip of its own that prints through its own image alone");
    Film_evidence evidence MEANING("How each group of numbers came to be known");
} Film_stock;

static_assert(sizeof(Film_spectrum) == 336U && sizeof(Film_characteristic) == 20U && sizeof(Film_population) == 8U && sizeof(Film_layer) == 432U);
static_assert(sizeof(Film_support) == 352U && sizeof(Film_gelatin) == 12U && sizeof(Film_development) == 28U && sizeof(Film_evidence) == 32U);
static_assert(sizeof(Film_stock) == 3180U && alignof(Film_stock) == 4U);

// --- [PRESETS]

PRESET Film_spectrum film_spectrum_even SOURCE("Exact, 1 at every wavelength") = {.shortest = 0.3F, .interval = 0.6F, .count = 2U, .values = {1.0F, 1.0F}};
PRESET Film_spectrum film_spectrum_clear SOURCE("Exact, 0 at every wavelength") = {.shortest = 0.3F, .interval = 0.6F, .count = 2U, .values = {0.0F, 0.0F}};
PRESET Film_spectrum film_spectrum_negative_cyan SOURCE("Kodak H-1-5219, traced") = {
    .shortest = 0.38F,
    .interval = 0.01F,
    .count = 41U,
    .values = {
        0.2F,
        0.2F,
        0.2F,
        0.157F,
        0.113F,
        0.0743F,
        0.0434F,
        0.0238F,
        0.0137F,
        0.0114F,
        0.0128F,
        0.0163F,
        0.0235F,
        0.0321F,
        0.0448F,
        0.0631F,
        0.0872F,
        0.122F,
        0.162F,
        0.206F,
        0.259F,
        0.339F,
        0.436F,
        0.535F,
        0.634F,
        0.725F,
        0.805F,
        0.876F,
        0.935F,
        0.978F,
        1.0F,
        0.999F,
        0.971F,
        0.918F,
        0.842F,
        0.748F,
        0.642F,
        0.528F,
        0.435F,
        0.342F,
        0.257F
    }
};
PRESET Film_spectrum film_spectrum_negative_magenta SOURCE("Kodak H-1-5219, traced") = {
    .shortest = 0.45F,
    .interval = 0.01F,
    .count = 34U,
    .values = {
        0.0F,
        0.0111F,
        0.0947F,
        0.213F,
        0.369F,
        0.537F,
        0.7F,
        0.849F,
        0.963F,
        1.0F,
        0.935F,
        0.787F,
        0.594F,
        0.414F,
        0.216F,
        0.173F,
        0.141F,
        0.111F,
        0.0893F,
        0.0761F,
        0.0679F,
        0.0626F,
        0.0584F,
        0.0552F,
        0.0521F,
        0.0509F,
        0.0475F,
        0.0437F,
        0.0396F,
        0.0369F,
        0.0321F,
        0.0269F,
        0.0226F,
        0.0179F
    }
};
PRESET Film_spectrum film_spectrum_negative_yellow SOURCE("Kodak H-1-5219, traced") = {
    .shortest = 0.38F,
    .interval = 0.01F,
    .count = 25U,
    .values = {
        0.49F,
        0.49F,
        0.49F,
        0.662F,
        0.794F,
        0.922F,
        0.99F,
        1.0F,
        0.937F,
        0.809F,
        0.646F,
        0.484F,
        0.348F,
        0.247F,
        0.187F,
        0.15F,
        0.126F,
        0.105F,
        0.0811F,
        0.0584F,
        0.0401F,
        0.0262F,
        0.0152F,
        0.00865F,
        0.00441F
    }
};
PRESET Film_spectrum film_spectrum_ektachrome_cyan SOURCE("Kodak H-1-5294, traced") = {
    .shortest = 0.38F,
    .interval = 0.01F,
    .count = 41U,
    .values = {
        0.141F,
        0.141F,
        0.141F,
        0.117F,
        0.0891F,
        0.0713F,
        0.0567F,
        0.0492F,
        0.0406F,
        0.0361F,
        0.0347F,
        0.0379F,
        0.0454F,
        0.0594F,
        0.0788F,
        0.103F,
        0.136F,
        0.178F,
        0.234F,
        0.301F,
        0.381F,
        0.476F,
        0.582F,
        0.682F,
        0.773F,
        0.848F,
        0.904F,
        0.934F,
        0.942F,
        0.923F,
        0.884F,
        0.829F,
        0.743F,
        0.532F,
        0.381F,
        0.273F,
        0.196F,
        0.14F,
        0.101F,
        0.072F,
        0.0516F
    }
};
PRESET Film_spectrum film_spectrum_ektachrome_magenta SOURCE("Kodak H-1-5294, traced") = {
    .shortest = 0.38F,
    .interval = 0.01F,
    .count = 31U,
    .values = {
        0.0702F,
        0.0702F,
        0.0704F,
        0.115F,
        0.111F,
        0.136F,
        0.141F,
        0.131F,
        0.148F,
        0.191F,
        0.261F,
        0.358F,
        0.53F,
        0.654F,
        0.729F,
        0.833F,
        0.91F,
        0.93F,
        0.899F,
        0.807F,
        0.69F,
        0.595F,
        0.424F,
        0.251F,
        0.166F,
        0.108F,
        0.072F,
        0.0484F,
        0.0317F,
        0.0201F,
        0.00543F
    }
};
PRESET Film_spectrum film_spectrum_ektachrome_yellow SOURCE("Kodak H-1-5294, traced") = {
    .shortest = 0.38F,
    .interval = 0.01F,
    .count = 18U,
    .values = {0.5F, 0.5F, 0.501F, 0.634F, 0.762F, 0.856F, 0.913F, 0.909F, 0.862F, 0.74F, 0.599F, 0.449F, 0.308F, 0.2F, 0.117F, 0.0629F, 0.0295F, 0.0077F}
};
PRESET Film_spectrum film_spectrum_print_cyan SOURCE("Kodak H-1-2383, traced") = {
    .shortest = 0.38F,
    .interval = 0.01F,
    .count = 41U,
    .values = {
        0.286F,
        0.295F,
        0.283F,
        0.248F,
        0.194F,
        0.138F,
        0.0865F,
        0.0634F,
        0.0444F,
        0.0338F,
        0.0307F,
        0.0304F,
        0.0304F,
        0.0359F,
        0.0497F,
        0.0712F,
        0.106F,
        0.153F,
        0.214F,
        0.294F,
        0.386F,
        0.503F,
        0.625F,
        0.746F,
        0.86F,
        0.957F,
        1.03F,
        1.07F,
        1.09F,
        1.08F,
        1.03F,
        0.962F,
        0.88F,
        0.817F,
        0.695F,
        0.565F,
        0.421F,
        0.333F,
        0.239F,
        0.171F,
        0.123F
    }
};
PRESET Film_spectrum film_spectrum_print_magenta SOURCE("Kodak H-1-2383, traced") = {
    .shortest = 0.38F,
    .interval = 0.01F,
    .count = 38U,
    .values = {
        0.0388F,
        0.0439F,
        0.0589F,
        0.0699F,
        0.0792F,
        0.0934F,
        0.0714F,
        0.0755F,
        0.11F,
        0.168F,
        0.256F,
        0.373F,
        0.516F,
        0.657F,
        0.762F,
        0.837F,
        0.877F,
        0.856F,
        0.763F,
        0.608F,
        0.444F,
        0.298F,
        0.197F,
        0.132F,
        0.0895F,
        0.0631F,
        0.0464F,
        0.0327F,
        0.0264F,
        0.0177F,
        0.0134F,
        0.00833F,
        0.00734F,
        0.00487F,
        0.00414F,
        0.0F,
        0.0F,
        0.00424F
    }
};
PRESET Film_spectrum film_spectrum_print_yellow SOURCE("Kodak H-1-2383, traced") = {
    .shortest = 0.38F,
    .interval = 0.01F,
    .count = 38U,
    .values = {
        0.205F,
        0.278F,
        0.388F,
        0.516F,
        0.649F,
        0.756F,
        0.805F,
        0.809F,
        0.764F,
        0.661F,
        0.524F,
        0.393F,
        0.261F,
        0.168F,
        0.108F,
        0.0722F,
        0.0517F,
        0.039F,
        0.0328F,
        0.0257F,
        0.0198F,
        0.015F,
        0.0122F,
        0.0073F,
        0.00736F,
        0.00786F,
        0.00993F,
        0.0154F,
        0.016F,
        0.0163F,
        0.0132F,
        0.00822F,
        0.00734F,
        0.00497F,
        0.00432F,
        0.0F,
        0.0F,
        0.00441F
    }
};
PRESET Film_spectrum film_spectrum_kodachrome_cyan SOURCE("Kodak E-88, read from the chart") = {
    .shortest = 0.38F,
    .interval = 0.01F,
    .count = 41U,
    .values = {
        0.22F,
        0.22F,
        0.22F,
        0.185F,
        0.15F,
        0.113F,
        0.08F,
        0.0523F,
        0.035F,
        0.029F,
        0.0243F,
        0.0211F,
        0.02F,
        0.0228F,
        0.0301F,
        0.04F,
        0.0599F,
        0.09F,
        0.124F,
        0.17F,
        0.244F,
        0.34F,
        0.484F,
        0.72F,
        0.968F,
        1.16F,
        1.26F,
        1.24F,
        1.15F,
        1.01F,
        0.84F,
        0.701F,
        0.58F,
        0.482F,
        0.4F,
        0.329F,
        0.27F,
        0.222F,
        0.181F,
        0.141F,
        0.1F
    }
};
PRESET Film_spectrum film_spectrum_kodachrome_magenta SOURCE("Kodak E-88, read from the chart") = {
    .shortest = 0.38F,
    .interval = 0.01F,
    .count = 41U,
    .values = {
        0.38F,
        0.38F,
        0.38F,
        0.351F,
        0.32F,
        0.282F,
        0.25F,
        0.233F,
        0.236F,
        0.27F,
        0.373F,
        0.506F,
        0.65F,
        0.808F,
        0.944F,
        1.03F,
        1.06F,
        1.03F,
        0.949F,
        0.82F,
        0.676F,
        0.523F,
        0.38F,
        0.277F,
        0.2F,
        0.147F,
        0.11F,
        0.0851F,
        0.0653F,
        0.05F,
        0.0385F,
        0.0293F,
        0.02F,
        0.02F,
        0.02F,
        0.02F,
        0.02F,
        0.02F,
        0.02F,
        0.02F,
        0.02F
    }
};
PRESET Film_spectrum film_spectrum_kodachrome_yellow SOURCE("Kodak E-88, read from the chart") = {
    .shortest = 0.38F,
    .interval = 0.01F,
    .count = 41U,
    .values = {
        0.5F,
        0.5F,
        0.5F,
        0.568F,
        0.64F,
        0.74F,
        0.768F,
        0.758F,
        0.714F,
        0.63F,
        0.486F,
        0.333F,
        0.2F,
        0.116F,
        0.0731F,
        0.05F,
        0.0316F,
        0.02F,
        0.0147F,
        0.0102F,
        0.0066F,
        0.00412F,
        0.003F,
        0.00266F,
        0.00237F,
        0.00214F,
        0.00194F,
        0.00178F,
        0.00163F,
        0.00149F,
        0.00134F,
        0.00118F,
        0.001F,
        0.001F,
        0.001F,
        0.001F,
        0.001F,
        0.001F,
        0.001F,
        0.001F,
        0.001F
    }
};
PRESET Film_spectrum film_spectrum_aerochrome_cyan SOURCE("Kodak TI-2562, read from the chart, preliminary data there") = {
    .shortest = 0.38F,
    .interval = 0.01F,
    .count = 41U,
    .values = {
        0.21F,
        0.21F,
        0.21F,
        0.169F,
        0.13F,
        0.0909F,
        0.06F,
        0.0397F,
        0.0233F,
        0.015F,
        0.0124F,
        0.0106F,
        0.01F,
        0.02F,
        0.04F,
        0.0656F,
        0.1F,
        0.145F,
        0.2F,
        0.266F,
        0.34F,
        0.417F,
        0.5F,
        0.591F,
        0.68F,
        0.761F,
        0.83F,
        0.886F,
        0.92F,
        0.929F,
        0.926F,
        0.903F,
        0.87F,
        0.825F,
        0.764F,
        0.7F,
        0.636F,
        0.569F,
        0.5F,
        0.43F,
        0.36F
    }
};
PRESET Film_spectrum film_spectrum_aerochrome_magenta SOURCE("Kodak TI-2562, read from the chart, preliminary data there") = {
    .shortest = 0.38F,
    .interval = 0.01F,
    .count = 41U,
    .values = {
        0.06F,
        0.06F,
        0.06F,
        0.0938F,
        0.12F,
        0.131F,
        0.14F,
        0.148F,
        0.16F,
        0.197F,
        0.26F,
        0.351F,
        0.47F,
        0.617F,
        0.76F,
        0.868F,
        0.917F,
        0.929F,
        0.9F,
        0.826F,
        0.72F,
        0.602F,
        0.48F,
        0.367F,
        0.27F,
        0.196F,
        0.14F,
        0.0979F,
        0.063F,
        0.04F,
        0.0276F,
        0.0188F,
        0.01F,
        0.01F,
        0.01F,
        0.01F,
        0.01F,
        0.01F,
        0.01F,
        0.01F,
        0.01F
    }
};
PRESET Film_spectrum film_spectrum_aerochrome_yellow SOURCE("Kodak TI-2562, read from the chart, preliminary data there") = {
    .shortest = 0.38F,
    .interval = 0.01F,
    .count = 32U,
    .values = {
        0.63F,
        0.63F,
        0.63F,
        0.732F,
        0.82F,
        0.887F,
        0.9F,
        0.9F,
        0.857F,
        0.774F,
        0.65F,
        0.504F,
        0.36F,
        0.241F,
        0.15F,
        0.0902F,
        0.05F,
        0.0232F,
        0.01F,
        0.00871F,
        0.00759F,
        0.00663F,
        0.00579F,
        0.00505F,
        0.00441F,
        0.00384F,
        0.00331F,
        0.00281F,
        0.00231F,
        0.00181F,
        0.00127F,
        0.00067F
    }
};
PRESET Film_spectrum film_spectrum_paper_cyan SOURCE("Kodak E-4070, read from the chart") = {
    .shortest = 0.38F,
    .interval = 0.01F,
    .count = 41U,
    .values = {
        0.08F,
        0.08F,
        0.08F,
        0.0636F,
        0.05F,
        0.0407F,
        0.0331F,
        0.03F,
        0.03F,
        0.03F,
        0.03F,
        0.03F,
        0.0333F,
        0.0422F,
        0.055F,
        0.07F,
        0.0972F,
        0.14F,
        0.2F,
        0.28F,
        0.393F,
        0.538F,
        0.7F,
        0.825F,
        0.903F,
        0.95F,
        0.986F,
        0.999F,
        0.98F,
        0.894F,
        0.752F,
        0.57F,
        0.42F,
        0.324F,
        0.25F,
        0.189F,
        0.138F,
        0.1F,
        0.0762F,
        0.0581F,
        0.04F
    }
};
PRESET Film_spectrum film_spectrum_paper_magenta SOURCE("Kodak E-4070, read from the chart") = {
    .shortest = 0.38F,
    .interval = 0.01F,
    .count = 41U,
    .values = {
        0.12F,
        0.12F,
        0.12F,
        0.0887F,
        0.07F,
        0.07F,
        0.07F,
        0.0914F,
        0.134F,
        0.2F,
        0.281F,
        0.387F,
        0.52F,
        0.677F,
        0.816F,
        0.92F,
        0.975F,
        1.0F,
        0.93F,
        0.73F,
        0.548F,
        0.365F,
        0.2F,
        0.117F,
        0.0681F,
        0.04F,
        0.0307F,
        0.0243F,
        0.02F,
        0.0169F,
        0.0144F,
        0.0123F,
        0.01F,
        0.01F,
        0.01F,
        0.01F,
        0.01F,
        0.01F,
        0.01F,
        0.01F,
        0.01F
    }
};
PRESET Film_spectrum film_spectrum_paper_yellow SOURCE("Kodak E-4070, read from the chart") = {
    .shortest = 0.38F,
    .interval = 0.01F,
    .count = 41U,
    .values = {
        0.58F,
        0.58F,
        0.58F,
        0.757F,
        0.889F,
        0.97F,
        0.998F,
        0.988F,
        0.931F,
        0.8F,
        0.656F,
        0.505F,
        0.353F,
        0.22F,
        0.143F,
        0.09F,
        0.0525F,
        0.03F,
        0.0202F,
        0.0132F,
        0.01F,
        0.00901F,
        0.00815F,
        0.00742F,
        0.0068F,
        0.00625F,
        0.00577F,
        0.00532F,
        0.0049F,
        0.00447F,
        0.00403F,
        0.00355F,
        0.003F,
        0.003F,
        0.003F,
        0.003F,
        0.003F,
        0.003F,
        0.003F,
        0.003F,
        0.003F
    }
};
PRESET Film_spectrum film_spectrum_transfer_cyan SOURCE("Assumed, acid dyes with narrower bands than coupled ones") = {
    .shortest = 0.38F,
    .interval = 0.01F,
    .count = 41U,
    .values = {
        0.0641F,
        0.0757F,
        0.08F,
        0.0784F,
        0.0738F,
        0.0668F,
        0.0581F,
        0.0485F,
        0.039F,
        0.0302F,
        0.0226F,
        0.0166F,
        0.0126F,
        0.011F,
        0.0124F,
        0.0181F,
        0.0302F,
        0.0513F,
        0.0851F,
        0.136F,
        0.206F,
        0.298F,
        0.411F,
        0.539F,
        0.674F,
        0.801F,
        0.906F,
        0.976F,
        1.0F,
        0.986F,
        0.946F,
        0.882F,
        0.801F,
        0.707F,
        0.607F,
        0.506F,
        0.411F,
        0.325F,
        0.249F,
        0.186F,
        0.135F
    }
};
PRESET Film_spectrum film_spectrum_transfer_magenta SOURCE("Assumed, acid dyes with narrower bands than coupled ones") = {
    .shortest = 0.38F,
    .interval = 0.01F,
    .count = 30U,
    .values = {
        0.0961F,
        0.114F,
        0.12F,
        0.119F,
        0.114F,
        0.107F,
        0.104F,
        0.109F,
        0.132F,
        0.18F,
        0.263F,
        0.384F,
        0.537F,
        0.703F,
        0.856F,
        0.964F,
        1.0F,
        0.935F,
        0.761F,
        0.54F,
        0.334F,
        0.18F,
        0.0847F,
        0.0347F,
        0.0124F,
        0.00387F,
        0.00105F,
        0.000249F,
        5.15e-5F,
        9.3e-6F
    }
};
PRESET Film_spectrum film_spectrum_transfer_yellow SOURCE("Assumed, acid dyes with narrower bands than coupled ones") = {
    .shortest = 0.38F,
    .interval = 0.01F,
    .count = 22U,
    .values = {
        0.325F, 0.458F, 0.607F, 0.755F, 0.882F, 0.969F, 1.0F, 0.952F, 0.823F, 0.644F, 0.458F, 0.295F, 0.172F, 0.0914F, 0.0439F, 0.0192F, 0.00758F, 0.00272F, 0.000884F, 0.000261F, 6.98e-5F, 1.69e-5F
    }
};
PRESET Film_spectrum film_spectrum_instant_cyan SOURCE("Assumed, metallized dyes with broad bands") = {
    .shortest = 0.38F,
    .interval = 0.01F,
    .count = 41U,
    .values = {
        0.131F,
        0.15F,
        0.166F,
        0.177F,
        0.18F,
        0.178F,
        0.171F,
        0.161F,
        0.148F,
        0.134F,
        0.12F,
        0.11F,
        0.105F,
        0.108F,
        0.12F,
        0.146F,
        0.186F,
        0.242F,
        0.315F,
        0.403F,
        0.503F,
        0.61F,
        0.718F,
        0.818F,
        0.903F,
        0.964F,
        0.996F,
        0.997F,
        0.969F,
        0.917F,
        0.844F,
        0.755F,
        0.657F,
        0.556F,
        0.458F,
        0.367F,
        0.286F,
        0.216F,
        0.159F,
        0.114F,
        0.0796F
    }
};
PRESET Film_spectrum film_spectrum_instant_magenta SOURCE("Assumed, metallized dyes with broad bands") = {
    .shortest = 0.38F,
    .interval = 0.01F,
    .count = 35U,
    .values = {
        0.122F,
        0.152F,
        0.178F,
        0.198F,
        0.208F,
        0.213F,
        0.217F,
        0.226F,
        0.246F,
        0.284F,
        0.347F,
        0.436F,
        0.548F,
        0.675F,
        0.802F,
        0.911F,
        0.983F,
        1.01F,
        0.966F,
        0.859F,
        0.708F,
        0.54F,
        0.381F,
        0.249F,
        0.151F,
        0.0847F,
        0.0439F,
        0.0211F,
        0.00939F,
        0.00387F,
        0.00147F,
        0.00052F,
        0.00017F,
        5.14e-5F,
        1.44e-5F
    }
};
PRESET Film_spectrum film_spectrum_instant_yellow SOURCE("Assumed, metallized dyes with broad bands") = {
    .shortest = 0.38F,
    .interval = 0.01F,
    .count = 39U,
    .values = {
        0.298F,
        0.411F,
        0.54F,
        0.675F,
        0.803F,
        0.909F,
        0.981F,
        1.01F,
        0.978F,
        0.887F,
        0.755F,
        0.604F,
        0.457F,
        0.331F,
        0.233F,
        0.164F,
        0.119F,
        0.0913F,
        0.074F,
        0.0622F,
        0.053F,
        0.0447F,
        0.0368F,
        0.0293F,
        0.0226F,
        0.0167F,
        0.0119F,
        0.00812F,
        0.00534F,
        0.00337F,
        0.00204F,
        0.00119F,
        0.000667F,
        0.000359F,
        0.000185F,
        9.2e-5F,
        4.39e-5F,
        2.01e-5F,
        8.86e-6F
    }
};
PRESET Film_spectrum film_spectrum_block_cyan SOURCE("Chosen, one band for each primary") = {
    .shortest = 0.53F,
    .interval = 0.01F,
    .count = 26U,
    .values = {0.0F, 1.3e-5F, 0.000158F, 0.00193F, 0.023F, 0.223F, 0.777F, 0.977F, 0.998F, 1.0F, 1.0F, 1.0F, 1.0F, 1.0F, 1.0F, 1.0F, 1.0F, 1.0F, 1.0F, 1.0F, 1.0F, 1.0F, 1.0F, 1.0F, 1.0F, 1.0F}
};
PRESET Film_spectrum film_spectrum_block_magenta SOURCE("Chosen, one band for each primary") = {
    .shortest = 0.44F,
    .interval = 0.01F,
    .count = 20U,
    .values = {0.0F, 1.3e-5F, 0.000158F, 0.00193F, 0.023F, 0.223F, 0.777F, 0.977F, 0.998F, 1.0F, 1.0F, 1.0F, 0.998F, 0.977F, 0.777F, 0.223F, 0.023F, 0.00193F, 0.000158F, 1.3e-5F}
};
PRESET Film_spectrum film_spectrum_block_yellow SOURCE("Chosen, one band for each primary") = {
    .shortest = 0.38F, .interval = 0.01F, .count = 17U, .values = {1.0F, 1.0F, 1.0F, 1.0F, 1.0F, 1.0F, 1.0F, 1.0F, 1.0F, 0.998F, 0.977F, 0.777F, 0.223F, 0.023F, 0.00193F, 0.000158F, 1.3e-5F}
};
PRESET Film_development film_development_ecn2 SOURCE("Kodak H-24.07, 3:00 at 41.1 C and 3:40 for a stop. Activation, still bath and exhaustion assumed") = {
    .seconds = 180.0F, .temperature = 314.25F, .activation = 8000.0F, .still = 0.7F, .push_step = 0.29F, .speed_gain = 0.21F, .exhaustion = 0.12F
};
PRESET Film_development film_development_c41 SOURCE("Kodak Z-131, 3:15 at 37.8 C and 3:45 for a stop. Activation, still bath and exhaustion assumed") = {
    .seconds = 195.0F, .temperature = 310.95F, .activation = 8000.0F, .still = 0.7F, .push_step = 0.206F, .speed_gain = 0.29F, .exhaustion = 0.12F
};
PRESET Film_development film_development_e6 SOURCE("Kodak Z-119, first developer 6:00 at 38 C and 8:00 for a stop. Activation, still bath and exhaustion assumed") = {
    .seconds = 360.0F, .temperature = 311.15F, .activation = 8000.0F, .still = 0.7F, .push_step = 0.415F, .speed_gain = 0.6F, .exhaustion = 0.1F
};
PRESET Film_development film_development_k14 SOURCE("First developer of K-14, 2:00 at 37.8 C. The rest assumed as for E-6") = {
    .seconds = 120.0F, .temperature = 310.95F, .activation = 8000.0F, .still = 0.7F, .push_step = 0.415F, .speed_gain = 0.6F, .exhaustion = 0.1F
};
PRESET Film_development film_development_d76 SOURCE(
    "Kodak F-4017, 6:45 at 20 C, activation fitted to the five temperatures of its table, still bath from its small and large tanks. Push and exhaustion assumed") = {
    .seconds = 405.0F, .temperature = 293.15F, .activation = 7651.0F, .still = 0.75F, .push_step = 0.4F, .speed_gain = 0.2F, .exhaustion = 0.2F
};
PRESET Film_development film_development_ecp2 SOURCE("Kodak H-24.09, 3:00 at 36.7 C. The rest assumed") = {
    .seconds = 180.0F, .temperature = 309.85F, .activation = 8000.0F, .still = 0.7F, .push_step = 0.263F, .speed_gain = 0.19F, .exhaustion = 0.08F
};
PRESET Film_development film_development_ra4 SOURCE(
    "Kodak E-4070, 0:45 at 35 C. The rest assumed") = {.seconds = 45.0F, .temperature = 308.15F, .activation = 8000.0F, .still = 0.7F, .push_step = 0.3F, .speed_gain = 0.15F, .exhaustion = 0.05F};
PRESET Film_development film_development_tray SOURCE(
    "Assumed, paper developer at 20 C") = {.seconds = 90.0F, .temperature = 293.15F, .activation = 7651.0F, .still = 0.8F, .push_step = 0.3F, .speed_gain = 0.15F, .exhaustion = 0.1F};
PRESET
    Film_stock
        film_stock_vision3_500t
            SOURCE("Kodak H-1-5219, charts traced, grain fitted to its rms curves through 48 um. Inhibition, depths, halation and clouds assumed") =
                {.layers =
                        {{.sensitivity =
                                 {.shortest = 0.45F,
                                     .interval = 0.01F,
                                     .count = 29U,
                                     .values =
                                         {
                                             0.0F, 4.06e-5F, 0.000128F, 0.000406F, 0.00128F, 0.00406F, 0.0128F, 0.0181F, 0.0197F, 0.0166F, 0.0151F, 0.0283F, 0.0493F, 0.117F, 0.349F, 0.489F, 0.653F, 0.912F, 0.856F, 0.84F, 1.0F, 0.905F, 0.435F, 0.173F, 0.0346F, 0.0069F, 0.00138F, 0.000275F, 5.48e-5F
                                         }},
                             .curve = {.toe = -3.04F, .shoulder = 0.706F, .contrast = 0.539F, .toe_width = 0.282F, .shoulder_width = 0.399F},
                             .dyes = {1.0F, 0.0F, 0.0F},
                             .inhibition = {0.14F, 0.12F, 0.05F, 0.0F},
                             .crystals = {{.mass = 0.832F, .share = 0.248F}, {.mass = 0.0168F, .share = 0.712F}, {.mass = 0.476F, .share = 0.04F}},
                             .fog = 0.074F,
                             .depth = 21.0F,
                             .scatter = 3.02F,
                             .halation = 0.42F,
                             .completion = 0.833F,
                             .reciprocity = 0.1F},
                            {.sensitivity =
                                    {.shortest = 0.39F,
                                        .interval = 0.01F,
                                        .count = 25U,
                                        .values =
                                            {
                                                0.0F, 5.47e-5F, 0.000173F, 0.000547F, 0.00173F, 0.00547F, 0.0173F, 0.0225F, 0.0287F, 0.0633F, 0.162F, 0.272F, 0.369F, 0.467F, 0.606F, 0.827F, 1.0F, 0.833F, 0.653F, 0.425F, 0.092F, 0.00896F, 0.00179F, 0.000357F, 7.12e-5F
                                            }},
                                .curve = {.toe = -3.02F, .shoulder = 0.848F, .contrast = 0.448F, .toe_width = 0.26F, .shoulder_width = 0.447F},
                                .dyes = {0.0F, 1.0F, 0.0F},
                                .inhibition = {0.12F, 0.14F, 0.09F, 0.0F},
                                .crystals = {{.mass = 1.08F, .share = 0.211F}, {.mass = 0.0219F, .share = 0.299F}, {.mass = 0.0109F, .share = 0.49F}},
                                .fog = 0.1F,
                                .depth = 14.0F,
                                .scatter = 3.41F,
                                .halation = 0.1F,
                                .completion = 0.833F,
                                .reciprocity = 0.1F},
                            {.sensitivity =
                                    {.shortest = 0.38F,
                                        .interval = 0.01F,
                                        .count = 19U,
                                        .values =
                                            {
                                                0.444F, 0.721F, 0.98F, 1.0F, 0.958F, 0.929F, 0.84F, 0.763F, 0.739F, 0.71F, 0.475F, 0.271F, 0.128F, 0.0503F, 0.0166F, 0.00324F, 0.000647F, 0.000129F, 2.58e-5F
                                            }},
                                .curve = {.toe = -3.01F, .shoulder = 0.717F, .contrast = 0.52F, .toe_width = 0.223F, .shoulder_width = 0.365F},
                                .dyes = {0.0F, 0.0F, 1.0F},
                                .inhibition = {0.05F, 0.09F, 0.14F, 0.0F},
                                .crystals = {{.mass = 1.39F, .share = 0.194F}, {.mass = 0.0282F, .share = 0.465F}, {.mass = 0.447F, .share = 0.341F}},
                                .fog = 1.45F,
                                .depth = 7.0F,
                                .scatter = 5.35F,
                                .halation = 0.012F,
                                .completion = 0.833F,
                                .reciprocity = 0.1F}},
                    .dyes = {film_spectrum_negative_cyan, film_spectrum_negative_magenta, film_spectrum_negative_yellow},
                    .support =
                        {.thickness = 125.0F,
                            .index = 1.48F,
                            .antihalation = 1.6F,
                            .density =
                                {.shortest = 0.38F,
                                    .interval = 0.01F,
                                    .count = 41U,
                                    .values =
                                        {0.5F,
                                            0.55F,
                                            0.6F,
                                            0.675F,
                                            0.75F,
                                            0.807F,
                                            0.865F,
                                            0.842F,
                                            0.812F,
                                            0.777F,
                                            0.745F,
                                            0.715F,
                                            0.718F,
                                            0.72F,
                                            0.65F,
                                            0.56F,
                                            0.542F,
                                            0.525F,
                                            0.529F,
                                            0.533F,
                                            0.497F,
                                            0.405F,
                                            0.31F,
                                            0.253F,
                                            0.237F,
                                            0.217F,
                                            0.17F,
                                            0.16F,
                                            0.15F,
                                            0.147F,
                                            0.145F,
                                            0.143F,
                                            0.14F,
                                            0.132F,
                                            0.124F,
                                            0.116F,
                                            0.108F,
                                            0.1F,
                                            0.093F,
                                            0.086F,
                                            0.0791F}}},
                    .gelatin = {.size_spread = 0.4F, .cloud_density = 0.04F, .inhibitor_reach = 11.0F},
                    .development = film_development_ecn2,
                    .middle_exposure = -1.59F,
                    .balance = 3200.0F,
                    .image = film_image_code_exposed,
                    .evidence = {
                        .sensitivity = film_evidence_code_measured,
                        .dyes = film_evidence_code_measured,
                        .curve = film_evidence_code_fitted,
                        .grain = film_evidence_code_fitted,
                        .inhibition = film_evidence_code_estimated,
                        .optics = film_evidence_code_estimated,
                        .development = film_evidence_code_estimated,
                        .reciprocity = film_evidence_code_estimated
                    }};
PRESET
    Film_stock
        film_stock_vision3_250d
            SOURCE("Kodak H-1-5207, charts traced, grain fitted to its rms curves through 48 um. Inhibition, depths, halation and clouds assumed") =
                {.layers =
                        {{.sensitivity =
                                 {.shortest = 0.48F,
                                     .interval = 0.01F,
                                     .count = 26U,
                                     .values =
                                         {
                                             0.0F, 4.91e-5F, 0.000155F, 0.000491F, 0.00155F, 0.00449F, 0.00435F, 0.0053F, 0.00866F, 0.0145F, 0.0572F, 0.185F, 0.299F, 0.457F, 0.636F, 0.698F, 0.825F, 1.0F, 0.889F, 0.428F, 0.162F, 0.0572F, 0.00583F, 0.00116F, 0.000232F, 4.63e-5F
                                         }},
                             .curve = {.toe = -2.78F, .shoulder = 0.795F, .contrast = 0.562F, .toe_width = 0.263F, .shoulder_width = 0.394F},
                             .dyes = {1.0F, 0.0F, 0.0F},
                             .inhibition = {0.14F, 0.12F, 0.05F, 0.0F},
                             .crystals = {{.mass = 0.489F, .share = 0.322F}, {.mass = 0.00989F, .share = 0.212F}, {.mass = 0.00491F, .share = 0.466F}},
                             .fog = 0.0674F,
                             .depth = 21.0F,
                             .scatter = 4.68F,
                             .halation = 0.42F,
                             .completion = 0.833F,
                             .reciprocity = 0.1F},
                            {.sensitivity =
                                    {.shortest = 0.38F,
                                        .interval = 0.01F,
                                        .count = 26U,
                                        .values =
                                            {
                                                0.00181F, 0.00574F, 0.017F, 0.0143F, 0.012F, 0.0103F, 0.00882F, 0.01F, 0.0135F, 0.0161F, 0.0361F, 0.152F, 0.258F, 0.378F, 0.477F, 0.62F, 0.818F, 1.0F, 0.802F, 0.601F, 0.376F, 0.0737F, 0.00843F, 0.00168F, 0.000335F, 6.69e-5F
                                            }},
                                .curve = {.toe = -2.75F, .shoulder = 0.948F, .contrast = 0.466F, .toe_width = 0.262F, .shoulder_width = 0.408F},
                                .dyes = {0.0F, 1.0F, 0.0F},
                                .inhibition = {0.12F, 0.14F, 0.09F, 0.0F},
                                .crystals = {{.mass = 0.643F, .share = 0.248F}, {.mass = 0.0445F, .share = 0.262F}, {.mass = 0.0293F, .share = 0.49F}},
                                .fog = 0.0508F,
                                .depth = 14.0F,
                                .scatter = 3.12F,
                                .halation = 0.1F,
                                .completion = 0.833F,
                                .reciprocity = 0.1F},
                            {.sensitivity =
                                    {.shortest = 0.38F,
                                        .interval = 0.01F,
                                        .count = 18U,
                                        .values =
                                            {0.344F, 0.505F, 0.802F, 0.826F, 0.788F, 0.86F, 0.898F, 0.803F, 0.918F, 1.0F, 0.458F, 0.0832F, 0.0333F, 0.0133F, 0.00417F, 0.000831F, 0.000166F, 3.31e-5F}},
                                .curve = {.toe = -2.75F, .shoulder = 0.826F, .contrast = 0.539F, .toe_width = 0.219F, .shoulder_width = 0.357F},
                                .dyes = {0.0F, 0.0F, 1.0F},
                                .inhibition = {0.05F, 0.09F, 0.14F, 0.0F},
                                .crystals = {{.mass = 0.685F, .share = 0.196F}, {.mass = 0.277F, .share = 0.764F}, {.mass = 0.00688F, .share = 0.04F}},
                                .fog = 0.314F,
                                .depth = 7.0F,
                                .scatter = 2.84F,
                                .halation = 0.012F,
                                .completion = 0.833F,
                                .reciprocity = 0.1F}},
                    .dyes = {film_spectrum_negative_cyan, film_spectrum_negative_magenta, film_spectrum_negative_yellow},
                    .support =
                        {.thickness = 125.0F,
                            .index = 1.48F,
                            .antihalation = 1.6F,
                            .density =
                                {.shortest = 0.38F,
                                    .interval = 0.01F,
                                    .count = 41U,
                                    .values =
                                        {0.52F,
                                            0.58F,
                                            0.64F,
                                            0.71F,
                                            0.78F,
                                            0.835F,
                                            0.89F,
                                            0.857F,
                                            0.833F,
                                            0.818F,
                                            0.78F,
                                            0.723F,
                                            0.67F,
                                            0.69F,
                                            0.65F,
                                            0.56F,
                                            0.545F,
                                            0.53F,
                                            0.526F,
                                            0.522F,
                                            0.49F,
                                            0.39F,
                                            0.28F,
                                            0.237F,
                                            0.23F,
                                            0.215F,
                                            0.2F,
                                            0.203F,
                                            0.205F,
                                            0.207F,
                                            0.21F,
                                            0.205F,
                                            0.2F,
                                            0.193F,
                                            0.185F,
                                            0.178F,
                                            0.17F,
                                            0.157F,
                                            0.143F,
                                            0.13F,
                                            0.117F}}},
                    .gelatin = {.size_spread = 0.4F, .cloud_density = 0.04F, .inhibitor_reach = 11.0F},
                    .development = film_development_ecn2,
                    .middle_exposure = -1.29F,
                    .balance = 5500.0F,
                    .image = film_image_code_exposed,
                    .evidence = {
                        .sensitivity = film_evidence_code_measured,
                        .dyes = film_evidence_code_measured,
                        .curve = film_evidence_code_fitted,
                        .grain = film_evidence_code_fitted,
                        .inhibition = film_evidence_code_estimated,
                        .optics = film_evidence_code_estimated,
                        .development = film_evidence_code_estimated,
                        .reciprocity = film_evidence_code_estimated
                    }};
PRESET
    Film_stock
        film_stock_portra_400
            SOURCE("Kodak E-4050, charts traced. Kodak states no rms, so red and green crystals follow 500T and the blue ones 250D, which is balanced for daylight as this film is") =
                {.layers =
                        {{.sensitivity =
                                 {.shortest = 0.44F,
                                     .interval = 0.01F,
                                     .count = 28U,
                                     .values =
                                         {
                                             0.0F, 6.21e-5F, 0.000196F, 0.000621F, 0.00196F, 0.00605F, 0.00847F, 0.0115F, 0.0149F, 0.0162F, 0.0149F, 0.0157F, 0.0264F, 0.0509F, 0.128F, 0.261F, 0.368F, 0.491F, 0.595F, 0.623F, 0.657F, 1.0F, 0.73F, 0.115F, 0.0109F, 0.00218F, 0.000434F, 8.67e-5F
                                         }},
                             .curve = {.toe = -2.65F, .shoulder = 2.04F, .contrast = 0.649F, .toe_width = 0.185F, .shoulder_width = 0.0517F},
                             .dyes = {1.0F, 0.0F, 0.0F},
                             .inhibition = {0.14F, 0.12F, 0.05F, 0.0F},
                             .crystals = {{.mass = 0.674F, .share = 0.248F}, {.mass = 0.0136F, .share = 0.712F}, {.mass = 0.386F, .share = 0.04F}},
                             .fog = 0.06F,
                             .depth = 21.0F,
                             .scatter = 4.93F,
                             .halation = 0.42F,
                             .completion = 0.286F,
                             .reciprocity = 0.12F},
                            {.sensitivity =
                                    {.shortest = 0.38F,
                                        .interval = 0.01F,
                                        .count = 26U,
                                        .values =
                                            {0.0164F,
                                                0.0522F,
                                                0.103F,
                                                0.0997F,
                                                0.0828F,
                                                0.0712F,
                                                0.0629F,
                                                0.0612F,
                                                0.0643F,
                                                0.0731F,
                                                0.129F,
                                                0.231F,
                                                0.32F,
                                                0.388F,
                                                0.48F,
                                                0.608F,
                                                0.835F,
                                                1.0F,
                                                0.851F,
                                                0.648F,
                                                0.425F,
                                                0.0962F,
                                                0.0122F,
                                                0.00242F,
                                                0.000484F,
                                                9.65e-5F}},
                                .curve = {.toe = -2.71F, .shoulder = 2.39F, .contrast = 0.44F, .toe_width = 0.121F, .shoulder_width = 0.86F},
                                .dyes = {0.0F, 1.0F, 0.0F},
                                .inhibition = {0.12F, 0.14F, 0.09F, 0.0F},
                                .crystals = {{.mass = 0.878F, .share = 0.211F}, {.mass = 0.0178F, .share = 0.299F}, {.mass = 0.00882F, .share = 0.49F}},
                                .fog = 0.081F,
                                .depth = 14.0F,
                                .scatter = 3.12F,
                                .halation = 0.1F,
                                .completion = 0.286F,
                                .reciprocity = 0.12F},
                            {.sensitivity =
                                    {.shortest = 0.38F,
                                        .interval = 0.01F,
                                        .count = 18U,
                                        .values =
                                            {0.142F, 0.407F, 0.949F, 1.0F, 0.9F, 0.916F, 0.894F, 0.814F, 0.861F, 0.954F, 0.49F, 0.109F, 0.0368F, 0.0143F, 0.0042F, 0.000837F, 0.000167F, 3.33e-5F}},
                                .curve = {.toe = -2.86F, .shoulder = 2.45F, .contrast = 0.628F, .toe_width = 0.13F, .shoulder_width = 0.0316F},
                                .dyes = {0.0F, 0.0F, 1.0F},
                                .inhibition = {0.05F, 0.09F, 0.14F, 0.0F},
                                .crystals = {{.mass = 0.705F, .share = 0.196F}, {.mass = 0.286F, .share = 0.764F}, {.mass = 0.00709F, .share = 0.04F}},
                                .fog = 0.324F,
                                .depth = 7.0F,
                                .scatter = 2.68F,
                                .halation = 0.012F,
                                .completion = 0.286F,
                                .reciprocity = 0.12F}},
                    .dyes = {film_spectrum_negative_cyan, film_spectrum_negative_magenta, film_spectrum_negative_yellow},
                    .support =
                        {.thickness = 125.0F,
                            .index = 1.48F,
                            .antihalation = 0.6F,
                            .density =
                                {.shortest = 0.38F,
                                    .interval = 0.01F,
                                    .count = 41U,
                                    .values =
                                        {0.72F,
                                            0.705F,
                                            0.69F,
                                            0.68F,
                                            0.75F,
                                            0.785F,
                                            0.82F,
                                            0.813F,
                                            0.8F,
                                            0.78F,
                                            0.76F,
                                            0.74F,
                                            0.76F,
                                            0.79F,
                                            0.74F,
                                            0.66F,
                                            0.627F,
                                            0.6F,
                                            0.58F,
                                            0.52F,
                                            0.43F,
                                            0.32F,
                                            0.24F,
                                            0.207F,
                                            0.197F,
                                            0.194F,
                                            0.19F,
                                            0.195F,
                                            0.2F,
                                            0.205F,
                                            0.21F,
                                            0.215F,
                                            0.22F,
                                            0.217F,
                                            0.215F,
                                            0.212F,
                                            0.21F,
                                            0.208F,
                                            0.205F,
                                            0.203F,
                                            0.2F}}},
                    .gelatin = {.size_spread = 0.4F, .cloud_density = 0.04F, .inhibitor_reach = 11.0F},
                    .development = film_development_c41,
                    .middle_exposure = -1.44F,
                    .balance = 5500.0F,
                    .image = film_image_code_exposed,
                    .evidence = {
                        .sensitivity = film_evidence_code_measured,
                        .dyes = film_evidence_code_measured,
                        .curve = film_evidence_code_fitted,
                        .grain = film_evidence_code_estimated,
                        .inhibition = film_evidence_code_estimated,
                        .optics = film_evidence_code_estimated,
                        .development = film_evidence_code_estimated,
                        .reciprocity = film_evidence_code_estimated
                    }};
PRESET
    Film_stock film_stock_ektar_100
        SOURCE("Kodak E-4046, charts traced. Crystals estimated from 250D. The blue layer holds the others back half as much as in the motion picture films, whose value drew its blue too strong") =
            {.layers =
                    {{.sensitivity =
                             {.shortest = 0.49F,
                                 .interval = 0.01F,
                                 .count = 25U,
                                 .values =
                                     {0.0F,
                                         2.08e-5F,
                                         6.57e-5F,
                                         0.000208F,
                                         0.000657F,
                                         0.00208F,
                                         0.00657F,
                                         0.0188F,
                                         0.0211F,
                                         0.0884F,
                                         0.299F,
                                         0.447F,
                                         0.527F,
                                         0.552F,
                                         0.63F,
                                         0.81F,
                                         1.0F,
                                         0.804F,
                                         0.247F,
                                         0.0993F,
                                         0.0421F,
                                         0.00828F,
                                         0.00165F,
                                         0.00033F,
                                         6.58e-5F}},
                         .curve = {.toe = -2.03F, .shoulder = 1.42F, .contrast = 0.729F, .toe_width = 0.2F, .shoulder_width = 0.772F},
                         .dyes = {1.0F, 0.0F, 0.0F},
                         .inhibition = {0.14F, 0.12F, 0.05F, 0.0F},
                         .crystals = {{.mass = 0.467F, .share = 0.322F}, {.mass = 0.00944F, .share = 0.212F}, {.mass = 0.00469F, .share = 0.466F}},
                         .fog = 0.0644F,
                         .depth = 21.0F,
                         .scatter = 4.93F,
                         .halation = 0.42F,
                         .completion = 0.286F,
                         .reciprocity = 0.12F},
                        {.sensitivity =
                                {.shortest = 0.38F,
                                    .interval = 0.01F,
                                    .count = 26U,
                                    .values =
                                        {0.0185F,
                                            0.0584F,
                                            0.14F,
                                            0.137F,
                                            0.113F,
                                            0.0909F,
                                            0.068F,
                                            0.0632F,
                                            0.063F,
                                            0.063F,
                                            0.11F,
                                            0.261F,
                                            0.375F,
                                            0.447F,
                                            0.57F,
                                            0.775F,
                                            0.966F,
                                            1.0F,
                                            0.921F,
                                            0.713F,
                                            0.393F,
                                            0.0339F,
                                            0.00677F,
                                            0.00135F,
                                            0.000269F,
                                            5.37e-5F}},
                            .curve = {.toe = -2.07F, .shoulder = 1.63F, .contrast = 0.482F, .toe_width = 0.14F, .shoulder_width = 0.874F},
                            .dyes = {0.0F, 1.0F, 0.0F},
                            .inhibition = {0.12F, 0.14F, 0.09F, 0.0F},
                            .crystals = {{.mass = 0.47F, .share = 0.248F}, {.mass = 0.0325F, .share = 0.262F}, {.mass = 0.0214F, .share = 0.49F}},
                            .fog = 0.0371F,
                            .depth = 14.0F,
                            .scatter = 3.6F,
                            .halation = 0.1F,
                            .completion = 0.286F,
                            .reciprocity = 0.12F},
                        {.sensitivity =
                                {.shortest = 0.38F,
                                    .interval = 0.01F,
                                    .count = 16U,
                                    .values = {0.0925F, 0.265F, 0.675F, 0.784F, 0.722F, 0.778F, 0.86F, 0.739F, 0.824F, 1.0F, 0.406F, 0.0395F, 0.0072F, 0.00144F, 0.000287F, 5.72e-5F}},
                            .curve = {.toe = -2.24F, .shoulder = 2.74F, .contrast = 0.673F, .toe_width = 0.158F, .shoulder_width = 0.974F},
                            .dyes = {0.0F, 0.0F, 1.0F},
                            .inhibition = {0.025F, 0.045F, 0.14F, 0.0F},
                            .crystals = {{.mass = 0.309F, .share = 0.196F}, {.mass = 0.125F, .share = 0.764F}, {.mass = 0.0031F, .share = 0.04F}},
                            .fog = 0.142F,
                            .depth = 7.0F,
                            .scatter = 3.12F,
                            .halation = 0.012F,
                            .completion = 0.286F,
                            .reciprocity = 0.12F}},
                .dyes = {film_spectrum_negative_cyan, film_spectrum_negative_magenta, film_spectrum_negative_yellow},
                .support =
                    {.thickness = 125.0F,
                        .index = 1.48F,
                        .antihalation = 0.6F,
                        .density =
                            {.shortest = 0.38F,
                                .interval = 0.01F,
                                .count = 41U,
                                .values =
                                    {0.76F,
                                        0.75F,
                                        0.74F,
                                        0.732F,
                                        0.795F,
                                        0.843F,
                                        0.87F,
                                        0.845F,
                                        0.82F,
                                        0.78F,
                                        0.74F,
                                        0.712F,
                                        0.693F,
                                        0.71F,
                                        0.68F,
                                        0.63F,
                                        0.615F,
                                        0.6F,
                                        0.595F,
                                        0.59F,
                                        0.53F,
                                        0.4F,
                                        0.28F,
                                        0.23F,
                                        0.211F,
                                        0.2F,
                                        0.208F,
                                        0.217F,
                                        0.225F,
                                        0.237F,
                                        0.249F,
                                        0.254F,
                                        0.253F,
                                        0.251F,
                                        0.249F,
                                        0.248F,
                                        0.246F,
                                        0.245F,
                                        0.243F,
                                        0.242F,
                                        0.24F}}},
                .gelatin = {.size_spread = 0.4F, .cloud_density = 0.04F, .inhibitor_reach = 11.0F},
                .development = film_development_c41,
                .middle_exposure = -0.84F,
                .balance = 5500.0F,
                .image = film_image_code_exposed,
                .evidence = {
                    .sensitivity = film_evidence_code_measured,
                    .dyes = film_evidence_code_measured,
                    .curve = film_evidence_code_fitted,
                    .grain = film_evidence_code_estimated,
                    .inhibition = film_evidence_code_estimated,
                    .optics = film_evidence_code_estimated,
                    .development = film_evidence_code_estimated,
                    .reciprocity = film_evidence_code_estimated
                }};
PRESET
    Film_stock
        film_stock_ektachrome_100d
            SOURCE("Kodak H-1-5294, charts traced, grain fitted to its rms curves through 48 um. Inhibition, depths, halation and clouds assumed") =
                {.layers =
                        {{.sensitivity =
                                 {.shortest = 0.51F,
                                     .interval = 0.01F,
                                     .count = 21U,
                                     .values =
                                         {
                                             0.0F, 5.74e-5F, 0.000181F, 0.000574F, 0.00181F, 0.00418F, 0.00627F, 0.0266F, 0.121F, 0.2F, 0.289F, 0.404F, 0.556F, 0.811F, 1.0F, 0.278F, 0.0388F, 0.00793F, 0.00195F, 0.00039F, 7.78e-5F
                                         }},
                             .curve = {.toe = -2.18F, .shoulder = -0.445F, .contrast = 1.78F, .toe_width = 0.169F, .shoulder_width = 0.268F},
                             .dyes = {1.0F, 0.0F, 0.0F},
                             .inhibition = {0.04F, 0.05F, 0.02F, 0.0F},
                             .crystals = {{.mass = 7.8F, .share = 0.35F}, {.mass = 1.46F, .share = 0.423F}, {.mass = 0.0784F, .share = 0.227F}},
                             .depth = 20.0F,
                             .scatter = 6.69F,
                             .halation = 0.42F,
                             .completion = 1.66F,
                             .reciprocity = 0.05F},
                            {.sensitivity =
                                    {.shortest = 0.41F,
                                        .interval = 0.01F,
                                        .count = 24U,
                                        .values =
                                            {
                                                0.0F, 4e-5F, 0.000127F, 0.0004F, 0.00127F, 0.004F, 0.0127F, 0.0379F, 0.114F, 0.229F, 0.33F, 0.461F, 0.645F, 0.9F, 1.0F, 0.999F, 0.993F, 0.516F, 0.0817F, 0.018F, 0.00338F, 0.000675F, 0.000135F, 2.69e-5F
                                            }},
                                .curve = {.toe = -2.15F, .shoulder = -0.823F, .contrast = 2.54F, .toe_width = 0.168F, .shoulder_width = 0.304F},
                                .dyes = {0.0F, 1.0F, 0.0F},
                                .inhibition = {0.05F, 0.04F, 0.035F, 0.0F},
                                .crystals = {{.mass = 8.59F, .share = 0.257F}, {.mass = 2.51F, .share = 0.41F}, {.mass = 0.0863F, .share = 0.333F}},
                                .depth = 12.0F,
                                .scatter = 4.16F,
                                .halation = 0.12F,
                                .completion = 1.66F,
                                .reciprocity = 0.05F},
                            {.sensitivity =
                                    {.shortest = 0.38F,
                                        .interval = 0.01F,
                                        .count = 18U,
                                        .values =
                                            {0.021F,
                                                0.0664F,
                                                0.225F,
                                                0.554F,
                                                0.842F,
                                                1.0F,
                                                0.685F,
                                                0.698F,
                                                0.713F,
                                                0.458F,
                                                0.104F,
                                                0.0424F,
                                                0.0244F,
                                                0.0133F,
                                                0.00612F,
                                                0.00122F,
                                                0.000244F,
                                                4.86e-5F}},
                                .curve = {.toe = -2.32F, .shoulder = -0.951F, .contrast = 2.54F, .toe_width = 0.158F, .shoulder_width = 0.331F},
                                .dyes = {0.0F, 0.0F, 1.0F},
                                .inhibition = {0.02F, 0.035F, 0.04F, 0.0F},
                                .crystals = {{.mass = 0.599F, .share = 0.01F}, {.mass = 12.2F, .share = 0.5F}, {.mass = 0.00602F, .share = 0.49F}},
                                .fog = 0.0029F,
                                .depth = 6.0F,
                                .scatter = 3.41F,
                                .halation = 0.015F,
                                .completion = 1.66F,
                                .reciprocity = 0.05F}},
                    .dyes = {film_spectrum_ektachrome_cyan, film_spectrum_ektachrome_magenta, film_spectrum_ektachrome_yellow},
                    .support =
                        {.thickness = 125.0F,
                            .index = 1.48F,
                            .antihalation = 0.9F,
                            .density =
                                {.shortest = 0.38F,
                                    .interval = 0.01F,
                                    .count = 41U,
                                    .values =
                                        {0.25F,
                                            0.225F,
                                            0.2F,
                                            0.194F,
                                            0.188F,
                                            0.182F,
                                            0.176F,
                                            0.17F,
                                            0.169F,
                                            0.168F,
                                            0.167F,
                                            0.166F,
                                            0.165F,
                                            0.164F,
                                            0.163F,
                                            0.162F,
                                            0.161F,
                                            0.16F,
                                            0.161F,
                                            0.162F,
                                            0.163F,
                                            0.164F,
                                            0.165F,
                                            0.166F,
                                            0.167F,
                                            0.168F,
                                            0.169F,
                                            0.17F,
                                            0.169F,
                                            0.168F,
                                            0.168F,
                                            0.167F,
                                            0.166F,
                                            0.165F,
                                            0.165F,
                                            0.164F,
                                            0.163F,
                                            0.162F,
                                            0.162F,
                                            0.161F,
                                            0.16F}}},
                    .gelatin = {.size_spread = 0.4F, .cloud_density = 0.3F, .inhibitor_reach = 9.0F},
                    .development = film_development_e6,
                    .middle_exposure = -0.99F,
                    .balance = 5500.0F,
                    .image = film_image_code_unexposed,
                    .evidence = {
                        .sensitivity = film_evidence_code_measured,
                        .dyes = film_evidence_code_measured,
                        .curve = film_evidence_code_fitted,
                        .grain = film_evidence_code_fitted,
                        .inhibition = film_evidence_code_estimated,
                        .optics = film_evidence_code_estimated,
                        .development = film_evidence_code_estimated,
                        .reciprocity = film_evidence_code_estimated
                    }};
PRESET Film_stock film_stock_kodachrome_64 SOURCE(
    "Kodak E-88, charts read by eye to 0.03 of density. Crystals follow Ektachrome, scaled to its visual rms of 10, scatter from its modulation transfer. Inhibition, depths and halation assumed") =
    {.layers =
            {{.sensitivity =
                     {.shortest = 0.47F,
                         .interval = 0.01F,
                         .count = 25U,
                         .values =
                             {0.0F,
                                 0.0017F,
                                 0.00182F,
                                 0.002F,
                                 0.00281F,
                                 0.00427F,
                                 0.00543F,
                                 0.00657F,
                                 0.00794F,
                                 0.0136F,
                                 0.0267F,
                                 0.0558F,
                                 0.12F,
                                 0.2F,
                                 0.262F,
                                 0.368F,
                                 0.575F,
                                 0.87F,
                                 1.0F,
                                 0.51F,
                                 0.116F,
                                 0.0232F,
                                 0.00689F,
                                 0.00205F,
                                 0.00024F}},
                 .curve = {.toe = -1.93F, .shoulder = -0.342F, .contrast = 1.91F, .toe_width = 0.134F, .shoulder_width = 0.237F},
                 .dyes = {1.0F, 0.0F, 0.0F},
                 .inhibition = {0.05F, 0.02F, 0.01F, 0.0F},
                 .crystals = {{.mass = 5.49F, .share = 0.35F}, {.mass = 1.03F, .share = 0.423F}, {.mass = 0.0552F, .share = 0.227F}},
                 .depth = 14.0F,
                 .scatter = 5.25F,
                 .halation = 0.42F,
                 .completion = 1.66F,
                 .reciprocity = 0.1F},
                {.sensitivity =
                        {.shortest = 0.42F,
                            .interval = 0.01F,
                            .count = 21U,
                            .values =
                                {0.0F,
                                    0.00651F,
                                    0.011F,
                                    0.0151F,
                                    0.0196F,
                                    0.0257F,
                                    0.055F,
                                    0.0859F,
                                    0.129F,
                                    0.215F,
                                    0.343F,
                                    0.513F,
                                    0.752F,
                                    0.973F,
                                    0.882F,
                                    0.571F,
                                    0.225F,
                                    0.0414F,
                                    0.00617F,
                                    0.00165F,
                                    0.000195F}},
                    .curve = {.toe = -1.93F, .shoulder = -0.467F, .contrast = 2.04F, .toe_width = 0.162F, .shoulder_width = 0.267F},
                    .dyes = {0.0F, 1.0F, 0.0F},
                    .inhibition = {0.02F, 0.05F, 0.02F, 0.0F},
                    .crystals = {{.mass = 6.05F, .share = 0.257F}, {.mass = 1.77F, .share = 0.41F}, {.mass = 0.0608F, .share = 0.333F}},
                    .depth = 9.0F,
                    .scatter = 4.6F,
                    .halation = 0.12F,
                    .completion = 1.66F,
                    .reciprocity = 0.1F},
                {.sensitivity =
                        {.shortest = 0.38F,
                            .interval = 0.01F,
                            .count = 17U,
                            .values = {0.0102F, 0.0446F, 0.162F, 0.363F, 0.904F, 0.938F, 0.763F, 0.589F, 0.466F, 0.346F, 0.229F, 0.13F, 0.0588F, 0.0204F, 0.00646F, 0.00175F, 0.000271F}},
                    .curve = {.toe = -2.02F, .shoulder = -0.568F, .contrast = 1.89F, .toe_width = 0.179F, .shoulder_width = 0.304F},
                    .dyes = {0.0F, 0.0F, 1.0F},
                    .inhibition = {0.01F, 0.02F, 0.05F, 0.0F},
                    .crystals = {{.mass = 0.422F, .share = 0.01F}, {.mass = 8.59F, .share = 0.5F}, {.mass = 0.00424F, .share = 0.49F}},
                    .fog = 0.00204F,
                    .depth = 5.0F,
                    .scatter = 4.0F,
                    .halation = 0.015F,
                    .completion = 1.66F,
                    .reciprocity = 0.1F}},
        .dyes = {film_spectrum_kodachrome_cyan, film_spectrum_kodachrome_magenta, film_spectrum_kodachrome_yellow},
        .support = {.thickness = 125.0F, .index = 1.48F, .antihalation = 1.6F, .density = {.shortest = 0.3F, .interval = 0.6F, .count = 2U, .values = {0.17F, 0.17F}}},
        .gelatin = {.size_spread = 0.4F, .cloud_density = 0.3F, .inhibitor_reach = 7.0F},
        .development = film_development_k14,
        .middle_exposure = -0.81F,
        .balance = 5500.0F,
        .image = film_image_code_unexposed,
        .evidence = {
            .sensitivity = film_evidence_code_measured,
            .dyes = film_evidence_code_measured,
            .curve = film_evidence_code_fitted,
            .grain = film_evidence_code_estimated,
            .inhibition = film_evidence_code_estimated,
            .optics = film_evidence_code_estimated,
            .development = film_evidence_code_estimated,
            .reciprocity = film_evidence_code_estimated
        }};
PRESET
    Film_stock
        film_stock_color_infrared
            SOURCE("Kodak TI-2562 for Aerochrome III 1443, charts read by eye to 0.05 of density. Its first layer records infrared. Every layer sees blue, so it is exposed through a yellow filter. "
                   "Crystals follow Ektachrome, scaled to its visual rms of 23. Depths, scatter and halation assumed") =
                {.layers =
                        {
                            {.sensitivity =
                                    {.shortest = 0.38F,
                                        .interval = 0.01F,
                                        .count = 54U,
                                        .values = {0.417F, 0.547F, 0.692F, 0.816F, 0.912F, 0.972F, 1.0F, 0.946F, 0.832F, 0.615F, 0.417F, 0.305F, 0.227F, 0.168F, 0.171F, 0.253F, 0.208F, 0.14F, 0.112F, 0.117F, 0.131F, 0.148F, 0.176F, 0.209F, 0.228F, 0.244F, 0.263F, 0.287F, 0.316F, 0.347F, 0.384F, 0.429F, 0.472F, 0.501F, 0.518F, 0.525F, 0.507F, 0.471F, 0.437F, 0.407F, 0.38F, 0.363F, 0.356F, 0.351F, 0.346F, 0.339F, 0.319F, 0.286F, 0.251F, 0.214F, 0.166F, 0.0872F, 0.0234F, 0.00123F}},
                                .curve = {.toe = -0.805F, .shoulder = -0.548F, .contrast = 13.5F, .toe_width = 0.13F, .shoulder_width = 0.216F},
                                .dyes = {1.0F, 0.0F, 0.0F},
                                .crystals = {{.mass = 26.1F, .share = 0.35F}, {.mass = 4.89F, .share = 0.423F}, {.mass = 0.262F, .share = 0.227F}},
                                .depth = 20.0F,
                                .scatter = 9.0F,
                                .halation = 0.42F,
                                .completion = 1.66F,
                                .reciprocity = 0.1F},
                            {.sensitivity =
                                    {
                                        .shortest = 0.38F, .interval = 0.01F, .count = 34U, .values = {0.589F, 0.651F, 0.692F, 0.664F, 0.599F, 0.525F, 0.43F, 0.323F, 0.234F, 0.16F, 0.105F, 0.0666F, 0.0434F, 0.0328F, 0.026F, 0.0224F, 0.0224F, 0.026F, 0.0328F, 0.0434F, 0.0666F, 0.105F, 0.158F, 0.234F, 0.333F, 0.468F, 0.72F, 0.988F, 0.708F, 0.236F, 0.0372F, 0.0103F, 0.00203F, 0.000144F}
                                    },
                                .curve = {.toe = -1.45F, .shoulder = -0.459F, .contrast = 3.69F, .toe_width = 0.24F, .shoulder_width = 0.22F},
                                .dyes = {0.0F, 1.0F, 0.0F},
                                .crystals = {{.mass = 28.7F, .share = 0.257F}, {.mass = 8.42F, .share = 0.41F}, {.mass = 0.289F, .share = 0.333F}},
                                .depth = 12.0F,
                                .scatter = 7.0F,
                                .halation = 0.12F,
                                .completion = 1.66F,
                                .reciprocity = 0.1F},
                            {.sensitivity =
                                    {
                                        .shortest = 0.38F, .interval = 0.01F, .count = 26U, .values = {0.38F, 0.496F, 0.631F, 0.785F, 0.891F, 0.906F, 0.912F, 0.862F, 0.762F, 0.676F, 0.602F, 0.562F, 0.603F, 0.697F, 0.794F, 0.878F, 0.962F, 1.0F, 0.975F, 0.912F, 0.603F, 0.214F, 0.038F, 0.00862F, 0.000911F, 6.03e-5F}
                                    },
                                .curve = {.toe = -1.02F, .shoulder = -0.817F, .contrast = 13.5F, .toe_width = 0.119F, .shoulder_width = 0.156F},
                                .dyes = {0.0F, 0.0F, 1.0F},
                                .crystals = {{.mass = 2.0F, .share = 0.01F}, {.mass = 40.8F, .share = 0.5F}, {.mass = 0.0202F, .share = 0.49F}},
                                .fog = 0.0097F,
                                .depth = 6.0F,
                                .scatter = 6.0F,
                                .halation = 0.03F,
                                .completion = 1.66F,
                                .reciprocity = 0.1F}
                        },
                    .dyes = {film_spectrum_aerochrome_cyan, film_spectrum_aerochrome_magenta, film_spectrum_aerochrome_yellow},
                    .support = {.thickness = 100.0F, .index = 1.64F, .antihalation = 0.4F, .density = {.shortest = 0.3F, .interval = 0.6F, .count = 2U, .values = {0.15F, 0.15F}}},
                    .gelatin = {.size_spread = 0.4F, .cloud_density = 0.3F, .inhibitor_reach = 9.0F},
                    .development = film_development_e6,
                    .middle_exposure = -0.6F,
                    .balance = 5500.0F,
                    .image = film_image_code_unexposed,
                    .evidence = {
                        .sensitivity = film_evidence_code_measured,
                        .dyes = film_evidence_code_measured,
                        .curve = film_evidence_code_fitted,
                        .grain = film_evidence_code_estimated,
                        .inhibition = film_evidence_code_chosen,
                        .optics = film_evidence_code_estimated,
                        .development = film_evidence_code_estimated,
                        .reciprocity = film_evidence_code_estimated
                    }};
PRESET
    Film_stock
        film_stock_tri_x_400
            SOURCE("Kodak F-4017, charts traced, grain fitted to its rms of 17, reciprocity fitted to its exposure table. Depth, halation and clouds assumed") =
                {.layers =
                        {
                            {.sensitivity =
                                    {.shortest = 0.38F,
                                        .interval = 0.01F,
                                        .count = 32U,
                                        .values =
                                            {
                                                1.0F, 0.991F, 0.971F, 0.947F, 0.914F, 0.865F, 0.804F, 0.735F, 0.65F, 0.548F, 0.451F, 0.375F, 0.333F, 0.331F, 0.359F, 0.401F, 0.446F, 0.489F, 0.524F, 0.55F, 0.545F, 0.497F, 0.459F, 0.477F, 0.504F, 0.426F, 0.185F, 0.0274F, 0.00496F, 0.00141F, 0.000282F, 5.62e-5F
                                            }},
                                .curve = {.toe = -2.71F, .shoulder = 0.49F, .contrast = 0.602F, .toe_width = 0.23F, .shoulder_width = 0.25F},
                                .dyes = {1.0F, 0.0F, 0.0F},
                                .crystals = {{.mass = 0.373F, .share = 0.348F}, {.mass = 1.6F, .share = 0.439F}, {.mass = 3.78F, .share = 0.213F}},
                                .fog = 0.0642F,
                                .depth = 8.0F,
                                .scatter = 3.6F,
                                .halation = 0.3F,
                                .completion = 0.551F,
                                .reciprocity = 0.37F}
                        },
                    .dyes = {film_spectrum_even},
                    .support = {.thickness = 125.0F, .index = 1.48F, .antihalation = 0.3F, .density = {.shortest = 0.3F, .interval = 0.6F, .count = 2U, .values = {0.32F, 0.32F}}},
                    .gelatin = {.size_spread = 0.4F, .cloud_density = 0.6F, .inhibitor_reach = 8.0F},
                    .development = film_development_d76,
                    .middle_exposure = -1.6F,
                    .balance = 5500.0F,
                    .image = film_image_code_exposed,
                    .evidence = {
                        .sensitivity = film_evidence_code_measured,
                        .dyes = film_evidence_code_measured,
                        .curve = film_evidence_code_fitted,
                        .grain = film_evidence_code_fitted,
                        .inhibition = film_evidence_code_chosen,
                        .optics = film_evidence_code_estimated,
                        .development = film_evidence_code_fitted,
                        .reciprocity = film_evidence_code_fitted
                    }};
PRESET
    Film_stock
        film_stock_vision_2383
            SOURCE("Kodak H-1-2383, charts traced, grain fitted to its rms curves through 48 um. Depths, halation and clouds assumed") =
                {.layers =
                        {{.sensitivity =
                                 {.shortest = 0.52F,
                                     .interval = 0.01F,
                                     .count = 26U,
                                     .values =
                                         {
                                             0.0F, 2.8e-5F, 8.86e-5F, 0.00028F, 0.000886F, 0.0028F, 0.00886F, 0.0422F, 0.0558F, 0.0769F, 0.12F, 0.171F, 0.204F, 0.218F, 0.275F, 0.457F, 0.74F, 1.0F, 0.906F, 0.488F, 0.168F, 0.0139F, 0.00278F, 0.000554F, 0.000111F, 2.21e-5F
                                         }},
                             .curve = {.toe = 1.09F, .shoulder = 1.44F, .contrast = 12.0F, .toe_width = 0.185F, .shoulder_width = 0.204F},
                             .dyes = {1.0F, 0.0F, 0.0F},
                             .crystals = {{.mass = 0.0246F, .share = 0.164F}, {.mass = 0.428F, .share = 0.552F}, {.mass = 1.18F, .share = 0.284F}},
                             .fog = 0.012F,
                             .depth = 8.0F,
                             .scatter = 1.97F,
                             .halation = 0.42F,
                             .completion = 1.08F,
                             .reciprocity = 0.1F},
                            {.sensitivity =
                                    {.shortest = 0.38F,
                                        .interval = 0.01F,
                                        .count = 24U,
                                        .values =
                                            {0.0F,
                                                2.67e-5F,
                                                8.46e-5F,
                                                0.000267F,
                                                0.000846F,
                                                0.00267F,
                                                0.00846F,
                                                0.0267F,
                                                0.0377F,
                                                0.0531F,
                                                0.0737F,
                                                0.112F,
                                                0.158F,
                                                0.174F,
                                                0.184F,
                                                0.218F,
                                                0.381F,
                                                1.0F,
                                                0.283F,
                                                0.0867F,
                                                0.0266F,
                                                0.00119F,
                                                0.000238F,
                                                4.74e-5F}},
                                .curve = {.toe = 0.705F, .shoulder = 1.26F, .contrast = 7.48F, .toe_width = 0.211F, .shoulder_width = 0.199F},
                                .dyes = {0.0F, 1.0F, 0.0F},
                                .crystals = {{.mass = 0.0389F, .share = 0.401F}, {.mass = 0.798F, .share = 0.432F}, {.mass = 2.15F, .share = 0.167F}},
                                .fog = 0.0128F,
                                .depth = 4.0F,
                                .scatter = 1.25F,
                                .halation = 0.1F,
                                .completion = 1.08F,
                                .reciprocity = 0.1F},
                            {.sensitivity =
                                    {.shortest = 0.38F,
                                        .interval = 0.01F,
                                        .count = 15U,
                                        .values = {0.185F, 0.134F, 0.11F, 0.123F, 0.175F, 0.278F, 0.361F, 0.552F, 0.907F, 1.0F, 0.27F, 0.0276F, 0.00309F, 0.000259F, 5.11e-5F}},
                                .curve = {.toe = 0.379F, .shoulder = 0.898F, .contrast = 8.04F, .toe_width = 0.23F, .shoulder_width = 0.0714F},
                                .dyes = {0.0F, 0.0F, 1.0F},
                                .crystals = {{.mass = 0.292F, .share = 0.34F}, {.mass = 13.2F, .share = 0.497F}, {.mass = 29.1F, .share = 0.163F}},
                                .fog = 0.175F,
                                .depth = 12.0F,
                                .scatter = 3.12F,
                                .halation = 0.012F,
                                .completion = 1.08F,
                                .reciprocity = 0.1F}},
                    .dyes = {film_spectrum_print_cyan, film_spectrum_print_magenta, film_spectrum_print_yellow},
                    .support =
                        {.thickness = 120.0F,
                            .index = 1.64F,
                            .antihalation = 1.2F,
                            .density =
                                {.shortest = 0.38F,
                                    .interval = 0.01F,
                                    .count = 41U,
                                    .values =
                                        {0.25F,
                                            0.185F,
                                            0.12F,
                                            0.105F,
                                            0.09F,
                                            0.085F,
                                            0.08F,
                                            0.075F,
                                            0.07F,
                                            0.065F,
                                            0.06F,
                                            0.055F,
                                            0.05F,
                                            0.049F,
                                            0.048F,
                                            0.047F,
                                            0.046F,
                                            0.045F,
                                            0.044F,
                                            0.043F,
                                            0.042F,
                                            0.041F,
                                            0.04F,
                                            0.0395F,
                                            0.039F,
                                            0.0385F,
                                            0.038F,
                                            0.0375F,
                                            0.037F,
                                            0.0365F,
                                            0.036F,
                                            0.0355F,
                                            0.035F,
                                            0.034F,
                                            0.033F,
                                            0.032F,
                                            0.031F,
                                            0.03F,
                                            0.03F,
                                            0.03F,
                                            0.03F}}},
                    .gelatin = {.size_spread = 0.4F, .cloud_density = 0.4F, .inhibitor_reach = 6.0F},
                    .development = film_development_ecp2,
                    .middle_image = 1.0F,
                    .balance = 3200.0F,
                    .image = film_image_code_exposed,
                    .evidence = {
                        .sensitivity = film_evidence_code_measured,
                        .dyes = film_evidence_code_measured,
                        .curve = film_evidence_code_fitted,
                        .grain = film_evidence_code_fitted,
                        .inhibition = film_evidence_code_chosen,
                        .optics = film_evidence_code_estimated,
                        .development = film_evidence_code_estimated,
                        .reciprocity = film_evidence_code_estimated
                    }};
PRESET
    Film_stock
        film_stock_three_strip
            SOURCE("Assumed after descriptions of the beam splitter camera. The red record lies behind the blue one, so it is the softest") =
                {.layers =
                        {{.sensitivity =
                                 {.shortest = 0.53F,
                                     .interval = 0.01F,
                                     .count = 24U,
                                     .values =
                                         {
                                             0.0F, 0.00012F, 0.000884F, 0.00509F, 0.0228F, 0.0796F, 0.216F, 0.458F, 0.755F, 0.969F, 0.986F, 0.882F, 0.707F, 0.506F, 0.325F, 0.186F, 0.0956F, 0.0439F, 0.0181F, 0.00665F, 0.00219F, 0.000644F, 0.00017F, 4.01e-5F
                                         }},
                             .curve = {.toe = -1.25F, .shoulder = 1.85F, .contrast = 0.65F, .toe_width = 0.25F, .shoulder_width = 0.3F},
                             .dyes = {1.0F, 0.0F, 0.0F},
                             .crystals = {{.mass = 0.346F, .share = 0.25F}, {.mass = 0.917F, .share = 0.5F}, {.mass = 2.17F, .share = 0.25F}},
                             .fog = 0.04F,
                             .depth = 8.0F,
                             .scatter = 13.0F,
                             .halation = 0.2F,
                             .completion = 0.551F,
                             .reciprocity = 0.3F},
                            {.sensitivity =
                                    {.shortest = 0.42F,
                                        .interval = 0.01F,
                                        .count = 23U,
                                        .values =
                                            {
                                                0.0F, 6.25e-5F, 0.000335F, 0.00153F, 0.00598F, 0.0198F, 0.0561F, 0.135F, 0.278F, 0.487F, 0.726F, 0.923F, 1.0F, 0.902F, 0.662F, 0.395F, 0.191F, 0.0756F, 0.0243F, 0.00633F, 0.00134F, 0.000232F, 3.26e-5F
                                            }},
                                .curve = {.toe = -1.25F, .shoulder = 1.85F, .contrast = 0.65F, .toe_width = 0.25F, .shoulder_width = 0.3F},
                                .dyes = {0.0F, 1.0F, 0.0F},
                                .crystals = {{.mass = 0.346F, .share = 0.25F}, {.mass = 0.917F, .share = 0.5F}, {.mass = 2.17F, .share = 0.25F}},
                                .fog = 0.04F,
                                .depth = 8.0F,
                                .scatter = 5.0F,
                                .halation = 0.25F,
                                .completion = 0.551F,
                                .reciprocity = 0.3F},
                            {.sensitivity =
                                    {.shortest = 0.38F,
                                        .interval = 0.01F,
                                        .count = 19U,
                                        .values =
                                            {0.0657F,
                                                0.135F,
                                                0.249F,
                                                0.411F,
                                                0.607F,
                                                0.801F,
                                                0.946F,
                                                1.0F,
                                                0.923F,
                                                0.726F,
                                                0.487F,
                                                0.278F,
                                                0.135F,
                                                0.0561F,
                                                0.0198F,
                                                0.00598F,
                                                0.00153F,
                                                0.000335F,
                                                6.25e-5F}},
                                .curve = {.toe = -1.25F, .shoulder = 1.85F, .contrast = 0.65F, .toe_width = 0.25F, .shoulder_width = 0.3F},
                                .dyes = {0.0F, 0.0F, 1.0F},
                                .crystals = {{.mass = 0.346F, .share = 0.25F}, {.mass = 0.917F, .share = 0.5F}, {.mass = 2.17F, .share = 0.25F}},
                                .fog = 0.04F,
                                .depth = 8.0F,
                                .scatter = 6.0F,
                                .halation = 0.05F,
                                .completion = 0.551F,
                                .reciprocity = 0.3F}},
                    .dyes = {film_spectrum_even, film_spectrum_even, film_spectrum_even},
                    .support = {.thickness = 130.0F, .index = 1.48F, .antihalation = 0.3F, .density = {.shortest = 0.3F, .interval = 0.6F, .count = 2U, .values = {0.12F, 0.12F}}},
                    .gelatin = {.size_spread = 0.4F, .cloud_density = 0.6F, .inhibitor_reach = 8.0F},
                    .development = film_development_d76,
                    .middle_exposure = 0.0F,
                    .balance = 5500.0F,
                    .image = film_image_code_exposed,
                    .separate = 1U,
                    .evidence = {
                        .sensitivity = film_evidence_code_estimated,
                        .dyes = film_evidence_code_chosen,
                        .curve = film_evidence_code_estimated,
                        .grain = film_evidence_code_estimated,
                        .inhibition = film_evidence_code_chosen,
                        .optics = film_evidence_code_estimated,
                        .development = film_evidence_code_estimated,
                        .reciprocity = film_evidence_code_estimated
                    }};
PRESET
    Film_stock film_stock_dye_transfer
        SOURCE("Assumed. Each matrix carries one record and its dye spreads in the gelatin of the blank, so the print adds no grain") =
            {.layers =
                    {{.sensitivity = film_spectrum_even,
                         .curve = {.toe = 0.0F, .shoulder = 1.25F, .contrast = 2.7F, .toe_width = 0.12F, .shoulder_width = 0.15F},
                         .dyes = {1.0F, 0.0F, 0.0F},
                         .crystals = {{.mass = 0.0F, .share = 0.25F}, {.mass = 0.0F, .share = 0.5F}, {.mass = 0.0F, .share = 0.25F}},
                         .depth = 8.0F,
                         .scatter = 12.0F},
                        {.sensitivity = film_spectrum_even,
                            .curve = {.toe = 0.0F, .shoulder = 1.25F, .contrast = 2.7F, .toe_width = 0.12F, .shoulder_width = 0.15F},
                            .dyes = {0.0F, 1.0F, 0.0F},
                            .crystals = {{.mass = 0.0F, .share = 0.25F}, {.mass = 0.0F, .share = 0.5F}, {.mass = 0.0F, .share = 0.25F}},
                            .depth = 6.0F,
                            .scatter = 12.0F},
                        {.sensitivity = film_spectrum_even,
                            .curve = {.toe = 0.0F, .shoulder = 1.25F, .contrast = 2.7F, .toe_width = 0.12F, .shoulder_width = 0.15F},
                            .dyes = {0.0F, 0.0F, 1.0F},
                            .crystals = {{.mass = 0.0F, .share = 0.25F}, {.mass = 0.0F, .share = 0.5F}, {.mass = 0.0F, .share = 0.25F}},
                            .depth = 4.0F,
                            .scatter = 12.0F}},
                .dyes = {film_spectrum_transfer_cyan, film_spectrum_transfer_magenta, film_spectrum_transfer_yellow},
                .support = {.thickness = 125.0F, .index = 1.48F, .antihalation = 1.0F, .density = {.shortest = 0.3F, .interval = 0.6F, .count = 2U, .values = {0.05F, 0.05F}}},
                .gelatin = {.size_spread = 0.0F, .cloud_density = 1.0F, .inhibitor_reach = 0.0F},
                .development = film_development_tray,
                .middle_image = 1.0F,
                .balance = 3200.0F,
                .image = film_image_code_exposed,
                .evidence = {
                    .sensitivity = film_evidence_code_chosen,
                    .dyes = film_evidence_code_estimated,
                    .curve = film_evidence_code_estimated,
                    .grain = film_evidence_code_chosen,
                    .inhibition = film_evidence_code_chosen,
                    .optics = film_evidence_code_estimated,
                    .development = film_evidence_code_chosen,
                    .reciprocity = film_evidence_code_chosen
                }};
PRESET
    Film_stock
        film_stock_instant
            SOURCE("Assumed. Dyes that no exposed silver holds travel to the surface, over a white pigment that stands in for paper") =
                {.layers =
                        {{.sensitivity =
                                 {.shortest = 0.5F,
                                     .interval = 0.01F,
                                     .count = 27U,
                                     .values =
                                         {
                                             0.0F, 4.01e-5F, 0.00017F, 0.000644F, 0.00219F, 0.00665F, 0.0181F, 0.0439F, 0.0956F, 0.186F, 0.325F, 0.506F, 0.707F, 0.882F, 0.986F, 0.98F, 0.835F, 0.607F, 0.375F, 0.198F, 0.0889F, 0.034F, 0.0111F, 0.00309F, 0.000732F, 0.000148F, 2.54e-5F
                                         }},
                             .curve = {.toe = -2.55F, .shoulder = -1.15F, .contrast = 0.72F, .toe_width = 0.2F, .shoulder_width = 0.28F},
                             .dyes = {1.0F, 0.0F, 0.0F},
                             .inhibition = {0.03F, 0.03F, 0.03F, 0.0F},
                             .crystals = {{.mass = 3.0F, .share = 0.25F}, {.mass = 1.0F, .share = 0.5F}, {.mass = 0.3F, .share = 0.25F}},
                             .fog = 0.02F,
                             .depth = 30.0F,
                             .scatter = 18.0F,
                             .halation = 0.02F,
                             .completion = 1.2F,
                             .reciprocity = 0.25F},
                            {.sensitivity =
                                    {.shortest = 0.41F,
                                        .interval = 0.01F,
                                        .count = 25U,
                                        .values =
                                            {
                                                0.0F, 8.36e-5F, 0.000335F, 0.0012F, 0.00387F, 0.0111F, 0.0286F, 0.0657F, 0.135F, 0.249F, 0.411F, 0.607F, 0.801F, 0.946F, 1.0F, 0.902F, 0.662F, 0.395F, 0.191F, 0.0756F, 0.0243F, 0.00633F, 0.00134F, 0.000232F, 3.26e-5F
                                            }},
                                .curve = {.toe = -2.55F, .shoulder = -1.15F, .contrast = 0.72F, .toe_width = 0.2F, .shoulder_width = 0.28F},
                                .dyes = {0.0F, 1.0F, 0.0F},
                                .inhibition = {0.03F, 0.03F, 0.03F, 0.0F},
                                .crystals = {{.mass = 3.0F, .share = 0.25F}, {.mass = 1.0F, .share = 0.5F}, {.mass = 0.3F, .share = 0.25F}},
                                .fog = 0.02F,
                                .depth = 20.0F,
                                .scatter = 16.0F,
                                .halation = 0.02F,
                                .completion = 1.2F,
                                .reciprocity = 0.25F},
                            {.sensitivity =
                                    {.shortest = 0.38F,
                                        .interval = 0.01F,
                                        .count = 21U,
                                        .values =
                                            {
                                                0.178F, 0.291F, 0.438F, 0.607F, 0.775F, 0.912F, 0.99F, 0.986F, 0.882F, 0.707F, 0.506F, 0.325F, 0.186F, 0.0956F, 0.0439F, 0.0181F, 0.00665F, 0.00219F, 0.000644F, 0.00017F, 4.01e-5F
                                            }},
                                .curve = {.toe = -2.55F, .shoulder = -1.15F, .contrast = 0.72F, .toe_width = 0.2F, .shoulder_width = 0.28F},
                                .dyes = {0.0F, 0.0F, 1.0F},
                                .inhibition = {0.03F, 0.03F, 0.03F, 0.0F},
                                .crystals = {{.mass = 4.0F, .share = 0.25F}, {.mass = 1.4F, .share = 0.5F}, {.mass = 0.4F, .share = 0.25F}},
                                .fog = 0.02F,
                                .depth = 10.0F,
                                .scatter = 14.0F,
                                .halation = 0.02F,
                                .completion = 1.2F,
                                .reciprocity = 0.25F}},
                    .dyes = {film_spectrum_instant_cyan, film_spectrum_instant_magenta, film_spectrum_instant_yellow},
                    .support =
                        {.thickness = 100.0F,
                            .index = 1.5F,
                            .reflectance = 0.78F,
                            .antihalation = 1.0F,
                            .density =
                                {.shortest = 0.38F,
                                    .interval = 0.01F,
                                    .count = 41U,
                                    .values =
                                        {0.09F,
                                            0.08F,
                                            0.07F,
                                            0.05F,
                                            0.05F,
                                            0.05F,
                                            0.05F,
                                            0.05F,
                                            0.05F,
                                            0.05F,
                                            0.05F,
                                            0.05F,
                                            0.05F,
                                            0.05F,
                                            0.05F,
                                            0.05F,
                                            0.05F,
                                            0.05F,
                                            0.05F,
                                            0.05F,
                                            0.05F,
                                            0.05F,
                                            0.05F,
                                            0.05F,
                                            0.05F,
                                            0.05F,
                                            0.05F,
                                            0.05F,
                                            0.05F,
                                            0.05F,
                                            0.05F,
                                            0.05F,
                                            0.05F,
                                            0.05F,
                                            0.05F,
                                            0.05F,
                                            0.05F,
                                            0.05F,
                                            0.05F,
                                            0.05F,
                                            0.05F}}},
                    .gelatin = {.size_spread = 0.5F, .cloud_density = 0.02F, .inhibitor_reach = 12.0F},
                    .development = {.seconds = 180.0F, .temperature = 294.15F, .activation = 6000.0F, .still = 1.0F, .push_step = 0.3F, .speed_gain = 0.1F},
                    .middle_exposure = -1.78F,
                    .balance = 5500.0F,
                    .image = film_image_code_unexposed,
                    .evidence = {
                        .sensitivity = film_evidence_code_estimated,
                        .dyes = film_evidence_code_estimated,
                        .curve = film_evidence_code_estimated,
                        .grain = film_evidence_code_estimated,
                        .inhibition = film_evidence_code_estimated,
                        .optics = film_evidence_code_estimated,
                        .development = film_evidence_code_estimated,
                        .reciprocity = film_evidence_code_estimated
                    }};
PRESET
    Film_stock
        film_stock_color_paper
            SOURCE("Kodak E-4070 for Endura Premier, charts read by eye. Reflection density turned into dye by the light that crosses the image twice. Crystals, scatter and depths assumed") =
                {.layers =
                        {{.sensitivity =
                                 {.shortest = 0.52F,
                                     .interval = 0.01F,
                                     .count = 24U,
                                     .values =
                                         {0.0F,
                                             0.024F,
                                             0.025F,
                                             0.0263F,
                                             0.0294F,
                                             0.0343F,
                                             0.0417F,
                                             0.0505F,
                                             0.0631F,
                                             0.0864F,
                                             0.135F,
                                             0.219F,
                                             0.251F,
                                             0.258F,
                                             0.299F,
                                             0.477F,
                                             0.776F,
                                             0.981F,
                                             0.871F,
                                             0.424F,
                                             0.158F,
                                             0.0547F,
                                             0.0209F,
                                             0.00307F}},
                             .curve = {.toe = -1.28F, .shoulder = -1.18F, .contrast = 11.3F, .toe_width = 0.127F, .shoulder_width = 0.141F},
                             .dyes = {1.0F, 0.0F, 0.0F},
                             .crystals = {{.mass = 0.02F, .share = 0.25F}, {.mass = 0.02F, .share = 0.5F}, {.mass = 0.02F, .share = 0.25F}},
                             .depth = 5.0F,
                             .scatter = 10.0F,
                             .halation = 0.03F,
                             .completion = 1.08F,
                             .reciprocity = 0.1F},
                            {.sensitivity =
                                    {.shortest = 0.41F,
                                        .interval = 0.01F,
                                        .count = 20U,
                                        .values =
                                            {0.0F,
                                                0.00891F,
                                                0.0118F,
                                                0.0158F,
                                                0.0221F,
                                                0.0316F,
                                                0.0465F,
                                                0.0708F,
                                                0.128F,
                                                0.186F,
                                                0.186F,
                                                0.186F,
                                                0.265F,
                                                0.529F,
                                                1.0F,
                                                0.123F,
                                                0.00891F,
                                                0.00265F,
                                                0.000579F,
                                                7.08e-5F}},
                                .curve = {.toe = -1.28F, .shoulder = -1.18F, .contrast = 8.92F, .toe_width = 0.11F, .shoulder_width = 0.114F},
                                .dyes = {0.0F, 1.0F, 0.0F},
                                .crystals = {{.mass = 0.02F, .share = 0.25F}, {.mass = 0.02F, .share = 0.5F}, {.mass = 0.02F, .share = 0.25F}},
                                .depth = 9.0F,
                                .scatter = 10.0F,
                                .halation = 0.03F,
                                .completion = 1.08F,
                                .reciprocity = 0.1F},
                            {.sensitivity =
                                    {.shortest = 0.38F,
                                        .interval = 0.01F,
                                        .count = 15U,
                                        .values = {0.0257F, 0.0592F, 0.0977F, 0.0867F, 0.0981F, 0.145F, 0.194F, 0.282F, 0.513F, 0.94F, 0.457F, 0.0575F, 0.00457F, 0.000646F, 4.05e-5F}},
                                .curve = {.toe = -1.3F, .shoulder = -1.17F, .contrast = 6.35F, .toe_width = 0.107F, .shoulder_width = 0.106F},
                                .dyes = {0.0F, 0.0F, 1.0F},
                                .crystals = {{.mass = 0.02F, .share = 0.25F}, {.mass = 0.02F, .share = 0.5F}, {.mass = 0.02F, .share = 0.25F}},
                                .depth = 13.0F,
                                .scatter = 10.0F,
                                .halation = 0.03F,
                                .completion = 1.08F,
                                .reciprocity = 0.1F}},
                    .dyes = {film_spectrum_paper_cyan, film_spectrum_paper_magenta, film_spectrum_paper_yellow},
                    .support = {.thickness = 230.0F, .index = 1.5F, .reflectance = 0.89F, .antihalation = 1.0F, .density = film_spectrum_clear},
                    .gelatin = {.size_spread = 0.4F, .cloud_density = 0.4F, .inhibitor_reach = 4.0F},
                    .development = film_development_ra4,
                    .middle_image = 0.35F,
                    .balance = 3000.0F,
                    .image = film_image_code_exposed,
                    .evidence = {
                        .sensitivity = film_evidence_code_measured,
                        .dyes = film_evidence_code_measured,
                        .curve = film_evidence_code_fitted,
                        .grain = film_evidence_code_estimated,
                        .inhibition = film_evidence_code_chosen,
                        .optics = film_evidence_code_estimated,
                        .development = film_evidence_code_estimated,
                        .reciprocity = film_evidence_code_estimated
                    }};
PRESET
    Film_stock
        film_stock_silver_paper
            SOURCE("Assumed, a bromide paper of grade 2 whose range of exposure is 1.1") =
                {.layers =
                        {
                            {.sensitivity =
                                    {.shortest = 0.38F,
                                        .interval = 0.01F,
                                        .count = 26U,
                                        .values =
                                            {
                                                0.726F, 0.835F, 0.923F, 0.98F, 1.0F, 0.978F, 0.912F, 0.815F, 0.707F, 0.607F, 0.536F, 0.504F, 0.509F, 0.536F, 0.558F, 0.55F, 0.47F, 0.319F, 0.17F, 0.0715F, 0.0238F, 0.00635F, 0.00143F, 0.000302F, 7.14e-5F, 2.05e-5F
                                            }},
                                .curve = {.toe = 0.0F, .shoulder = 0.62F, .contrast = 1.62F, .toe_width = 0.12F, .shoulder_width = 0.13F},
                                .dyes = {1.0F, 0.0F, 0.0F},
                                .crystals = {{.mass = 0.03F, .share = 0.25F}, {.mass = 0.03F, .share = 0.5F}, {.mass = 0.03F, .share = 0.25F}},
                                .depth = 8.0F,
                                .scatter = 9.0F,
                                .halation = 0.03F,
                                .completion = 1.0F,
                                .reciprocity = 0.3F}
                        },
                    .dyes = {film_spectrum_even},
                    .support = {.thickness = 230.0F, .index = 1.5F, .reflectance = 0.88F, .antihalation = 1.0F, .density = film_spectrum_clear},
                    .gelatin = {.size_spread = 0.4F, .cloud_density = 0.6F, .inhibitor_reach = 6.0F},
                    .development = film_development_tray,
                    .middle_image = 0.35F,
                    .balance = 3000.0F,
                    .image = film_image_code_exposed,
                    .evidence = {
                        .sensitivity = film_evidence_code_estimated,
                        .dyes = film_evidence_code_chosen,
                        .curve = film_evidence_code_estimated,
                        .grain = film_evidence_code_estimated,
                        .inhibition = film_evidence_code_chosen,
                        .optics = film_evidence_code_estimated,
                        .development = film_evidence_code_estimated,
                        .reciprocity = film_evidence_code_estimated
                    }};
PRESET
    Film_stock film_stock_scanner SOURCE("Chosen. The layers are the channels of a sensor under three diodes and the image is the inverted file, so it adds no crystals, halo or spread") =
        {.layers =
                {{.sensitivity = {.shortest = 0.57F, .interval = 0.01F, .count = 12U, .values = {0.0F, 0.00017F, 0.00387F, 0.0439F, 0.249F, 0.707F, 1.0F, 0.707F, 0.249F, 0.0439F, 0.00387F, 0.00017F}},
                     .curve = {.toe = 0.0F, .shoulder = 1.75F, .contrast = 1.75F, .toe_width = 0.3F, .shoulder_width = 0.2F},
                     .dyes = {1.0F, 0.0F, 0.0F},
                     .crystals = {{.mass = 0.0F, .share = 0.25F}, {.mass = 0.0F, .share = 0.5F}, {.mass = 0.0F, .share = 0.25F}},
                     .depth = 1.0F},
                    {.sensitivity =
                            {
                                .shortest = 0.46F, .interval = 0.01F, .count = 15U, .values = {0.0F, 2.09e-5F, 0.000445F, 0.00571F, 0.0439F, 0.203F, 0.563F, 0.938F, 0.938F, 0.563F, 0.203F, 0.0439F, 0.00571F, 0.000445F, 2.09e-5F}
                            },
                        .curve = {.toe = 0.0F, .shoulder = 1.75F, .contrast = 1.75F, .toe_width = 0.3F, .shoulder_width = 0.2F},
                        .dyes = {0.0F, 1.0F, 0.0F},
                        .crystals = {{.mass = 0.0F, .share = 0.25F}, {.mass = 0.0F, .share = 0.5F}, {.mass = 0.0F, .share = 0.25F}},
                        .depth = 1.0F},
                    {.sensitivity =
                            {
                                .shortest = 0.39F, .interval = 0.01F, .count = 13U, .values = {0.0F, 2.74e-5F, 0.000884F, 0.0142F, 0.114F, 0.458F, 0.917F, 0.917F, 0.458F, 0.114F, 0.0142F, 0.000884F, 2.74e-5F}
                            },
                        .curve = {.toe = 0.0F, .shoulder = 1.75F, .contrast = 1.75F, .toe_width = 0.3F, .shoulder_width = 0.2F},
                        .dyes = {0.0F, 0.0F, 1.0F},
                        .crystals = {{.mass = 0.0F, .share = 0.25F}, {.mass = 0.0F, .share = 0.5F}, {.mass = 0.0F, .share = 0.25F}},
                        .depth = 1.0F}},
            .dyes = {film_spectrum_block_cyan, film_spectrum_block_magenta, film_spectrum_block_yellow},
            .support = {.thickness = 100.0F, .index = 1.5F, .antihalation = 1.0F, .density = film_spectrum_clear},
            .gelatin = {.size_spread = 0.0F, .cloud_density = 1.0F, .inhibitor_reach = 0.0F},
            .development = film_development_tray,
            .middle_image = 0.745F,
            .balance = 5500.0F,
            .image = film_image_code_exposed,
            .evidence = {
                .sensitivity = film_evidence_code_chosen,
                .dyes = film_evidence_code_chosen,
                .curve = film_evidence_code_chosen,
                .grain = film_evidence_code_chosen,
                .inhibition = film_evidence_code_chosen,
                .optics = film_evidence_code_chosen,
                .development = film_evidence_code_chosen,
                .reciprocity = film_evidence_code_chosen
            }};

// --- [OPERATIONS] ----------------------------------------------------------------------

#if defined(__METAL_VERSION__) || defined(__cplusplus)
#ifdef __METAL_VERSION__
static inline auto film_stock(const film_stock_code code, const constant Film_stock* const measured) -> const constant Film_stock* {
#else
static inline const Film_stock* _Nullable film_stock(const film_stock_code code, const Film_stock* _Nullable const measured) {
#endif
    switch (code) {
    case film_stock_code_vision3_500t:
        return &film_stock_vision3_500t;
    case film_stock_code_vision3_250d:
        return &film_stock_vision3_250d;
    case film_stock_code_ektachrome_100d:
        return &film_stock_ektachrome_100d;
    case film_stock_code_portra_400:
        return &film_stock_portra_400;
    case film_stock_code_ektar_100:
        return &film_stock_ektar_100;
    case film_stock_code_tri_x_400:
        return &film_stock_tri_x_400;
    case film_stock_code_none:
    case film_stock_code_vision_2383:
        return &film_stock_vision_2383;
    case film_stock_code_kodachrome_64:
        return &film_stock_kodachrome_64;
    case film_stock_code_three_strip:
        return &film_stock_three_strip;
    case film_stock_code_dye_transfer:
        return &film_stock_dye_transfer;
    case film_stock_code_color_infrared:
        return &film_stock_color_infrared;
    case film_stock_code_instant:
        return &film_stock_instant;
    case film_stock_code_color_paper:
        return &film_stock_color_paper;
    case film_stock_code_silver_paper:
        return &film_stock_silver_paper;
    case film_stock_code_scanner:
        return &film_stock_scanner;
    case film_stock_code_measured:
        return measured;
    }
}
#endif
