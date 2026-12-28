#pragma once

#include "copying.h"
#include "halftones.h"
#include "inks.h"
#include "paper.h"
#include "processes.h"
#include "tearing.h"

// --- [VALUES] --------------------------------------------------------------------------

// --- [LATTICES]

PRESET Screen_lattice screen_lattice_square = {.columns = 8U, .aspect = 1.0F};
PRESET Screen_lattice screen_lattice_hexagonal = {.columns = 8U, .aspect = 0.8660254F, .stagger = 0.5F};
PRESET Screen_lattice screen_lattice_matrix = {.columns = 16U, .aspect = 1.0F};

// --- [OUTLINES]

PRESET Screen_mark screen_mark_round = {.outline = mark_outline_ellipse, .size = {1.0F, 1.0F}, .growth = {1.0F, 1.0F}};
PRESET Screen_mark screen_mark_euclidean = {.outline = mark_outline_ellipse, .size = {1.0F, 1.0F}, .growth = {1.0F, 1.0F}, .joining = 1.0F};
PRESET Screen_mark screen_mark_chain = {.outline = mark_outline_ellipse, .size = {1.0F, 0.78F}, .growth = {1.0F, 1.0F}, .joining = 1.0F};
PRESET Screen_mark screen_mark_square = {.outline = mark_outline_box, .size = {1.0F, 1.0F}, .growth = {1.0F, 1.0F}};
PRESET Screen_mark screen_mark_diamond = {.outline = mark_outline_star, .size = {1.4142135F, 1.4142135F}, .growth = {1.0F, 1.0F}, .sides = 4.0F};
PRESET Screen_mark screen_mark_triangle = {.outline = mark_outline_star, .size = {1.3F, 1.3F}, .growth = {1.0F, 1.0F}, .sides = 3.0F};
PRESET Screen_mark screen_mark_star = {.outline = mark_outline_star, .size = {1.4F, 1.4F}, .growth = {1.0F, 1.0F}, .sides = 5.0F, .inset = 0.5F};
PRESET Screen_mark screen_mark_cross = {.outline = mark_outline_cross, .size = {1.2F, 1.2F}, .growth = {1.0F, 1.0F}, .inset = 0.65F};
PRESET Screen_mark screen_mark_annulus = {.outline = mark_outline_ellipse, .size = {1.0F, 1.0F}, .growth = {1.0F, 1.0F}, .ring = 0.6F};
PRESET Screen_mark screen_mark_line = {.outline = mark_outline_box, .size = {4.0F, 1.0F}, .growth = {0.0F, 1.0F}};
PRESET Screen_mark screen_mark_crossed_lines = {.outline = mark_outline_box, .size = {4.0F, 1.0F}, .growth = {0.0F, 1.0F}, .crossing = 0.6F};
PRESET Screen_mark screen_mark_dash = {.outline = mark_outline_box, .size = {1.0F, 0.16F}, .growth = {1.0F, 0.0F}, .roundness = 1.0F};

// --- [GRAINS]

PRESET Screen_grain screen_grain_stochastic = {.dot = 1.6F, .spacing = 1.8F, .elongation = 1.0F, .rounds = 6U, .seed = 1U};
PRESET Screen_grain screen_grain_mezzotint = {.dot = 3.0F, .spacing = 2.4F, .elongation = 2.5F, .angle = 0.7853982F, .rounds = 6U, .seed = 2U};
PRESET Screen_grain screen_grain_aquatint = {.dot = 5.0F, .spacing = 1.5F, .elongation = 1.0F, .rounds = 6U, .seed = 3U};
PRESET Screen_grain screen_grain_reticulation = {.dot = 8.0F, .spacing = 1.3F, .elongation = 1.0F, .rounds = 6U, .seed = 4U};
PRESET Screen_grain screen_grain_fibers = {.dot = 2.0F, .spacing = 1.8F, .elongation = 8.0F, .rounds = 6U, .seed = 5U};

// --- [RASTERS]

PRESET Print_raster print_raster_risograph = {.resolution = {300.0F, 300.0F}, .dot = 1.0e-4F, .roundness = 1.0F, .coalescence = 2.0e-5F, .seed = 3U};
PRESET Print_raster print_raster_thermal = {.resolution = {203.0F, 203.0F}, .dot = 1.25e-4F, .roundness = 0.35F, .coalescence = 1.0e-5F, .dropout = 0.004F, .seed = 4U};
PRESET Print_raster print_raster_facsimile = {.resolution = {204.0F, 98.0F}, .dot = 2.4e-4F, .roundness = 0.2F, .dropout = 0.002F, .seed = 5U};
PRESET Print_raster print_raster_dot_matrix = {.resolution = {120.0F, 72.0F}, .dot = 3.2e-4F, .roundness = 1.0F, .coalescence = 2.0e-5F, .wander = 1.2e-5F, .band = 8U, .banding = 5.0e-5F, .seed = 6U};

// --- [INKS]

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

// --- [PLATE_MARKS]

PRESET Plate_marks plate_marks_sheetfed = {.distance = 0.003F, .length = 0.005F, .width = 8.8e-5F, .target = 0.003F, .wedge = 0.005F, .label = 0.004F};

// --- [OFFSET]

PRESET Print_press print_press_offset = {
    .film = 1.0e-6F,
    .roughness = 0.35F,
    .spread = 5e-6F,
    .raggedness = 1.5e-6F,
    .rim = 1.5e-5F,
    .rim_gain = 0.08F,
    .starvation = 0.002F,
    .misregistration = 2.5e-5F,
    .skew = 5e-5F,
    .mottle = {.amount = 0.02F, .width = 0.0006F, .length = 0.0006F}
};

PRESET Print_plate print_plates_offset[] = {
    {.ink = ink_offset_black,
        .screen = {.ruling = 175.0F, .angle = 0.785398F, .least_dot = 0.02F, .lattice = screen_lattice_square, .mark = screen_mark_chain},
        .press = print_press_offset,
        .neutral = 0.6F},
    {.ink = ink_offset_cyan, .screen = {.ruling = 175.0F, .angle = 0.261799F, .least_dot = 0.02F, .lattice = screen_lattice_square, .mark = screen_mark_chain}, .press = print_press_offset},
    {.ink = ink_offset_magenta, .screen = {.ruling = 175.0F, .angle = 1.308997F, .least_dot = 0.02F, .lattice = screen_lattice_square, .mark = screen_mark_chain}, .press = print_press_offset},
    {.ink = ink_offset_yellow, .screen = {.ruling = 175.0F, .least_dot = 0.02F, .lattice = screen_lattice_square, .mark = screen_mark_chain}, .press = print_press_offset}
};

PRESET Print_process print_process_offset = {
    .count = 4U,
    .texel_size = 5.0e-5F,
    .separation = {.ink_limit = 3.2F, .gain_compensation = 1.0F, .trap = 5e-5F, .economy = 1.0e-4F},
    .stock = {
        .reflectance = reflectance_coated_paper,
        .weight = 0.115F,
        .density = 1250.0F,
        .scattering = 70.0F,
        .spread = 4e-5F,
        .tooth = {.height = 1e-6F, .size = {0.00018F, 6e-5F}, .crossings = 3U},
        .fiber = 6e-5F,
        .formation = 0.004F,
        .formation_size = 0.003F,
        .roughness = 0.35F,
        .relaxation = 0.02F,
        .softness = 0.45F,
        .crossing = 0.004F
    }
};

// --- [NEWSPRINT]

PRESET Print_press print_press_newsprint = {
    .film = 1.5e-6F,
    .roughness = 0.9F,
    .spread = 1.8e-5F,
    .raggedness = 1.4e-5F,
    .starvation = 0.04F,
    .misregistration = 0.00012F,
    .skew = 0.0004F,
    .ghost = 0.03F,
    .ghost_offset = {0.0003F, 0.0011F},
    .mottle = {.amount = 0.12F, .width = 0.0005F, .length = 0.0005F},
    .streaks = {.amount = 0.03F, .width = 0.004F, .length = 0.4F, .angle = 1.570796F}
};

PRESET Print_plate print_plates_newsprint[] = {
    {.ink = ink_newsprint_black,
        .screen = {.ruling = 85.0F, .angle = 0.785398F, .least_dot = 0.04F, .lattice = screen_lattice_square, .mark = screen_mark_euclidean},
        .press = print_press_newsprint,
        .neutral = 0.7F},
    {.ink = ink_newsprint_cyan, .screen = {.ruling = 85.0F, .angle = 0.261799F, .least_dot = 0.04F, .lattice = screen_lattice_square, .mark = screen_mark_euclidean}, .press = print_press_newsprint},
    {.ink = ink_newsprint_magenta,
        .screen = {.ruling = 85.0F, .angle = 1.308997F, .least_dot = 0.04F, .lattice = screen_lattice_square, .mark = screen_mark_euclidean},
        .press = print_press_newsprint},
    {.ink = ink_newsprint_yellow, .screen = {.ruling = 85.0F, .least_dot = 0.04F, .lattice = screen_lattice_square, .mark = screen_mark_euclidean}, .press = print_press_newsprint}
};

PRESET Print_process print_process_newsprint = {
    .count = 4U,
    .texel_size = 5.0e-5F,
    .separation = {.ink_limit = 2.4F, .gain_compensation = 0.6F, .economy = 1.0e-4F},
    .stock = {
        .reflectance = reflectance_gray_board,
        .weight = 0.045F,
        .density = 667.0F,
        .scattering = 54.0F,
        .spread = 0.0001F,
        .tooth = {.height = 3.6e-6F, .size = {0.0005F, 0.0005F}, .detail = 5.0F, .roughness = 0.71F, .seed = 1U},
        .fiber = 0.00011F,
        .formation = 0.035F,
        .formation_size = 0.0012F,
        .roughness = 0.95F,
        .relaxation = 0.03F,
        .softness = 0.45F,
        .crossing = 0.004F,
        .flecks = {
            .scattered = {.shape = mark_shape_line, .spacing = 0.0041F, .size = 0.00042F, .size_spread = 0.3F, .width = 2.8e-05F, .curl = 3.0F, .angle_spread = 3.1415927F, .variation = 1.0F},
            .charring = 0.45F
        }
    }
};

// --- [RISOGRAPH]

PRESET Print_press print_press_risograph SOURCE(
    "sites.saic.edu EverythingRiso_2024.pdf and intranet.mcad.edu riso-info.pdf: register within a few millimeters between passes. Tracks of the feed tire by eye") = {
    .film = 4.0e-6F,
    .roughness = 0.9F,
    .spread = 8e-6F,
    .raggedness = 1e-5F,
    .starvation = 0.05F,
    .misregistration = 0.0008F,
    .skew = 0.001F,
    .ghost = 0.015F,
    .ghost_offset = {0.0F, 0.02F},
    .feed = {.lift = 0.02F, .width = 0.025F, .circumference = 0.11F},
    .mottle = {.amount = 0.09F, .width = 0.0004F, .length = 0.0005F},
    .streaks = {.amount = 0.05F, .width = 0.0015F, .length = 0.15F, .angle = 1.570796F}
};

PRESET Print_plate print_plates_risograph[] = {
    {.ink = ink_risograph_yellow, .screen = {.ruling = 150.0F, .lattice = {.columns = 52U, .aspect = 1.0F}, .grain = screen_grain_stochastic}, .press = print_press_risograph},
    {.ink = ink_risograph_fluorescent_pink, .screen = {.ruling = 150.0F, .lattice = {.columns = 52U, .aspect = 1.0F}, .grain = screen_grain_stochastic}, .press = print_press_risograph},
    {.ink = ink_risograph_blue, .screen = {.ruling = 150.0F, .lattice = {.columns = 52U, .aspect = 1.0F}, .grain = screen_grain_stochastic}, .press = print_press_risograph}
};

PRESET Print_process print_process_risograph = {
    .count = 3U,
    .texel_size = 5.0e-5F,
    .separation = {.ink_limit = 2.6F, .gain_compensation = 0.5F, .economy = 1.0e-4F},
    .stock = {
        .reflectance = reflectance_office_paper,
        .weight = 0.08F,
        .density = 755.0F,
        .scattering = 67.0F,
        .spread = 8e-5F,
        .tooth = {.height = 4.8e-6F, .size = {0.00047F, 0.00047F}, .detail = 5.0F, .roughness = 0.71F},
        .fiber = 0.00013F,
        .formation = 0.02F,
        .formation_size = 0.002F,
        .roughness = 0.95F,
        .relaxation = 0.02F,
        .softness = 0.45F,
        .crossing = 0.004F,
        .flecks = {
            .scattered = {.shape = mark_shape_line, .spacing = 0.011F, .size = 0.00049F, .size_spread = 0.3F, .width = 3.2e-05F, .curl = 3.0F, .angle_spread = 3.1415927F, .variation = 1.0F},
            .charring = 0.45F
        }
    }
};

// --- [SCREEN_PRINT]

PRESET Print_press print_press_screen_print = {
    .film = 1.2e-5F,
    .roughness = 0.6F,
    .spread = 1.2e-5F,
    .raggedness = 6e-6F,
    .rim = 6e-5F,
    .rim_gain = 0.12F,
    .starvation = 0.003F,
    .misregistration = 0.0002F,
    .skew = 0.0004F,
    .mottle = {.amount = 0.03F, .width = 0.0015F, .length = 0.0015F},
    .streaks = {.amount = 0.04F, .width = 0.002F, .length = 0.3F, .angle = 1.570796F}
};

PRESET Print_plate print_plates_screen_print[] = {
    {.ink = ink_hansa_yellow, .screen = {.ruling = 45.0F, .angle = 0.392699F, .least_dot = 0.05F, .lattice = screen_lattice_square, .mark = screen_mark_chain}, .press = print_press_screen_print},
    {.ink = ink_pyrrole_red, .screen = {.ruling = 45.0F, .angle = 0.916298F, .least_dot = 0.05F, .lattice = screen_lattice_square, .mark = screen_mark_chain}, .press = print_press_screen_print},
    {.ink = ink_phthalo_blue, .screen = {.ruling = 45.0F, .angle = 1.439897F, .least_dot = 0.05F, .lattice = screen_lattice_square, .mark = screen_mark_chain}, .press = print_press_screen_print},
    {.ink = ink_carbon_black,
        .screen = {.ruling = 45.0F, .angle = 1.178097F, .least_dot = 0.05F, .lattice = screen_lattice_square, .mark = screen_mark_chain},
        .press = print_press_screen_print,
        .neutral = 0.8F}
};

PRESET Print_process print_process_screen_print = {
    .count = 4U,
    .texel_size = 5.0e-5F,
    .separation = {.ink_limit = 3.0F, .gain_compensation = 0.8F, .economy = 1.0e-4F},
    .stock = {
        .reflectance = reflectance_natural_paper,
        .weight = 0.25F,
        .density = 800.0F,
        .scattering = 45.0F,
        .spread = 7e-5F,
        .tooth = {.height = 9e-6F, .size = {0.00048F, 0.00016F}, .crossings = 3U},
        .fiber = 0.00016F,
        .formation = 0.012F,
        .formation_size = 0.003F,
        .roughness = 0.9F,
        .relaxation = 0.03F,
        .softness = 0.45F,
        .crossing = 0.004F
    }
};

// --- [LETTERPRESS]

PRESET Print_press print_press_letterpress = {
    .film = 4.0e-6F,
    .roughness = 0.5F,
    .spread = 2e-5F,
    .raggedness = 1e-5F,
    .rim = 7e-5F,
    .rim_gain = 0.35F,
    .bite = 0.00014F,
    .starvation = 0.025F,
    .misregistration = 0.00012F,
    .skew = 0.0005F,
    .mottle = {.amount = 0.09F, .width = 0.0007F, .length = 0.0007F}
};

PRESET Print_plate print_plates_letterpress[] = {
    {.ink = ink_pyrrole_red, .screen = {.tool = 8.0e-5F}, .press = print_press_letterpress},
    {.ink = ink_carbon_black,
        .screen = {.ruling = 110.0F, .angle = 0.785398F, .least_dot = 0.05F, .lattice = screen_lattice_square, .mark = screen_mark_euclidean},
        .press = print_press_letterpress,
        .neutral = 0.9F}
};

PRESET Print_process print_process_letterpress = {
    .count = 2U,
    .texel_size = 5.0e-5F,
    .separation = {.ink_limit = 2.0F, .gain_compensation = 0.6F, .economy = 1.0e-4F},
    .stock = {
        .reflectance = reflectance_natural_paper,
        .weight = 0.3F,
        .density = 550.0F,
        .scattering = 40.0F,
        .spread = 9e-5F,
        .tooth = {.height = 1.6e-5F, .size = {0.00072F, 0.00024F}, .crossings = 3U},
        .fiber = 0.00024F,
        .formation = 0.015F,
        .formation_size = 0.004F,
        .roughness = 0.95F,
        .relaxation = 0.05F,
        .softness = 0.45F,
        .crossing = 0.004F,
        .flecks = {
            .scattered = {.shape = mark_shape_line, .spacing = 0.011F, .size = 0.00049F, .size_spread = 0.3F, .width = 6e-05F, .curl = 3.0F, .angle_spread = 3.1415927F, .variation = 1.0F},
            .charring = 0.45F
        }
    }
};

// --- [ENGRAVING]

PRESET Print_press print_press_engraving = {
    .film = 1.2e-5F, .roughness = 0.5F, .spread = 6.0e-6F, .raggedness = 8.0e-6F, .bite = -6.0e-5F, .starvation = 0.004F, .mottle = {.amount = 0.12F, .width = 4.0e-4F, .length = 4.0e-4F}
};

PRESET Print_plate print_plates_engraving[] = {
    {.ink = ink_vine_black,
        .screen = {.ruling = 60.0F, .angle = 0.4363323F, .least_dot = 0.04F, .relief = 2.2e-3F, .tool = 6.0e-4F, .lattice = screen_lattice_square, .mark = screen_mark_line},
        .press = print_press_engraving,
        .neutral = 1.0F}
};

PRESET Print_process print_process_engraving = {
    .count = 1U,
    .texel_size = 5.0e-5F,
    .separation = {.ink_limit = 1.0F, .gain_compensation = 0.8F, .economy = 1.0e-4F},
    .stock = {
        .reflectance = reflectance_cream_paper,
        .weight = 0.25F,
        .density = 600.0F,
        .scattering = 40.0F,
        .spread = 8.0e-5F,
        .tooth = {.height = 8.0e-6F, .size = {0.00048F, 1.6e-4F}, .crossings = 3U},
        .fiber = 1.6e-4F,
        .formation = 0.02F,
        .formation_size = 3.0e-3F,
        .roughness = 0.95F,
        .relaxation = 0.03F,
        .softness = 0.45F,
        .crossing = 0.004F
    }
};

// --- [MEZZOTINT]

PRESET Print_press print_press_mezzotint = {
    .film = 6.0e-6F, .roughness = 0.8F, .spread = 1.5e-5F, .raggedness = 1.5e-5F, .bite = -2.0e-5F, .starvation = 0.004F, .mottle = {.amount = 0.2F, .width = 5.0e-4F, .length = 5.0e-4F}
};

PRESET Print_plate print_plates_mezzotint[] = {
    {.ink = ink_bone_black, .screen = {.ruling = 115.0F, .lattice = {.columns = 23U, .aspect = 1.0F}, .grain = screen_grain_mezzotint}, .press = print_press_mezzotint, .neutral = 1.0F}
};

PRESET Print_process print_process_mezzotint = {
    .count = 1U,
    .texel_size = 5.0e-5F,
    .separation = {.ink_limit = 1.0F, .gain_compensation = 0.8F, .economy = 1.0e-4F},
    .stock = {
        .reflectance = reflectance_cream_paper,
        .weight = 0.25F,
        .density = 600.0F,
        .scattering = 40.0F,
        .spread = 1.0e-4F,
        .tooth = {.height = 1.0e-5F, .size = {0.0006F, 2.0e-4F}, .crossings = 3U},
        .fiber = 2.0e-4F,
        .formation = 0.02F,
        .formation_size = 3.0e-3F,
        .roughness = 0.95F,
        .relaxation = 0.03F,
        .softness = 0.45F,
        .crossing = 0.004F
    }
};

// --- [LINOCUT]

PRESET Print_press print_press_linocut = {
    .film = 9.0e-6F,
    .roughness = 0.5F,
    .spread = 3e-5F,
    .raggedness = 2.5e-5F,
    .rim = 0.00022F,
    .rim_gain = 0.3F,
    .bite = 4e-5F,
    .starvation = 0.07F,
    .misregistration = 0.0005F,
    .skew = 0.002F,
    .mottle = {.amount = 0.2F, .width = 0.0005F, .length = 0.0005F},
    .chatter = {.amount = 0.035F, .width = 0.0007F, .length = 0.009F, .angle = 0.5F}
};

PRESET Print_plate print_plates_linocut[] = {
    {.ink = ink_yellow_ochre, .screen = {.tool = 7.0e-4F}, .press = print_press_linocut},
    {.ink = ink_phthalo_green, .screen = {.tool = 6.0e-4F}, .press = print_press_linocut},
    {.ink = ink_carbon_black, .screen = {.tool = 5.0e-4F}, .press = print_press_linocut, .neutral = 1.0F}
};

PRESET Print_process print_process_linocut = {
    .count = 3U,
    .texel_size = 5.0e-5F,
    .separation = {.ink_limit = 3.0F, .economy = 1.0e-4F},
    .stock = {
        .reflectance = reflectance_cream_paper,
        .weight = 0.12F,
        .density = 600.0F,
        .scattering = 40.0F,
        .spread = 9e-5F,
        .tooth = {.height = 5.6e-6F, .size = {0.0008F, 0.0008F}, .detail = 5.0F, .roughness = 0.71F, .laid = 0.0011F, .chain = 0.027F, .mark = 2e-5F, .seed = 3U},
        .fiber = 0.00026F,
        .formation = 0.03F,
        .formation_size = 0.003F,
        .roughness = 0.95F,
        .relaxation = 0.03F,
        .softness = 0.45F,
        .crossing = 0.004F,
        .flecks = {
            .scattered = {.shape = mark_shape_line, .spacing = 0.0063F, .size = 0.00063F, .size_spread = 0.3F, .width = 6.5e-05F, .curl = 3.0F, .angle_spread = 3.1415927F, .variation = 1.0F},
            .charring = 0.45F
        }
    }
};

// --- [WOODBLOCK]

PRESET Print_press print_press_woodblock = {
    .film = 2.0e-6F,
    .roughness = 0.95F,
    .spread = 3e-5F,
    .raggedness = 4e-5F,
    .bite = 2e-5F,
    .starvation = 0.04F,
    .misregistration = 0.0003F,
    .skew = 0.0008F,
    .mottle = {.amount = 0.12F, .width = 0.0012F, .length = 0.0012F},
    .streaks = {.amount = 0.22F, .width = 0.0006F, .length = 0.05F, .angle = 0.02F}
};

PRESET Print_plate print_plates_woodblock[] = {
    {.ink = ink_gamboge, .screen = {.tool = 5.0e-4F}, .press = print_press_woodblock},
    {.ink = ink_indigo, .screen = {.tool = 5.0e-4F}, .press = print_press_woodblock},
    {.ink = ink_prussian_blue, .screen = {.tool = 4.0e-4F}, .press = print_press_woodblock},
    {.ink = ink_lampblack, .screen = {.tool = 2.5e-4F}, .press = print_press_woodblock, .neutral = 0.9F}
};

PRESET Print_process print_process_woodblock = {
    .count = 4U,
    .texel_size = 5.0e-5F,
    .separation = {.ink_limit = 3.0F, .economy = 1.0e-4F},
    .stock = {
        .reflectance = reflectance_cream_paper,
        .weight = 0.06F,
        .density = 380.0F,
        .scattering = 30.0F,
        .spread = 0.00013F,
        .tooth = {.height = 1.4e-5F, .size = {0.0009F, 0.0003F}, .crossings = 3U, .detail = 5.0F, .roughness = 0.71F, .laid = 0.0011F, .chain = 0.027F, .mark = 1e-5F, .seed = 3U},
        .fiber = 0.0003F,
        .formation = 0.05F,
        .formation_size = 0.0025F,
        .roughness = 1.0F,
        .relaxation = 0.05F,
        .softness = 0.45F,
        .crossing = 0.004F,
        .flecks = {
            .scattered = {.shape = mark_shape_line, .spacing = 0.005F, .size = 0.0011F, .size_spread = 0.3F, .width = 7.5e-05F, .curl = 3.0F, .angle_spread = 3.1415927F, .variation = 1.0F},
            .charring = 0.45F
        }
    }
};

// --- [THERMAL]

PRESET Print_press print_press_thermal = {
    .film = 1.0e-6F,
    .roughness = 0.4F,
    .spread = 4e-6F,
    .raggedness = 6e-6F,
    .starvation = 0.01F,
    .mottle = {.amount = 0.06F, .width = 0.0003F, .length = 0.0003F},
    .streaks = {.amount = 0.08F, .width = 0.0005F, .length = 0.3F, .angle = 1.570796F}
};

PRESET Print_plate print_plates_thermal[] = {
    {.ink = ink_thermal_black, .screen = {.ruling = 203.0F, .lattice = {.columns = 52U, .aspect = 1.0F}, .grain = screen_grain_stochastic}, .press = print_press_thermal, .neutral = 1.0F}
};

PRESET Print_process print_process_thermal = {
    .count = 1U,
    .texel_size = 5.0e-5F,
    .separation = {.ink_limit = 1.0F, .gain_compensation = 0.6F, .economy = 1.0e-4F},
    .stock = {
        .reflectance = reflectance_white_board,
        .weight = 0.055F,
        .density = 900.0F,
        .scattering = 70.0F,
        .spread = 5e-5F,
        .tooth = {.height = 2e-6F, .size = {0.00024F, 8e-5F}, .crossings = 3U},
        .fiber = 8e-5F,
        .formation = 0.012F,
        .formation_size = 0.002F,
        .roughness = 0.4F,
        .relaxation = 0.01F,
        .softness = 0.45F,
        .crossing = 0.004F
    }
};

// --- [PHOTOCOPY]

PRESET Print_press print_press_photocopy = {
    .film = 8.0e-6F, .roughness = 0.45F, .spread = 6e-6F, .raggedness = 1.4e-5F, .starvation = 0.01F, .mottle = {.amount = 0.08F, .width = 0.0004F, .length = 0.0004F}
};

PRESET Print_plate print_plates_photocopy[] = {{.ink = ink_toner_black, .screen = {.tool = 3.0e-5F}, .press = print_press_photocopy, .neutral = 1.0F}};

PRESET Print_process print_process_photocopy = {
    .count = 1U,
    .texel_size = 5.0e-5F,
    .separation = {.ink_limit = 1.0F, .economy = 1.0e-4F},
    .stock = {
        .reflectance = reflectance_office_paper,
        .weight = 0.08F,
        .density = 755.0F,
        .scattering = 67.0F,
        .spread = 7e-5F,
        .tooth = {.height = 3e-6F, .size = {0.0004F, 0.0004F}, .detail = 5.0F, .roughness = 0.71F},
        .fiber = 0.00011F,
        .formation = 0.02F,
        .formation_size = 0.0025F,
        .roughness = 0.9F,
        .relaxation = 0.02F,
        .softness = 0.45F,
        .crossing = 0.004F
    }
};

// --- [DOT_MATRIX]

PRESET Print_press print_press_dot_matrix = {
    .film = 2.0e-6F,
    .roughness = 0.9F,
    .spread = 1e-5F,
    .raggedness = 1.6e-5F,
    .rim = 5e-5F,
    .rim_gain = 0.2F,
    .bite = 2.5e-5F,
    .starvation = 0.12F,
    .mottle = {.amount = 0.25F, .width = 0.0009F, .length = 0.0009F},
    .streaks = {.amount = 0.1F, .width = 0.0028F, .length = 0.2F}
};

PRESET Print_plate print_plates_dot_matrix[] = {
    {.ink = ink_ribbon_black, .screen = {.ruling = 72.0F, .lattice = {.columns = 52U, .aspect = 1.0F}, .grain = screen_grain_stochastic}, .press = print_press_dot_matrix, .neutral = 1.0F}
};

PRESET Print_process print_process_dot_matrix = {
    .count = 1U,
    .texel_size = 5.0e-5F,
    .separation = {.ink_limit = 1.0F, .gain_compensation = 0.6F, .economy = 1.0e-4F},
    .stock = {
        .reflectance = reflectance_white_board,
        .weight = 0.06F,
        .density = 750.0F,
        .scattering = 60.0F,
        .spread = 8e-5F,
        .tooth = {.height = 3.6e-6F, .size = {0.00044F, 0.00044F}, .detail = 5.0F, .roughness = 0.71F},
        .fiber = 0.00012F,
        .formation = 0.03F,
        .formation_size = 0.0025F,
        .roughness = 0.95F,
        .relaxation = 0.02F,
        .softness = 0.45F,
        .crossing = 0.004F
    }
};

// --- [SCREEN_PRINT_ON_DARK]

PRESET Print_plate print_plates_screen_print_on_dark[] = {
    {.ink = ink_opaque_white,
        .screen = {.ruling = 45.0F, .angle = 1.178097F, .least_dot = 0.05F, .lattice = screen_lattice_square, .mark = screen_mark_chain},
        .press = print_press_screen_print,
        .growth = -0.00025F},
    {.ink = ink_hansa_yellow, .screen = {.ruling = 45.0F, .angle = 0.392699F, .least_dot = 0.05F, .lattice = screen_lattice_square, .mark = screen_mark_chain}, .press = print_press_screen_print},
    {.ink = ink_pyrrole_red, .screen = {.ruling = 45.0F, .angle = 0.916298F, .least_dot = 0.05F, .lattice = screen_lattice_square, .mark = screen_mark_chain}, .press = print_press_screen_print},
    {.ink = ink_phthalo_blue, .screen = {.ruling = 45.0F, .angle = 1.439897F, .least_dot = 0.05F, .lattice = screen_lattice_square, .mark = screen_mark_chain}, .press = print_press_screen_print}
};

PRESET Print_process print_process_screen_print_on_dark = {
    .count = 4U,
    .texel_size = 5.0e-5F,
    .separation = {.ink_limit = 4.0F, .gain_compensation = 0.8F, .absolute = 1.0F, .economy = 1.0e-4F},
    .stock = {
        .reflectance = reflectance_natural_paper,
        .dye = {1.25F, 1.25F, 1.22F},
        .weight = 0.27F,
        .density = 800.0F,
        .scattering = 45.0F,
        .spread = 7e-5F,
        .tooth = {.height = 9e-6F, .size = {0.00048F, 0.00016F}, .crossings = 3U},
        .fiber = 0.00016F,
        .formation = 0.012F,
        .formation_size = 0.003F,
        .roughness = 0.9F,
        .relaxation = 0.03F,
        .softness = 0.45F,
        .crossing = 0.004F
    }
};

// --- [WHOLE_SHEET]

PRESET Paper_sheet Paper_sheet_flat = {
    .size = {0.21F, 0.297F}, .contact = 1.0F, .age = {.color = {0.93F, 0.8F, 0.5F}, .edge_reach = 0.01F}, .light = {.toward = {-0.7F, -0.6F, 1.0F}, .ambient = 0.5F, .spread = 0.05F}
};

PRESET Paper_sheet Paper_sheet_folded = {
    .size = {0.21F, 0.297F},
    .contact = 1.0F,
    .age = {.color = {0.93F, 0.8F, 0.5F}, .yellowing = 0.25F, .edge = 0.5F, .edge_reach = 0.008F},
    .light = {.toward = {-0.7F, -0.6F, 1.0F}, .ambient = 0.5F, .spread = 0.05F}
};

PRESET Sheet_crease Whole_sheet_folded_folds[] = {
    {.from = {-0.5F, 0.0F}, .to = {0.5F, 0.0F}, .angle = 0.22F, .radius = 0.00018F, .wear = 0.55F, .band = 0.0009F, .crossing = sheet_crossing_turning},
    {.from = {0.0F, -0.5F}, .to = {0.0F, 0.5F}, .angle = -0.2F, .radius = 0.00016F, .wear = 0.45F, .band = 0.0008F, .crossing = sheet_crossing_turning},
    {.from = {-0.06F, 0.071F}, .to = {0.09F, 0.073F}, .angle = -0.16F, .radius = 0.00014F, .taper = 0.03F, .wear = 0.3F, .band = 0.00065F, .crossing = sheet_crossing_apart}
};

PRESET Paper_waves Whole_sheet_folded_waves[] = {{.height = 0.0003F, .width = 0.05F, .length = 0.08F, .angle = 0.4F}};

PRESET Paper_sheet Paper_sheet_crumpled = {
    .size = {0.21F, 0.297F},
    .contact = 1.0F,
    .crushing = {.size = 0.055F, .ratio = 0.62F, .count = 6U, .slope = 0.085F, .evenness = 0.15F, .patch = 0.1F, .width = 0.0002F, .wear = 0.35F, .seed = 5U},
    .age = {.color = {0.93F, 0.8F, 0.5F}, .yellowing = 0.1F, .edge_reach = 0.01F},
    .light = {.toward = {-0.7F, -0.6F, 1.0F}, .ambient = 0.5F, .spread = 0.05F}
};

PRESET Paper_waves Whole_sheet_crumpled_waves[] = {{.height = 0.0003F, .width = 0.05F, .length = 0.08F, .angle = 0.4F}};

PRESET Paper_sheet Paper_sheet_torn = {
    .size = {0.19F, 0.26F},
    .contact = 1.0F,
    .tear = {.sides = {0.0F, 0.0F, 0.0F, 0.012F}, .wander = 0.06F, .core = 0.002F},
    .age = {.color = {0.93F, 0.8F, 0.5F}, .yellowing = 0.2F, .edge_reach = 0.01F},
    .light = {.toward = {-0.7F, -0.6F, 1.0F}, .ambient = 0.5F, .spread = 0.05F}
};

PRESET Paper_rip Whole_sheet_torn_rips[] = {{.count = 5U, .action = rip_action_removed, .following = 0.5F, .straying = 0.004F, .core = 0.0022F, .lift = 0.0006F}};

PRESET Rip_point Whole_sheet_torn_points[] = {{.place = {0.1F, -0.02F}}, {.place = {0.07F, -0.045F}}, {.place = {0.045F, -0.06F}}, {.place = {0.03F, -0.095F}}, {.place = {0.012F, -0.135F}}};

PRESET Paper_waves Whole_sheet_torn_waves[] = {{.height = 0.0003F, .width = 0.05F, .length = 0.08F, .angle = 0.4F}};

PRESET Paper_sheet Paper_sheet_burned = {
    .size = {0.19F, 0.26F},
    .contact = 1.0F,
    .burn =
        {.sides = {0.022F, 0.0F, 0.0F, 0.03F},
            .wander = 0.045F,
            .charring = 1.6F,
            .char_reach = 0.0011F,
            .tar = 2.3F,
            .tar_reach = 0.002F,
            .plateau = 0.17F,
            .plateau_reach = 0.007F,
            .tooth = 0.0012F,
            .flake = 0.009F,
            .flake_lift = 0.0006F},
    .age = {.color = {0.93F, 0.8F, 0.5F}, .yellowing = 0.3F, .edge = 0.4F, .edge_reach = 0.01F},
    .light = {.toward = {-0.7F, -0.6F, 1.0F}, .ambient = 0.5F, .spread = 0.05F}
};

PRESET Paper_waves Whole_sheet_burned_waves[] = {{.height = 0.0005F, .width = 0.03F, .length = 0.04F, .angle = 0.4F}};

PRESET Paper_sheet Paper_sheet_aged = {
    .size = {0.21F, 0.297F},
    .contact = 1.0F,
    .age = {.color = {0.93F, 0.8F, 0.5F}, .yellowing = 0.9F, .edge = 1.6F, .edge_reach = 0.012F, .crease = 7.5F, .grime = 0.1F},
    .light = {.toward = {-0.7F, -0.6F, 1.0F}, .ambient = 0.5F, .spread = 0.05F}
};

PRESET Sheet_crease Whole_sheet_aged_folds[] = {{.from = {-0.5F, 0.0F}, .to = {0.5F, 0.0F}, .angle = 0.12F, .radius = 0.0002F, .wear = 0.4F, .band = 0.0008F, .crossing = sheet_crossing_turning}};

PRESET Paper_waves Whole_sheet_aged_waves[] = {{.height = 0.0003F, .width = 0.05F, .length = 0.08F, .angle = 0.4F}};

PRESET Paper_marks Whole_sheet_aged_marks[] = {
    {.scattered = {.shape = mark_shape_spot, .spacing = 0.128F, .size = 0.05F, .size_spread = 0.5F, .roughness = 0.18F}, .browning = 0.35F, .rim = 1.3F, .rim_width = 0.0005F},
    {.scattered = {.shape = mark_shape_spot, .spacing = 0.02F, .size = 0.0009F, .size_spread = 0.75F, .softness = 1.0F, .variation = 1.0F}, .browning = 4.0F}
};

PRESET Paper_sheet Paper_sheet_pasted = {
    .size = {0.6F, 0.85F}, .contact = 1.0F, .age = {.color = {0.93F, 0.8F, 0.5F}, .yellowing = 0.2F, .edge_reach = 0.02F}, .light = {.toward = {-0.7F, -0.6F, 1.0F}, .ambient = 0.5F, .spread = 0.05F}
};

PRESET Paper_waves Whole_sheet_pasted_waves[] = {{.height = 0.0001F, .width = 0.03F, .length = 0.05F, .angle = 0.4F}};

PRESET Paper_marks Whole_sheet_pasted_marks[] = {
    {.scattered = {.shape = mark_shape_lap, .spacing = 0.22F, .size = 0.2F, .size_spread = 0.3F, .width = 0.008F, .curl = 0.48F, .angle = -1.1F, .angle_spread = 0.2F}, .height = 0.00035F},
    {.scattered = {.shape = mark_shape_lap, .spacing = 0.4F, .size = 0.2F, .size_spread = 0.3F, .width = 0.008F, .curl = 0.2F, .fork = 0.48F, .angle = -1.1F, .angle_spread = 0.2F, .seed = 1U},
        .height = 0.00035F},
    {.scattered = {.shape = mark_shape_line, .spacing = 0.055F, .size = 0.032F, .size_spread = 0.3F, .width = 0.0006F, .curl = 0.48F, .fork = 0.31F, .angle = -1.1F, .angle_spread = 0.2F},
        .height = 0.00025F}
};

PRESET Paper_sheet Paper_sheet_freshly_pasted = {
    .size = {0.6F, 0.85F}, .contact = 1.0F, .age = {.color = {0.93F, 0.8F, 0.5F}, .yellowing = 0.2F, .edge_reach = 0.02F}, .light = {.toward = {-0.7F, -0.6F, 1.0F}, .ambient = 0.5F, .spread = 0.05F}
};

PRESET Paper_waves Whole_sheet_freshly_pasted_waves[] = {{.height = 0.0001F, .width = 0.03F, .length = 0.05F, .angle = 0.4F}};

PRESET Paper_marks Whole_sheet_freshly_pasted_marks[] = {
    {.scattered = {.shape = mark_shape_spot, .spacing = 0.1F, .size = 0.16F, .size_spread = 0.4F, .roughness = 0.2F}, .water = 1.0F},
    {.scattered = {.shape = mark_shape_spot, .spacing = 0.012F, .size = 0.0012F, .size_spread = 0.4F, .roughness = 0.2F}, .water = -1.0F},
    {.scattered = {.shape = mark_shape_lap, .spacing = 0.22F, .size = 0.2F, .size_spread = 0.3F, .width = 0.008F, .curl = 0.48F, .angle = -1.1F, .angle_spread = 0.2F}, .height = 0.00035F},
    {.scattered = {.shape = mark_shape_lap, .spacing = 0.4F, .size = 0.2F, .size_spread = 0.3F, .width = 0.008F, .curl = 0.2F, .fork = 0.48F, .angle = -1.1F, .angle_spread = 0.2F, .seed = 1U},
        .height = 0.00035F},
    {.scattered = {.shape = mark_shape_line, .spacing = 0.055F, .size = 0.032F, .size_spread = 0.3F, .width = 0.0006F, .curl = 0.48F, .fork = 0.31F, .angle = -1.1F, .angle_spread = 0.2F},
        .height = 0.00025F}
};

PRESET Paper_sheet Paper_sheet_corrugated = {
    .size = {0.3F, 0.4F}, .contact = 1.0F, .age = {.color = {0.93F, 0.8F, 0.5F}, .edge_reach = 0.01F}, .light = {.toward = {-0.8F, -0.5F, 0.9F}, .ambient = 0.5F, .spread = 0.05F}
};

PRESET Paper_waves Whole_sheet_corrugated_waves[] = {{.height = 3e-05F, .width = 0.0072F, .angle = 1.5707964F}};

PRESET Paper_sheet Paper_sheet_rained_on = {
    .size = {0.42F, 0.594F},
    .contact = 1.0F,
    .age = {.color = {0.93F, 0.8F, 0.5F}, .yellowing = 0.3F, .edge = 0.4F, .edge_reach = 0.012F},
    .light = {.toward = {-0.8F, -0.5F, 0.8F}, .ambient = 0.5F, .spread = 0.05F}
};

PRESET Sheet_crease Whole_sheet_rained_on_folds[] = {
    {.from = {-0.5F, 0.0F}, .to = {0.5F, 0.0F}, .angle = 0.22F, .radius = 0.00018F, .wear = 0.55F, .band = 0.0009F, .crossing = sheet_crossing_turning},
    {.from = {0.0F, -0.5F}, .to = {0.0F, 0.5F}, .angle = -0.2F, .radius = 0.00016F, .wear = 0.45F, .band = 0.0008F, .crossing = sheet_crossing_turning},
    {.from = {-0.06F, 0.071F}, .to = {0.09F, 0.073F}, .angle = -0.16F, .radius = 0.00014F, .taper = 0.03F, .wear = 0.3F, .band = 0.00065F, .crossing = sheet_crossing_apart}
};

PRESET Paper_waves Whole_sheet_rained_on_waves[] = {{.height = 0.0008F, .width = 0.035F, .length = 0.0875F}};

PRESET Paper_marks Whole_sheet_rained_on_marks[] = {
    {.scattered = {.shape = mark_shape_spot, .spacing = 0.22F, .size = 0.07F, .size_spread = 0.5F, .roughness = 0.18F}, .browning = 0.12F, .rim = 0.5F, .rim_width = 0.0007F},
    {.scattered = {.shape = mark_shape_spot, .spacing = 0.03F, .size = 0.0039F, .size_spread = 0.45F, .roughness = 0.18F, .angle = 1.5707964F}, .rim = 0.5F, .rim_width = 0.0007F, .carrying = 0.012F},
    {.scattered = {.shape = mark_shape_run, .spacing = 0.2F, .size = 0.195F, .size_spread = 0.35F, .width = 0.004F, .roughness = 0.9F, .angle = 1.5707964F},
        .rim = 0.5F,
        .rim_width = 0.0007F,
        .carrying = 0.012F}
};

PRESET Paper_sheet Paper_sheet_intaglio = {
    .size = {0.28F, 0.38F},
    .contact = 1.0F,
    .plate_mark = {.size = {0.18F, 0.24F}, .depth = 0.00022F, .corner = 0.0018F, .bevel = 0.0014F, .flattening = 0.75F},
    .tear = {.sides = {0.0015F, 0.0015F, 0.0015F, 0.0015F}, .wander = 0.02F, .core = 0.0008F},
    .age = {.color = {0.93F, 0.8F, 0.5F}, .yellowing = 0.1F, .edge_reach = 0.01F},
    .light = {.toward = {-1.0F, -0.35F, 0.45F}, .ambient = 0.4F, .spread = 0.05F}
};

PRESET Paper_sheet Paper_sheet_dog_eared = {
    .size = {0.21F, 0.297F}, .contact = 1.0F, .age = {.color = {0.93F, 0.8F, 0.5F}, .edge_reach = 0.01F}, .light = {.toward = {-0.7F, -0.6F, 1.0F}, .ambient = 0.5F, .spread = 0.05F}
};

PRESET Paper_curl Whole_sheet_dog_eared_curls[] = {{.from = {0.075F, -0.15F}, .to = {0.106F, -0.112F}, .radius = {0.0009F, 0.0016F}, .turn = 2.7F}};

// --- [IMAGING_SCAN]

PRESET Imaging_scan Imaging_scan_flatbed = {
    .lid = {0.78F, 0.78F, 0.76F},
    .skew = 0.006F,
    .gutter_reach = 0.03F,
    .lamp = 0.012F,
    .lamp_lean = 0.7F,
    .lamp_return = 0.55F,
    .lift = 0.0025F,
    .shadow = 0.7F,
    .drag_length = 0.05F,
    .streaks = 0.006F,
    .streak_width = 0.004F,
    .fringe = {2e-06F, 6.5e-06F},
    .white = 1.0F,
    .wipes = {.amount = 0.004F, .width = 0.002F, .length = 0.06F, .angle = 0.4F},
    .debris = {
        .color = {0.22F, 0.2F, 0.18F},
        .dust = {.shape = mark_shape_spot, .spacing = 0.012F, .clear = 0.3F, .burst = 0.04F, .size = 2.4e-05F, .size_spread = 0.9F, .roughness = 0.24F},
        .hairs = {
            .shape = mark_shape_line,
            .spacing = 0.18F,
            .clear = 0.5F,
            .burst = 0.04F,
            .size = 0.0015F,
            .size_spread = 0.35F,
            .width = 6e-05F,
            .curl = 3.0F,
            .angle_spread = 3.1415927F,
            .variation = 1.0F
        }
    }
};

PRESET Imaging_scan Imaging_scan_book = {
    .lid = {0.02F, 0.02F, 0.02F},
    .skew = -0.008F,
    .spine = -0.5F,
    .gutter = 0.02F,
    .gutter_reach = 0.042F,
    .lamp = 0.009F,
    .lamp_lean = 0.7F,
    .lamp_return = 0.55F,
    .lift = 0.004F,
    .shadow = 0.7F,
    .focus = 0.06F,
    .drag_length = 0.05F,
    .streaks = 0.01F,
    .streak_width = 0.004F,
    .fringe = {2e-06F, 6.5e-06F},
    .white = 0.92F,
    .wipes = {.amount = 0.0F, .width = 0.002F, .length = 0.06F, .angle = 0.4F},
    .debris = {
        .color = {0.22F, 0.2F, 0.18F},
        .dust = {.shape = mark_shape_spot, .spacing = 0.0094F, .clear = 0.3F, .burst = 0.04F, .size = 2.8e-05F, .size_spread = 0.9F, .roughness = 0.24F},
        .hairs = {
            .shape = mark_shape_line,
            .spacing = 0.155F,
            .clear = 0.5F,
            .burst = 0.04F,
            .size = 0.0015F,
            .size_spread = 0.35F,
            .width = 6e-05F,
            .curl = 3.0F,
            .angle_spread = 3.1415927F,
            .variation = 1.0F
        }
    }
};

PRESET Imaging_scan Imaging_scan_dragged = {
    .lid = {0.03F, 0.03F, 0.03F},
    .skew = 0.03F,
    .gutter_reach = 0.03F,
    .lamp = 0.012F,
    .lamp_lean = 0.8F,
    .lamp_return = 0.35F,
    .lift = 0.004F,
    .shadow = 0.7F,
    .drag = 0.004F,
    .sway = 0.003F,
    .drag_length = 0.05F,
    .streaks = 0.06F,
    .streak_width = 0.006F,
    .banding = 0.05F,
    .split = 0.0002F,
    .fringe = {2e-06F, 6.5e-06F},
    .black = 0.01F,
    .white = 0.95F,
    .wipes = {.amount = 0.008F, .width = 0.0025F, .length = 0.08F, .angle = 1.2F},
    .debris = {
        .color = {0.22F, 0.2F, 0.18F},
        .dust = {.shape = mark_shape_spot, .spacing = 0.0051F, .clear = 0.3F, .burst = 0.04F, .size = 3.2e-05F, .size_spread = 0.9F, .roughness = 0.24F},
        .hairs = {
            .shape = mark_shape_line,
            .spacing = 0.082F,
            .clear = 0.5F,
            .burst = 0.04F,
            .size = 0.0018F,
            .size_spread = 0.35F,
            .width = 6e-05F,
            .curl = 3.0F,
            .angle_spread = 3.1415927F,
            .variation = 1.0F
        }
    }
};

PRESET Imaging_scan Imaging_scan_dirty = {
    .lid = {0.78F, 0.78F, 0.76F},
    .skew = 0.006F,
    .gutter_reach = 0.03F,
    .lamp = 0.012F,
    .lamp_lean = 0.7F,
    .lamp_return = 0.55F,
    .lift = 0.0025F,
    .shadow = 0.7F,
    .drag_length = 0.05F,
    .streaks = 0.006F,
    .streak_width = 0.004F,
    .fringe = {2e-06F, 6.5e-06F},
    .white = 1.0F,
    .wipes = {.amount = 0.004F, .width = 0.002F, .length = 0.06F, .angle = 0.4F},
    .debris = {
        .color = {0.22F, 0.2F, 0.18F},
        .dust = {.shape = mark_shape_spot, .spacing = 0.0014F, .clear = 0.3F, .burst = 0.04F, .size = 2.4e-05F, .size_spread = 0.9F, .roughness = 0.24F},
        .hairs =
            {.shape = mark_shape_line,
                .spacing = 0.18F,
                .clear = 0.5F,
                .burst = 0.04F,
                .size = 0.0015F,
                .size_spread = 0.35F,
                .width = 6e-05F,
                .curl = 3.0F,
                .angle_spread = 3.1415927F,
                .variation = 1.0F},
        .flakes = {.shape = mark_shape_spot, .spacing = 0.07F, .size = 0.0012F, .size_spread = 0.5F, .roughness = 0.35F}
    }
};

PRESET Imaging_scan Imaging_scan_open_lid = {
    .lid = {0.0F, 0.0F, 0.0F},
    .skew = 0.006F,
    .gutter_reach = 0.03F,
    .lamp = 0.012F,
    .lamp_lean = 0.7F,
    .lamp_return = 0.55F,
    .lift = 0.0025F,
    .shadow = 0.7F,
    .drag_length = 0.05F,
    .streaks = 0.006F,
    .streak_width = 0.004F,
    .fringe = {2e-06F, 6.5e-06F},
    .veil = {0.009F, 0.0095F, 0.0065F},
    .white = 1.0F,
    .wipes = {.amount = 0.004F, .width = 0.002F, .length = 0.06F, .angle = 0.4F},
    .debris = {
        .color = {0.22F, 0.2F, 0.18F},
        .dust = {.shape = mark_shape_spot, .spacing = 0.012F, .clear = 0.3F, .burst = 0.04F, .size = 2.4e-05F, .size_spread = 0.9F, .roughness = 0.24F},
        .hairs = {
            .shape = mark_shape_line,
            .spacing = 0.18F,
            .clear = 0.5F,
            .burst = 0.04F,
            .size = 0.0015F,
            .size_spread = 0.35F,
            .width = 6e-05F,
            .curl = 3.0F,
            .angle_spread = 3.1415927F,
            .variation = 1.0F
        }
    }
};

// --- [IMAGING_PAGE_PHOTOGRAPH]

PRESET Imaging_page_photograph Imaging_page_photograph_book = {
    .aim = {0.0F, 0.01F},
    .distance = 0.38F,
    .tilt = 0.22F,
    .turn = 1.45F,
    .roll = 0.03F,
    .view = 1.15F,
    .focus = 0.012F,
    .rise = 0.011F,
    .reach = 0.024F,
    .ground = {0.13F, 0.08F, 0.05F},
    .light = {.toward = {-1.0F, -0.36F, 0.71F}, .ambient = 0.35F, .spread = 0.12F},
    .shadow = {.center = {0.09F, 0.05F}, .size = {0.09F, 0.2F}, .turn = 0.35F, .corner = 0.03F, .height = 0.25F, .darkness = 0.85F}
};

PRESET Imaging_page_photograph Imaging_page_photograph_sheet = {
    .aim = {0.0F, 0.0F},
    .distance = 0.34F,
    .tilt = 0.12F,
    .turn = 1.6F,
    .roll = -0.02F,
    .view = 1.15F,
    .focus = 0.01F,
    .rise = 0.0F,
    .reach = 0.024F,
    .ground = {0.3F, 0.21F, 0.14F},
    .light = {.toward = {0.6F, -0.8F, 1.0F}, .ambient = 0.5F, .spread = 0.2F},
    .shadow = {.center = {0.0F, 0.09F}, .size = {0.075F, 0.155F}, .turn = 0.0F, .corner = 0.012F, .height = 0.32F, .darkness = 0.6F}
};

// --- [PHOTOCOPIER]

PRESET Photocopier Photocopier_office = {
    .blur = 7e-05F,
    .exposure = 0.4F,
    .contrast = 5.0F,
    .starvation = 0.15F,
    .starvation_reach = 0.0025F,
    .grain = 0.03F,
    .grain_size = 7e-05F,
    .stray = {.shape = mark_shape_spot, .spacing = 0.0026F, .size = 8.7e-05F, .size_spread = 0.35F, .roughness = 0.24F},
    .stray_reach = 0.0004F,
    .scars = {.shape = mark_shape_spot, .spacing = 0.13F, .size = 0.00062F, .size_spread = 0.35F, .roughness = 0.24F},
    .drum_length = 0.094F,
    .supply = 1.0F,
    .enlargement = 1.0F,
    .skew_spread = 0.001F,
    .shift_spread = 0.0003F,
    .glass = {.color = {0.3F, 0.3F, 0.3F}, .dust = {.shape = mark_shape_spot, .spacing = 0.027F, .clear = 0.3F, .burst = 0.05F, .size = 3.2e-05F, .size_spread = 0.9F, .roughness = 0.24F}}
};

PRESET Photocopier Photocopier_worn = {
    .blur = 0.00011F,
    .exposure = 0.42F,
    .contrast = 9.0F,
    .starvation = 0.45F,
    .starvation_reach = 0.002F,
    .grain = 0.02F,
    .grain_size = 9e-05F,
    .stray = {.shape = mark_shape_spot, .spacing = 0.0011F, .size = 0.00011F, .size_spread = 0.35F, .roughness = 0.24F},
    .stray_reach = 0.0006F,
    .scars = {.shape = mark_shape_spot, .spacing = 0.05F, .size = 0.00062F, .size_spread = 0.35F, .roughness = 0.24F},
    .drum_length = 0.094F,
    .supply = 0.94F,
    .fading = {.amount = 0.05F, .width = 0.03F, .length = 0.2F, .angle = 1.5707964F},
    .enlargement = 1.004F,
    .skew = 0.003F,
    .skew_spread = 0.004F,
    .shift = {0.0003F, 0.0005F},
    .shift_spread = 0.0008F,
    .open_lid = 0.8F,
    .lid_reach = 0.006F,
    .glass = {
        .color = {0.2F, 0.2F, 0.2F},
        .dust = {.shape = mark_shape_spot, .spacing = 0.0094F, .clear = 0.3F, .burst = 0.05F, .size = 4.4e-05F, .size_spread = 0.9F, .roughness = 0.24F},
        .hairs = {
            .shape = mark_shape_line,
            .spacing = 0.17F,
            .clear = 0.5F,
            .burst = 0.05F,
            .size = 0.0018F,
            .size_spread = 0.35F,
            .width = 7e-05F,
            .curl = 3.0F,
            .angle_spread = 3.1415927F,
            .variation = 1.0F
        }
    }
};
