#pragma once

#include "graphics/shading/color/spectra.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/substances.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/color/pigment.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [INKS]

typedef enum __attribute__((flag_enum)) Ink_measurement_flags : uint32_t {
    ink_measurement_flags_none MEANING("Every value fitted or chosen by eye") = 0U,
    ink_measurement_flags_reflectance = 1U << 0U,
    ink_measurement_flags_film MEANING("Thickness of the film whose reflectance was measured") = 1U << 1U,
    ink_measurement_flags_scattering = 1U << 2U,
    ink_measurement_flags_excitation = 1U << 3U,
    ink_measurement_flags_emission = 1U << 4U,
    ink_measurement_flags_metal = 1U << 5U
} Ink_measurement_flags;

typedef struct SUBJECT(light) Ink_fluorescence {
    metal_sampled_spectrum excitation MEANING("Share of incident energy absorbed by the fluorescent pigment at each wavelength");
    metal_sampled_spectrum emission MEANING("Relative energy emitted at each wavelength after excitation");
    float efficiency PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the absorbed energy emitted toward the viewing side by a full film");
} Ink_fluorescence;

typedef struct SUBJECT(light) Ink_metal {
    packed_float3 facing REFLECTANCE("Color of the flakes, leaf or foil seen head on");
    packed_float3 edge REFLECTANCE("Color of them seen along the sheet");
    float cover PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a full film that flakes, leaf or foil cover, 0 for an ink without them");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Scatter of the flakes from the sheet, low for foil and high for a gold ink");
    float titania PARAMETER(parameter_unit_micrometer, 0.0F, 0.5F, "Titania on clear mica flakes, whose interference gives a pearl ink its color in place of the two above. 0 for metal")
        USUAL(0.04F, 0.16F);
} Ink_metal;

typedef struct SUBJECT(color) Print_ink {
    metal_sampled_spectrum printed MEANING("Reflectance of one full film as measured, with any light it gives off, or of the opaque ink where no sheet is given");
    metal_sampled_spectrum sheet MEANING("Reflectance of the bare sheet under that film, left out for an opaque ink");
    packed_float3 density PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Optical density added to the measured film in red, green and blue light, below 0 for a paler print");
    float scattering PARAMETER(parameter_unit_per_meter, 0.0F, 1.0e+6F, "Light turned back per meter of dry ink, low for clear inks and high for covering ones") USUAL(5.0e+3F, 1.5e+5F);
    float solubility PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the dry film water lifts from the sheet");
    float refusal PARAMETER(parameter_unit_one,
        0.0F,
        1.0F,
        "Share of their film later inks of the same run fail to lay on this one while it is wet, 0.2 where a press room reads 80 % trapping. The largest beneath a place counts");
    Ink_fluorescence fluorescence;
    Ink_metal metal;
    float light PARAMETER(parameter_unit_kelvin, 0.0F, 25000.0F, "Daylight the reflectance was measured under. 0 where the source states none, which takes the 5003 K prints are judged in");
    Ink_measurement_flags measured MEANING("Quantities taken from a measurement");
} Print_ink;

static_assert(sizeof(Ink_fluorescence) == 148U && sizeof(Ink_metal) == 36U);
static_assert(sizeof(Print_ink) == 360U && alignof(Print_ink) == 4U && __builtin_offsetof(Print_ink, density) == 144U && __builtin_offsetof(Print_ink, fluorescence) == 168U);

// --- [TABLES]

typedef enum __attribute__((enum_extensibility(closed))) Plate_limit { plate_limit_count MEANING("Most plates of one job, as many colorants as one DeviceN separation holds") = 32U } Plate_limit;

typedef enum __attribute__((enum_extensibility(closed))) Ink_table {
    ink_table_passed MEANING("Light one crossing of a full film passes, two columns of four bands") = 0U,
    ink_table_reflected MEANING("Light a full film turns back, two columns of four bands") = 2U,
    ink_table_facing MEANING("Color of flakes and foil seen head on, then the darkness of a solid") = 4U,
    ink_table_edge MEANING("Color of them seen along the sheet, then their roughness") = 5U,
    ink_table_width = 6U
} Ink_table;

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
PRESET metal_sampled_spectrum reflectance_rag_paper SOURCE(
    "redrivercatalog.com Red River Paper Epson P700 P900 ICC Profiles v2.1.zip, RR Aurora Natural Epson P700 P900 v2.icc, targ tag: bare sheet of cotton rag") = {
    .shortest = 0.38F, .interval = 0.025F, .values = {0.415F, 0.7048F, 0.8682F, 0.8869F, 0.9044F, 0.9096F, 0.9122F, 0.9127F, 0.9257F, 0.9322F, 0.9342F, 0.9374F, 0.938F, 0.9398F, 0.9381F, 0.9381F}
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

// --- [BINDER]

#ifdef __METAL_VERSION__
constexpr constant float print_binder_index = 1.5F;
constexpr constant float least_binder_cosine = 0.745356F;
#endif

// --- [INK_PRESETS]

PRESET Print_ink ink_offset_black SOURCE("color.org/chardata/FOGRA51_Spectral.txt: refusal fitted to the two-ink and three-ink solids of patches 81, 657, 721, 729, 1262, 1266 and 1278") = {
    .printed = reflectance_offset_black, .sheet = reflectance_coated_paper, .scattering = 2.0e+4F, .refusal = 0.84F, .light = 5003.0F, .measured = ink_measurement_flags_reflectance
};
PRESET Print_ink ink_offset_cyan SOURCE("color.org/chardata/FOGRA51_Spectral.txt: refusal fitted to the two-ink and three-ink solids of patches 81, 657, 721, 729, 1262, 1266 and 1278") = {
    .printed = reflectance_offset_cyan, .sheet = reflectance_coated_paper, .scattering = 2.0e+4F, .refusal = 0.33F, .light = 5003.0F, .measured = ink_measurement_flags_reflectance
};
PRESET Print_ink ink_offset_magenta SOURCE("color.org/chardata/FOGRA51_Spectral.txt: refusal fitted to the two-ink and three-ink solids of patches 81, 657, 721, 729, 1262, 1266 and 1278") = {
    .printed = reflectance_offset_magenta, .sheet = reflectance_coated_paper, .scattering = 2.0e+4F, .refusal = 0.37F, .light = 5003.0F, .measured = ink_measurement_flags_reflectance
};
PRESET Print_ink ink_offset_yellow = {.printed = reflectance_offset_yellow, .sheet = reflectance_coated_paper, .scattering = 2.0e+4F, .light = 5003.0F, .measured = ink_measurement_flags_reflectance};
PRESET Print_ink ink_newsprint_black SOURCE("color.org/chardata/IFRA26S.txt: density moved to the solid measured on newsprint, refusal fitted to its two-ink and three-ink solids") = {
    .printed = reflectance_offset_black, .sheet = reflectance_coated_paper, .density = {-0.77F, -0.719F, -0.742F}, .scattering = 3.5e+4F, .refusal = 0.8F
};
PRESET Print_ink ink_newsprint_cyan SOURCE("color.org/chardata/IFRA26S.txt: density moved to the solid measured on newsprint, refusal fitted to its two-ink and three-ink solids") = {
    .printed = reflectance_offset_cyan, .sheet = reflectance_coated_paper, .density = {-0.734F, -0.117F, 0.003F}, .scattering = 3.5e+4F, .refusal = 0.42F
};
PRESET Print_ink ink_newsprint_magenta SOURCE("color.org/chardata/IFRA26S.txt: density moved to the solid measured on newsprint, refusal fitted to its two-ink and three-ink solids") = {
    .printed = reflectance_offset_magenta, .sheet = reflectance_coated_paper, .density = {-0.013F, -0.66F, -0.242F}, .scattering = 3.5e+4F, .refusal = 0.61F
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
    .scattering = 1.0e+4F,
    .measured = ink_measurement_flags_reflectance
};
PRESET Print_ink ink_risograph_fluorescent_pink SOURCE("exploriso.info RISO_MZ770_YellowFPinkBlueBlack.icc, targ tag: solid fluorescent pink. Excitation is the light lost against the bare sheet "
                                                       "below 0.59 um, emission the light above it past 0.59 um, both fitted") = {
    .printed =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {0.2569F, 0.4603F, 0.7726F, 0.696F, 0.4259F, 0.2357F, 0.1397F, 0.1555F, 0.3421F, 1.0974F, 1.0749F, 0.9978F, 0.9289F, 0.8982F, 0.888F, 0.888F}},
    .sheet = reflectance_office_paper,
    .scattering = 1.0e+4F,
    .fluorescence =
        {.excitation = {.shortest = 0.38F, .interval = 0.025F, .values = {0.2597F, 0.2642F, 0.2485F, 0.2943F, 0.542F, 0.7363F, 0.8389F, 0.8172F, 0.5932F, 0.0F, 0.0F, 0.0F, 0.0F, 0.0F, 0.0F, 0.0F}},
            .emission = {.shortest = 0.38F, .interval = 0.025F, .values = {0.0F, 0.0F, 0.0F, 0.0F, 0.0F, 0.0F, 0.0F, 0.0F, 0.0F, 1.0F, 0.8288F, 0.4598F, 0.1706F, 0.0382F, 0.0F, 0.0F}},
            .efficiency = 0.151F},
    .measured = ink_measurement_flags_reflectance
};
PRESET Print_ink ink_risograph_blue SOURCE("exploriso.info RISO_MZ770_YellowFPinkBlueBlack.icc, targ tag: solid blue") = {
    .printed =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {0.053F, 0.1094F, 0.2082F, 0.3686F, 0.3736F, 0.2613F, 0.1172F, 0.0474F, 0.032F, 0.0352F, 0.0421F, 0.0463F, 0.0458F, 0.0506F, 0.0649F, 0.0649F}},
    .sheet = reflectance_office_paper,
    .scattering = 1.0e+4F,
    .measured = ink_measurement_flags_reflectance
};
PRESET Print_ink ink_risograph_black SOURCE("exploriso.info RISO_MZ770_YellowFPinkBlueBlack.icc, targ tag: solid black") = {
    .printed =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {0.0354F, 0.0378F, 0.0395F, 0.0404F, 0.0418F, 0.0428F, 0.0437F, 0.0448F, 0.0458F, 0.0468F, 0.0478F, 0.0488F, 0.0496F, 0.0504F, 0.0516F, 0.0516F}},
    .sheet = reflectance_office_paper,
    .scattering = 1.0e+4F,
    .measured = ink_measurement_flags_reflectance
};
PRESET Print_ink ink_hansa_yellow SOURCE("rit-mcsl.org/StudentResearch/paint_research.zip GOLDEN_fluid_matte_all_sce.txt HansaYellowMedium_100: opaque acrylic") = {
    .printed =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {0.0402F, 0.0392F, 0.0396F, 0.0405F, 0.0455F, 0.1289F, 0.4408F, 0.6391F, 0.691F, 0.7039F, 0.7015F, 0.6904F, 0.6734F, 0.6562F, 0.6353F, 0.6139F}},
    .scattering = 4.5e+4F,
    .measured = ink_measurement_flags_reflectance
};
PRESET Print_ink ink_pyrrole_red SOURCE("rit-mcsl.org/StudentResearch/paint_research.zip GOLDEN_fluid_matte_all_sce.txt PyrroleRed_100: opaque acrylic") = {
    .printed =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {0.0404F, 0.038F, 0.0379F, 0.0387F, 0.0387F, 0.0388F, 0.0383F, 0.0412F, 0.0544F, 0.3704F, 0.6763F, 0.7704F, 0.7889F, 0.7919F, 0.7801F, 0.7655F}},
    .scattering = 5.5e+4F,
    .measured = ink_measurement_flags_reflectance
};
PRESET Print_ink ink_phthalo_blue SOURCE("rit-mcsl.org/StudentResearch/paint_research.zip GOLDEN_fluid_matte_all_sce.txt PhthaloBlueGShade_060: opaque acrylic, 60 parts to 40 of titanium white") = {
    .printed =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {0.0788F, 0.2312F, 0.3365F, 0.4758F, 0.4558F, 0.3434F, 0.2028F, 0.108F, 0.0696F, 0.0612F, 0.0594F, 0.0612F, 0.0615F, 0.058F, 0.0655F, 0.1051F}},
    .scattering = 5.5e+4F,
    .measured = ink_measurement_flags_reflectance
};
PRESET Print_ink ink_phthalo_green SOURCE("rit-mcsl.org/StudentResearch/paint_research.zip GOLDEN_fluid_matte_all_sce.txt PhthaloGreenBShade_100: opaque acrylic") = {
    .printed =
        {.shortest = 0.38F, .interval = 0.025F, .values = {0.0465F, 0.0478F, 0.05F, 0.056F, 0.0808F, 0.0792F, 0.0475F, 0.0377F, 0.0356F, 0.0382F, 0.0422F, 0.046F, 0.0488F, 0.0481F, 0.0494F, 0.0522F}},
    .scattering = 1.2e+4F,
    .measured = ink_measurement_flags_reflectance
};
PRESET Print_ink ink_yellow_ochre SOURCE("rit-mcsl.org/StudentResearch/paint_research.zip GOLDEN_fluid_matte_all_sce.txt YellowOchre_100: opaque acrylic") = {
    .printed =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {0.0494F, 0.0532F, 0.0622F, 0.0762F, 0.0809F, 0.1034F, 0.1627F, 0.2676F, 0.3619F, 0.3868F, 0.3791F, 0.3757F, 0.3875F, 0.4159F, 0.447F, 0.4583F}},
    .scattering = 2.8e+4F,
    .measured = ink_measurement_flags_reflectance
};
PRESET Print_ink ink_carbon_black SOURCE("rit-mcsl.org/StudentResearch/paint_research.zip GOLDEN_fluid_matte_all_sce.txt CarbonBlack_100: opaque acrylic") = {
    .printed =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {0.0489F, 0.0486F, 0.0486F, 0.0482F, 0.0479F, 0.0477F, 0.0474F, 0.0478F, 0.0478F, 0.0477F, 0.0481F, 0.0478F, 0.0485F, 0.0484F, 0.0489F, 0.0478F}},
    .scattering = 7.0e+4F,
    .measured = ink_measurement_flags_reflectance
};
PRESET Print_ink ink_bone_black SOURCE("chsopensource.org/download/2565 bone black.txt, in acrylic binder, taken as opaque") = {
    .printed = {.shortest = 0.38F, .interval = 0.025F, .values = {0.0398F, 0.0268F, 0.0236F, 0.022F, 0.0223F, 0.0219F, 0.02F, 0.0208F, 0.02F, 0.02F, 0.019F, 0.0188F, 0.018F, 0.018F, 0.0184F, 0.019F}},
    .scattering = 1.9e+4F,
    .measured = ink_measurement_flags_reflectance
};
PRESET Print_ink ink_vine_black SOURCE("chsopensource.org/download/94363 gum arabic refletion probe.csv vineblack, taken as opaque") = {
    .printed =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {0.0758F, 0.0598F, 0.0574F, 0.0546F, 0.0534F, 0.0532F, 0.0528F, 0.0528F, 0.0531F, 0.0532F, 0.0536F, 0.0541F, 0.0544F, 0.0547F, 0.0549F, 0.0552F}},
    .scattering = 2.1e+4F,
    .measured = ink_measurement_flags_reflectance
};
PRESET Print_ink ink_gamboge SOURCE("chsopensource.org/download/94363 gum arabic refletion probe.csv gamboge, taken as opaque") = {
    .printed =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {0.0957F, 0.039F, 0.0225F, 0.015F, 0.0134F, 0.0508F, 0.243F, 0.4872F, 0.6059F, 0.6469F, 0.6827F, 0.7248F, 0.7461F, 0.7724F, 0.8037F, 0.8311F}},
    .scattering = 7.5e+3F,
    .measured = ink_measurement_flags_reflectance
};
PRESET Print_ink ink_indigo SOURCE("chsopensource.org/download/94363 gum arabic refletion probe.csv indigo, taken as opaque") = {
    .printed =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {0.0873F, 0.0742F, 0.0689F, 0.0599F, 0.0524F, 0.0462F, 0.0411F, 0.0384F, 0.0375F, 0.0377F, 0.0389F, 0.0416F, 0.0475F, 0.062F, 0.0929F, 0.1434F}},
    .scattering = 2.1e+4F,
    .measured = ink_measurement_flags_reflectance
};
PRESET Print_ink ink_prussian_blue SOURCE("chsopensource.org/download/94363 gum arabic refletion probe.csv prussianblue, taken as opaque") = {
    .printed =
        {.shortest = 0.38F, .interval = 0.025F, .values = {0.0578F, 0.0462F, 0.054F, 0.053F, 0.0374F, 0.024F, 0.0176F, 0.0146F, 0.0132F, 0.0131F, 0.0141F, 0.0157F, 0.0174F, 0.019F, 0.0201F, 0.021F}},
    .scattering = 2.6e+4F,
    .measured = ink_measurement_flags_reflectance
};
PRESET Print_ink ink_lampblack SOURCE("chsopensource.org/download/94363 gum arabic refletion probe.csv lampblack, taken as opaque") = {
    .printed =
        {.shortest = 0.38F,
            .interval = 0.025F,
            .values = {0.0876F, 0.0741F, 0.0686F, 0.0646F, 0.0631F, 0.0616F, 0.0606F, 0.0601F, 0.0598F, 0.0595F, 0.0593F, 0.059F, 0.0588F, 0.0589F, 0.0589F, 0.0587F}},
    .scattering = 1.2e+5F,
    .measured = ink_measurement_flags_reflectance
};
PRESET Print_ink ink_thermal_black SOURCE(
    "No measured spectrum found, color chosen by eye") = {.printed = reflectance_white_board, .sheet = reflectance_white_board, .density = {1.301F, 1.328F, 1.208F}, .scattering = 2.0e+4F};
PRESET Print_ink ink_toner_black SOURCE(
    "No measured spectrum found, color chosen by eye") = {.printed = reflectance_office_paper, .sheet = reflectance_office_paper, .density = {1.585F, 1.602F, 1.62F}, .scattering = 6.5e+3F};
PRESET Print_ink ink_ribbon_black SOURCE(
    "No measured spectrum found, color chosen by eye") = {.printed = reflectance_white_board, .sheet = reflectance_white_board, .density = {1.046F, 1.071F, 0.959F}, .scattering = 1.0e+4F};

// --- [COVERS_AND_FINISHES]

PRESET Print_ink ink_opaque_white SOURCE("US 4908391 Table II, scattering of 0.12 rutile by volume. Color assumed") = {
    .printed = {.shortest = 0.38F, .interval = 0.025F, .values = {0.32F, 0.74F, 0.88F, 0.89F, 0.89F, 0.9F, 0.9F, 0.9F, 0.9F, 0.9F, 0.9F, 0.9F, 0.9F, 0.9F, 0.9F, 0.9F}}, .scattering = 1.78e+5F
};
PRESET Print_ink ink_clear_varnish SOURCE("Assumed to take no visible light") = {.printed = reflectance_white_board, .sheet = reflectance_white_board};
PRESET Print_ink ink_gold_foil SOURCE("refractiveindex.info main/Au/nk/McPeak: conductor_gold. Scatter assumed") = {
    .printed = reflectance_white_board, .sheet = reflectance_white_board, .metal = {.facing = {1.0533F, 0.78328F, 0.34247F}, .edge = {1.0F, 0.98F, 0.93F}, .cover = 1.0F, .roughness = 0.12F}
};
PRESET Print_ink ink_silver_foil SOURCE("refractiveindex.info main/Ag/nk/McPeak: conductor_silver. Scatter assumed") = {
    .printed = reflectance_white_board, .sheet = reflectance_white_board, .metal = {.facing = {0.98989F, 0.9876F, 0.97912F}, .edge = {0.99F, 0.99F, 0.98F}, .cover = 1.0F, .roughness = 0.12F}
};
PRESET Print_ink ink_metallic_gold SOURCE("refractiveindex.info other/alloys/Cu-Zn/nk/Querry-Cu85Zn15: bronze flakes as conductor_brass_85_15. Cover and scatter assumed") = {
    .printed = reflectance_white_board,
    .sheet = reflectance_white_board,
    .scattering = 8.0e+3F,
    .metal = {.facing = {0.91272F, 0.71409F, 0.41982F}, .edge = {0.96F, 0.94F, 0.86F}, .cover = 0.8F, .roughness = 0.42F}
};
PRESET Print_ink ink_pearl_white SOURCE("Titania of 0.055 um on mica, the first order in silver. Cover and scatter assumed") = {
    .printed = reflectance_white_board, .sheet = reflectance_white_board, .metal = {.cover = 0.5F, .roughness = 0.35F, .titania = 0.055F}
};

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FILMS]

template <typename Metal>
static inline auto flakes_reflectance(const Metal& flakes, const float cosine) -> Band_spectrum {
    constexpr float2 titania(2.61F, 0.1F);
    constexpr float mica = 1.58F;
    const auto pearl = [&](const Wavelengths at) {
        const metal_film_layer film{flakes.titania, titania.x, titania.y, 0.0F};
        const float4 face = film_light(cosine, at, film, Phasor(mica), print_binder_index).reflected;
        return 2.0F * face / (1.0F + face);
    };
    const float facing = safe_div(cosine - least_binder_cosine, 1.0F - least_binder_cosine);
    return flakes.titania > 0.0F ? Band_spectrum::sampled(pearl) : Band_spectrum::reflecting(metal::mix(float3(flakes.edge), float3(flakes.facing), facing));
}

template <typename Ink>
static inline auto ink_layer(const Ink& ink, const float thickness) -> Ink_layer {
    const bool opaque = ink.sheet.interval <= 0.0F;
    const bool glows = ink.fluorescence.efficiency > 0.0F;
    const float4 scattering = metal::max(ink.scattering * thickness, 0.0F);
    const auto layered = [&](const float4 printed, const float4 sheet) {
        const float4 measured = metal::clamp(printed, FLT_MIN, glows ? 2.0F : 1.0F);
        const float4 stock = metal::clamp(sheet, FLT_MIN, 1.0F);
        const float4 absorption = opaque ? kubelka_munk_ratio(measured) * scattering : metal::max(-0.5F * metal::log(measured / stock), 0.0F);
        const float4 solid = opaque ? kubelka_munk_reflectance(absorption, scattering, stock) : measured;
        const float4 scattered = kubelka_munk_reflectance(absorption, scattering, float4(0.0F));
        const float4 brighter = metal::max(solid - stock, 0.0F);
        const float4 minimum = safe_div(brighter, (1.0F - stock) * (1.0F - stock) + stock * brighter);
        const float4 front = glows ? metal::min(scattered + brighter, solid) : metal::clamp(scattered, metal::min(minimum, solid), solid);
        const float4 through = metal::min(metal::sqrt((solid - front) * (1.0F - front * stock) / stock), glows ? float4(1.0F) : 1.0F - front);
        return metal::float2x4(through, front);
    };
    const Band_spectrum printed = Band_spectrum::sampled(ink.printed) * Band_spectrum::reflecting(metal::exp10(-float3(ink.density)));
    const Band_spectrum sheet = opaque ? Band_spectrum(1.0F) : Band_spectrum::sampled(ink.sheet);
    const metal::float2x4 shorter = layered(printed.shorter, sheet.shorter);
    const metal::float2x4 longer = layered(printed.longer, sheet.longer);
    const float cover = ink.metal.cover;
    const bool pearl = cover > 0.0F && ink.metal.titania > 0.0F;
    const Band_spectrum between = pearl ? Band_spectrum(1.0F) - flakes_reflectance(ink.metal, 1.0F) * cover : Band_spectrum(1.0F - cover);
    return thickness > 0.0F ? Ink_layer{Band_spectrum(shorter[0], longer[0]) * between, Band_spectrum(shorter[1], longer[1]) * between} : Ink_layer{1.0F, 0.0F};
}

static inline auto filmed(const Ink_layer ink, const float share, const float depth = 1.0F) -> Ink_layer {
    const auto deeper = [&](const float4 passed) { return depth == 1.0F ? passed : metal::powr(metal::max(passed, FLT_MIN), depth); };
    return {ink.passed.mapped([&](const float4 passed) { return metal::mix(float4(1.0F), deeper(passed), share); }), ink.reflected.mapped([&](const float4 turned) {
                return share * (1.0F - deeper(1.0F - turned));
            })};
}

template <typename Table>
static inline auto solved_ink(const Table inks, const uint plate) -> Ink_layer {
    const auto band = [&](const uint column) { return inks.read(uint2(column, plate)); };
    return {{band(ink_table_passed), band(ink_table_passed + 1U)}, {band(ink_table_reflected), band(ink_table_reflected + 1U)}};
}

static inline auto solid_darkness(const Ink_layer ink) -> float {
    const auto over_white = [](const float4 passed, const float4 turned) { return turned + safe_div(passed * passed, 1.0F - turned); };
    return 1.0F - metal::dot(metal::saturate(ink.passed.mapped(ink.reflected, over_white).color()), float3(1.0F / 3.0F));
}

// --- [LAMPS]

struct Lamp_light {
    float3 color MEANING("Light seen, with what the inks give off");
    float4 emission MEANING("Light the inks give off alone, then the mean wavelength of what excites them, um");
};

struct Lamp_response {
    metal::texture2d<float, metal::access::read> table;
    metal::texture2d<float, metal::access::read> inks;
    uint count;

    auto lit(const uint row, const Band_spectrum light) const -> float4 {
        const auto coefficients = [&](const uint first) {
            return metal::float4x4(table.read(uint2(first, row)), table.read(uint2(first + 1U, row)), table.read(uint2(first + 2U, row)), table.read(uint2(first + 3U, row)));
        };
        return coefficients(0U) * light.shorter + coefficients(4U) * light.longer;
    }

    template <typename Film>
    auto operator()(const Band_spectrum reflected, const Film film, const bool apart) const -> Lamp_light {
        struct Emitted {
            Band_spectrum through;
            float3 color;
            float3 emission;
            float2 excited;
        };

        const auto over = [&](const uint index, const Emitted held) {
            const uint plate = count - 1U - index;
            const float2 laid = film(plate);
            const auto glowing = [&] {
                const float4 light = lit(plate + 1U, held.through);
                const float2 whole = apart ? laid.x * lit(count + 1U + plate, held.through).xy : float2(0.0F);
                return Emitted{
                    held.through * filmed(solved_ink(inks, plate), laid.x, safe_div(laid.y, laid.x)).passed,
                    held.color + light.rgb * (light.a * laid.x),
                    held.emission + light.rgb * whole.x,
                    held.excited + whole
                };
            };
            return laid.x > 0.0F ? glowing() : held;
        };
        const auto seen = [&] {
            const Emitted total = fold(Steps<plate_limit_count>(count), Emitted{1.0F, lit(0U, reflected).rgb, float3(0.0F), float2(0.0F)}, over);
            return Lamp_light{total.color, float4(total.emission, safe_div(total.excited.y, total.excited.x))};
        };
        return metal::is_null_texture(table) ? Lamp_light{reflected.color(), float4(0.0F)} : seen();
    }
};

#endif
