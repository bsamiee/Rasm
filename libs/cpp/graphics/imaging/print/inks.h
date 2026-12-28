#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/surfaces/substances.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/color/pigment.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Print_ink {
    metal_sampled_spectrum printed MEANING("Reflectance of one full film as measured, or of the opaque ink where no sheet is given");
    metal_sampled_spectrum sheet MEANING("Reflectance of the bare sheet under that film, left out for an opaque ink");
    packed_float3 density MEANING("Optical density added to the measured film in red, green and blue light, below 0 for a paler print");
    float scattering PARAMETER(parameter_unit_per_meter, 0.0F, 1.0e+6F, "Light turned back per meter of dry ink, low for clear inks and high for covering ones") USUAL(5.0e+3F, 1.5e+5F);
} Print_ink;

typedef struct Ink_fluorescence {
    metal_sampled_spectrum excitation MEANING("Share of incident energy absorbed by the fluorescent pigment at each wavelength");
    metal_sampled_spectrum emission MEANING("Relative energy emitted at each wavelength after excitation");
    float efficiency PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the absorbed energy emitted toward the viewing side by a full film");
} Ink_fluorescence;

static_assert(sizeof(Print_ink) == 160U && alignof(Print_ink) == 4U && __builtin_offsetof(Print_ink, density) == 144U);

#ifdef __METAL_VERSION__

struct Ink_layer {
    Band_spectrum passed;
    Band_spectrum reflected;
};

#endif

// --- [VALUES] --------------------------------------------------------------------------

// --- [PAPER_SPECTRA]

PRESET metal_sampled_spectrum reflectance_coated_paper SOURCE("color.org/chardata/FOGRA51_Spectral.txt patch 1: premium coated paper, 115 g/m2") = {
    .shortest = 0.38F, .interval = 0.025F, .values = {0.276F, 0.541F, 1.026F, 0.97F, 0.932F, 0.9098F, 0.8805F, 0.8628F, 0.8565F, 0.8645F, 0.887F, 0.9118F, 0.919F, 0.9258F, 0.936F, 0.936F}
};
PRESET metal_sampled_spectrum reflectance_gray_board SOURCE(
    "zenodo.org/records/3269922 paper400_700_10.tar.gz cardboardsce.asc line 120: unnamed board, nearest in color to the newsprint of IFRA26S") = {
    .shortest = 0.38F, .interval = 0.025F, .values = {0.6179F, 0.6162F, 0.5989F, 0.5915F, 0.604F, 0.6429F, 0.6735F, 0.6839F, 0.7011F, 0.6896F, 0.6751F, 0.6834F, 0.6912F, 0.7162F, 0.7162F, 0.7162F}
};
PRESET metal_sampled_spectrum reflectance_office_paper SOURCE("exploriso.info RISO_MZ770_YellowFPinkBlueBlack.icc, targ tag: bare sheet") = {
    .shortest = 0.38F, .interval = 0.025F, .values = {0.347F, 0.6256F, 1.0281F, 0.9862F, 0.9299F, 0.8939F, 0.8671F, 0.8505F, 0.841F, 0.8448F, 0.8595F, 0.8798F, 0.8861F, 0.8879F, 0.8946F, 0.8946F}
};
PRESET metal_sampled_spectrum reflectance_natural_paper SOURCE("zenodo.org/records/3269922 paper400_700_10.tar.gz papersce.asc line 140: unnamed white paper") = {
    .shortest = 0.38F, .interval = 0.025F, .values = {0.5842F, 0.6444F, 0.8304F, 0.835F, 0.8334F, 0.8387F, 0.8456F, 0.856F, 0.8641F, 0.872F, 0.8786F, 0.8837F, 0.8877F, 0.8906F, 0.8906F, 0.8906F}
};
PRESET metal_sampled_spectrum reflectance_cream_paper SOURCE("zenodo.org/records/3269922 paper400_700_10.tar.gz papersce.asc line 130: unnamed cream paper") = {
    .shortest = 0.38F, .interval = 0.025F, .values = {0.6799F, 0.6806F, 0.6736F, 0.673F, 0.6961F, 0.7677F, 0.8445F, 0.8728F, 0.8831F, 0.889F, 0.8922F, 0.8938F, 0.8947F, 0.8971F, 0.8971F, 0.8971F}
};
PRESET metal_sampled_spectrum reflectance_white_board SOURCE("zenodo.org/records/3269922 paper400_700_10.tar.gz cardboardsce.asc line 112: unnamed white board") = {
    .shortest = 0.38F, .interval = 0.025F, .values = {0.6712F, 0.7114F, 0.8409F, 0.8628F, 0.8729F, 0.8826F, 0.8888F, 0.8968F, 0.9033F, 0.911F, 0.917F, 0.9225F, 0.9255F, 0.9286F, 0.9286F, 0.9286F}
};

// --- [INK_SPECTRA]

PRESET metal_sampled_spectrum reflectance_offset_black SOURCE("color.org/chardata/FOGRA51_Spectral.txt patch 1260: solid on premium coated paper") = {
    .shortest = 0.38F, .interval = 0.025F, .values = {0.0185F, 0.0206F, 0.0214F, 0.0213F, 0.0215F, 0.0214F, 0.0212F, 0.0208F, 0.0205F, 0.0207F, 0.0213F, 0.0226F, 0.0236F, 0.0237F, 0.0257F, 0.0257F}
};
PRESET metal_sampled_spectrum reflectance_offset_cyan SOURCE("color.org/chardata/FOGRA51_Spectral.txt patch 73: solid on premium coated paper") = {
    .shortest = 0.38F, .interval = 0.025F, .values = {0.0597F, 0.2822F, 0.5856F, 0.7478F, 0.744F, 0.6333F, 0.414F, 0.1818F, 0.0626F, 0.0389F, 0.0371F, 0.052F, 0.0609F, 0.0438F, 0.057F, 0.057F}
};
PRESET metal_sampled_spectrum reflectance_offset_magenta SOURCE("color.org/chardata/FOGRA51_Spectral.txt patch 9: solid on premium coated paper") = {
    .shortest = 0.38F, .interval = 0.025F, .values = {0.1052F, 0.1452F, 0.2431F, 0.2196F, 0.1289F, 0.0607F, 0.03F, 0.0247F, 0.0467F, 0.4955F, 0.7783F, 0.836F, 0.8519F, 0.8602F, 0.8803F, 0.8803F}
};
PRESET metal_sampled_spectrum reflectance_offset_yellow SOURCE("color.org/chardata/FOGRA51_Spectral.txt patch 649: solid on premium coated paper") = {
    .shortest = 0.38F, .interval = 0.025F, .values = {0.0715F, 0.0566F, 0.0526F, 0.0506F, 0.0693F, 0.4312F, 0.7662F, 0.7997F, 0.8048F, 0.8344F, 0.8596F, 0.8864F, 0.8947F, 0.9011F, 0.9141F, 0.9141F}
};

// --- [BAND_CENTERS]

#ifdef __METAL_VERSION__
constexpr constant float4 shorter_band_centers(0.428F, 0.454F, 0.482F, 0.516F);
constexpr constant float4 longer_band_centers(0.545F, 0.575F, 0.604F, 0.639F);
#endif

// --- [INK_PRESETS]

PRESET Print_ink ink_offset_black = {.printed = reflectance_offset_black, .sheet = reflectance_coated_paper, .scattering = 2.0e+4F};
PRESET Print_ink ink_offset_cyan = {.printed = reflectance_offset_cyan, .sheet = reflectance_coated_paper, .scattering = 2.0e+4F};
PRESET Print_ink ink_offset_magenta = {.printed = reflectance_offset_magenta, .sheet = reflectance_coated_paper, .scattering = 2.0e+4F};
PRESET Print_ink ink_offset_yellow = {.printed = reflectance_offset_yellow, .sheet = reflectance_coated_paper, .scattering = 2.0e+4F};
PRESET Print_ink ink_newsprint_black SOURCE("color.org/chardata/IFRA26S.txt: density moved to the solid measured on newsprint") = {
    .printed = reflectance_offset_black, .sheet = reflectance_coated_paper, .density = {-0.77F, -0.719F, -0.742F}, .scattering = 3.5e+4F
};
PRESET Print_ink ink_newsprint_cyan SOURCE("color.org/chardata/IFRA26S.txt: density moved to the solid measured on newsprint") = {
    .printed = reflectance_offset_cyan, .sheet = reflectance_coated_paper, .density = {-0.734F, -0.117F, 0.003F}, .scattering = 3.5e+4F
};
PRESET Print_ink ink_newsprint_magenta SOURCE("color.org/chardata/IFRA26S.txt: density moved to the solid measured on newsprint") = {
    .printed = reflectance_offset_magenta, .sheet = reflectance_coated_paper, .density = {-0.008F, -0.737F, -0.212F}, .scattering = 3.5e+4F
};
PRESET Print_ink ink_newsprint_yellow SOURCE("color.org/chardata/IFRA26S.txt: density moved to the solid measured on newsprint") = {
    .printed = reflectance_offset_yellow, .sheet = reflectance_coated_paper, .density = {0.025F, 0.032F, -0.547F}, .scattering = 3.5e+4F
};
PRESET Print_ink ink_risograph_yellow SOURCE("exploriso.info RISO_MZ770_YellowFPinkBlueBlack.icc, targ tag: solid yellow") = {
    .printed =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {0.0606F, 0.0654F, 0.0706F, 0.0695F, 0.0731F, 0.3384F, 0.8079F, 0.8286F, 0.8253F, 0.8342F, 0.8484F, 0.8703F, 0.8748F, 0.8769F, 0.8811F, 0.8811F}},
    .sheet = reflectance_office_paper,
    .scattering = 1.0e+4F
};
PRESET Print_ink ink_risograph_fluorescent_pink SOURCE("exploriso.info RISO_MZ770_YellowFPinkBlueBlack.icc, targ tag: solid fluorescent pink") = {
    .printed =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {0.2569F, 0.4603F, 0.7726F, 0.696F, 0.4259F, 0.2357F, 0.1397F, 0.1555F, 0.3421F, 1.0974F, 1.0749F, 0.9978F, 0.9289F, 0.8982F, 0.888F, 0.888F}},
    .sheet = reflectance_office_paper,
    .scattering = 1.0e+4F
};
PRESET Print_ink ink_risograph_blue SOURCE("exploriso.info RISO_MZ770_YellowFPinkBlueBlack.icc, targ tag: solid blue") = {
    .printed =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {0.053F, 0.1094F, 0.2082F, 0.3686F, 0.3736F, 0.2613F, 0.1172F, 0.0474F, 0.032F, 0.0352F, 0.0421F, 0.0463F, 0.0458F, 0.0506F, 0.0649F, 0.0649F}},
    .sheet = reflectance_office_paper,
    .scattering = 1.0e+4F
};
PRESET Print_ink ink_risograph_black SOURCE("exploriso.info RISO_MZ770_YellowFPinkBlueBlack.icc, targ tag: solid black") = {
    .printed =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {0.0354F, 0.0378F, 0.0395F, 0.0404F, 0.0418F, 0.0428F, 0.0437F, 0.0448F, 0.0458F, 0.0468F, 0.0478F, 0.0488F, 0.0496F, 0.0504F, 0.0516F, 0.0516F}},
    .sheet = reflectance_office_paper,
    .scattering = 1.0e+4F
};
PRESET Print_ink ink_hansa_yellow SOURCE("rit-mcsl.org/StudentResearch/paint_research.zip GOLDEN_fluid_matte_all_sce.txt HansaYellowMedium_100: opaque acrylic") = {
    .printed =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {0.0402F, 0.0392F, 0.0396F, 0.0405F, 0.0455F, 0.1289F, 0.4408F, 0.6391F, 0.691F, 0.7039F, 0.7015F, 0.6904F, 0.6734F, 0.6562F, 0.6353F, 0.6139F}},
    .scattering = 4.5e+4F
};
PRESET Print_ink ink_pyrrole_red SOURCE("rit-mcsl.org/StudentResearch/paint_research.zip GOLDEN_fluid_matte_all_sce.txt PyrroleRed_100: opaque acrylic") = {
    .printed =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {0.0404F, 0.038F, 0.0379F, 0.0387F, 0.0387F, 0.0388F, 0.0383F, 0.0412F, 0.0544F, 0.3704F, 0.6763F, 0.7704F, 0.7889F, 0.7919F, 0.7801F, 0.7655F}},
    .scattering = 5.5e+4F
};
PRESET Print_ink ink_phthalo_blue SOURCE("rit-mcsl.org/StudentResearch/paint_research.zip GOLDEN_fluid_matte_all_sce.txt PhthaloBlueGShade_060: opaque acrylic, 60 parts to 40 of titanium white") = {
    .printed =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {0.0788F, 0.2312F, 0.3365F, 0.4758F, 0.4558F, 0.3434F, 0.2028F, 0.108F, 0.0696F, 0.0612F, 0.0594F, 0.0612F, 0.0615F, 0.058F, 0.0655F, 0.1051F}},
    .scattering = 5.5e+4F
};
PRESET Print_ink ink_phthalo_green SOURCE("rit-mcsl.org/StudentResearch/paint_research.zip GOLDEN_fluid_matte_all_sce.txt PhthaloGreenBShade_100: opaque acrylic") = {
    .printed =
        {.shortest = 0.38F, .interval = 0.025F, .values = {0.0465F, 0.0478F, 0.05F, 0.056F, 0.0808F, 0.0792F, 0.0475F, 0.0377F, 0.0356F, 0.0382F, 0.0422F, 0.046F, 0.0488F, 0.0481F, 0.0494F, 0.0522F}},
    .scattering = 1.2e+4F
};
PRESET Print_ink ink_yellow_ochre SOURCE("rit-mcsl.org/StudentResearch/paint_research.zip GOLDEN_fluid_matte_all_sce.txt YellowOchre_100: opaque acrylic") = {
    .printed =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {0.0494F, 0.0532F, 0.0622F, 0.0762F, 0.0809F, 0.1034F, 0.1627F, 0.2676F, 0.3619F, 0.3868F, 0.3791F, 0.3757F, 0.3875F, 0.4159F, 0.447F, 0.4583F}},
    .scattering = 2.8e+4F
};
PRESET Print_ink ink_carbon_black SOURCE("rit-mcsl.org/StudentResearch/paint_research.zip GOLDEN_fluid_matte_all_sce.txt CarbonBlack_100: opaque acrylic") = {
    .printed =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {0.0489F, 0.0486F, 0.0486F, 0.0482F, 0.0479F, 0.0477F, 0.0474F, 0.0478F, 0.0478F, 0.0477F, 0.0481F, 0.0478F, 0.0485F, 0.0484F, 0.0489F, 0.0478F}},
    .scattering = 7.0e+4F
};
PRESET Print_ink ink_bone_black SOURCE("chsopensource.org/download/2565 bone black.txt, in acrylic binder, taken as opaque") = {
    .printed = {.shortest = 0.38F, .interval = 0.025F, .values = {0.0398F, 0.0268F, 0.0236F, 0.022F, 0.0223F, 0.0219F, 0.02F, 0.0208F, 0.02F, 0.02F, 0.019F, 0.0188F, 0.018F, 0.018F, 0.0184F, 0.019F}},
    .scattering = 1.9e+4F
};
PRESET Print_ink ink_vine_black SOURCE("chsopensource.org/download/94363 gum arabic refletion probe.csv vineblack, taken as opaque") = {
    .printed =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {0.0758F, 0.0598F, 0.0574F, 0.0546F, 0.0534F, 0.0532F, 0.0528F, 0.0528F, 0.0531F, 0.0532F, 0.0536F, 0.0541F, 0.0544F, 0.0547F, 0.0549F, 0.0552F}},
    .scattering = 2.1e+4F
};
PRESET Print_ink ink_gamboge SOURCE("chsopensource.org/download/94363 gum arabic refletion probe.csv gamboge, taken as opaque") = {
    .printed =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {0.0957F, 0.039F, 0.0225F, 0.015F, 0.0134F, 0.0508F, 0.243F, 0.4872F, 0.6059F, 0.6469F, 0.6827F, 0.7248F, 0.7461F, 0.7724F, 0.8037F, 0.8311F}},
    .scattering = 7.5e+3F
};
PRESET Print_ink ink_indigo SOURCE("chsopensource.org/download/94363 gum arabic refletion probe.csv indigo, taken as opaque") = {
    .printed =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {0.0873F, 0.0742F, 0.0689F, 0.0599F, 0.0524F, 0.0462F, 0.0411F, 0.0384F, 0.0375F, 0.0377F, 0.0389F, 0.0416F, 0.0475F, 0.062F, 0.0929F, 0.1434F}},
    .scattering = 2.1e+4F
};
PRESET Print_ink ink_prussian_blue SOURCE("chsopensource.org/download/94363 gum arabic refletion probe.csv prussianblue, taken as opaque") = {
    .printed =
        {.shortest = 0.38F, .interval = 0.025F, .values = {0.0578F, 0.0462F, 0.054F, 0.053F, 0.0374F, 0.024F, 0.0176F, 0.0146F, 0.0132F, 0.0131F, 0.0141F, 0.0157F, 0.0174F, 0.019F, 0.0201F, 0.021F}},
    .scattering = 2.6e+4F
};
PRESET Print_ink ink_lampblack SOURCE("chsopensource.org/download/94363 gum arabic refletion probe.csv lampblack, taken as opaque") = {
    .printed =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {0.0876F, 0.0741F, 0.0686F, 0.0646F, 0.0631F, 0.0616F, 0.0606F, 0.0601F, 0.0598F, 0.0595F, 0.0593F, 0.059F, 0.0588F, 0.0589F, 0.0589F, 0.0587F}},
    .scattering = 1.2e+5F
};
PRESET Print_ink ink_thermal_black SOURCE(
    "No measured spectrum found, color chosen by eye") = {.printed = reflectance_white_board, .sheet = reflectance_white_board, .density = {1.301F, 1.328F, 1.208F}, .scattering = 2.0e+4F};
PRESET Print_ink ink_toner_black SOURCE(
    "No measured spectrum found, color chosen by eye") = {.printed = reflectance_office_paper, .sheet = reflectance_office_paper, .density = {1.585F, 1.602F, 1.62F}, .scattering = 6.5e+3F};
PRESET Print_ink ink_ribbon_black SOURCE(
    "No measured spectrum found, color chosen by eye") = {.printed = reflectance_white_board, .sheet = reflectance_white_board, .density = {1.046F, 1.071F, 0.959F}, .scattering = 1.0e+4F};

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto product(const Band_spectrum a, const Band_spectrum b) -> Band_spectrum {
    return a.mapped(b, [](const float4 x, const float4 y) { return x * y; });
}

template <typename Curve>
static inline auto sampled_bands(const Curve& curve) -> Band_spectrum {
    const auto sample = [&](const float4 wavelengths) { return curve({wavelengths, 0.0F}); };
    return {sample(shorter_band_centers), sample(longer_band_centers)};
}

static inline auto ink_layer(const constant Print_ink& ink, const float thickness) -> Ink_layer {
    const bool opaque = ink.sheet.interval <= 0.0F;
    const float4 scattering = metal::max(ink.scattering * thickness, 0.0F);
    const auto layered = [&](const float4 printed, const float4 sheet) {
        const float4 measured = metal::clamp(printed, FLT_MIN, 1.0F);
        const float4 stock = metal::clamp(sheet, FLT_MIN, 1.0F);
        const float4 absorption = opaque ? kubelka_munk_ratio(measured) * scattering : metal::max(-0.5F * metal::log(measured / stock), 0.0F);
        const float4 solid = opaque ? kubelka_munk_reflectance(absorption, scattering, stock) : measured;
        const float4 scattered = kubelka_munk_reflectance(absorption, scattering, float4(0.0F));
        const float4 brighter = metal::max(solid - stock, 0.0F);
        const float4 minimum = safe_div(brighter, (1.0F - stock) * (1.0F - stock) + stock * brighter);
        const float4 front = metal::clamp(scattered, metal::min(minimum, solid), solid);
        const float4 through = metal::min(metal::sqrt((solid - front) * (1.0F - front * stock) / stock), 1.0F - front);
        return metal::float2x4(through, front);
    };
    const Band_spectrum printed = product(sampled_bands(ink.printed), Band_spectrum::reflecting(metal::exp10(-float3(ink.density))));
    const Band_spectrum sheet = opaque ? Band_spectrum(1.0F) : sampled_bands(ink.sheet);
    const metal::float2x4 shorter = layered(printed.shorter, sheet.shorter);
    const metal::float2x4 longer = layered(printed.longer, sheet.longer);
    return thickness > 0.0F ? Ink_layer{{shorter[0], longer[0]}, {shorter[1], longer[1]}} : Ink_layer{1.0F, 0.0F};
}

static inline auto filmed(const Ink_layer ink, const float film) -> Ink_layer {
    const float share = metal::saturate(film);
    const float depth = metal::max(film, 1.0F);
    const auto deeper = [&](const float4 passed) { return depth > 1.0F ? metal::powr(passed, depth) : passed; };
    return {ink.passed.mapped([&](const float4 passed) { return metal::mix(float4(1.0F), deeper(passed), share); }), ink.reflected.mapped([&](const float4 turned) {
                return share * (1.0F - deeper(1.0F - turned));
            })};
}

#endif
