#pragma once

#include "graphics/shading/color/spectra.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/substances.h"
#include "halftones.h"
#include "inks.h"
#include "paper.h"
#include "plates.h"
#include "press.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Print_separation {
    float ink_limit PARAMETER(parameter_unit_one, 0.5F, 32.0F, "Most ink on one spot, in full films. Black takes over from the colors where it binds") USUAL(1.8F, 3.4F);
    float gain_compensation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of each unit's dot gain the plates allow for. 0 prints dark, as copy shops and fanzines do");
    float absolute PARAMETER(parameter_unit_one, 0.0F, 1.0F, "0 moves white to the paper and black to the darkest ink, 1 matches colors in absolute light");
    float trap PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Reach of a lighter ink under a darker neighbor");
    float economy PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Weight of saving ink against matching color. Higher values print with fewer inks") USUAL(1.0e-5F, 0.01F);
} Print_separation;

typedef struct Print_process {
    uint32_t count PARAMETER(parameter_unit_one, 1.0F, 32.0F, "Plates in print order, first ink lowest. Their rows follow this record in the same buffer");
    float texel_size PARAMETER(parameter_unit_meter, 1.0e-7F, 0.1F, "Width of sheet one pixel shows");
    packed_float2 center MEANING("Place on the sheet the middle of this image shows, meters, for a print drawn in windows");
    packed_float2 place MEANING("Middle of the picture handed in, meters from the middle of the sheet. It can be one part of the print");
    packed_float2 size MEANING("Width and height that picture covers, meters");
    metal_seed_parameters paper MEANING("Draw of the sheet's fibers");
    metal_seed_parameters registration MEANING("Draw of where every plate lands. Held through a clip, or drawn again at each impression as hand printing does");
    metal_seed_parameters screen MEANING("Draw of chance in the screens");
    metal_seed_parameters press MEANING("Draw of clouds, streaks, starvation, washes and drops");
    Print_separation separation;
    Paper_stock stock;
    uint32_t reserved[2];
} Print_process;

static_assert(sizeof(Print_separation) == 20U && alignof(Print_process) == 4U);
static_assert(sizeof(Print_process) % 16U == 0U && sizeof(Print_process) == 60U + 4U * sizeof(metal_seed_parameters) + sizeof(Paper_stock));

// --- [VALUES] --------------------------------------------------------------------------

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
        .tooth = 1e-6F,
        .tooth_size = 6e-5F,
        .fiber_aspect = 3.0F,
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
        .tooth = 6e-6F,
        .tooth_size = 0.00011F,
        .fiber_aspect = 3.0F,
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
        .tooth = 8e-6F,
        .tooth_size = 0.00013F,
        .fiber_aspect = 3.0F,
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
        .tooth = 9e-6F,
        .tooth_size = 0.00016F,
        .fiber_aspect = 3.0F,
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
        .tooth = 1.6e-5F,
        .tooth_size = 0.00024F,
        .fiber_aspect = 3.0F,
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
        .tooth = 8.0e-6F,
        .tooth_size = 1.6e-4F,
        .fiber_aspect = 3.0F,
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
        .tooth = 1.0e-5F,
        .tooth_size = 2.0e-4F,
        .fiber_aspect = 3.0F,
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
        .tooth = 1.8e-5F,
        .tooth_size = 0.00026F,
        .fiber_aspect = 3.0F,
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
        .tooth = 1.4e-5F,
        .tooth_size = 0.0003F,
        .fiber_aspect = 3.0F,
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
        .tooth = 2e-6F,
        .tooth_size = 8e-5F,
        .fiber_aspect = 3.0F,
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
        .tooth = 5e-6F,
        .tooth_size = 0.00011F,
        .fiber_aspect = 3.0F,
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
        .tooth = 6e-6F,
        .tooth_size = 0.00012F,
        .fiber_aspect = 3.0F,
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
        .tooth = 9e-6F,
        .tooth_size = 0.00016F,
        .fiber_aspect = 3.0F,
        .formation = 0.012F,
        .formation_size = 0.003F,
        .roughness = 0.9F,
        .relaxation = 0.03F,
        .softness = 0.45F,
        .crossing = 0.004F
    }
};

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto print_plates(const device Print_process& process) -> const device Print_plate* { return reinterpret_cast<const device Print_plate*>(&process + 1); }

static inline auto print_groups(const device Print_process& process) -> uint { return (metal::min(process.count, uint(plate_limit_count)) + 3U) / 4U; }

static inline auto picture_place(const device Print_process& process, const float2 point) -> float2 { return (point - float2(process.place)) / float2(process.size) + 0.5F; }

template <typename Stock>
static inline auto sheet_bands(const Stock& stock) -> Band_spectrum {
    return Band_spectrum::sampled(stock.reflectance) * Band_spectrum::reflecting(metal::exp10(-float3(stock.dye)));
}

static inline auto dot_contrast(const Print_screen screen, const float spread) -> float { return screen.ruling > 0.0F ? metal::exp(-math_tau * spread * screen.ruling / meters_per_inch) : 0.0F; }

static inline auto unresolved_contrast(const Print_screen screen, const float spread, const float texel) -> float {
    return dot_contrast(screen, spread) * (1.0F - screen_resolved(screen.ruling / meters_per_inch * texel));
}

#endif
