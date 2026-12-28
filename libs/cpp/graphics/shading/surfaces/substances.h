#pragma once

#include "graphics/shading/color/pigment.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/light/media.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct metal_measured_lobe {
    packed_float3 base MEANING("Diffuse part of the fit per steradian, linear Rec.709, pi times which is its reflectance");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Perceptual roughness of the core lobe");
    float haze PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of reflection in the wide lobe");
    float haze_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Place of the wide lobe between the core and full roughness");
} metal_measured_lobe;

typedef struct metal_measured_color {
    packed_float3 mean COLOR("Mean diffuse color of the samples, linear Rec.709");
    packed_float3 deviation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation between the samples, 0 where it is not known");
    uint32_t samples PARAMETER(parameter_unit_one, 1, 1000, "Samples measured");
#ifdef __METAL_VERSION__
    auto drawn(const float standard) const -> float3;
#endif
} metal_measured_color;

static_assert(sizeof(metal_measured_lobe) == 24U && alignof(metal_measured_lobe) == 4U);
static_assert(sizeof(metal_measured_color) == 28U && alignof(metal_measured_color) == 4U);

// --- [VALUES] --------------------------------------------------------------------------

// --- [PIGMENTS]

PRESET metal_pigment pigment_titanium_white SOURCE(
    "US 4908391 Table II, scattering of 0.12 rutile by volume. Color assumed. Index of Gettens and Stout, Painting Materials, 1942. Grain assumed at the 0.2 um that scatters most") = {
    .color = {0.9F, 0.9F, 0.88F}, .scattering = 1.48e+06F, .index = 2.71F, .grain = 0.2F, .packing = 0.12F
};
PRESET metal_pigment pigment_zinc_white SOURCE(
    "fligt/revigo-spectra, CC0, oil film of 100 um. Index of Gettens and Stout, Painting Materials, 1942. Grain fitted to the fall of scattering with wavelength") = {
    .color = {0.836F, 0.85F, 0.795F}, .scattering = 3.4e+05F, .index = 2.01F, .grain = 0.13F, .packing = 0.22F, .reflectance = {0.747F, 0.822F, 0.843F, 0.849F, 0.845F, 0.841F, 0.84F, 0.845F}
};
PRESET metal_pigment pigment_lead_white SOURCE(
    "fligt/revigo-spectra, CC0, oil film of 100 um, per meter of paint. Index of Gettens and Stout, Painting Materials, 1942. Grain fitted to the fall of scattering with wavelength") = {
    .color = {0.93F, 0.928F, 0.871F}, .scattering = 6.4e+04F, .index = 2.02F, .grain = 0.15F, .reflectance = {0.842F, 0.891F, 0.91F, 0.921F, 0.927F, 0.928F, 0.928F, 0.935F}
};
PRESET metal_pigment pigment_chalk SOURCE(
    "fligt/revigo-spectra, CC0, oil film of 100 um. Index of Gettens and Stout, Painting Materials, 1942. Grain fitted to the fall of scattering with wavelength") = {
    .color = {0.231F, 0.224F, 0.121F}, .scattering = 1.0e+03F, .index = 1.6F, .grain = 0.16F, .packing = 0.47F, .reflectance = {0.097F, 0.14F, 0.191F, 0.213F, 0.224F, 0.225F, 0.229F, 0.233F}
};
PRESET metal_pigment pigment_lime SOURCE("Assumed, no measurement found") = {.color = {0.87F, 0.86F, 0.82F}, .scattering = 9.0e+04F};
PRESET metal_pigment pigment_chrome_yellow SOURCE("fligt/revigo-spectra, CC0, oil film of 100 um, per meter of paint") = {
    .color = {0.674F, 0.206F, 0.0F}, .scattering = 2.3e+05F, .reflectance = {0.013F, 0.011F, 0.012F, 0.052F, 0.256F, 0.458F, 0.511F, 0.558F}
};
PRESET metal_pigment pigment_yellow_ochre SOURCE("Deborah 2022 Hyperspectral Pigments, Zenodo 5592485, CC BY 4.0, opaque film of Kremer 40040, French JCLES. Scattering assumed") = {
    .color = {0.445F, 0.174F, 0.064F}, .scattering = 2.0e+05F, .reflectance = {0.081F, 0.08F, 0.088F, 0.12F, 0.193F, 0.28F, 0.361F, 0.434F}
};
PRESET metal_pigment pigment_yellow_ochre_sahara SOURCE("Deborah 2022 Hyperspectral Pigments, Zenodo 5592485, CC BY 4.0, opaque film of Kremer 40130, French Sahara. Scattering assumed") = {
    .color = {0.158F, 0.1F, 0.065F}, .scattering = 2.0e+05F, .reflectance = {0.072F, 0.069F, 0.069F, 0.084F, 0.108F, 0.125F, 0.136F, 0.154F}
};
PRESET metal_pigment pigment_iron_oxide_yellow SOURCE("Deborah 2022 Hyperspectral Pigments, Zenodo 5592485, CC BY 4.0, opaque film of Kremer 48000, iron oxide 920. Scattering assumed") = {
    .color = {0.459F, 0.229F, 0.067F}, .scattering = 2.0e+05F, .reflectance = {0.085F, 0.09F, 0.099F, 0.145F, 0.262F, 0.354F, 0.374F, 0.398F}
};
PRESET metal_pigment pigment_iron_oxide_orange SOURCE("Deborah 2022 Hyperspectral Pigments, Zenodo 5592485, CC BY 4.0, opaque film of Kremer 48060, iron oxide 960. Scattering assumed") = {
    .color = {0.34F, 0.119F, 0.065F}, .scattering = 2.0e+05F, .reflectance = {0.079F, 0.073F, 0.076F, 0.092F, 0.126F, 0.197F, 0.281F, 0.342F}
};
PRESET metal_pigment pigment_iron_oxide_red SOURCE("Deborah 2022 Hyperspectral Pigments, Zenodo 5592485, CC BY 4.0, opaque film of Kremer 48100, iron oxide 110 M. Scattering assumed") = {
    .color = {0.233F, 0.064F, 0.055F}, .scattering = 2.0e+05F, .reflectance = {0.066F, 0.056F, 0.054F, 0.055F, 0.066F, 0.111F, 0.189F, 0.257F}
};
PRESET metal_pigment pigment_cadmium_orange SOURCE("Deborah 2022 Hyperspectral Pigments, Zenodo 5592485, CC BY 4.0, opaque film of Kremer 21100, no. 1. Scattering assumed") = {
    .color = {0.698F, 0.07F, 0.044F}, .scattering = 2.0e+05F, .reflectance = {0.075F, 0.051F, 0.049F, 0.05F, 0.068F, 0.23F, 0.573F, 0.76F}
};
PRESET metal_pigment pigment_red_lead SOURCE(
    "fligt/revigo-spectra, CC0, oil film of 100 um, per meter of paint. Index of Gettens and Stout, Painting Materials, 1942. Grain assumed within the 1 to 50 um of webexhibits.org/pigments") = {
    .color = {0.712F, 0.041F, 0.0F}, .scattering = 2.2e+04F, .index = 2.42F, .grain = 7.0F, .reflectance = {0.011F, 0.01F, 0.01F, 0.01F, 0.033F, 0.226F, 0.604F, 0.717F}
};
PRESET metal_pigment pigment_vermilion SOURCE(
    "fligt/revigo-spectra, CC0, oil film of 100 um, per meter of paint. Index of Gettens and Stout, Painting Materials, 1942. Grain assumed within the 1 to 30 um of webexhibits.org/pigments") = {
    .color = {0.338F, 0.018F, 0.016F}, .scattering = 5.5e+04F, .index = 2.99F, .grain = 5.0F, .reflectance = {0.022F, 0.022F, 0.02F, 0.022F, 0.026F, 0.067F, 0.238F, 0.475F}
};
PRESET metal_pigment pigment_raw_umber SOURCE("Deborah 2022 Hyperspectral Pigments, Zenodo 5592485, CC BY 4.0, opaque film of Kremer 40610, Cyprus raw. Scattering assumed") = {
    .color = {0.115F, 0.06F, 0.049F}, .scattering = 1.0e+05F, .reflectance = {0.061F, 0.047F, 0.048F, 0.053F, 0.065F, 0.076F, 0.093F, 0.13F}
};
PRESET metal_pigment pigment_burnt_umber SOURCE("Deborah 2022 Hyperspectral Pigments, Zenodo 5592485, CC BY 4.0, opaque film of Kremer 40720, Cyprus dark. Scattering assumed") = {
    .color = {0.063F, 0.046F, 0.047F}, .scattering = 1.0e+05F, .reflectance = {0.052F, 0.046F, 0.046F, 0.048F, 0.045F, 0.05F, 0.057F, 0.07F}
};
PRESET metal_pigment pigment_chrome_oxide_green SOURCE("Deborah 2022 Hyperspectral Pigments, Zenodo 5592485, CC BY 4.0, opaque film of Kremer 44204, DD. Scattering assumed") = {
    .color = {0.139F, 0.151F, 0.089F}, .scattering = 2.0e+05F, .reflectance = {0.131F, 0.074F, 0.096F, 0.157F, 0.184F, 0.103F, 0.105F, 0.234F}
};
PRESET metal_pigment pigment_viridian SOURCE(
    "fligt/revigo-spectra, CC0, oil film of 100 um, per meter of paint. Mean of the three indices and grain assumed within the 1 to 10 um of webexhibits.org/pigments") = {
    .color = {0.0F, 0.029F, 0.021F}, .scattering = 9.7e+03F, .index = 1.79F, .grain = 3.0F, .reflectance = {0.016F, 0.02F, 0.037F, 0.047F, 0.019F, 0.008F, 0.007F, 0.009F}
};
PRESET metal_pigment pigment_phthalo_green SOURCE("Deborah 2022 Hyperspectral Pigments, Zenodo 5592485, CC BY 4.0, opaque film of Kremer 23000, dark bluish. Scattering assumed") = {
    .color = {0.026F, 0.044F, 0.052F}, .scattering = 3.0e+04F, .reflectance = {0.047F, 0.049F, 0.069F, 0.059F, 0.034F, 0.03F, 0.033F, 0.046F}
};
PRESET metal_pigment pigment_phthalo_blue SOURCE("Deborah 2022 Hyperspectral Pigments, Zenodo 5592485, CC BY 4.0, opaque film of Kremer 23050. Scattering assumed") = {
    .color = {0.048F, 0.046F, 0.102F}, .scattering = 3.0e+04F, .reflectance = {0.079F, 0.107F, 0.089F, 0.051F, 0.041F, 0.045F, 0.049F, 0.059F}
};
PRESET metal_pigment pigment_cobalt_turquoise SOURCE("Deborah 2022 Hyperspectral Pigments, Zenodo 5592485, CC BY 4.0, opaque film of Kremer 45750, light. Scattering assumed as cobalt blue") = {
    .color = {0.0F, 0.258F, 0.38F}, .scattering = 8.5e+04F, .reflectance = {0.211F, 0.425F, 0.461F, 0.365F, 0.202F, 0.079F, 0.076F, 0.186F}
};
PRESET metal_pigment pigment_cobalt_blue SOURCE("fligt/revigo-spectra, CC0, oil film of 100 um") = {
    .color = {0.0F, 0.023F, 0.171F}, .scattering = 8.7e+04F, .packing = 0.18F, .reflectance = {0.144F, 0.168F, 0.124F, 0.046F, 0.008F, 0.005F, 0.006F, 0.016F}
};
PRESET metal_pigment pigment_ultramarine SOURCE("fligt/revigo-spectra, CC0, oil film of 100 um, scattering above 0.5 um taken as below it. Index of Gettens and Stout, Painting Materials, 1942. Grain "
                                                "assumed within the 1 to 50 um of webexhibits.org/pigments") = {
    .color = {0.003F, 0.0F, 0.07F}, .scattering = 1.0e+04F, .index = 1.5F, .grain = 2.0F, .packing = 0.36F, .reflectance = {0.063F, 0.073F, 0.017F, 0.006F, 0.003F, 0.002F, 0.002F, 0.003F}
};
PRESET metal_pigment pigment_ivory_black SOURCE(
    "Deborah 2022 Hyperspectral Pigments, Zenodo 5592485, CC BY 4.0, opaque film of Kremer 12000, genuine. Scattering from its ratio and the absorption of bone black in fligt/revigo-spectra, CC0, "
    "oil film of 100 um") = {.color = {0.05F, 0.044F, 0.052F}, .scattering = 3.1e+05F, .reflectance = {0.057F, 0.048F, 0.046F, 0.045F, 0.044F, 0.044F, 0.048F, 0.054F}};
PRESET metal_pigment pigment_grape_black SOURCE("Deborah 2022 Hyperspectral Pigments, Zenodo 5592485, CC BY 4.0, opaque film of Kremer 12015. Scattering assumed as ivory black") = {
    .color = {0.045F, 0.05F, 0.052F}, .scattering = 3.1e+05F, .reflectance = {0.056F, 0.05F, 0.05F, 0.05F, 0.05F, 0.049F, 0.044F, 0.047F}
};
PRESET metal_pigment pigment_aniline_black SOURCE("Deborah 2022 Hyperspectral Pigments, Zenodo 5592485, CC BY 4.0, opaque film of Kremer 24100. Scattering assumed as ivory black") = {
    .color = {0.039F, 0.036F, 0.047F}, .scattering = 3.1e+05F, .reflectance = {0.057F, 0.041F, 0.038F, 0.037F, 0.037F, 0.037F, 0.037F, 0.04F}
};

#if __STDC_HOSTED__ || defined(__METAL_VERSION__)

// --- [CONDUCTORS]

PRESET metal_conductor conductor_aluminium SOURCE("refractiveindex.info main/Al/nk/McPeak") = {
    .index =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {0.33596F, 0.38521F, 0.441F, 0.50123F, 0.56801F, 0.64031F, 0.72079F, 0.80835F, 0.90857F, 1.0161F, 1.1363F, 1.2753F, 1.426F, 1.5963F, 1.7864F, 2.0053F}},
    .extinction =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {4.0026F, 4.2813F, 4.5591F, 4.8328F, 5.1059F, 5.3748F, 5.6418F, 5.9053F, 6.1652F, 6.4174F, 6.6631F, 6.8984F, 7.1163F, 7.3114F, 7.4754F, 7.5852F}},
    .reflectance = {0.90618F, 0.91624F, 0.92258F},
    .edge = {0.88761F, 0.91841F, 0.9473F}
};
PRESET metal_conductor conductor_silver SOURCE("refractiveindex.info main/Ag/nk/McPeak") = {
    .index =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {0.050752F, 0.045063F, 0.041993F, 0.040945F, 0.040781F, 0.041464F, 0.042204F, 0.04411F, 0.04682F, 0.04819F, 0.051102F, 0.052151F, 0.054219F, 0.055643F, 0.057733F, 0.05958F}},
    .extinction =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {1.8587F, 2.1831F, 2.4653F, 2.7267F, 2.9722F, 3.2054F, 3.4332F, 3.6536F, 3.8707F, 4.0843F, 4.2931F, 4.5018F, 4.7059F, 4.9098F, 5.1132F, 5.3156F}},
    .reflectance = {0.98989F, 0.9876F, 0.97912F},
    .edge = {0.99376F, 0.99561F, 0.99891F}
};
PRESET metal_conductor conductor_gold SOURCE("refractiveindex.info main/Au/nk/McPeak") = {
    .index =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {1.6781F, 1.6604F, 1.6123F, 1.5096F, 1.2529F, 0.7494F, 0.43804F, 0.30335F, 0.22894F, 0.18039F, 0.14637F, 0.12148F, 0.10574F, 0.09804F, 0.096904F, 0.09874F}},
    .extinction =
        {.shortest = 0.38F, .interval = 0.025F, .values = {1.9484F, 1.9749F, 1.9595F, 1.8925F, 1.7821F, 1.8882F, 2.295F, 2.6689F, 2.9995F, 3.3F, 3.5776F, 3.8444F, 4.1027F, 4.3547F, 4.5958F, 4.8272F}},
    .reflectance = {1.0533F, 0.78328F, 0.34247F},
    .edge = {0.97209F, 1.0046F, 0.96568F}
};
PRESET metal_conductor conductor_copper SOURCE("refractiveindex.info main/Cu/nk/McPeak") = {
    .index =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {1.1658F, 1.1081F, 1.0672F, 1.0459F, 1.0404F, 1.0235F, 0.95753F, 0.72926F, 0.30805F, 0.13959F, 0.11007F, 0.10314F, 0.10122F, 0.1014F, 0.10085F, 0.10155F}},
    .extinction =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {2.0463F, 2.1675F, 2.3068F, 2.4393F, 2.5496F, 2.6069F, 2.6036F, 2.5648F, 2.7745F, 3.2047F, 3.5466F, 3.8281F, 4.0823F, 4.3185F, 4.5415F, 4.7629F}},
    .reflectance = {1.0463F, 0.68765F, 0.56172F},
    .edge = {0.9994F, 0.9634F, 0.95971F}
};
PRESET metal_conductor conductor_iron SOURCE("refractiveindex.info main/Fe/nk/Johnson") = {
    .index =
        {.shortest = 0.38F, .interval = 0.025F, .values = {2.1123F, 2.2953F, 2.4736F, 2.6081F, 2.6956F, 2.7805F, 2.8979F, 2.9496F, 2.941F, 2.8949F, 2.8891F, 2.919F, 2.893F, 2.86F, 2.8629F, 2.8697F}},
    .extinction =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {2.4948F, 2.6167F, 2.7068F, 2.7806F, 2.8434F, 2.8929F, 2.9166F, 2.9377F, 2.9864F, 3.0311F, 3.066F, 3.0943F, 3.1397F, 3.1919F, 3.236F, 3.2783F}},
    .reflectance = {0.52969F, 0.51316F, 0.49435F},
    .edge = {0.76502F, 0.76718F, 0.8014F}
};
PRESET metal_conductor conductor_austenitic_steel SOURCE("refractiveindex.info other/alloys/stainless steel/nk/Karlsson-austenitic") = {
    .index =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {1.4786F, 1.5371F, 1.6058F, 1.6971F, 1.7921F, 1.8814F, 1.9709F, 2.0622F, 2.1557F, 2.2521F, 2.3537F, 2.4618F, 2.5731F, 2.6836F, 2.7912F, 2.8944F}},
    .extinction =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {2.6681F, 2.8249F, 2.9903F, 3.1485F, 3.2933F, 3.4276F, 3.5615F, 3.7013F, 3.8451F, 3.9837F, 4.0943F, 4.2039F, 4.3155F, 4.4308F, 4.5469F, 4.6294F}},
    .reflectance = {0.66946F, 0.63889F, 0.59847F},
    .edge = {0.78856F, 0.82332F, 0.87015F}
};
PRESET metal_conductor conductor_ferritic_steel SOURCE("refractiveindex.info other/alloys/stainless steel/nk/Karlsson-ferritic") = {
    .index =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {1.2344F, 1.3249F, 1.4132F, 1.515F, 1.6307F, 1.7459F, 1.8406F, 1.9201F, 1.9969F, 2.0711F, 2.1416F, 2.2074F, 2.2679F, 2.323F, 2.373F, 2.4183F}},
    .extinction =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {2.4214F, 2.5599F, 2.68F, 2.7937F, 2.9055F, 3.0127F, 3.1075F, 3.1855F, 3.2617F, 3.3406F, 3.4195F, 3.4967F, 3.5707F, 3.6412F, 3.7089F, 3.7747F}},
    .reflectance = {0.60451F, 0.58667F, 0.56801F},
    .edge = {0.81376F, 0.84663F, 0.90262F}
};
PRESET metal_conductor conductor_brass_70_30 SOURCE("refractiveindex.info other/alloys/Cu-Zn/nk/Querry-Cu70Zn30") = {
    .index =
        {.shortest = 0.38F, .interval = 0.025F, .values = {1.487F, 1.4269F, 1.278F, 1.0438F, 0.816F, 0.66114F, 0.573F, 0.51594F, 0.468F, 0.451F, 0.445F, 0.4445F, 0.444F, 0.44692F, 0.452F, 0.4575F}},
    .extinction =
        {.shortest = 0.38F, .interval = 0.025F, .values = {1.818F, 1.7995F, 1.784F, 1.8532F, 2.046F, 2.3039F, 2.568F, 2.8124F, 3.059F, 3.2993F, 3.522F, 3.7367F, 3.943F, 4.1461F, 4.346F, 4.5399F}},
    .reflectance = {0.90993F, 0.7783F, 0.4228F},
    .edge = {0.95196F, 0.97872F, 1.021F}
};
PRESET metal_conductor conductor_brass_85_15 SOURCE("refractiveindex.info other/alloys/Cu-Zn/nk/Querry-Cu85Zn15") = {
    .index =
        {.shortest = 0.38F, .interval = 0.025F, .values = {1.237F, 1.1064F, 0.999F, 0.91206F, 0.824F, 0.71244F, 0.583F, 0.48332F, 0.422F, 0.40224F, 0.393F, 0.389F, 0.386F, 0.386F, 0.386F, 0.386F}},
    .extinction =
        {.shortest = 0.38F, .interval = 0.025F, .values = {1.44F, 1.5126F, 1.63F, 1.7536F, 1.873F, 1.9976F, 2.167F, 2.3816F, 2.614F, 2.8338F, 3.034F, 3.2242F, 3.407F, 3.5851F, 3.759F, 3.9284F}},
    .reflectance = {0.91272F, 0.71409F, 0.41982F},
    .edge = {0.96578F, 1.0033F, 1.0562F}
};
PRESET metal_conductor conductor_brass_90_10 SOURCE("refractiveindex.info other/alloys/Cu-Zn/nk/Querry-Cu90Zn10") = {
    .index =
        {.shortest = 0.38F, .interval = 0.025F, .values = {1.156F, 1.0848F, 1.024F, 0.9695F, 0.912F, 0.82344F, 0.667F, 0.48638F, 0.377F, 0.34224F, 0.327F, 0.3185F, 0.311F, 0.30546F, 0.302F, 0.297F}},
    .extinction =
        {.shortest = 0.38F, .interval = 0.025F, .values = {1.587F, 1.7191F, 1.847F, 1.9678F, 2.073F, 2.1561F, 2.262F, 2.4639F, 2.739F, 2.9987F, 3.226F, 3.4373F, 3.638F, 3.8337F, 4.022F, 4.2079F}},
    .reflectance = {0.96263F, 0.71333F, 0.46404F},
    .edge = {0.97059F, 0.99368F, 1.0193F}
};
PRESET metal_conductor conductor_gold_silver_50_50 SOURCE("refractiveindex.info other/alloys/Au-Ag/nk/Rioux-Au50Ag50") = {
    .index =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {1.2304F, 1.0229F, 0.74236F, 0.52725F, 0.4149F, 0.35619F, 0.32401F, 0.30665F, 0.29846F, 0.2964F, 0.29868F, 0.30422F, 0.31228F, 0.32238F, 0.33419F, 0.34746F}},
    .extinction =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {1.5814F, 1.6157F, 1.7613F, 2.0467F, 2.3537F, 2.6407F, 2.9079F, 3.1599F, 3.4005F, 3.6321F, 3.8568F, 4.0759F, 4.2904F, 4.5011F, 4.7086F, 4.9133F}},
    .reflectance = {0.9305F, 0.89734F, 0.62279F},
    .edge = {0.96756F, 0.97653F, 1.0322F}
};
PRESET metal_conductor conductor_gold_silver_80_20 SOURCE("refractiveindex.info other/alloys/Au-Ag/nk/Rioux-Au80Ag20") = {
    .index =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {1.4914F, 1.3757F, 1.2435F, 1.0418F, 0.75425F, 0.52201F, 0.39406F, 0.32895F, 0.29442F, 0.2758F, 0.26642F, 0.26292F, 0.26344F, 0.26689F, 0.27256F, 0.28F}},
    .extinction =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {1.7599F, 1.7864F, 1.8221F, 1.8575F, 2.0028F, 2.2887F, 2.6092F, 2.9108F, 3.1892F, 3.4495F, 3.6965F, 3.9333F, 4.1624F, 4.3853F, 4.6032F, 4.817F}},
    .reflectance = {0.96554F, 0.84836F, 0.42468F},
    .edge = {0.96658F, 0.98612F, 1.0222F}
};
PRESET metal_conductor conductor_permalloy SOURCE("refractiveindex.info other/alloys/Ni-Fe/nk/Tikuisis_bare150nm") = {
    .index =
        {.shortest = 0.38F, .interval = 0.025F, .values = {1.7328F, 1.787F, 1.8492F, 1.9173F, 1.9896F, 2.0645F, 2.1409F, 2.2179F, 2.295F, 2.3716F, 2.4475F, 2.5225F, 2.5963F, 2.6688F, 2.74F, 2.8099F}},
    .extinction =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {2.7232F, 2.8716F, 3.0191F, 3.1629F, 3.3019F, 3.4356F, 3.5641F, 3.6877F, 3.8066F, 3.9213F, 4.032F, 4.1391F, 4.2428F, 4.3436F, 4.4416F, 4.5372F}},
    .reflectance = {0.65662F, 0.62587F, 0.57877F},
    .edge = {0.78333F, 0.81105F, 0.84924F}
};
PRESET metal_conductor conductor_nickel SOURCE("refractiveindex.info main/Ni/nk/Johnson") = {
    .index =
        {.shortest = 0.38F, .interval = 0.025F, .values = {1.7197F, 1.71F, 1.7093F, 1.7376F, 1.7962F, 1.8306F, 1.8705F, 1.9292F, 1.958F, 1.9846F, 1.99F, 1.99F, 2.0139F, 2.0614F, 2.094F, 2.1284F}},
    .extinction =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {2.4741F, 2.6281F, 2.8131F, 2.9775F, 3.1483F, 3.3105F, 3.4822F, 3.6463F, 3.7881F, 3.9453F, 4.0966F, 4.2379F, 4.3757F, 4.5048F, 4.6203F, 4.726F}},
    .reflectance = {0.69701F, 0.64048F, 0.56337F},
    .edge = {0.81499F, 0.83406F, 0.87084F}
};
PRESET metal_conductor conductor_chromium SOURCE("refractiveindex.info main/Cr/nk/Johnson") = {
    .index =
        {.shortest = 0.38F, .interval = 0.025F, .values = {1.9157F, 2.039F, 2.1835F, 2.3629F, 2.5975F, 2.8207F, 3.0275F, 3.1922F, 3.2198F, 3.192F, 3.1451F, 3.0955F, 3.0647F, 3.05F, 3.0594F, 3.0791F}},
    .extinction =
        {.shortest = 0.38F, .interval = 0.025F, .values = {2.7356F, 2.8795F, 3.0344F, 3.1611F, 3.2665F, 3.3148F, 3.33F, 3.3274F, 3.3003F, 3.3F, 3.3063F, 3.3356F, 3.3646F, 3.3908F, 3.4054F, 3.4193F}},
    .reflectance = {0.54935F, 0.55605F, 0.55448F},
    .edge = {0.74062F, 0.7484F, 0.81403F}
};
PRESET metal_conductor conductor_titanium_evaporated SOURCE("refractiveindex.info main/Ti/nk/Johnson") = {
    .index =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {1.9836F, 2.1114F, 2.2065F, 2.2809F, 2.3346F, 2.3845F, 2.4736F, 2.5533F, 2.5963F, 2.6454F, 2.6973F, 2.7513F, 2.8053F, 2.8624F, 2.9268F, 2.9971F}},
    .extinction =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {2.9283F, 2.9645F, 3.0084F, 3.0493F, 3.1304F, 3.2277F, 3.3414F, 3.4577F, 3.5714F, 3.6761F, 3.7605F, 3.8291F, 3.903F, 3.9614F, 3.9943F, 4.01F}},
    .reflectance = {0.61902F, 0.57932F, 0.54228F},
    .edge = {0.76853F, 0.79052F, 0.82062F}
};
PRESET metal_conductor conductor_titanium_sputtered SOURCE("refractiveindex.info main/Ti/nk/Palm") = {
    .index =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {1.5269F, 1.5973F, 1.6527F, 1.7033F, 1.7486F, 1.7885F, 1.8285F, 1.8736F, 1.9253F, 1.9828F, 2.0456F, 2.1124F, 2.1806F, 2.2479F, 2.3128F, 2.3737F}},
    .extinction =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {1.7228F, 1.7637F, 1.8088F, 1.857F, 1.9062F, 1.9603F, 2.0217F, 2.0879F, 2.1546F, 2.2192F, 2.2798F, 2.3341F, 2.381F, 2.4208F, 2.4544F, 2.4831F}},
    .reflectance = {0.44089F, 0.40045F, 0.36133F},
    .edge = {0.86484F, 0.90553F, 0.94621F}
};
PRESET metal_conductor conductor_titanium_nitride SOURCE("refractiveindex.info main/TiN/nk/Schnabel") = {
    .index =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {2.0619F, 1.8913F, 1.682F, 1.4516F, 1.2559F, 1.114F, 1.0266F, 0.95663F, 0.899F, 0.85826F, 0.8259F, 0.80486F, 0.79122F, 0.78555F, 0.78667F, 0.80045F}},
    .extinction =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {0.96663F, 0.90364F, 0.90915F, 0.9979F, 1.1654F, 1.3678F, 1.564F, 1.7672F, 1.9567F, 2.1486F, 2.3335F, 2.516F, 2.7025F, 2.8745F, 3.0409F, 3.2209F}},
    .reflectance = {0.67147F, 0.40835F, 0.14976F},
    .edge = {0.97133F, 1.0614F, 1.0514F}
};
PRESET metal_conductor conductor_zinc SOURCE("refractiveindex.info main/Zn/nk/Werner-DFT") = {
    .index =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {0.6621F, 0.78167F, 0.91834F, 1.075F, 1.2545F, 1.4629F, 1.7034F, 1.9885F, 2.356F, 2.7641F, 3.1441F, 3.5169F, 3.8751F, 4.1947F, 4.4911F, 4.7956F}},
    .extinction =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {4.2151F, 4.5402F, 4.8653F, 5.1899F, 5.5148F, 5.8365F, 6.1609F, 6.4534F, 6.7608F, 7.005F, 7.0543F, 7.0425F, 7.0207F, 6.9922F, 6.9473F, 6.869F}},
    .reflectance = {0.81048F, 0.84637F, 0.86509F},
    .edge = {0.76345F, 0.83503F, 0.8968F}
};
PRESET metal_conductor conductor_lead SOURCE("refractiveindex.info main/Pb/nk/Mathewson-298K") = {
    .index =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {1.4043F, 1.6417F, 1.896F, 2.148F, 2.3281F, 2.4376F, 2.5007F, 2.5548F, 2.5872F, 2.6062F, 2.5983F, 2.5671F, 2.4947F, 2.3888F, 2.2758F, 2.1681F}},
    .extinction =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {3.8334F, 4.0342F, 4.1571F, 4.1909F, 4.1982F, 4.1784F, 4.1873F, 4.1821F, 4.1793F, 4.1824F, 4.1644F, 4.1612F, 4.1789F, 4.2253F, 4.3029F, 4.4198F}},
    .reflectance = {0.65699F, 0.66072F, 0.69313F},
    .edge = {0.77559F, 0.77922F, 0.81352F}
};
PRESET metal_conductor conductor_tin SOURCE(
    "refractiveindex.info main/Sn/nk/Golovashkin-293K, measured from 0.73 um on. Shorter waves are an estimate, the straight line through its first two points carried down") = {
    .index =
        {.shortest = 0.38F, .interval = 0.025F, .values = {1.06F, 1.1386F, 1.2171F, 1.2957F, 1.3743F, 1.4529F, 1.5314F, 1.61F, 1.6886F, 1.7671F, 1.8457F, 1.9243F, 2.0029F, 2.0814F, 2.16F, 2.2386F}},
    .extinction =
        {.shortest = 0.38F, .interval = 0.025F, .values = {4.7F, 4.8179F, 4.9357F, 5.0536F, 5.1714F, 5.2893F, 5.4071F, 5.525F, 5.6429F, 5.7607F, 5.8786F, 5.9964F, 6.1143F, 6.2321F, 6.35F, 6.4679F}},
    .reflectance = {0.82661F, 0.82767F, 0.83254F},
    .edge = {0.82826F, 0.84801F, 0.87285F}
};
PRESET metal_conductor conductor_magnesium SOURCE("refractiveindex.info main/Mg/nk/Palm") = {
    .index =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {0.35233F, 0.39046F, 0.43335F, 0.51747F, 0.62398F, 0.70967F, 0.76172F, 0.8163F, 0.86396F, 0.91617F, 0.97084F, 1.0248F, 1.0823F, 1.1464F, 1.2151F, 1.2866F}},
    .extinction =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {3.371F, 3.6072F, 3.8812F, 4.1404F, 4.3816F, 4.5665F, 4.767F, 4.9738F, 5.1855F, 5.4031F, 5.6203F, 5.8394F, 6.0635F, 6.2885F, 6.5119F, 6.734F}},
    .reflectance = {0.89243F, 0.88164F, 0.89393F},
    .edge = {0.8968F, 0.9136F, 0.94856F}
};
PRESET metal_conductor conductor_cobalt SOURCE("refractiveindex.info main/Co/nk/Johnson") = {
    .index =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {1.5275F, 1.5893F, 1.6666F, 1.7542F, 1.8357F, 1.9116F, 1.9976F, 2.0657F, 2.1259F, 2.171F, 2.2095F, 2.2445F, 2.2774F, 2.3115F, 2.3527F, 2.3981F}},
    .extinction =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {2.8122F, 2.9902F, 3.1639F, 3.3049F, 3.4624F, 3.5977F, 3.7262F, 3.8469F, 3.9515F, 4.0598F, 4.1607F, 4.2545F, 4.3543F, 4.4538F, 4.546F, 4.6363F}},
    .reflectance = {0.68296F, 0.65524F, 0.61604F},
    .edge = {0.79888F, 0.81959F, 0.85881F}
};
PRESET metal_conductor conductor_vanadium SOURCE("refractiveindex.info main/V/nk/Johnson") = {
    .index = {.shortest = 0.38F, .interval = 0.025F, .values = {2.8562F, 3.191F, 3.514F, 3.6224F, 3.866F, 3.9023F, 3.8941F, 3.9908F, 3.843F, 3.6409F, 3.4341F, 3.2632F, 3.2032F, 3.18F, 3.19F, 3.2F}},
    .extinction =
        {.shortest = 0.38F, .interval = 0.025F, .values = {3.4473F, 3.4869F, 3.49F, 3.4489F, 3.3365F, 3.2303F, 3.1337F, 3.0285F, 3.0002F, 3.0102F, 3.037F, 3.0836F, 3.12F, 3.1511F, 3.1767F, 3.1991F}},
    .reflectance = {0.51925F, 0.53487F, 0.56698F},
    .edge = {0.72847F, 0.70033F, 0.71846F}
};
PRESET metal_conductor conductor_manganese SOURCE("refractiveindex.info main/Mn/nk/Johnson") = {
    .index =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {1.9175F, 1.9793F, 2.0571F, 2.1243F, 2.2135F, 2.2747F, 2.3432F, 2.4055F, 2.4667F, 2.4973F, 2.5251F, 2.555F, 2.5871F, 2.6214F, 2.658F, 2.6983F}},
    .extinction =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {2.6647F, 2.7799F, 2.8958F, 2.9963F, 3.0898F, 3.1716F, 3.2628F, 3.3492F, 3.4239F, 3.5036F, 3.5752F, 3.6392F, 3.7109F, 3.7827F, 3.8486F, 3.9079F}},
    .reflectance = {0.60264F, 0.57444F, 0.54109F},
    .edge = {0.7826F, 0.80183F, 0.83555F}
};
PRESET metal_conductor conductor_palladium SOURCE("refractiveindex.info main/Pd/nk/Johnson") = {
    .index =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {1.2581F, 1.3152F, 1.3679F, 1.4193F, 1.4822F, 1.5382F, 1.593F, 1.6488F, 1.6771F, 1.7272F, 1.7672F, 1.7951F, 1.8267F, 1.8615F, 1.9036F, 1.9483F}},
    .extinction =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {2.8234F, 2.9801F, 3.1339F, 3.2855F, 3.4453F, 3.591F, 3.7314F, 3.8733F, 4.0091F, 4.146F, 4.2762F, 4.3999F, 4.5283F, 4.6548F, 4.7716F, 4.8854F}},
    .reflectance = {0.7327F, 0.6969F, 0.65238F},
    .edge = {0.83153F, 0.85181F, 0.88694F}
};
PRESET metal_conductor conductor_platinum SOURCE("refractiveindex.info main/Pt/nk/Rakic-BB") = {
    .index =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {1.6782F, 1.741F, 1.7998F, 1.8566F, 1.9134F, 1.9719F, 2.0331F, 2.0979F, 2.1664F, 2.2384F, 2.3136F, 2.3914F, 2.4709F, 2.5518F, 2.6331F, 2.7143F}},
    .extinction =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {2.7285F, 2.8765F, 3.0211F, 3.1653F, 3.3099F, 3.4551F, 3.6001F, 3.7441F, 3.8859F, 4.0249F, 4.1603F, 4.2914F, 4.4179F, 4.5398F, 4.6569F, 4.7695F}},
    .reflectance = {0.67895F, 0.63954F, 0.58363F},
    .edge = {0.79199F, 0.81905F, 0.85405F}
};
PRESET metal_conductor conductor_tungsten SOURCE("refractiveindex.info main/W/nk/Rakic-BB") = {
    .index =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {3.212F, 3.2484F, 3.2831F, 3.3209F, 3.3642F, 3.4128F, 3.4649F, 3.5166F, 3.5645F, 3.6051F, 3.6357F, 3.6547F, 3.661F, 3.6554F, 3.6368F, 3.6068F}},
    .extinction =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {2.525F, 2.5426F, 2.5735F, 2.6135F, 2.6573F, 2.6995F, 2.7357F, 2.7635F, 2.7821F, 2.7923F, 2.7958F, 2.7951F, 2.7924F, 2.7903F, 2.7907F, 2.7958F}},
    .reflectance = {0.50611F, 0.49668F, 0.47663F},
    .edge = {0.71779F, 0.7293F, 0.74425F}
};
PRESET metal_conductor conductor_molybdenum SOURCE("refractiveindex.info main/Mo/nk/Querry") = {
    .index =
        {.shortest = 0.38F, .interval = 0.025F, .values = {4.507F, 4.4666F, 4.4951F, 4.6033F, 4.769F, 4.9505F, 5.0766F, 5.0684F, 5.01F, 4.9758F, 4.96F, 4.9437F, 4.919F, 4.8934F, 4.8362F, 4.7592F}},
    .extinction =
        {.shortest = 0.38F, .interval = 0.025F, .values = {3.488F, 3.5844F, 3.7228F, 3.8577F, 3.94F, 3.9402F, 3.8348F, 3.7158F, 3.702F, 3.7224F, 3.7509F, 3.767F, 3.787F, 3.7874F, 3.7847F, 3.788F}},
    .reflectance = {0.5939F, 0.60496F, 0.60046F},
    .edge = {0.66268F, 0.66009F, 0.67706F}
};
PRESET metal_conductor conductor_rhodium SOURCE("refractiveindex.info main/Rh/nk/Weaver") = {
    .index =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {1.236F, 1.4562F, 1.6455F, 1.7835F, 1.856F, 1.8888F, 1.9218F, 1.9794F, 2.0304F, 2.0834F, 2.1442F, 2.2063F, 2.2749F, 2.3458F, 2.4224F, 2.5202F}},
    .extinction =
        {.shortest = 0.38F, .interval = 0.025F, .values = {4.0158F, 4.2368F, 4.3712F, 4.4743F, 4.5636F, 4.7047F, 4.8746F, 5.0502F, 5.226F, 5.403F, 5.5864F, 5.7777F, 5.956F, 6.1443F, 6.335F, 6.5081F}},
    .reflectance = {0.79709F, 0.76452F, 0.7421F},
    .edge = {0.80791F, 0.81822F, 0.83632F}
};
PRESET metal_conductor conductor_iridium SOURCE("refractiveindex.info main/Ir/nk/Schmitt-ALD") = {
    .index =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {1.8401F, 1.9643F, 2.0539F, 2.1369F, 2.2367F, 2.352F, 2.4753F, 2.5983F, 2.7155F, 2.8245F, 2.9211F, 3.0071F, 3.0797F, 3.1416F, 3.1928F, 3.2355F}},
    .extinction =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {3.8433F, 4.0451F, 4.2213F, 4.4178F, 4.6172F, 4.8052F, 4.974F, 5.1249F, 5.2594F, 5.3809F, 5.4909F, 5.5946F, 5.6941F, 5.7922F, 5.8921F, 5.9952F}},
    .reflectance = {0.74492F, 0.73385F, 0.70444F},
    .edge = {0.75878F, 0.78084F, 0.81039F}
};
PRESET metal_conductor conductor_niobium SOURCE("refractiveindex.info main/Nb/nk/Golovashkin-293K") = {
    .index = {.shortest = 0.38F, .interval = 0.025F, .values = {1.5F, 1.5118F, 1.7628F, 1.9878F, 2.02F, 2.151F, 2.2152F, 2.2825F, 2.29F, 2.2716F, 2.275F, 2.27F, 2.23F, 2.2119F, 2.1478F, 2.1159F}},
    .extinction =
        {.shortest = 0.38F, .interval = 0.025F, .values = {2.99F, 2.9732F, 2.962F, 2.9943F, 3.04F, 3.0729F, 3.1133F, 3.1641F, 3.23F, 3.25F, 3.2682F, 3.349F, 3.38F, 3.4175F, 3.4525F, 3.582F}},
    .reflectance = {0.58064F, 0.55901F, 0.5616F},
    .edge = {0.80795F, 0.81559F, 0.85313F}
};
PRESET metal_conductor conductor_zirconium SOURCE("refractiveindex.info main/Zr/nk/Querry") = {
    .index =
        {.shortest = 0.38F, .interval = 0.025F, .values = {1.636F, 1.7593F, 1.8857F, 2.0092F, 2.134F, 2.2727F, 2.4123F, 2.561F, 2.731F, 2.8858F, 3.0236F, 3.1544F, 3.274F, 3.3856F, 3.488F, 3.5782F}},
    .extinction =
        {.shortest = 0.38F, .interval = 0.025F, .values = {2.452F, 2.6116F, 2.7636F, 2.8989F, 3.033F, 3.1615F, 3.274F, 3.382F, 3.466F, 3.5118F, 3.5525F, 3.5814F, 3.603F, 3.6181F, 3.6259F, 3.6296F}},
    .reflectance = {0.58378F, 0.57274F, 0.53448F},
    .edge = {0.74545F, 0.79254F, 0.85371F}
};
PRESET metal_conductor conductor_beryllium SOURCE("refractiveindex.info main/Be/nk/Rakic-BB") = {
    .index =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {2.7795F, 2.9029F, 3.0066F, 3.0935F, 3.1662F, 3.2269F, 3.2773F, 3.3189F, 3.3526F, 3.3796F, 3.4006F, 3.4162F, 3.4271F, 3.4337F, 3.4366F, 3.4358F}},
    .extinction =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {3.143F, 3.1368F, 3.1304F, 3.1257F, 3.1235F, 3.1244F, 3.1287F, 3.1364F, 3.1476F, 3.1622F, 3.1803F, 3.2014F, 3.226F, 3.2535F, 3.2841F, 3.3176F}},
    .reflectance = {0.53895F, 0.53341F, 0.53372F},
    .edge = {0.73055F, 0.73828F, 0.75484F}
};
PRESET metal_conductor conductor_bismuth SOURCE("refractiveindex.info main/Bi/nk/Hagemann") = {
    .index =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {1.5471F, 1.5528F, 1.5845F, 1.6821F, 1.8011F, 1.8954F, 1.9754F, 2.0515F, 2.1255F, 2.1994F, 2.2742F, 2.3462F, 2.4157F, 2.4845F, 2.5541F, 2.6262F}},
    .extinction =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {2.0203F, 2.2163F, 2.3633F, 2.4898F, 2.6033F, 2.7063F, 2.7983F, 2.8827F, 2.9642F, 3.0475F, 3.1372F, 3.2336F, 3.3344F, 3.4373F, 3.5398F, 3.6397F}},
    .reflectance = {0.56114F, 0.53082F, 0.49041F},
    .edge = {0.80996F, 0.84562F, 0.90449F}
};
PRESET metal_conductor conductor_indium SOURCE("refractiveindex.info main/In/nk/Mathewson-298K") = {
    .index =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {0.5715F, 0.64202F, 0.69551F, 0.77461F, 0.85447F, 0.93772F, 1.0076F, 1.0691F, 1.1404F, 1.1906F, 1.2529F, 1.3094F, 1.3695F, 1.4378F, 1.4978F, 1.5866F}},
    .extinction =
        {.shortest = 0.38F, .interval = 0.025F, .values = {3.562F, 3.7802F, 4.0188F, 4.225F, 4.4046F, 4.5622F, 4.7629F, 4.9986F, 5.1471F, 5.3785F, 5.5235F, 5.6922F, 5.8659F, 6.025F, 6.188F, 6.3485F}},
    .reflectance = {0.86149F, 0.85045F, 0.85198F},
    .edge = {0.87097F, 0.89093F, 0.92343F}
};
PRESET metal_conductor conductor_mercury SOURCE("refractiveindex.info main/Hg/nk/Inagaki") = {
    .index =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {0.76988F, 0.86502F, 0.96961F, 1.0828F, 1.2012F, 1.3251F, 1.4507F, 1.5773F, 1.7044F, 1.8321F, 1.9635F, 2.0994F, 2.2364F, 2.3716F, 2.5063F, 2.6403F}},
    .extinction =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {3.2226F, 3.4607F, 3.6892F, 3.907F, 4.1155F, 4.3162F, 4.5068F, 4.6888F, 4.8694F, 5.0476F, 5.2162F, 5.3766F, 5.5298F, 5.6761F, 5.8172F, 5.9521F}},
    .reflectance = {0.78174F, 0.77966F, 0.77871F},
    .edge = {0.81324F, 0.85174F, 0.90226F}
};
PRESET metal_conductor conductor_silicon SOURCE("refractiveindex.info main/Si/nk/Aspnes") = {
    .index =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {6.5598F, 5.4215F, 4.9228F, 4.6223F, 4.4203F, 4.2709F, 4.1579F, 4.0686F, 3.9954F, 3.9362F, 3.8865F, 3.8431F, 3.8072F, 3.777F, 3.7513F, 3.7299F}},
    .extinction =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {1.0019F, 0.33218F, 0.19505F, 0.13851F, 0.086306F, 0.066852F, 0.052928F, 0.035873F, 0.030787F, 0.026432F, 0.019819F, 0.015723F, 0.013653F, 0.011703F, 0.0099615F, 0.0088541F}},
    .reflectance = {0.3453F, 0.36909F, 0.42524F},
    .edge = {0.71971F, 0.70139F, 0.66361F}
};
PRESET metal_conductor conductor_germanium SOURCE("refractiveindex.info main/Ge/nk/Aspnes") = {
    .index =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {4.1426F, 4.1224F, 4.0364F, 4.0656F, 4.2015F, 4.4445F, 4.8942F, 5.2022F, 5.6215F, 5.6938F, 5.5044F, 5.2757F, 5.114F, 4.9912F, 4.8946F, 4.816F}},
    .extinction =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {2.4224F, 2.1796F, 2.1419F, 2.2241F, 2.3213F, 2.4236F, 2.3923F, 2.1563F, 1.8141F, 1.2674F, 0.81371F, 0.62492F, 0.52677F, 0.45413F, 0.39986F, 0.36626F}},
    .reflectance = {0.50045F, 0.51826F, 0.4649F},
    .edge = {0.61938F, 0.65277F, 0.70159F}
};
PRESET metal_conductor conductor_haematite SOURCE("refractiveindex.info main/Fe2O3/nk/Querry-o") = {
    .index =
        {.shortest = 0.38F, .interval = 0.025F, .values = {2.545F, 2.8103F, 3.052F, 3.2008F, 3.264F, 3.2782F, 3.266F, 3.3346F, 3.348F, 3.2412F, 3.135F, 3.0622F, 3.008F, 2.9637F, 2.929F, 2.8973F}},
    .extinction =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {1.258F, 1.2862F, 1.173F, 0.98073F, 0.809F, 0.64642F, 0.564F, 0.47011F, 0.274F, 0.12988F, 0.073F, 0.054F, 0.038F, 0.029425F, 0.024F, 0.020375F}},
    .reflectance = {0.27151F, 0.29697F, 0.31296F},
    .edge = {0.78099F, 0.76593F, 0.77979F}
};

// --- [DIELECTRICS]

PRESET metal_dielectric dielectric_water SOURCE("refractiveindex.info main/H2O/nk/Daimon-20.0C, absorption main/H2O/nk/Hale") = {
    .index = {.strengths = {0.568402757F, 0.172617739F, 0.0208618958F, 0.113074869F}, .resonances = {0.00510182971F, 0.0182115394F, 0.0262072229F, 10.6979272F}, .cauchy = {0.0F, 0.0F}},
    .absorption = {
        .shortest = 0.38F,
        .interval = 0.025F,
        .values = {0.10201F, 0.05296F, 0.035866F, 0.027466F, 0.024565F, 0.025716F, 0.033472F, 0.048968F, 0.098926F, 0.24238F, 0.28717F, 0.33029F, 0.44081F, 0.71264F, 1.8252F, 2.589F}
    }
};
PRESET metal_dielectric dielectric_ice SOURCE("refractiveindex.info main/H2O/nk/Warren-2008") = {
    .index = {.strengths = {2.8253992F, -2.13991522F, 0.0F, 0.0F}, .resonances = {0.0327002449F, 0.0F, 0.0F, 0.0F}, .cauchy = {-0.03064509F, -0.001073765F}},
    .absorption = {
        .shortest = 0.38F,
        .interval = 0.025F,
        .values = {0.00066139F, 0.00077957F, 0.0012099F, 0.0030541F, 0.0074901F, 0.017172F, 0.033408F, 0.057846F, 0.09011F, 0.12995F, 0.20744F, 0.29616F, 0.38623F, 0.56405F, 0.74021F, 1.072F}
    }
};
PRESET metal_dielectric dielectric_soda_lime_clear SOURCE("refractiveindex.info glass/misc/soda-lime/nk/Rubin-clear") = {
    .index = {.strengths = {2.55101744F, -1.27339794F, 0.0F, 0.0F}, .resonances = {0.028599044F, 0.0F, 0.0F, 0.0F}, .cauchy = {-0.0186388F, -0.0007519671F}},
    .absorption = {
        .shortest = 0.38F, .interval = 0.025F, .values = {19.63F, 6.5609F, 7.005F, 4.963F, 4.4061F, 3.7214F, 4.1943F, 5.3537F, 7.7197F, 10.141F, 13.789F, 16.767F, 20.273F, 23.021F, 27.285F, 31.507F}
    }
};
PRESET metal_dielectric dielectric_soda_lime_low_iron SOURCE("refractiveindex.info glass/misc/soda-lime/nk/Rubin-lowiron") = {
    .index = {.strengths = {2.55101744F, -1.27339794F, 0.0F, 0.0F}, .resonances = {0.028599044F, 0.0F, 0.0F, 0.0F}, .cauchy = {-0.0186388F, -0.0007519671F}},
    .absorption = {
        .shortest = 0.38F,
        .interval = 0.025F,
        .values = {4.3288F, 1.4867F, 1.7178F, 1.0499F, 1.0459F, 0.84543F, 0.96998F, 1.2522F, 1.8626F, 2.2931F, 3.0598F, 3.6481F, 4.5756F, 5.1567F, 6.0783F, 6.9997F}
    }
};
PRESET metal_dielectric dielectric_soda_lime_green SOURCE("refractiveindex.info glass/misc/soda-lime/nk/Rubin-green") = {
    .index = {.strengths = {2.55101744F, -1.27339794F, 0.0F, 0.0F}, .resonances = {0.028599044F, 0.0F, 0.0F, 0.0F}, .cauchy = {-0.0186388F, -0.0007519671F}},
    .absorption = {
        .shortest = 0.38F,
        .interval = 0.025F,
        .values = {97.356F, 32.905F, 35.215F, 25.666F, 22.012F, 22.091F, 24.635F, 27.918F, 39.107F, 49.559F, 61.296F, 79.389F, 86.597F, 99.533F, 115.85F, 132.79F}
    }
};
PRESET metal_dielectric dielectric_soda_lime_grey SOURCE("refractiveindex.info glass/misc/soda-lime/nk/Rubin-grey") = {
    .index = {.strengths = {2.55101744F, -1.27339794F, 0.0F, 0.0F}, .resonances = {0.028599044F, 0.0F, 0.0F, 0.0F}, .cauchy = {-0.0186388F, -0.0007519671F}},
    .absorption = {
        .shortest = 0.38F, .interval = 0.025F, .values = {111.74F, 81.65F, 110.85F, 121.65F, 125.17F, 135.14F, 132.49F, 110.44F, 131.32F, 138.18F, 141.08F, 134.99F, 100.9F, 75.817F, 78.428F, 84.777F}
    }
};
PRESET metal_dielectric dielectric_soda_lime_bronze SOURCE("refractiveindex.info glass/misc/soda-lime/nk/Rubin-bronze") = {
    .index = {.strengths = {2.55101744F, -1.27339794F, 0.0F, 0.0F}, .resonances = {0.028599044F, 0.0F, 0.0F, 0.0F}, .cauchy = {-0.0186388F, -0.0007519671F}},
    .absorption = {
        .shortest = 0.38F, .interval = 0.025F, .values = {149.28F, 99.383F, 113.3F, 118.54F, 120.58F, 117.07F, 102.88F, 82.519F, 84.065F, 81.858F, 83.157F, 85.096F, 79.02F, 76.53F, 83.833F, 92.459F}
    }
};
PRESET metal_dielectric dielectric_n_bk7 SOURCE("refractiveindex.info specs/schott/optical/N-BK7") = {
    .index = {.strengths = {1.03961212F, 0.231792344F, 1.01046945F, 0.0F}, .resonances = {0.00600069867F, 0.0200179144F, 103.560653F, 0.0F}, .cauchy = {0.0F, 0.0F}},
    .absorption = {
        .shortest = 0.38F,
        .interval = 0.025F,
        .values = {0.68586F, 0.28098F, 0.30652F, 0.28904F, 0.26002F, 0.23127F, 0.1867F, 0.17144F, 0.2005F, 0.22627F, 0.24073F, 0.24072F, 0.19934F, 0.15948F, 0.15546F, 0.15171F}
    }
};
PRESET metal_dielectric dielectric_n_sf11 SOURCE("refractiveindex.info specs/schott/optical/N-SF11") = {
    .index = {.strengths = {1.73759695F, 0.313747346F, 1.89878101F, 0.0F}, .resonances = {0.013188707F, 0.0623068142F, 155.23629F, 0.0F}, .cauchy = {0.0F, 0.0F}},
    .absorption = {
        .shortest = 0.38F,
        .interval = 0.025F,
        .values = {84.81F, 16.019F, 6.6174F, 3.7815F, 2.6011F, 1.8039F, 1.2297F, 0.82214F, 0.64517F, 0.72341F, 0.76732F, 0.76731F, 0.68354F, 0.5936F, 0.54109F, 0.49205F}
    }
};
PRESET metal_dielectric dielectric_fused_silica SOURCE("refractiveindex.info main/SiO2/nk/Malitson") = {
    .index = {.strengths = {0.6961663F, 0.4079426F, 0.8974794F, 0.0F}, .resonances = {0.00467914826F, 0.0135120631F, 97.9340025F, 0.0F}, .cauchy = {0.0F, 0.0F}}
};
PRESET metal_dielectric dielectric_quartz_ordinary SOURCE(
    "refractiveindex.info main/SiO2/nk/Ghosh-o") = {.index = {.strengths = {1.07044083F, 1.10202242F, 0.28604141F, 0.0F}, .resonances = {0.0100585997F, 100.0F, 0.0F, 0.0F}, .cauchy = {0.0F, 0.0F}}};
PRESET metal_dielectric dielectric_calcite_ordinary SOURCE(
    "refractiveindex.info main/CaCO3/nk/Ghosh-o") = {.index = {.strengths = {0.96464345F, 1.82831454F, 0.73358749F, 0.0F}, .resonances = {0.0194325203F, 120.0F, 0.0F, 0.0F}, .cauchy = {0.0F, 0.0F}}};
PRESET metal_dielectric dielectric_calcite_extraordinary SOURCE(
    "refractiveindex.info main/CaCO3/nk/Ghosh-e") = {.index = {.strengths = {0.8242783F, 0.14429128F, 0.35859695F, 0.0F}, .resonances = {0.0106689543F, 120.0F, 0.0F, 0.0F}, .cauchy = {0.0F, 0.0F}}};
PRESET metal_dielectric dielectric_sapphire_ordinary SOURCE("refractiveindex.info main/Al2O3/nk/Malitson-o") = {
    .index = {.strengths = {1.4313493F, 0.65054713F, 5.3414021F, 0.0F}, .resonances = {0.0052799261F, 0.0142382647F, 325.017834F, 0.0F}, .cauchy = {0.0F, 0.0F}}
};
PRESET metal_dielectric dielectric_diamond SOURCE(
    "refractiveindex.info main/C/nk/Peter") = {.index = {.strengths = {0.3306F, 4.3356F, 0.0F, 0.0F}, .resonances = {0.030625F, 0.011236F, 0.0F, 0.0F}, .cauchy = {0.0F, 0.0F}}};
PRESET metal_dielectric dielectric_cubic_zirconia SOURCE("refractiveindex.info main/ZrO2/nk/Synowicki") = {
    .index = {.strengths = {1.72566979F, 1.68286031F, 0.0F, 0.0F}, .resonances = {0.0305763466F, 0.0F, 0.0F, 0.0F}, .cauchy = {0.003032375F, -4.611918e-05F}}
};
PRESET metal_dielectric dielectric_rutile_ordinary SOURCE("refractiveindex.info main/TiO2/nk/Devore-o") = {
    .index = {.strengths = {3.03985056F, 1.87314944F, 0.0F, 0.0F}, .resonances = {0.0803F, 0.0F, 0.0F, 0.0F}, .cauchy = {2.040593e-13F, 1.637856e-14F}}
};
PRESET metal_dielectric dielectric_spinel SOURCE(
    "refractiveindex.info main/MgAl2O4/nk/Tropf") = {.index = {.strengths = {1.8938F, 3.0755F, 0.0F, 0.0F}, .resonances = {0.0098843364F, 250.462276F, 0.0F, 0.0F}, .cauchy = {0.0F, 0.0F}}};
PRESET metal_dielectric dielectric_yttrium_aluminium_garnet SOURCE(
    "refractiveindex.info main/Y3Al5O12/nk/Zelmon") = {.index = {.strengths = {2.282F, 3.27644F, 0.0F, 0.0F}, .resonances = {0.01185F, 282.734F, 0.0F, 0.0F}, .cauchy = {0.0F, 0.0F}}};
PRESET metal_dielectric dielectric_halite SOURCE("refractiveindex.info main/NaCl/nk/Li") = {
    .index = {.strengths = {1.25774943F, 0.070595632F, 0.0F, 0.0F}, .resonances = {0.0211932903F, 0.0F, 0.0F, 0.0F}, .cauchy = {-0.0026294F, -9.411641e-05F}}
};
PRESET metal_dielectric dielectric_fluorite SOURCE("refractiveindex.info main/CaF2/nk/Malitson") = {
    .index = {.strengths = {0.5675888F, 0.4710914F, 3.8484723F, 0.0F}, .resonances = {0.00252642999F, 0.0100783328F, 1200.55597F, 0.0F}, .cauchy = {0.0F, 0.0F}}
};
PRESET metal_dielectric dielectric_zinc_oxide_ordinary SOURCE("refractiveindex.info main/ZnO/nk/Bond-o") = {
    .index = {.strengths = {0.955709723F, 1.7290699F, 0.0F, 0.0F}, .resonances = {0.0916695658F, 0.0F, 0.0F, 0.0F}, .cauchy = {-0.0005844315F, -0.0002954834F}}
};
PRESET metal_dielectric dielectric_acrylic SOURCE("refractiveindex.info organic/(C5H8O2)n - poly(methyl methacrylate)/nk/Szczurowski") = {
    .index = {.strengths = {0.99654F, 0.18964F, 0.00411F, 0.0F}, .resonances = {0.00787F, 0.02191F, 3.85727F, 0.0F}, .cauchy = {0.0F, 0.0F}}
};
PRESET metal_dielectric dielectric_polycarbonate SOURCE("refractiveindex.info organic/(C16H14O3)n - polycarbonate/nk/Zhang") = {
    .index = {.strengths = {5.82788652e-22F, 1.44027158F, 0.0F, 0.0F}, .resonances = {0.0940061967F, 0.0F, 0.0F, 0.0F}, .cauchy = {0.008919325F, 0.0003235522F}},
    .absorption = {
        .shortest = 0.38F,
        .interval = 0.025F,
        .values = {370.38F, 171.23F, 10.375F, 6.9338F, 6.5188F, 7.3661F, 8.0377F, 9.4597F, 10.421F, 9.6338F, 6.9414F, 3.9312F, 1.763F, 1.0811F, 0.47511F, 0.58005F}
    }
};
PRESET metal_dielectric dielectric_polystyrene SOURCE("refractiveindex.info organic/(C8H8)n - polystyrene/nk/Zhang") = {
    .index = {.strengths = {0.00203671147F, 1.43487241F, 0.0F, 0.0F}, .resonances = {0.000269989792F, 0.0F, 0.0F, 0.0F}, .cauchy = {0.00974637F, 3.237912e-05F}},
    .absorption = {
        .shortest = 0.38F, .interval = 0.025F, .values = {26.885F, 23.733F, 19.58F, 17.174F, 15.944F, 15.217F, 13.325F, 13.451F, 12.891F, 13.181F, 12.247F, 11.214F, 10.423F, 10.392F, 9.9154F, 9.5278F}
    }
};
PRESET metal_dielectric dielectric_pet SOURCE("refractiveindex.info organic/(C10H8O4)n - polyethylene terephthalate/nk/Zhang") = {
    .index = {.strengths = {0.190893942F, 1.18141626F, 0.0F, 0.0F}, .resonances = {0.000294343616F, 0.0F, 0.0F, 0.0F}, .cauchy = {0.009463445F, 0.0002077916F}},
    .absorption = {
        .shortest = 0.38F, .interval = 0.025F, .values = {76.39F, 66.333F, 46.466F, 38.184F, 34.819F, 33.344F, 32.009F, 30.227F, 30.116F, 26.794F, 24.534F, 20.116F, 16.835F, 15.365F, 14.322F, 12.62F}
    }
};
PRESET metal_dielectric dielectric_cellulose SOURCE(
    "refractiveindex.info organic/(C6H10O5)n - cellulose/nk/Sultanova") = {.index = {.strengths = {1.124F, 0.0F, 0.0F, 0.0F}, .resonances = {0.011087F, 0.0F, 0.0F, 0.0F}, .cauchy = {0.0F, 0.0F}}};
PRESET metal_dielectric dielectric_ethanol SOURCE("refractiveindex.info organic/C2H6O - ethanol/nk/Rheims") = {
    .index = {.strengths = {0.0377184715F, 0.791943244F, 0.0F, 0.0F}, .resonances = {0.00534985163F, 0.0F, 0.0F, 0.0F}, .cauchy = {0.002985512F, 1.957603e-05F}}
};
PRESET metal_dielectric dielectric_glycerol SOURCE("refractiveindex.info organic/C3H8O3 - glycerol/nk/Rheims") = {
    .index = {.strengths = {0.0297740076F, 1.09590222F, 0.0F, 0.0F}, .resonances = {0.00568503828F, 0.0F, 0.0F, 0.0F}, .cauchy = {0.005922041F, -0.0003603527F}}
};

// --- [MEDIA]

PRESET metal_medium_coefficients medium_apple SOURCE("Jensen 2001 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {3.0F, 3.4F, 46.0F}, .scattering = {2290.0F, 2390.0F, 1970.0F}};
PRESET metal_medium_coefficients medium_chicken_1 SOURCE("Jensen 2001 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {15.0F, 77.0F, 190.0F}, .scattering = {150.0F, 210.0F, 380.0F}};
PRESET metal_medium_coefficients medium_chicken_2 SOURCE("Jensen 2001 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {18.0F, 88.0F, 200.0F}, .scattering = {190.0F, 250.0F, 320.0F}};
PRESET metal_medium_coefficients medium_cream SOURCE("Jensen 2001 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {0.2F, 2.8F, 16.3F}, .scattering = {7380.0F, 5470.0F, 3150.0F}};
PRESET metal_medium_coefficients medium_ketchup SOURCE("Jensen 2001 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {61.0F, 970.0F, 1450.0F}, .scattering = {180.0F, 70.0F, 30.0F}};
PRESET metal_medium_coefficients medium_marble SOURCE("Jensen 2001 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {2.1F, 4.1F, 7.1F}, .scattering = {2190.0F, 2620.0F, 3000.0F}};
PRESET metal_medium_coefficients medium_potato SOURCE("Jensen 2001 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {2.4F, 9.0F, 120.0F}, .scattering = {680.0F, 700.0F, 550.0F}};
PRESET metal_medium_coefficients medium_skimmilk SOURCE("Jensen 2001 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {1.4F, 2.5F, 14.2F}, .scattering = {700.0F, 1220.0F, 1900.0F}};
PRESET metal_medium_coefficients medium_skin_1 SOURCE("Jensen 2001 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {32.0F, 170.0F, 480.0F}, .scattering = {740.0F, 880.0F, 1010.0F}};
PRESET metal_medium_coefficients medium_skin_2 SOURCE("Jensen 2001 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {13.0F, 70.0F, 145.0F}, .scattering = {1090.0F, 1590.0F, 1790.0F}};
PRESET metal_medium_coefficients medium_spectralon SOURCE("Jensen 2001 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {0.0F, 0.0F, 0.0F}, .scattering = {11600.0F, 20400.0F, 14900.0F}};
PRESET metal_medium_coefficients medium_wholemilk SOURCE("Jensen 2001 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {1.1F, 2.4F, 14.0F}, .scattering = {2550.0F, 3210.0F, 3770.0F}};
PRESET metal_medium_coefficients medium_lowfat_milk SOURCE("Narasimhan 2006 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {2.875F, 5.75F, 11.5F}, .scattering = {891.87F, 1513.6F, 2532.0F}};
PRESET metal_medium_coefficients medium_reduced_milk SOURCE(
    "Narasimhan 2006 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {2.5556F, 5.1111F, 12.778F}, .scattering = {2485.8F, 3166.9F, 4521.4F}};
PRESET metal_medium_coefficients medium_regular_milk SOURCE("Narasimhan 2006 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {1.5333F, 4.6F, 19.933F}, .scattering = {4551.3F, 5829.4F, 7136.0F}};
PRESET metal_medium_coefficients medium_espresso SOURCE("Narasimhan 2006 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {4798.4F, 6575.1F, 8849.3F}, .scattering = {723.78F, 845.57F, 1024.7F}};
PRESET metal_medium_coefficients medium_mint_mocha_coffee SOURCE(
    "Narasimhan 2006 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {3772.0F, 5822.8F, 7820.0F}, .scattering = {316.02F, 385.38F, 481.31F}};
PRESET metal_medium_coefficients medium_lowfat_soy_milk SOURCE(
    "Narasimhan 2006 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {1.4375F, 7.1875F, 35.937F}, .scattering = {305.76F, 342.33F, 616.64F}};
PRESET metal_medium_coefficients medium_regular_soy_milk SOURCE(
    "Narasimhan 2006 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {1.9167F, 9.5833F, 65.167F}, .scattering = {592.23F, 738.66F, 1469.3F}};
PRESET metal_medium_coefficients medium_lowfat_chocolate_milk SOURCE(
    "Narasimhan 2006 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {11.5F, 36.8F, 156.4F}, .scattering = {649.25F, 839.16F, 1105.7F}};
PRESET metal_medium_coefficients medium_regular_chocolate_milk SOURCE(
    "Narasimhan 2006 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {10.063F, 43.125F, 143.75F}, .scattering = {1458.5F, 2128.9F, 2952.7F}};
PRESET metal_medium_coefficients medium_coke SOURCE("Narasimhan 2006 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {100.14F, 165.03F, 246.8F}, .scattering = {0.089053F, 0.08372F, 0.0F}};
PRESET metal_medium_coefficients medium_pepsi SOURCE("Narasimhan 2006 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {91.641F, 141.58F, 207.29F}, .scattering = {0.061697F, 0.042564F, 0.0F}};
PRESET metal_medium_coefficients medium_sprite SOURCE(
    "Narasimhan 2006 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {1.886F, 1.8308F, 2.0025F}, .scattering = {0.0060306F, 0.0064139F, 0.0065504F}};
PRESET metal_medium_coefficients medium_gatorade SOURCE("Narasimhan 2006 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {24.794F, 19.289F, 8.878F}, .scattering = {2.4574F, 3.007F, 3.7325F}};
PRESET metal_medium_coefficients medium_chardonnay SOURCE(
    "Narasimhan 2006 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {10.782F, 11.855F, 23.997F}, .scattering = {0.017982F, 0.013758F, 0.012023F}};
PRESET metal_medium_coefficients medium_white_zinfandel SOURCE(
    "Narasimhan 2006 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {12.072F, 16.184F, 19.843F}, .scattering = {0.017501F, 0.019069F, 0.01288F}};
PRESET metal_medium_coefficients medium_merlot SOURCE("Narasimhan 2006 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {116.32F, 251.91F, 294.34F}, .scattering = {0.021129F, 0.0F, 0.0F}};
PRESET metal_medium_coefficients medium_budweiser_beer SOURCE(
    "Narasimhan 2006 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {11.492F, 24.911F, 57.786F}, .scattering = {0.024356F, 0.024079F, 0.010564F}};
PRESET metal_medium_coefficients medium_coors_light_beer SOURCE(
    "Narasimhan 2006 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {6.164F, 13.984F, 34.983F}, .scattering = {0.050922F, 0.04301F, 0.0F}};
PRESET metal_medium_coefficients medium_clorox SOURCE("Narasimhan 2006 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {3.3542F, 14.892F, 26.297F}, .scattering = {2.4035F, 3.1373F, 3.991F}};
PRESET metal_medium_coefficients medium_apple_juice SOURCE(
    "Narasimhan 2006 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {12.957F, 23.741F, 52.184F}, .scattering = {0.13612F, 0.15836F, 0.227F}};
PRESET metal_medium_coefficients medium_cranberry_juice SOURCE(
    "Narasimhan 2006 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {39.437F, 94.223F, 124.26F}, .scattering = {0.10402F, 0.11646F, 0.078139F}};
PRESET metal_medium_coefficients medium_grape_juice SOURCE("Narasimhan 2006 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {104.04F, 239.58F, 293.25F}, .scattering = {0.05382F, 0.0F, 0.0F}};
PRESET metal_medium_coefficients medium_ruby_grapefruit_juice SOURCE(
    "Narasimhan 2006 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {85.867F, 183.14F, 252.62F}, .scattering = {11.002F, 10.927F, 11.036F}};
PRESET metal_medium_coefficients medium_white_grapefruit_juice SOURCE(
    "Narasimhan 2006 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {13.8F, 18.831F, 56.781F}, .scattering = {228.26F, 239.98F, 327.48F}};
PRESET metal_medium_coefficients medium_shampoo SOURCE("Narasimhan 2006 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {14.107F, 45.693F, 61.717F}, .scattering = {0.7176F, 0.8303F, 0.9016F}};
PRESET metal_medium_coefficients medium_strawberry_shampoo SOURCE(
    "Narasimhan 2006 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {14.49F, 57.96F, 75.823F}, .scattering = {0.15671F, 0.15947F, 0.01518F}};
PRESET metal_medium_coefficients medium_head_shoulders_shampoo SOURCE(
    "Narasimhan 2006 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {84.621F, 156.88F, 203.65F}, .scattering = {23.805F, 28.804F, 34.306F}};
PRESET metal_medium_coefficients medium_lemon_tea_powder SOURCE(
    "Narasimhan 2006 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {2428.8F, 4575.7F, 7212.7F}, .scattering = {40.224F, 45.264F, 51.081F}};
PRESET metal_medium_coefficients medium_orange_powder SOURCE(
    "Narasimhan 2006 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {1.449F, 3.441F, 7.863F}, .scattering = {0.15617F, 0.17482F, 0.1762F}};
PRESET metal_medium_coefficients medium_pink_lemonade_powder SOURCE(
    "Narasimhan 2006 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {1.165F, 2.366F, 3.195F}, .scattering = {0.12103F, 0.13073F, 0.12528F}};
PRESET metal_medium_coefficients medium_cappuccino_powder SOURCE(
    "Narasimhan 2006 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {35844.0F, 49547.0F, 61084.0F}, .scattering = {1843.6F, 2585.1F, 2166.2F}};
PRESET metal_medium_coefficients medium_salt_powder SOURCE(
    "Narasimhan 2006 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {284.15F, 325.7F, 341.48F}, .scattering = {27.333F, 32.451F, 31.979F}};
PRESET metal_medium_coefficients medium_sugar_powder SOURCE(
    "Narasimhan 2006 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {12.638F, 31.051F, 50.124F}, .scattering = {0.22272F, 0.25513F, 0.271F}};
PRESET metal_medium_coefficients medium_suisse_mocha_powder SOURCE(
    "Narasimhan 2006 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {17502.0F, 27004.0F, 35433.0F}, .scattering = {2797.9F, 3545.2F, 4336.5F}};
PRESET metal_medium_coefficients medium_pacific_ocean_surface_water SOURCE(
    "Narasimhan 2006 through pbrt-v4 src/pbrt/media.cpp") = {.absorption = {31.845F, 31.324F, 30.147F}, .scattering = {0.1764F, 0.32095F, 0.19617F}};

// --- [LOBES]

PRESET metal_measured_lobe lobe_alum_bronze SOURCE("MERL alum-bronze.binary, backscatter slice fit") = {.base = {0.019F, 0.014F, 0.009F}, .roughness = 0.159F, .haze = 0.943F, .haze_spread = 0.371F};
PRESET metal_measured_lobe lobe_alumina_oxide SOURCE(
    "MERL alumina-oxide.binary, backscatter slice fit") = {.base = {0.329F, 0.306F, 0.273F}, .roughness = 0.063F, .haze = 0.66F, .haze_spread = 0.054F};
PRESET metal_measured_lobe lobe_aluminium SOURCE("MERL aluminium.binary, backscatter slice fit") = {.base = {0.004F, 0.004F, 0.005F}, .roughness = 0.114F, .haze = 0.579F, .haze_spread = 0.222F};
PRESET metal_measured_lobe lobe_aventurnine SOURCE("MERL aventurnine.binary, backscatter slice fit") = {.base = {0.054F, 0.062F, 0.054F}, .roughness = 0.063F, .haze = 0.771F, .haze_spread = 0.117F};
PRESET metal_measured_lobe lobe_beige_fabric SOURCE("MERL beige-fabric.binary, backscatter slice fit") = {.base = {0.185F, 0.125F, 0.11F}, .roughness = 0.778F, .haze = 0.203F, .haze_spread = 1.0F};
PRESET metal_measured_lobe lobe_black_fabric SOURCE("MERL black-fabric.binary, backscatter slice fit") = {.base = {0.007F, 0.002F, 0.002F}, .roughness = 0.716F, .haze = 0.975F, .haze_spread = 0.718F};
PRESET metal_measured_lobe lobe_black_obsidian SOURCE("MERL black-obsidian.binary, backscatter slice fit") = {.base = {0.0F, 0.0F, 0.0F}, .roughness = 0.063F, .haze = 0.83F, .haze_spread = 0.064F};
PRESET metal_measured_lobe lobe_black_oxidized_steel SOURCE(
    "MERL black-oxidized-steel.binary, backscatter slice fit") = {.base = {0.008F, 0.006F, 0.005F}, .roughness = 0.471F, .haze = 0.824F, .haze_spread = 0.354F};
PRESET metal_measured_lobe lobe_black_phenolic SOURCE(
    "MERL black-phenolic.binary, backscatter slice fit") = {.base = {0.001F, 0.001F, 0.001F}, .roughness = 0.134F, .haze = 0.551F, .haze_spread = 0.174F};
PRESET metal_measured_lobe lobe_black_soft_plastic SOURCE(
    "MERL black-soft-plastic.binary, backscatter slice fit") = {.base = {0.001F, 0.001F, 0.001F}, .roughness = 0.605F, .haze = 0.331F, .haze_spread = 1.0F};
PRESET metal_measured_lobe lobe_blue_acrylic SOURCE("MERL blue-acrylic.binary, backscatter slice fit") = {.base = {0.012F, 0.036F, 0.106F}, .roughness = 0.081F, .haze = 0.625F, .haze_spread = 0.174F};
PRESET metal_measured_lobe lobe_blue_fabric SOURCE("MERL blue-fabric.binary, backscatter slice fit") = {.base = {0.014F, 0.016F, 0.04F}, .roughness = 0.778F, .haze = 0.549F, .haze_spread = 1.0F};
PRESET metal_measured_lobe lobe_blue_metallic_paint SOURCE(
    "MERL blue-metallic-paint.binary, backscatter slice fit") = {.base = {0.0F, 0.0F, 0.0F}, .roughness = 0.337F, .haze = 0.963F, .haze_spread = 0.145F};
PRESET metal_measured_lobe lobe_blue_metallic_paint_2 SOURCE(
    "MERL blue-metallic-paint2.binary, backscatter slice fit") = {.base = {0.002F, 0.002F, 0.004F}, .roughness = 0.088F, .haze = 0.595F, .haze_spread = 0.216F};
PRESET metal_measured_lobe lobe_blue_rubber SOURCE("MERL blue-rubber.binary, backscatter slice fit") = {.base = {0.036F, 0.071F, 0.149F}, .roughness = 0.433F, .haze = 0.919F, .haze_spread = 0.397F};
PRESET metal_measured_lobe lobe_brass SOURCE("MERL brass.binary, backscatter slice fit") = {.base = {0.005F, 0.004F, 0.003F}, .roughness = 0.104F, .haze = 0.475F, .haze_spread = 0.328F};
PRESET metal_measured_lobe lobe_cherry_235 SOURCE("MERL cherry-235.binary, backscatter slice fit") = {.base = {0.033F, 0.015F, 0.008F}, .roughness = 0.398F, .haze = 0.445F, .haze_spread = 1.0F};
PRESET metal_measured_lobe lobe_chrome SOURCE("MERL chrome.binary, backscatter slice fit") = {.base = {0.001F, 0.001F, 0.001F}, .roughness = 0.088F, .haze = 0.063F, .haze_spread = 0.378F};
PRESET metal_measured_lobe lobe_chrome_steel SOURCE("MERL chrome-steel.binary, backscatter slice fit") = {.base = {0.0F, 0.0F, 0.0F}, .roughness = 0.081F, .haze = 0.36F, .haze_spread = 0.345F};
PRESET metal_measured_lobe lobe_colonial_maple_223 SOURCE(
    "MERL colonial-maple-223.binary, backscatter slice fit") = {.base = {0.064F, 0.023F, 0.012F}, .roughness = 0.433F, .haze = 0.73F, .haze_spread = 0.858F};
PRESET metal_measured_lobe lobe_color_changing_paint_1 SOURCE(
    "MERL color-changing-paint1.binary, backscatter slice fit") = {.base = {0.0F, 0.001F, 0.0F}, .roughness = 0.204F, .haze = 0.537F, .haze_spread = 0.167F};
PRESET metal_measured_lobe lobe_color_changing_paint_2 SOURCE(
    "MERL color-changing-paint2.binary, backscatter slice fit") = {.base = {0.003F, 0.004F, 0.005F}, .roughness = 0.204F, .haze = 0.773F, .haze_spread = 0.133F};
PRESET metal_measured_lobe lobe_color_changing_paint_3 SOURCE(
    "MERL color-changing-paint3.binary, backscatter slice fit") = {.base = {0.001F, 0.001F, 0.0F}, .roughness = 0.173F, .haze = 0.767F, .haze_spread = 0.166F};
PRESET metal_measured_lobe lobe_dark_blue_paint SOURCE(
    "MERL dark-blue-paint.binary, backscatter slice fit") = {.base = {0.002F, 0.004F, 0.018F}, .roughness = 0.605F, .haze = 0.614F, .haze_spread = 0.61F};
PRESET metal_measured_lobe lobe_dark_red_paint SOURCE(
    "MERL dark-red-paint.binary, backscatter slice fit") = {.base = {0.232F, 0.032F, 0.003F}, .roughness = 0.557F, .haze = 0.965F, .haze_spread = 0.358F};
PRESET metal_measured_lobe lobe_dark_specular_fabric SOURCE(
    "MERL dark-specular-fabric.binary, backscatter slice fit") = {.base = {0.013F, 0.005F, 0.003F}, .roughness = 0.512F, .haze = 0.857F, .haze_spread = 0.417F};
PRESET metal_measured_lobe lobe_delrin SOURCE("MERL delrin.binary, backscatter slice fit") = {.base = {0.268F, 0.253F, 0.21F}, .roughness = 0.31F, .haze = 0.932F, .haze_spread = 0.428F};
PRESET metal_measured_lobe lobe_fruitwood_241 SOURCE(
    "MERL fruitwood-241.binary, backscatter slice fit") = {.base = {0.056F, 0.041F, 0.024F}, .roughness = 0.285F, .haze = 0.411F, .haze_spread = 0.207F};
PRESET metal_measured_lobe lobe_gold_metallic_paint SOURCE(
    "MERL gold-metallic-paint.binary, backscatter slice fit") = {.base = {0.0F, 0.0F, 0.0F}, .roughness = 0.433F, .haze = 0.06F, .haze_spread = 0.218F};
PRESET metal_measured_lobe lobe_gold_metallic_paint_2 SOURCE(
    "MERL gold-metallic-paint2.binary, backscatter slice fit") = {.base = {0.025F, 0.019F, 0.011F}, .roughness = 0.063F, .haze = 0.986F, .haze_spread = 0.324F};
PRESET metal_measured_lobe lobe_gold_metallic_paint_3 SOURCE(
    "MERL gold-metallic-paint3.binary, backscatter slice fit") = {.base = {0.014F, 0.008F, 0.004F}, .roughness = 0.124F, .haze = 0.56F, .haze_spread = 0.277F};
PRESET metal_measured_lobe lobe_gold_paint SOURCE("MERL gold-paint.binary, backscatter slice fit") = {.base = {0.11F, 0.051F, 0.022F}, .roughness = 0.398F, .haze = 0.67F, .haze_spread = 0.344F};
PRESET metal_measured_lobe lobe_gray_plastic SOURCE("MERL gray-plastic.binary, backscatter slice fit") = {.base = {0.104F, 0.105F, 0.096F}, .roughness = 0.134F, .haze = 0.805F, .haze_spread = 0.174F};
PRESET metal_measured_lobe lobe_grease_covered_steel SOURCE(
    "MERL grease-covered-steel.binary, backscatter slice fit") = {.base = {0.001F, 0.001F, 0.001F}, .roughness = 0.104F, .haze = 0.355F, .haze_spread = 0.26F};
PRESET metal_measured_lobe lobe_green_acrylic SOURCE(
    "MERL green-acrylic.binary, backscatter slice fit") = {.base = {0.016F, 0.074F, 0.041F}, .roughness = 0.088F, .haze = 0.579F, .haze_spread = 0.146F};
PRESET metal_measured_lobe lobe_green_fabric SOURCE("MERL green-fabric.binary, backscatter slice fit") = {.base = {0.029F, 0.025F, 0.029F}, .roughness = 0.716F, .haze = 0.773F, .haze_spread = 0.718F};
PRESET metal_measured_lobe lobe_green_latex SOURCE("MERL green-latex.binary, backscatter slice fit") = {.base = {0.048F, 0.064F, 0.03F}, .roughness = 0.658F, .haze = 0.861F, .haze_spread = 0.549F};
PRESET metal_measured_lobe lobe_green_metallic_paint SOURCE(
    "MERL green-metallic-paint.binary, backscatter slice fit") = {.base = {0.001F, 0.0F, 0.005F}, .roughness = 0.398F, .haze = 0.828F, .haze_spread = 0.189F};
PRESET metal_measured_lobe lobe_green_metallic_paint_2 SOURCE(
    "MERL green-metallic-paint2.binary, backscatter slice fit") = {.base = {0.001F, 0.003F, 0.001F}, .roughness = 0.124F, .haze = 0.534F, .haze_spread = 0.244F};
PRESET metal_measured_lobe lobe_green_plastic SOURCE(
    "MERL green-plastic.binary, backscatter slice fit") = {.base = {0.015F, 0.087F, 0.096F}, .roughness = 0.063F, .haze = 0.758F, .haze_spread = 0.102F};
PRESET metal_measured_lobe lobe_hematite SOURCE("MERL hematite.binary, backscatter slice fit") = {.base = {0.003F, 0.002F, 0.002F}, .roughness = 0.114F, .haze = 0.565F, .haze_spread = 0.252F};
PRESET metal_measured_lobe lobe_ipswich_pine_221 SOURCE(
    "MERL ipswich-pine-221.binary, backscatter slice fit") = {.base = {0.04F, 0.014F, 0.004F}, .roughness = 0.366F, .haze = 0.589F, .haze_spread = 1.0F};
PRESET metal_measured_lobe lobe_light_brown_fabric SOURCE(
    "MERL light-brown-fabric.binary, backscatter slice fit") = {.base = {0.034F, 0.013F, 0.007F}, .roughness = 0.778F, .haze = 0.864F, .haze_spread = 1.0F};
PRESET metal_measured_lobe lobe_light_red_paint SOURCE(
    "MERL light-red-paint.binary, backscatter slice fit") = {.base = {0.42F, 0.033F, 0.002F}, .roughness = 0.605F, .haze = 0.236F, .haze_spread = 1.0F};
PRESET metal_measured_lobe lobe_maroon_plastic SOURCE(
    "MERL maroon-plastic.binary, backscatter slice fit") = {.base = {0.194F, 0.036F, 0.034F}, .roughness = 0.063F, .haze = 0.725F, .haze_spread = 0.117F};
PRESET metal_measured_lobe lobe_natural_209 SOURCE("MERL natural-209.binary, backscatter slice fit") = {.base = {0.068F, 0.019F, 0.008F}, .roughness = 0.366F, .haze = 0.747F, .haze_spread = 1.0F};
PRESET metal_measured_lobe lobe_neoprene_rubber SOURCE(
    "MERL neoprene-rubber.binary, backscatter slice fit") = {.base = {0.248F, 0.206F, 0.18F}, .roughness = 0.366F, .haze = 0.808F, .haze_spread = 0.551F};
PRESET metal_measured_lobe lobe_nickel SOURCE("MERL nickel.binary, backscatter slice fit") = {.base = {0.0F, 0.0F, 0.0F}, .roughness = 0.104F, .haze = 0.996F, .haze_spread = 0.176F};
PRESET metal_measured_lobe lobe_nylon SOURCE("MERL nylon.binary, backscatter slice fit") = {.base = {0.201F, 0.213F, 0.195F}, .roughness = 0.104F, .haze = 0.994F, .haze_spread = 0.229F};
PRESET metal_measured_lobe lobe_orange_paint SOURCE("MERL orange-paint.binary, backscatter slice fit") = {.base = {0.398F, 0.124F, 0.002F}, .roughness = 0.658F, .haze = 0.293F, .haze_spread = 0.765F};
PRESET metal_measured_lobe lobe_pearl_paint SOURCE("MERL pearl-paint.binary, backscatter slice fit") = {.base = {0.14F, 0.136F, 0.122F}, .roughness = 0.512F, .haze = 0.128F, .haze_spread = 1.0F};
PRESET metal_measured_lobe lobe_pickled_oak_260 SOURCE(
    "MERL pickled-oak-260.binary, backscatter slice fit") = {.base = {0.143F, 0.103F, 0.081F}, .roughness = 0.366F, .haze = 0.834F, .haze_spread = 1.0F};
PRESET metal_measured_lobe lobe_pink_fabric SOURCE("MERL pink-fabric.binary, backscatter slice fit") = {.base = {0.252F, 0.187F, 0.18F}, .roughness = 0.778F, .haze = 0.395F, .haze_spread = 1.0F};
PRESET metal_measured_lobe lobe_pink_fabric_2 SOURCE("MERL pink-fabric2.binary, backscatter slice fit") = {.base = {0.178F, 0.046F, 0.042F}, .roughness = 0.204F, .haze = 1.0F, .haze_spread = 0.643F};
PRESET metal_measured_lobe lobe_pink_felt SOURCE("MERL pink-felt.binary, backscatter slice fit") = {.base = {0.251F, 0.175F, 0.171F}, .roughness = 0.716F, .haze = 0.109F, .haze_spread = 0.718F};
PRESET metal_measured_lobe lobe_pink_jasper SOURCE("MERL pink-jasper.binary, backscatter slice fit") = {.base = {0.232F, 0.143F, 0.113F}, .roughness = 0.069F, .haze = 0.89F, .haze_spread = 0.128F};
PRESET metal_measured_lobe lobe_pink_plastic SOURCE("MERL pink-plastic.binary, backscatter slice fit") = {.base = {0.343F, 0.085F, 0.062F}, .roughness = 0.471F, .haze = 0.89F, .haze_spread = 1.0F};
PRESET metal_measured_lobe lobe_polyethylene SOURCE("MERL polyethylene.binary, backscatter slice fit") = {.base = {0.185F, 0.224F, 0.224F}, .roughness = 0.605F, .haze = 0.698F, .haze_spread = 0.797F};
PRESET metal_measured_lobe lobe_polyurethane_foam SOURCE(
    "MERL polyurethane-foam.binary, backscatter slice fit") = {.base = {0.067F, 0.019F, 0.013F}, .roughness = 0.778F, .haze = 0.976F, .haze_spread = 1.0F};
PRESET metal_measured_lobe lobe_pure_rubber SOURCE("MERL pure-rubber.binary, backscatter slice fit") = {.base = {0.283F, 0.248F, 0.222F}, .roughness = 0.433F, .haze = 0.965F, .haze_spread = 0.498F};
PRESET metal_measured_lobe lobe_purple_paint SOURCE("MERL purple-paint.binary, backscatter slice fit") = {.base = {0.279F, 0.031F, 0.025F}, .roughness = 0.262F, .haze = 0.596F, .haze_spread = 0.399F};
PRESET metal_measured_lobe lobe_pvc SOURCE("MERL pvc.binary, backscatter slice fit") = {.base = {0.032F, 0.035F, 0.04F}, .roughness = 0.134F, .haze = 0.915F, .haze_spread = 0.148F};
PRESET metal_measured_lobe lobe_red_fabric SOURCE("MERL red-fabric.binary, backscatter slice fit") = {.base = {0.157F, 0.02F, 0.0F}, .roughness = 0.337F, .haze = 0.987F, .haze_spread = 0.665F};
PRESET metal_measured_lobe lobe_red_fabric_2 SOURCE("MERL red-fabric2.binary, backscatter slice fit") = {.base = {0.127F, 0.015F, 0.002F}, .roughness = 0.716F, .haze = 0.853F, .haze_spread = 1.0F};
PRESET metal_measured_lobe lobe_red_metallic_paint SOURCE(
    "MERL red-metallic-paint.binary, backscatter slice fit") = {.base = {0.007F, 0.001F, 0.0F}, .roughness = 0.104F, .haze = 0.617F, .haze_spread = 0.229F};
PRESET metal_measured_lobe lobe_red_phenolic SOURCE("MERL red-phenolic.binary, backscatter slice fit") = {.base = {0.167F, 0.024F, 0.008F}, .roughness = 0.124F, .haze = 0.725F, .haze_spread = 0.184F};
PRESET metal_measured_lobe lobe_red_plastic SOURCE("MERL red-plastic.binary, backscatter slice fit") = {.base = {0.251F, 0.038F, 0.012F}, .roughness = 0.557F, .haze = 0.214F, .haze_spread = 1.0F};
PRESET metal_measured_lobe lobe_red_specular_plastic SOURCE(
    "MERL red-specular-plastic.binary, backscatter slice fit") = {.base = {0.255F, 0.037F, 0.018F}, .roughness = 0.081F, .haze = 0.556F, .haze_spread = 0.134F};
PRESET metal_measured_lobe lobe_silicon_nitrade SOURCE(
    "MERL silicon-nitrade.binary, backscatter slice fit") = {.base = {0.007F, 0.007F, 0.007F}, .roughness = 0.069F, .haze = 0.728F, .haze_spread = 0.111F};
PRESET metal_measured_lobe lobe_silver_metallic_paint SOURCE(
    "MERL silver-metallic-paint.binary, backscatter slice fit") = {.base = {0.0F, 0.0F, 0.0F}, .roughness = 0.398F, .haze = 0.122F, .haze_spread = 0.189F};
PRESET metal_measured_lobe lobe_silver_metallic_paint_2 SOURCE(
    "MERL silver-metallic-paint2.binary, backscatter slice fit") = {.base = {0.029F, 0.031F, 0.032F}, .roughness = 0.337F, .haze = 0.905F, .haze_spread = 0.145F};
PRESET metal_measured_lobe lobe_silver_paint SOURCE("MERL silver-paint.binary, backscatter slice fit") = {.base = {0.134F, 0.103F, 0.087F}, .roughness = 0.173F, .haze = 0.998F, .haze_spread = 0.361F};
PRESET metal_measured_lobe lobe_special_walnut_224 SOURCE(
    "MERL special-walnut-224.binary, backscatter slice fit") = {.base = {0.009F, 0.004F, 0.002F}, .roughness = 0.398F, .haze = 0.874F, .haze_spread = 0.263F};
PRESET metal_measured_lobe lobe_specular_black_phenolic SOURCE(
    "MERL specular-black-phenolic.binary, backscatter slice fit") = {.base = {0.002F, 0.003F, 0.003F}, .roughness = 0.063F, .haze = 0.647F, .haze_spread = 0.102F};
PRESET metal_measured_lobe lobe_specular_blue_phenolic SOURCE(
    "MERL specular-blue-phenolic.binary, backscatter slice fit") = {.base = {0.005F, 0.014F, 0.034F}, .roughness = 0.063F, .haze = 0.719F, .haze_spread = 0.076F};
PRESET metal_measured_lobe lobe_specular_green_phenolic SOURCE(
    "MERL specular-green-phenolic.binary, backscatter slice fit") = {.base = {0.007F, 0.027F, 0.024F}, .roughness = 0.063F, .haze = 0.719F, .haze_spread = 0.076F};
PRESET metal_measured_lobe lobe_specular_maroon_phenolic SOURCE(
    "MERL specular-maroon-phenolic.binary, backscatter slice fit") = {.base = {0.155F, 0.027F, 0.008F}, .roughness = 0.063F, .haze = 0.71F, .haze_spread = 0.076F};
PRESET metal_measured_lobe lobe_specular_orange_phenolic SOURCE(
    "MERL specular-orange-phenolic.binary, backscatter slice fit") = {.base = {0.332F, 0.053F, 0.006F}, .roughness = 0.069F, .haze = 0.596F, .haze_spread = 0.145F};
PRESET metal_measured_lobe lobe_specular_red_phenolic SOURCE(
    "MERL specular-red-phenolic.binary, backscatter slice fit") = {.base = {0.313F, 0.035F, 0.01F}, .roughness = 0.063F, .haze = 0.737F, .haze_spread = 0.076F};
PRESET metal_measured_lobe lobe_specular_violet_phenolic SOURCE(
    "MERL specular-violet-phenolic.binary, backscatter slice fit") = {.base = {0.07F, 0.018F, 0.022F}, .roughness = 0.063F, .haze = 0.7F, .haze_spread = 0.076F};
PRESET metal_measured_lobe lobe_specular_white_phenolic SOURCE(
    "MERL specular-white-phenolic.binary, backscatter slice fit") = {.base = {0.286F, 0.24F, 0.132F}, .roughness = 0.063F, .haze = 0.571F, .haze_spread = 0.064F};
PRESET metal_measured_lobe lobe_specular_yellow_phenolic SOURCE(
    "MERL specular-yellow-phenolic.binary, backscatter slice fit") = {.base = {0.316F, 0.14F, 0.016F}, .roughness = 0.063F, .haze = 0.72F, .haze_spread = 0.088F};
PRESET metal_measured_lobe lobe_ss_440 SOURCE("MERL ss440.binary, backscatter slice fit") = {.base = {0.002F, 0.002F, 0.002F}, .roughness = 0.081F, .haze = 0.19F, .haze_spread = 0.197F};
PRESET metal_measured_lobe lobe_steel SOURCE("MERL steel.binary, backscatter slice fit") = {.base = {0.002F, 0.001F, 0.001F}, .roughness = 0.081F, .haze = 0.234F, .haze_spread = 0.197F};
PRESET metal_measured_lobe lobe_teflon SOURCE("MERL teflon.binary, backscatter slice fit") = {.base = {0.291F, 0.28F, 0.26F}, .roughness = 0.337F, .haze = 0.986F, .haze_spread = 0.484F};
PRESET metal_measured_lobe lobe_tungsten_carbide SOURCE(
    "MERL tungsten-carbide.binary, backscatter slice fit") = {.base = {0.001F, 0.001F, 0.001F}, .roughness = 0.081F, .haze = 0.091F, .haze_spread = 0.383F};
PRESET metal_measured_lobe lobe_two_layer_gold SOURCE(
    "MERL two-layer-gold.binary, backscatter slice fit") = {.base = {0.016F, 0.011F, 0.005F}, .roughness = 0.075F, .haze = 0.989F, .haze_spread = 0.35F};
PRESET metal_measured_lobe lobe_two_layer_silver SOURCE(
    "MERL two-layer-silver.binary, backscatter slice fit") = {.base = {0.028F, 0.03F, 0.031F}, .roughness = 0.075F, .haze = 0.988F, .haze_spread = 0.35F};
PRESET metal_measured_lobe lobe_violet_acrylic SOURCE(
    "MERL violet-acrylic.binary, backscatter slice fit") = {.base = {0.041F, 0.011F, 0.017F}, .roughness = 0.081F, .haze = 0.944F, .haze_spread = 0.31F};
PRESET metal_measured_lobe lobe_violet_rubber SOURCE(
    "MERL violet-rubber.binary, backscatter slice fit") = {.base = {0.222F, 0.051F, 0.107F}, .roughness = 0.366F, .haze = 0.867F, .haze_spread = 0.551F};
PRESET metal_measured_lobe lobe_white_acrylic SOURCE(
    "MERL white-acrylic.binary, backscatter slice fit") = {.base = {0.325F, 0.312F, 0.278F}, .roughness = 0.063F, .haze = 0.912F, .haze_spread = 0.15F};
PRESET metal_measured_lobe lobe_white_diffuse_bball SOURCE(
    "MERL white-diffuse-bball.binary, backscatter slice fit") = {.base = {0.288F, 0.236F, 0.16F}, .roughness = 0.337F, .haze = 0.966F, .haze_spread = 0.571F};
PRESET metal_measured_lobe lobe_white_fabric SOURCE("MERL white-fabric.binary, backscatter slice fit") = {.base = {0.279F, 0.19F, 0.108F}, .roughness = 0.716F, .haze = 0.396F, .haze_spread = 1.0F};
PRESET metal_measured_lobe lobe_white_fabric_2 SOURCE(
    "MERL white-fabric2.binary, backscatter slice fit") = {.base = {0.046F, 0.04F, 0.049F}, .roughness = 0.716F, .haze = 0.809F, .haze_spread = 0.718F};
PRESET metal_measured_lobe lobe_white_marble SOURCE("MERL white-marble.binary, backscatter slice fit") = {.base = {0.24F, 0.228F, 0.199F}, .roughness = 0.104F, .haze = 0.689F, .haze_spread = 0.153F};
PRESET metal_measured_lobe lobe_white_paint SOURCE("MERL white-paint.binary, backscatter slice fit") = {.base = {0.335F, 0.332F, 0.325F}, .roughness = 0.285F, .haze = 0.925F, .haze_spread = 0.448F};
PRESET metal_measured_lobe lobe_yellow_matte_plastic SOURCE(
    "MERL yellow-matte-plastic.binary, backscatter slice fit") = {.base = {0.281F, 0.109F, 0.02F}, .roughness = 0.173F, .haze = 0.893F, .haze_spread = 0.199F};
PRESET metal_measured_lobe lobe_yellow_paint SOURCE("MERL yellow-paint.binary, backscatter slice fit") = {.base = {0.287F, 0.176F, 0.024F}, .roughness = 0.337F, .haze = 0.999F, .haze_spread = 0.571F};
PRESET metal_measured_lobe lobe_yellow_phenolic SOURCE(
    "MERL yellow-phenolic.binary, backscatter slice fit") = {.base = {0.281F, 0.202F, 0.089F}, .roughness = 0.075F, .haze = 0.845F, .haze_spread = 0.14F};
PRESET metal_measured_lobe lobe_yellow_plastic SOURCE(
    "MERL yellow-plastic.binary, backscatter slice fit") = {.base = {0.219F, 0.184F, 0.04F}, .roughness = 0.433F, .haze = 0.9F, .haze_spread = 0.397F};

// --- [COLORS]

PRESET metal_measured_color color_construction_concrete SOURCE(
    "ECOSTRESS, 5 samples: 0598uuucnc, 0092uuu_cnc, 0397uuucnc, 0424uuucnc, 0432uuucnc") = {.mean = {0.3412F, 0.296F, 0.2452F}, .deviation = {0.024F, 0.0453F, 0.0521F}, .samples = 5U};
PRESET metal_measured_color color_asphaltic_concrete SOURCE("ECOSTRESS manmade.concrete.pavingconcrete.solid.all.0425uuuasp.jhu.becknic") = {.mean = {0.2198F, 0.1744F, 0.1343F}, .samples = 1U};
PRESET metal_measured_color color_red_smooth_faced_brick SOURCE(
    "ECOSTRESS manmade.generalconstructionmaterial.brick.solid.all.0097uuubrk.jhu.becknic") = {.mean = {0.2251F, 0.1318F, 0.1001F}, .samples = 1U};
PRESET metal_measured_color color_weathered_red_brick SOURCE(
    "ECOSTRESS manmade.generalconstructionmaterial.brick.solid.all.0412uuubrk.jhu.becknic") = {.mean = {0.206F, 0.0651F, 0.0325F}, .samples = 1U};
PRESET metal_measured_color color_bare_red_brick SOURCE("ECOSTRESS manmade.generalconstructionmaterial.brick.solid.all.0413uuubrk.jhu.becknic") = {.mean = {0.2114F, 0.0705F, 0.0376F}, .samples = 1U};
PRESET metal_measured_color color_ashen_cinders SOURCE("ECOSTRESS manmade.generalconstructionmaterial.cinder.solid.all.0101uuucin.jhu.becknic") = {.mean = {0.044F, 0.0408F, 0.0368F}, .samples = 1U};
PRESET metal_measured_color color_plate_window_glass SOURCE(
    "ECOSTRESS manmade.generalconstructionmaterial.glas.solid.all.0796uuugls.jhu.becknic") = {.mean = {0.1061F, 0.1144F, 0.118F}, .samples = 1U};
PRESET metal_measured_color color_white_marble SOURCE("ECOSTRESS, 2 samples: 0722uuumbl, marble6") = {.mean = {0.8291F, 0.8083F, 0.7372F}, .deviation = {0.0018F, 0.0303F, 0.0879F}, .samples = 2U};
PRESET metal_measured_color color_olive_green_gloss_paint SOURCE(
    "ECOSTRESS, 2 samples: 0385uuupnt, 0386uuupnt") = {.mean = {0.0988F, 0.1934F, 0.1011F}, .deviation = {0.0008F, 0.0013F, 0.0007F}, .samples = 2U};
PRESET metal_measured_color color_black_gloss_paint SOURCE(
    "ECOSTRESS, 3 samples: 0402uuupnt, 0403uuupnt, 0405uuupnt") = {.mean = {0.038F, 0.0395F, 0.0381F}, .deviation = {0.003F, 0.0033F, 0.0056F}, .samples = 3U};
PRESET metal_measured_color color_black_paint SOURCE("ECOSTRESS manmade.generalconstructionmaterial.paint.solid.all.0406uuupnt.jhu.becknic") = {.mean = {0.0356F, 0.0358F, 0.0335F}, .samples = 1U};
PRESET metal_measured_color color_olive_green_paint SOURCE(
    "ECOSTRESS, 2 samples: 0407uuupnt, 0408uuupnt") = {.mean = {0.0981F, 0.195F, 0.1041F}, .deviation = {0.0041F, 0.0053F, 0.0038F}, .samples = 2U};
PRESET metal_measured_color color_pine_wood SOURCE("ECOSTRESS, 2 samples: 0404uuuwod, 0410uuuwod") = {.mean = {0.7232F, 0.4634F, 0.2153F}, .deviation = {0.038F, 0.0203F, 0.0032F}, .samples = 2U};
PRESET metal_measured_color color_construction_asphalt SOURCE(
    "ECOSTRESS, 3 samples: 0095uuuasp, 0096uuuasp, 0674uuuasp") = {.mean = {0.0842F, 0.0724F, 0.0587F}, .deviation = {0.0046F, 0.0026F, 0.0097F}, .samples = 3U};
PRESET metal_measured_color color_construction_tar SOURCE(
    "ECOSTRESS, 2 samples: 0099uuutar, 0100uuutar") = {.mean = {0.0596F, 0.0622F, 0.0654F}, .deviation = {0.0143F, 0.0153F, 0.019F}, .samples = 2U};
PRESET metal_measured_color color_aluminum SOURCE("ECOSTRESS manmade.roofingmaterial.metal.solid.all.0384uuualm.jhu.becknic") = {.mean = {0.5275F, 0.4961F, 0.4418F}, .samples = 1U};
PRESET metal_measured_color color_galvanized_steel_rusted SOURCE("ECOSTRESS manmade.roofingmaterial.metal.solid.all.0525uuustla.jhu.becknic") = {.mean = {0.092F, 0.0356F, 0.0213F}, .samples = 1U};
PRESET metal_measured_color color_galvanized_steel SOURCE("ECOSTRESS manmade.roofingmaterial.metal.solid.all.0525uuustlb.jhu.becknic") = {.mean = {0.2821F, 0.3034F, 0.2973F}, .samples = 1U};
PRESET metal_measured_color color_galvanized_steel_oxidized SOURCE("ECOSTRESS manmade.roofingmaterial.metal.solid.all.0526uuustla.jhu.becknic") = {.mean = {0.2364F, 0.2642F, 0.2841F}, .samples = 1U};
PRESET metal_measured_color color_copper_tarnished SOURCE("ECOSTRESS manmade.roofingmaterial.metal.solid.all.0681uuucop.jhu.becknic") = {.mean = {0.178F, 0.1531F, 0.12F}, .samples = 1U};
PRESET metal_measured_color color_copper_bare SOURCE("ECOSTRESS manmade.roofingmaterial.metal.solid.all.0682uuucop.jhu.becknic") = {.mean = {0.3865F, 0.1525F, 0.0566F}, .samples = 1U};
PRESET metal_measured_color color_copper_green SOURCE("ECOSTRESS manmade.roofingmaterial.metal.solid.all.0692uuucop.jhu.becknic") = {.mean = {0.2944F, 0.4096F, 0.3211F}, .samples = 1U};
PRESET metal_measured_color color_black_tar_paper SOURCE(
    "ECOSTRESS, 2 samples: 0522uuutar, 0523uuutar") = {.mean = {0.0343F, 0.0334F, 0.0326F}, .deviation = {0.0107F, 0.0119F, 0.0132F}, .samples = 2U};
PRESET metal_measured_color color_asphalt_shingle SOURCE("ECOSTRESS manmade.roofingmaterial.roofingshingle.solid.all.0490uuuasp.jhu.becknic") = {.mean = {0.3077F, 0.3013F, 0.2859F}, .samples = 1U};
PRESET metal_measured_color color_white_rubberized_coating SOURCE("ECOSTRESS manmade.roofingmaterial.rubber.solid.all.0795uuurbr.jhu.becknic") = {.mean = {0.5642F, 0.511F, 0.4134F}, .samples = 1U};
PRESET metal_measured_color color_black_rubber SOURCE("ECOSTRESS manmade.roofingmaterial.rubber.solid.all.0833uuurbr.jhu.becknic") = {.mean = {0.0633F, 0.0622F, 0.0596F}, .samples = 1U};
PRESET metal_measured_color color_white_fiberglass_rubber SOURCE("ECOSTRESS manmade.roofingmaterial.rubber.solid.all.0834uuurbr.jhu.becknic") = {.mean = {0.6969F, 0.6529F, 0.5633F}, .samples = 1U};
PRESET metal_measured_color color_asphalt_roofing_shingle SOURCE("ECOSTRESS manmade.roofingmaterial.shingle.solid.all.0597uuuasp.jhu.becknic") = {.mean = {0.2966F, 0.275F, 0.2411F}, .samples = 1U};
PRESET metal_measured_color color_reddish_asphalt_roofing_shingle SOURCE(
    "ECOSTRESS manmade.roofingmaterial.shingle.solid.all.0672uuuasp.jhu.becknic") = {.mean = {0.0601F, 0.0382F, 0.0311F}, .samples = 1U};
PRESET metal_measured_color color_slate_stone_shingle SOURCE("ECOSTRESS manmade.roofingmaterial.shingle.solid.all.0680uuusto.jhu.becknic") = {.mean = {0.184F, 0.17F, 0.1591F}, .samples = 1U};
PRESET metal_measured_color color_reddish_asphalt_shingle SOURCE("ECOSTRESS manmade.roofingmaterial.shingle.solid.all.0683uuuasp.jhu.becknic") = {.mean = {0.1997F, 0.0719F, 0.0545F}, .samples = 1U};
PRESET metal_measured_color color_terra_cotta_tiles SOURCE("ECOSTRESS manmade.roofingmaterial.tile.solid.all.0484uuupot.jhu.becknic") = {.mean = {0.147F, 0.1098F, 0.085F}, .samples = 1U};
PRESET metal_measured_color color_abies_concolor_bark SOURCE("ECOSTRESS, 2 samples: vh311, vh315") = {.mean = {0.1305F, 0.1017F, 0.0736F}, .deviation = {0.0457F, 0.032F, 0.022F}, .samples = 2U};
PRESET metal_measured_color color_acer_rubrum_bark SOURCE("ECOSTRESS, 2 samples: acru-1-81, acru-2-82") = {.mean = {0.1804F, 0.1555F, 0.1128F}, .deviation = {0.0767F, 0.064F, 0.0525F}, .samples = 2U};
PRESET metal_measured_color color_betula_papyrifera_bark SOURCE(
    "ECOSTRESS, 2 samples: bepa-1-85, bepa-2-86") = {.mean = {0.5454F, 0.4993F, 0.4323F}, .deviation = {0.0054F, 0.0051F, 0.0131F}, .samples = 2U};
PRESET metal_measured_color color_calocedrus_decurrens_bark SOURCE("ECOSTRESS, 2 samples: vh312, vh316") = {.mean = {0.2686F, 0.1935F, 0.1424F}, .deviation = {0.01F, 0.0092F, 0.0142F}, .samples = 2U};
PRESET metal_measured_color color_pinus_coulteri_bark SOURCE(
    "ECOSTRESS, 3 samples: vh342, vh343, vh344") = {.mean = {0.0984F, 0.0777F, 0.0568F}, .deviation = {0.0207F, 0.0123F, 0.0027F}, .samples = 3U};
PRESET metal_measured_color color_pinus_lambertiana_bark SOURCE(
    "ECOSTRESS nonphotosyntheticvegetation.bark.pinus.lambertiana.vswir.vh317.ucsb.asd") = {.mean = {0.1261F, 0.092F, 0.0717F}, .samples = 1U};
PRESET metal_measured_color color_pinus_ponderosa_bark SOURCE("ECOSTRESS, 2 samples: vh313, vh314") = {.mean = {0.2258F, 0.1938F, 0.1666F}, .deviation = {0.0551F, 0.0421F, 0.0342F}, .samples = 2U};
PRESET metal_measured_color color_pinus_strobus_bark SOURCE(
    "ECOSTRESS, 2 samples: pist-1-83, pist-2-84") = {.mean = {0.1348F, 0.0924F, 0.0693F}, .deviation = {0.0062F, 0.0134F, 0.0139F}, .samples = 2U};
PRESET metal_measured_color color_quercus_rubra_bark SOURCE(
    "ECOSTRESS, 2 samples: quru-1-79, quru-2-80") = {.mean = {0.0982F, 0.0848F, 0.0594F}, .deviation = {0.0293F, 0.0296F, 0.0288F}, .samples = 2U};
PRESET metal_measured_color color_rhyolite SOURCE(
    "ECOSTRESS, 24 samples: ap-936-10, ap-936-185, ap-936-186, ap-936-193b, ap-936-194, ap-937-100, ap-937-168, ap-937-182, ap-937-200, ap-938-226, ap-938-90, ap-938-91, ap-938-93, ap-939-212b, "
    "ap-939-214, ap-939-220a, ap-939-221, ap-939-223, ap-960-134, ap-961-149, ap-980-121, ap-981-175, ap-981-176, rhyolite_h1") = {
    .mean = {0.395F, 0.3157F, 0.2288F}, .deviation = {0.1349F, 0.1309F, 0.1126F}, .samples = 24U
};
PRESET metal_measured_color color_aplite SOURCE("ECOSTRESS rock.igneous.felsic.solid.all.aplite_h1.jhu.becknic") = {.mean = {0.5127F, 0.4891F, 0.423F}, .samples = 1U};
PRESET metal_measured_color color_altered_volcanic_tuff SOURCE(
    "ECOSTRESS, 8 samples: cup1, cup2, cup3, cup4, cup5, cup6, cup7, cup8") = {.mean = {0.4187F, 0.3454F, 0.2812F}, .deviation = {0.0869F, 0.1023F, 0.0928F}, .samples = 8U};
PRESET metal_measured_color color_alkalic_granite SOURCE("ECOSTRESS rock.igneous.felsic.solid.all.granite_h1.jhu.becknic") = {.mean = {0.1679F, 0.1708F, 0.1517F}, .samples = 1U};
PRESET metal_measured_color color_granite SOURCE(
    "ECOSTRESS, 3 samples: granite_h2, granite_h3, granite_h5") = {.mean = {0.2725F, 0.2238F, 0.1876F}, .deviation = {0.0584F, 0.0443F, 0.0455F}, .samples = 3U};
PRESET metal_measured_color color_augite_hypersthene_andesite SOURCE(
    "ECOSTRESS, 2 samples: andesite_h1, andesite_h2") = {.mean = {0.1426F, 0.1414F, 0.1332F}, .deviation = {0.1037F, 0.1042F, 0.1004F}, .samples = 2U};
PRESET metal_measured_color color_basaltic_andesite SOURCE("ECOSTRESS rock.igneous.intermediate.solid.all.andesite_h4.jhu.becknic") = {.mean = {0.1138F, 0.1061F, 0.0948F}, .samples = 1U};
PRESET metal_measured_color color_diorite SOURCE("ECOSTRESS rock.igneous.intermediate.solid.all.diorite_h1.jhu.becknic") = {.mean = {0.1059F, 0.1162F, 0.1079F}, .samples = 1U};
PRESET metal_measured_color color_granodiorite SOURCE(
    "ECOSTRESS, 2 samples: granodior_h1, granodior_h2") = {.mean = {0.1489F, 0.146F, 0.1288F}, .deviation = {0.0479F, 0.0537F, 0.0568F}, .samples = 2U};
PRESET metal_measured_color color_monzonite SOURCE("ECOSTRESS rock.igneous.intermediate.solid.all.monzonite_h1.jhu.becknic") = {.mean = {0.2966F, 0.2792F, 0.2303F}, .samples = 1U};
PRESET metal_measured_color color_rhyolitic_obsidian SOURCE("ECOSTRESS rock.igneous.intermediate.solid.all.obsidian_h1.jhu.becknic") = {.mean = {0.0518F, 0.0514F, 0.0577F}, .samples = 1U};
PRESET metal_measured_color color_quartz_monzonite SOURCE("ECOSTRESS rock.igneous.intermediate.solid.all.qmonzonite_h1.jhu.becknic") = {.mean = {0.3267F, 0.2767F, 0.1939F}, .samples = 1U};
PRESET metal_measured_color color_alkalic_syenite SOURCE("ECOSTRESS rock.igneous.intermediate.solid.all.syenite_h1.jhu.becknic") = {.mean = {0.1561F, 0.1457F, 0.1211F}, .samples = 1U};
PRESET metal_measured_color color_nepheline_syenite SOURCE("ECOSTRESS rock.igneous.intermediate.solid.all.syenite_h2.jhu.becknic") = {.mean = {0.3925F, 0.3858F, 0.3438F}, .samples = 1U};
PRESET metal_measured_color color_tonalite SOURCE("ECOSTRESS rock.igneous.intermediate.solid.all.tonalite_h1.jhu.becknic") = {.mean = {0.2452F, 0.2483F, 0.2246F}, .samples = 1U};
PRESET metal_measured_color color_anorthosite SOURCE("ECOSTRESS rock.igneous.mafic.solid.all.anorthos_h1.jhu.becknic") = {.mean = {0.1602F, 0.1694F, 0.1592F}, .samples = 1U};
PRESET metal_measured_color color_basalt SOURCE(
    "ECOSTRESS, 24 samples: basalt_7, basalt_h1, basalt_h10, basalt_h2, basalt_h5, basalt_h9, me10b, me11a, me13, me13a, me14b, me15a, me16b, me17, me24, me28, me28b, me3, me41, me5, me64, me67, "
    "me69, mewy9") = {.mean = {0.1432F, 0.1304F, 0.1156F}, .deviation = {0.0728F, 0.0616F, 0.0517F}, .samples = 24U};
PRESET metal_measured_color color_unaltered_volcanic_tuff SOURCE("ECOSTRESS rock.igneous.mafic.solid.all.cup9.usgs.perknic") = {.mean = {0.1739F, 0.1231F, 0.095F}, .samples = 1U};
PRESET metal_measured_color color_diabase SOURCE("ECOSTRESS, 2 samples: diabase_h1, diabase_h2") = {.mean = {0.1691F, 0.1696F, 0.1569F}, .deviation = {0.0188F, 0.017F, 0.0162F}, .samples = 2U};
PRESET metal_measured_color color_gabbro SOURCE("ECOSTRESS rock.igneous.mafic.solid.all.gabbro_h1.jhu.becknic") = {.mean = {0.1055F, 0.1048F, 0.0953F}, .samples = 1U};
PRESET metal_measured_color color_lamprophyre SOURCE("ECOSTRESS rock.igneous.mafic.solid.all.lamproph_h1.jhu.becknic") = {.mean = {0.0849F, 0.0842F, 0.081F}, .samples = 1U};
PRESET metal_measured_color color_basanite SOURCE("ECOSTRESS, 2 samples: mewy327, mewy327b") = {.mean = {0.1109F, 0.119F, 0.1285F}, .deviation = {0.0018F, 0.0006F, 0.0011F}, .samples = 2U};
PRESET metal_measured_color color_alkali_basalt SOURCE("ECOSTRESS, 2 samples: mewy366, mewy410a") = {.mean = {0.2205F, 0.2207F, 0.2171F}, .deviation = {0.075F, 0.0609F, 0.0408F}, .samples = 2U};
PRESET metal_measured_color color_norite SOURCE("ECOSTRESS, 2 samples: norite_h1, norite_h2") = {.mean = {0.1956F, 0.1975F, 0.185F}, .deviation = {0.1305F, 0.1352F, 0.1389F}, .samples = 2U};
PRESET metal_measured_color color_chloritic_gneiss SOURCE("ECOSTRESS rock.metamorphic.gneis.coarse.all.gneiss1.jhu.becknic") = {.mean = {0.3328F, 0.4155F, 0.3378F}, .samples = 1U};
PRESET metal_measured_color color_garnet_gneiss SOURCE("ECOSTRESS rock.metamorphic.gneis.coarse.all.gneiss2.jhu.becknic") = {.mean = {0.2204F, 0.2078F, 0.1875F}, .samples = 1U};
PRESET metal_measured_color color_felsitic_gneiss SOURCE("ECOSTRESS rock.metamorphic.gneis.coarse.all.gneiss3.jhu.becknic") = {.mean = {0.35F, 0.2779F, 0.2168F}, .samples = 1U};
PRESET metal_measured_color color_syenite_gneiss SOURCE("ECOSTRESS rock.metamorphic.gneis.coarse.all.gneiss4.jhu.becknic") = {.mean = {0.233F, 0.2235F, 0.1968F}, .samples = 1U};
PRESET metal_measured_color color_albite_gneiss SOURCE("ECOSTRESS rock.metamorphic.gneis.coarse.all.gneiss5.jhu.becknic") = {.mean = {0.4966F, 0.51F, 0.4308F}, .samples = 1U};
PRESET metal_measured_color color_hornblende_gneiss SOURCE("ECOSTRESS rock.metamorphic.gneis.coarse.all.gneiss6.jhu.becknic") = {.mean = {0.0642F, 0.0671F, 0.0636F}, .samples = 1U};
PRESET metal_measured_color color_diorite_gneiss SOURCE("ECOSTRESS rock.metamorphic.gneis.coarse.all.gneiss7.jhu.becknic") = {.mean = {0.0826F, 0.0944F, 0.05F}, .samples = 1U};
PRESET metal_measured_color color_augen_gneiss SOURCE("ECOSTRESS rock.metamorphic.gneis.coarse.all.gneiss8.jhu.becknic") = {.mean = {0.2186F, 0.2059F, 0.1689F}, .samples = 1U};
PRESET metal_measured_color color_dolomitic_marble SOURCE("ECOSTRESS, 2 samples: marble1, marble4") = {.mean = {0.5218F, 0.5303F, 0.5112F}, .deviation = {0.2418F, 0.2336F, 0.2041F}, .samples = 2U};
PRESET metal_measured_color color_serpentine_marble SOURCE("ECOSTRESS, 2 samples: marble2, marble5") = {.mean = {0.5696F, 0.5594F, 0.4054F}, .deviation = {0.3094F, 0.2747F, 0.0545F}, .samples = 2U};
PRESET metal_measured_color color_marble SOURCE("ECOSTRESS rock.metamorphic.marble.coarse.all.marble3.jhu.becknic") = {.mean = {0.8879F, 0.8619F, 0.797F}, .samples = 1U};
PRESET metal_measured_color color_pink_marble SOURCE("ECOSTRESS rock.metamorphic.marble.coarse.all.marble7.jhu.becknic") = {.mean = {0.5954F, 0.4464F, 0.3608F}, .samples = 1U};
PRESET metal_measured_color color_purple_quartzite SOURCE("ECOSTRESS rock.metamorphic.quartzite.coarse.all.qrtzit4.jhu.becknic") = {.mean = {0.4957F, 0.3873F, 0.3384F}, .samples = 1U};
PRESET metal_measured_color color_gray_quartzite SOURCE("ECOSTRESS rock.metamorphic.quartzite.coarse.all.qrtzit5.jhu.becknic") = {.mean = {0.4824F, 0.4018F, 0.3206F}, .samples = 1U};
PRESET metal_measured_color color_red_quartzite SOURCE("ECOSTRESS rock.metamorphic.quartzite.coarse.all.qtzite1.jhu.becknic") = {.mean = {0.3104F, 0.1245F, 0.0682F}, .samples = 1U};
PRESET metal_measured_color color_green_quartzite SOURCE("ECOSTRESS rock.metamorphic.quartzite.coarse.all.qtzite2.jhu.becknic") = {.mean = {0.4972F, 0.5716F, 0.4804F}, .samples = 1U};
PRESET metal_measured_color color_pink_quartzite SOURCE("ECOSTRESS rock.metamorphic.quartzite.coarse.all.qtzite3.jhu.becknic") = {.mean = {0.313F, 0.142F, 0.1041F}, .samples = 1U};
PRESET metal_measured_color color_quartzite SOURCE("ECOSTRESS rock.metamorphic.quartzite.solid.all.ap-958-111.usgs.perknic") = {.mean = {0.2821F, 0.2581F, 0.2336F}, .samples = 1U};
PRESET metal_measured_color color_green_schist SOURCE("ECOSTRESS rock.metamorphic.schist.coarse.all.schist1.jhu.becknic") = {.mean = {0.3145F, 0.3153F, 0.1967F}, .samples = 1U};
PRESET metal_measured_color color_graphite_schist SOURCE("ECOSTRESS, 2 samples: schist10, schist5") = {.mean = {0.0905F, 0.088F, 0.0827F}, .deviation = {0.0148F, 0.0133F, 0.0104F}, .samples = 2U};
PRESET metal_measured_color color_hornblende_schist SOURCE("ECOSTRESS, 2 samples: schist2, schist9") = {.mean = {0.1052F, 0.1103F, 0.0971F}, .deviation = {0.0347F, 0.0376F, 0.0354F}, .samples = 2U};
PRESET metal_measured_color color_mica_schist SOURCE("ECOSTRESS rock.metamorphic.schist.coarse.all.schist3.jhu.becknic") = {.mean = {0.1721F, 0.1559F, 0.1277F}, .samples = 1U};
PRESET metal_measured_color color_tourmaline_schist SOURCE("ECOSTRESS rock.metamorphic.schist.coarse.all.schist4.jhu.becknic") = {.mean = {0.1384F, 0.1103F, 0.0807F}, .samples = 1U};
PRESET metal_measured_color color_tremolite_schist SOURCE("ECOSTRESS rock.metamorphic.schist.coarse.all.schist6.jhu.becknic") = {.mean = {0.7886F, 0.7778F, 0.7037F}, .samples = 1U};
PRESET metal_measured_color color_chlorite_schist SOURCE("ECOSTRESS, 2 samples: schist7, ap-961-197") = {.mean = {0.1481F, 0.16F, 0.1605F}, .deviation = {0.0324F, 0.0313F, 0.0664F}, .samples = 2U};
PRESET metal_measured_color color_anthophyllite_mica_schist SOURCE("ECOSTRESS rock.metamorphic.schist.coarse.all.schist8.jhu.becknic") = {.mean = {0.1061F, 0.0834F, 0.0645F}, .samples = 1U};
PRESET metal_measured_color color_biotite_schist SOURCE("ECOSTRESS rock.metamorphic.schist.solid.all.ap-938-95.usgs.perknic") = {.mean = {0.1146F, 0.0779F, 0.0488F}, .samples = 1U};
PRESET metal_measured_color color_gray_slate SOURCE("ECOSTRESS rock.metamorphic.slate.coarse.all.slate1.jhu.becknic") = {.mean = {0.186F, 0.1963F, 0.1846F}, .samples = 1U};
PRESET metal_measured_color color_green_slate SOURCE("ECOSTRESS rock.metamorphic.slate.coarse.all.slate2.jhu.becknic") = {.mean = {0.1281F, 0.1401F, 0.1364F}, .samples = 1U};
PRESET metal_measured_color color_chiastolic_slate SOURCE("ECOSTRESS rock.metamorphic.slate.coarse.all.slate3.jhu.becknic") = {.mean = {0.0847F, 0.0867F, 0.0844F}, .samples = 1U};
PRESET metal_measured_color color_fossiliferous_limestone SOURCE("ECOSTRESS rock.sedimentary.limestone.coarse.all.limestone_1.jhu.becknic") = {.mean = {0.3861F, 0.3123F, 0.2202F}, .samples = 1U};
PRESET metal_measured_color color_dolomitic_limestone SOURCE("ECOSTRESS rock.sedimentary.limestone.coarse.all.limestone_2.jhu.becknic") = {.mean = {0.6496F, 0.5497F, 0.3904F}, .samples = 1U};
PRESET metal_measured_color color_limestone SOURCE("ECOSTRESS rock.sedimentary.limestone.coarse.all.limestone_3.jhu.becknic") = {.mean = {0.1271F, 0.1301F, 0.125F}, .samples = 1U};
PRESET metal_measured_color color_oolitic_limestone SOURCE(
    "ECOSTRESS, 2 samples: limestone_4, limestone_7") = {.mean = {0.2311F, 0.1734F, 0.119F}, .deviation = {0.0683F, 0.0245F, 0.0081F}, .samples = 2U};
PRESET metal_measured_color color_lithographic_limestone SOURCE("ECOSTRESS rock.sedimentary.limestone.coarse.all.limestone_5.jhu.becknic") = {.mean = {0.6519F, 0.5331F, 0.3849F}, .samples = 1U};
PRESET metal_measured_color color_argillaceous_limestone SOURCE("ECOSTRESS rock.sedimentary.limestone.coarse.all.limestone_6.jhu.becknic") = {.mean = {0.4194F, 0.363F, 0.2924F}, .samples = 1U};
PRESET metal_measured_color color_greywacke_sandstone SOURCE("ECOSTRESS rock.sedimentary.sandstone.coarse.all.greywacke_1.jhu.becknic") = {.mean = {0.0945F, 0.091F, 0.0755F}, .samples = 1U};
PRESET metal_measured_color color_arkosic_sandstone SOURCE("ECOSTRESS rock.sedimentary.sandstone.coarse.all.sandstone_1.jhu.becknic") = {.mean = {0.4382F, 0.342F, 0.2225F}, .samples = 1U};
PRESET metal_measured_color color_glauconitic_sandstone SOURCE("ECOSTRESS rock.sedimentary.sandstone.coarse.all.sandstone_2.jhu.becknic") = {.mean = {0.1661F, 0.1569F, 0.1048F}, .samples = 1U};
PRESET metal_measured_color color_sandstone_micaceous_red SOURCE("ECOSTRESS rock.sedimentary.sandstone.coarse.all.sandstone_3.jhu.becknic") = {.mean = {0.1509F, 0.0686F, 0.0421F}, .samples = 1U};
PRESET metal_measured_color color_ferruginous_sandstone SOURCE("ECOSTRESS rock.sedimentary.sandstone.coarse.all.sandstone_4.jhu.becknic") = {.mean = {0.1703F, 0.112F, 0.0842F}, .samples = 1U};
PRESET metal_measured_color color_purple_banded_sandstone SOURCE("ECOSTRESS rock.sedimentary.sandstone.coarse.all.sandstone_6.jhu.becknic") = {.mean = {0.408F, 0.3408F, 0.253F}, .samples = 1U};
PRESET metal_measured_color color_sandstone_red SOURCE("ECOSTRESS rock.sedimentary.sandstone.coarse.all.sandstone_7.jhu.becknic") = {.mean = {0.375F, 0.1424F, 0.074F}, .samples = 1U};
PRESET metal_measured_color color_shale_arenaceous SOURCE("ECOSTRESS rock.sedimentary.shale.coarse.all.shale_1.jhu.becknic") = {.mean = {0.2254F, 0.2014F, 0.1787F}, .samples = 1U};
PRESET metal_measured_color color_shale_phosphatic SOURCE("ECOSTRESS rock.sedimentary.shale.coarse.all.shale_2.jhu.becknic") = {.mean = {0.133F, 0.1177F, 0.0922F}, .samples = 1U};
PRESET metal_measured_color color_shale_calcareous SOURCE("ECOSTRESS rock.sedimentary.shale.coarse.all.shale_3.jhu.becknic") = {.mean = {0.3097F, 0.2878F, 0.2545F}, .samples = 1U};
PRESET metal_measured_color color_black_shale SOURCE("ECOSTRESS rock.sedimentary.shale.coarse.all.shale_4.jhu.becknic") = {.mean = {0.0814F, 0.0707F, 0.053F}, .samples = 1U};
PRESET metal_measured_color color_illite_bearing_shale SOURCE("ECOSTRESS rock.sedimentary.shale.coarse.all.shale_5.jhu.becknic") = {.mean = {0.1562F, 0.1768F, 0.1643F}, .samples = 1U};
PRESET metal_measured_color color_carbonaceous_shale SOURCE("ECOSTRESS rock.sedimentary.shale.coarse.all.shale_6.jhu.becknic") = {.mean = {0.0837F, 0.0756F, 0.0604F}, .samples = 1U};
PRESET metal_measured_color color_argillaceous_shale SOURCE("ECOSTRESS rock.sedimentary.shale.coarse.all.shale_7.jhu.becknic") = {.mean = {0.1485F, 0.1362F, 0.1141F}, .samples = 1U};
PRESET metal_measured_color color_phosphorite SOURCE(
    "ECOSTRESS, 7 samples: phop002, phop004, phop005, phop008, phop009, phop011, phop02a") = {.mean = {0.2714F, 0.222F, 0.1761F}, .deviation = {0.1077F, 0.0987F, 0.0832F}, .samples = 7U};
PRESET metal_measured_color color_travertine SOURCE("ECOSTRESS rock.sedimentary.travertine.coarse.all.travertine_1.jhu.becknic") = {.mean = {0.3961F, 0.2072F, 0.1209F}, .samples = 1U};
PRESET metal_measured_color color_ice SOURCE("ECOSTRESS water.ice.none.solid.all.ice_dat_.jhu.becknic") = {.mean = {0.0178F, 0.0181F, 0.0186F}, .samples = 1U};
PRESET metal_measured_color color_coarse_granular_snow SOURCE("ECOSTRESS water.snow.coarsegranular.coarse.all.coarse_snw_.jhu.becknic") = {.mean = {0.9524F, 0.9738F, 0.9778F}, .samples = 1U};
PRESET metal_measured_color color_tap_water SOURCE("ECOSTRESS water.tapwater.none.liquid.all.tapwater.jhu.becknic") = {.mean = {0.0267F, 0.0268F, 0.0286F}, .samples = 1U};
PRESET metal_measured_color color_chart_dark_skin SOURCE("BabelColor, mean spectrum of 30 ColorChecker charts under D65") = {.mean = {0.1725F, 0.0837F, 0.0576F}, .samples = 30U};
PRESET metal_measured_color color_chart_light_skin SOURCE("BabelColor, mean spectrum of 30 ColorChecker charts under D65") = {.mean = {0.5482F, 0.2985F, 0.2169F}, .samples = 30U};
PRESET metal_measured_color color_chart_blue_sky SOURCE("BabelColor, mean spectrum of 30 ColorChecker charts under D65") = {.mean = {0.1103F, 0.1968F, 0.3359F}, .samples = 30U};
PRESET metal_measured_color color_chart_foliage SOURCE("BabelColor, mean spectrum of 30 ColorChecker charts under D65") = {.mean = {0.1038F, 0.1502F, 0.0521F}, .samples = 30U};
PRESET metal_measured_color color_chart_blue_flower SOURCE("BabelColor, mean spectrum of 30 ColorChecker charts under D65") = {.mean = {0.2244F, 0.2177F, 0.4302F}, .samples = 30U};
PRESET metal_measured_color color_chart_bluish_green SOURCE("BabelColor, mean spectrum of 30 ColorChecker charts under D65") = {.mean = {0.1232F, 0.519F, 0.4044F}, .samples = 30U};
PRESET metal_measured_color color_chart_orange SOURCE("BabelColor, mean spectrum of 30 ColorChecker charts under D65") = {.mean = {0.7169F, 0.199F, 0.0271F}, .samples = 30U};
PRESET metal_measured_color color_chart_purplish_blue SOURCE("BabelColor, mean spectrum of 30 ColorChecker charts under D65") = {.mean = {0.065F, 0.1062F, 0.3925F}, .samples = 30U};
PRESET metal_measured_color color_chart_moderate_red SOURCE("BabelColor, mean spectrum of 30 ColorChecker charts under D65") = {.mean = {0.5418F, 0.0883F, 0.1203F}, .samples = 30U};
PRESET metal_measured_color color_chart_purple SOURCE("BabelColor, mean spectrum of 30 ColorChecker charts under D65") = {.mean = {0.1042F, 0.0438F, 0.1396F}, .samples = 30U};
PRESET metal_measured_color color_chart_yellow_green SOURCE("BabelColor, mean spectrum of 30 ColorChecker charts under D65") = {.mean = {0.3546F, 0.5078F, 0.0482F}, .samples = 30U};
PRESET metal_measured_color color_chart_orange_yellow SOURCE("BabelColor, mean spectrum of 30 ColorChecker charts under D65") = {.mean = {0.7805F, 0.354F, 0.0215F}, .samples = 30U};
PRESET metal_measured_color color_chart_blue SOURCE("BabelColor, mean spectrum of 30 ColorChecker charts under D65") = {.mean = {0.0234F, 0.0492F, 0.2916F}, .samples = 30U};
PRESET metal_measured_color color_chart_green SOURCE("BabelColor, mean spectrum of 30 ColorChecker charts under D65") = {.mean = {0.0652F, 0.3019F, 0.0645F}, .samples = 30U};
PRESET metal_measured_color color_chart_red SOURCE("BabelColor, mean spectrum of 30 ColorChecker charts under D65") = {.mean = {0.4294F, 0.0319F, 0.0402F}, .samples = 30U};
PRESET metal_measured_color color_chart_yellow SOURCE("BabelColor, mean spectrum of 30 ColorChecker charts under D65") = {.mean = {0.8568F, 0.5753F, 0.0078F}, .samples = 30U};
PRESET metal_measured_color color_chart_magenta SOURCE("BabelColor, mean spectrum of 30 ColorChecker charts under D65") = {.mean = {0.5032F, 0.0889F, 0.3055F}, .samples = 30U};
PRESET metal_measured_color color_chart_cyan SOURCE("BabelColor, mean spectrum of 30 ColorChecker charts under D65") = {.mean = {-0.0286F, 0.249F, 0.383F}, .samples = 30U};
PRESET metal_measured_color color_chart_white_9_5 SOURCE("BabelColor, mean spectrum of 30 ColorChecker charts under D65") = {.mean = {0.9164F, 0.9154F, 0.8705F}, .samples = 30U};
PRESET metal_measured_color color_chart_neutral_8 SOURCE("BabelColor, mean spectrum of 30 ColorChecker charts under D65") = {.mean = {0.582F, 0.5911F, 0.5839F}, .samples = 30U};
PRESET metal_measured_color color_chart_neutral_6_5 SOURCE("BabelColor, mean spectrum of 30 ColorChecker charts under D65") = {.mean = {0.3552F, 0.3609F, 0.3589F}, .samples = 30U};
PRESET metal_measured_color color_chart_neutral_5 SOURCE("BabelColor, mean spectrum of 30 ColorChecker charts under D65") = {.mean = {0.1876F, 0.1923F, 0.1917F}, .samples = 30U};
PRESET metal_measured_color color_chart_neutral_3_5 SOURCE("BabelColor, mean spectrum of 30 ColorChecker charts under D65") = {.mean = {0.0871F, 0.0901F, 0.0908F}, .samples = 30U};
PRESET metal_measured_color color_chart_black_2 SOURCE("BabelColor, mean spectrum of 30 ColorChecker charts under D65") = {.mean = {0.0321F, 0.0319F, 0.0326F}, .samples = 30U};

// --- [EMISSION_LINES]

PRESET metal_line_spectrum lines_hydrogen SOURCE("NIST Atomic Spectra Database, transition probabilities of H I") = {
    .lengths = {{0.38353874F, 0.38890522F, 0.39700754F, 0.41017381F}, {0.43404672F, 0.4861329F, 0.65628071F, 0.0F}, {0.0F, 0.0F, 0.0F, 0.0F}, {0.0F, 0.0F, 0.0F, 0.0F}},
    .radiances = {{0.0005208F, 0.0007394F, 0.001099F, 0.001733F}, {0.002957F, 0.005621F, 0.01227F, 0.0F}, {0.0F, 0.0F, 0.0F, 0.0F}, {0.0F, 0.0F, 0.0F, 0.0F}},
    .energies = {{1.343F, 1.2985F, 1.2334F, 1.1332F}, {0.96699F, 0.66103F, 0.0F, 0.0F}, {0.0F, 0.0F, 0.0F, 0.0F}, {0.0F, 0.0F, 0.0F, 0.0F}},
    .temperature = 11600.0F
};
PRESET metal_line_spectrum lines_helium SOURCE("NIST Atomic Spectra Database, transition probabilities of He I") = {
    .lengths =
        {{0.38886429F, 0.39647288F, 0.40092565F, 0.4026209F},
            {0.41208352F, 0.41437591F, 0.43879291F, 0.44375534F},
            {0.44715022F, 0.47131711F, 0.4921931F, 0.5015678F},
            {0.50477386F, 0.5875661F, 0.66781517F, 0.70652489F}},
    .radiances =
        {{0.0003033F, 7.274e-05F, 5.108e-05F, 0.0005977F},
            {4.484e-05F, 8.146e-05F, 0.0001417F, 1.019e-05F},
            {0.00114F, 8.382e-05F, 0.0002791F, 0.0001106F},
            {1.855e-05F, 0.002496F, 0.0006597F, 0.0001636F}},
    .energies = {{0.28864F, 1.0236F, 1.5911F, 1.3242F}, {1.2535F, 1.4908F, 1.3243F, 1.2927F}, {1.0176F, 0.87549F, 1.0179F, 0.36855F}, {0.9551F, 0.35519F, 0.35561F, 0.0F}},
    .temperature = 11600.0F
};
PRESET metal_line_spectrum lines_lithium SOURCE("NIST Atomic Spectra Database, transition probabilities of Li I") = {
    .lengths = {{0.38356234F, 0.39153255F, 0.3985517F, 0.41325945F}, {0.42731F, 0.46028667F, 0.49717133F, 0.61036047F}, {0.670781F, 0.687308F, 0.713517F, 0.758245F}, {0.0F, 0.0F, 0.0F, 0.0F}},
    .radiances = {{0.001185F, 0.02219F, 0.001897F, 0.0384F}, {0.003243F, 0.07358F, 0.00609F, 0.1638F}, {0.04813F, 3.548e-05F, 4.419e-05F, 5.051e-05F}, {0.0F, 0.0F, 0.0F, 0.0F}},
    .energies = {{3.2315F, 3.1657F, 3.11F, 2.9993F}, {2.9007F, 2.6929F, 2.4931F, 2.0307F}, {0.0F, 3.3287F, 3.2624F, 3.16F}, {0.0F, 0.0F, 0.0F, 0.0F}},
    .temperature = 2000.0F
};
PRESET metal_line_spectrum lines_neon SOURCE("NIST Atomic Spectra Database, transition probabilities of Ne I") = {
    .lengths =
        {{0.57644054F, 0.58524879F, 0.58818952F, 0.59448342F},
            {0.60299969F, 0.60743377F, 0.60961631F, 0.61430626F},
            {0.61635939F, 0.62172812F, 0.6266495F, 0.63047889F},
            {0.63344278F, 0.63829917F, 0.64022472F, 0.65065281F}},
    .radiances =
        {{0.0004919F, 0.0002847F, 0.0001589F, 0.0002575F},
            {7.562e-05F, 0.000269F, 0.0004022F, 0.0006219F},
            {0.0001925F, 8.328e-05F, 0.000323F, 8.938e-05F},
            {0.0003443F, 0.0004088F, 0.001525F, 0.0006246F}},
    .energies = {{2.3239F, 0.58433F, 0.34476F, 0.32245F}, {0.34476F, 0.32975F, 0.32245F, 0.25517F}, {0.34476F, 0.23108F, 0.31174F, 0.25517F}, {0.19421F, 0.23108F, 0.17348F, 0.19421F}},
    .temperature = 11600.0F
};
PRESET metal_line_spectrum lines_sodium SOURCE("NIST Atomic Spectra Database, transition probabilities of Na I") = {
    .lengths =
        {{0.42767709F, 0.4324615F, 0.4390022F, 0.439334F},
            {0.449418F, 0.4497657F, 0.46648107F, 0.46685592F},
            {0.49785414F, 0.49828129F, 0.56826333F, 0.56882036F},
            {0.58899509F, 0.58959242F, 0.61542255F, 0.61607471F}},
    .radiances =
        {{2.246e-05F, 3.24e-05F, 2.752e-05F, 5.455e-05F},
            {3.364e-05F, 6.651e-05F, 5.48e-05F, 0.0001092F},
            {0.000101F, 0.0002006F, 0.0002184F, 0.0004358F},
            {0.001285F, 0.0006399F, 2.496e-05F, 4.967e-05F}},
    .energies = {{2.9003F, 2.8683F, 2.8234F, 2.8234F}, {2.758F, 2.758F, 2.6571F, 2.6571F}, {2.4897F, 2.4897F, 2.1812F, 2.1812F}, {0.002132F, 0.0F, 2.0141F, 2.0141F}},
    .temperature = 2000.0F
};
PRESET metal_line_spectrum lines_argon SOURCE("NIST Atomic Spectra Database, transition probabilities of Ar I") = {
    .lengths =
        {{0.41585907F, 0.42006747F, 0.42593617F, 0.42662867F},
            {0.42721689F, 0.43001009F, 0.43335612F, 0.5495873F},
            {0.55587018F, 0.56067329F, 0.6032127F, 0.60432232F},
            {0.696543F, 0.70672175F, 0.73839801F, 0.76351054F}},
    .radiances =
        {{0.002213F, 0.002125F, 0.001229F, 0.0004777F}, {0.0007386F, 0.0005764F, 0.0008647F, 0.003639F}, {0.001679F, 0.001548F, 0.004826F, 0.002239F}, {0.003624F, 0.003535F, 0.007568F, 0.0211F}},
    .energies = {{1.3758F, 1.3459F, 1.585F, 1.3758F}, {1.3718F, 1.3529F, 1.5351F, 2.1779F}, {1.9837F, 1.9646F, 1.9774F, 1.9928F}, {0.17471F, 0.14908F, 0.14908F, 0.018634F}},
    .temperature = 11600.0F
};
PRESET metal_line_spectrum lines_potassium SOURCE("NIST Atomic Spectra Database, transition probabilities of K I") = {
    .lengths =
        {{0.40441422F, 0.40472132F, 0.48697574F, 0.49650297F},
            {0.50992001F, 0.51122504F, 0.53232786F, 0.53396873F},
            {0.53429693F, 0.53595685F, 0.57823999F, 0.58017662F},
            {0.58121521F, 0.58318729F, 0.76648991F, 0.76989646F}},
    .radiances = {{1.623F, 0.7544F, 0.5101F, 0.6432F}, {0.4512F, 0.7849F, 0.3548F, 0.7006F}, {0.4123F, 0.8625F, 0.5852F, 1.155F}, {0.2808F, 0.6045F, 28.14F, 13.84F}},
    .energies = {{1.4549F, 1.4526F, 2.5525F, 2.5036F}, {2.4379F, 2.4317F, 2.3284F, 2.3284F}, {2.3199F, 2.3199F, 2.1436F, 2.1436F}, {2.1326F, 2.1326F, 0.0071552F, 0.0F}},
    .temperature = 2000.0F
};
PRESET metal_line_spectrum lines_krypton SOURCE("NIST Atomic Spectra Database, transition probabilities of Kr I") = {
    .lengths =
        {{0.42739694F, 0.43185519F, 0.43195796F, 0.43761216F},
            {0.43999663F, 0.44636898F, 0.45023543F, 0.55622253F},
            {0.55702893F, 0.58709157F, 0.60121557F, 0.60561265F},
            {0.60752552F, 0.64210269F, 0.64562888F, 0.76015454F}},
    .radiances =
        {{0.002184F, 0.0005572F, 0.0019F, 0.0008018F}, {0.001343F, 0.0007446F, 0.0008126F, 9.276e-05F}, {0.0004951F, 0.0005673F, 0.001865F, 0.003021F}, {0.00187F, 0.003876F, 0.008696F, 0.01686F}},
    .energies = {{1.2892F, 1.2593F, 1.2586F, 1.3387F}, {1.9346F, 1.2831F, 1.2593F, 0.61754F}, {0.61431F, 0.61754F, 1.839F, 1.824F}, {2.0599F, 1.8489F, 1.8368F, 0.019707F}},
    .temperature = 11600.0F
};
PRESET metal_line_spectrum lines_xenon SOURCE("NIST Atomic Spectra Database, transition probabilities of Xe I") = {
    .lengths =
        {{0.4500979F, 0.4524681F, 0.4582747F, 0.4624276F},
            {0.4671226F, 0.4690972F, 0.4697021F, 0.4734152F},
            {0.4807019F, 0.4829708F, 0.4843293F, 0.4916506F},
            {0.4923151F, 0.5820498F, 0.6111949F, 0.6198256F}},
    .radiances =
        {{0.0008147F, 0.0004256F, 0.0002375F, 0.002191F},
            {0.003124F, 0.0001499F, 0.0006559F, 0.00122F},
            {0.0007471F, 0.000312F, 0.0006067F, 0.0008174F},
            {0.0008282F, 0.0002877F, 0.0004794F, 0.0004457F}},
    .energies = {{0.16757F, 0.15315F, 0.23965F, 0.09415F}, {0.06721F, 0.05604F, 0.052637F, 0.15315F}, {0.11346F, 0.10135F, 0.09415F, 0.05604F}, {0.052637F, 0.94871F, 0.84716F, 0.67833F}},
    .temperature = 11600.0F
};
PRESET metal_line_spectrum lines_mercury SOURCE("NIST Atomic Spectra Database, transition probabilities of Hg I") = {
    .lengths =
        {{0.40465643F, 0.4077837F, 0.4108054F, 0.43392228F},
            {0.43474951F, 0.43583363F, 0.4916045F, 0.50256307F},
            {0.54607498F, 0.57696095F, 0.57906591F, 0.607266F},
            {0.623435F, 0.671636F, 0.690746F, 0.7728825F}},
    .radiances =
        {{0.0005468F, 3.495e-05F, 1.908e-05F, 0.0001191F},
            {0.0003442F, 0.001373F, 4.204e-05F, 5.679e-07F},
            {0.0009591F, 0.0007287F, 0.0009648F, 1.056e-06F},
            {5.143e-06F, 3.819e-06F, 4.126e-05F, 8.298e-06F}},
    .energies = {{0.0F, 0.19562F, 1.9904F, 1.8297F}, {1.8243F, 0.0F, 1.4945F, 1.4396F}, {0.0F, 1.1215F, 1.1141F, 2.0411F}, {2.1838F, 2.0411F, 1.7944F, 1.7994F}},
    .temperature = 11600.0F
};

#endif

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto metal_measured_color::drawn(const float standard) const -> float3 {
    const float3 relative = safe_div(float3(deviation), float3(mean));
    const float3 spread = metal::sqrt(metal::log(1.0F + relative * relative));
    return float3(mean) * metal::exp(spread * (standard - 0.5F * spread));
}

#endif
