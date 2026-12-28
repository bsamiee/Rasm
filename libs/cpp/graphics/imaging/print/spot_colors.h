#pragma once

#include "graphics/shading/color/spectra.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "inks.h"
#include "screens.h"
#ifdef __METAL_VERSION__
#include "graphics/imaging/color/program.h"
#include "graphics/shading/color/perceptual.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/textures.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

typedef enum Separation_table { separation_table_side = 33U, separation_table_rounds = 24U } Separation_table;

typedef enum Ink_table { ink_table_bands = 4U, ink_table_width } Ink_table;

#ifdef __METAL_VERSION__
constexpr constant float binder_index = 1.5F;
constexpr constant float separation_stiffness = 1.0e-4F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PLATES]

typedef struct Plate_curve {
    float onset PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Tone the plate begins to print at");
    float full PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Tone it prints solid at, 0 to leave the tones as they are");
    float lift PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Halvings of the exponent between them, above 0 for darker middle tones");
} Plate_curve;

typedef struct Print_plate {
    Print_ink ink;
    Print_screen screen;
    packed_float2 offset MEANING("Shift of the plate from register, meters");
    float turn PARAMETER(parameter_unit_radian, -0.1F, 0.1F, "Rotation of the plate from register");
    float stretch PARAMETER(parameter_unit_one, -0.1F, 0.1F, "Growth of the printed picture as a share of the plate's length");
    float load PARAMETER(parameter_unit_one, -1.0F, 4.0F, "Film this plate carries beyond the press's own, as a share of it");
    float dulling PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Roughness this ink adds to the press's own, below 0 for a gloss");
    uint32_t follows PARAMETER(parameter_unit_one, 0.0F, 7.0F, "Places back to the plate whose tones this one prints again, 0 for a separation of its own");
    Plate_curve curve;
} Print_plate;

typedef struct Print_separation {
    uint32_t key MEANING("Plate that replaces neutral mixtures, or an index outside the printed plates for none");
    float black_replacement PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a neutral mixture the key plate prints in its place");
    float ink_limit PARAMETER(parameter_unit_one, 0.5F, 8.0F, "Most ink on one spot, in full films") USUAL(1.8F, 3.4F);
    float gain_compensation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the press's dot gain the plates allow for. 0 prints dark, as copy shops and fanzines do");
    float absolute PARAMETER(parameter_unit_one, 0.0F, 1.0F, "0 moves white to the paper and black to the darkest ink, 1 matches colors in absolute light");
    float trap PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Reach of a lighter ink under a darker neighbor");
} Print_separation;

// --- [PRESSES]

typedef struct Film_variation {
    float amount PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the film as a share of its thickness");
    float width PARAMETER(parameter_unit_meter, 1.0e-5F, 1.0F, "Distance between changes across the direction");
    float length PARAMETER(parameter_unit_meter, 1.0e-5F, 10.0F, "Distance between changes along the direction");
    float angle PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction the pattern runs in");
} Film_variation;

typedef struct Ink_wash {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sheet one wash of thin ink reaches, 0 for a full film");
    float size PARAMETER(parameter_unit_meter, 1.0e-4F, 1.0F, "Width of a pool");
    uint32_t layers PARAMETER(parameter_unit_one, 1.0F, 6.0F, "Washes laid one over another");
    float pooling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the film inside a pool");
    float tide PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Film pigment leaves where a pool dries, as a share of its thickness");
    float tide_width PARAMETER(parameter_unit_meter, 1.0e-5F, 0.05F, "Width of that line");
} Ink_wash;

typedef struct Ink_splatter {
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Mean distance between the largest drops, 0 for none");
    float size PARAMETER(parameter_unit_meter, 1.0e-5F, 0.1F, "Width of the largest drops");
    uint32_t halvings PARAMETER(parameter_unit_one, 0.0F, 7.0F, "Times the size halves and the number of drops doubles");
} Ink_splatter;

typedef struct Print_press {
    float film PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Thickness of the dry film of a solid") USUAL(5.0e-7F, 3.0e-5F);
    float roughness PARAMETER(parameter_unit_one, 0.02F, 1.0F, "Roughness of the dry film, low for gloss");
    float spread PARAMETER(parameter_unit_meter, -0.0002F, 0.001F, "Creep of ink past the plate's edge, the cause of dot gain") USUAL(0.0F, 4.0e-5F);
    float raggedness PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Standard deviation of an edge along the fibers it meets");
    float rim PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Distance inside an edge where squeezed ink gathers");
    float rim_gain PARAMETER(parameter_unit_one, -1.0F, 4.0F, "Film added at that distance, as a share of its thickness");
    float starvation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a solid the ink fails to reach in the hollows of the sheet");
    float wear PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Loss of a worn plate's edges");
    float misregistration PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Standard deviation of a plate from register");
    float skew PARAMETER(parameter_unit_radian, 0.0F, 0.05F, "Standard deviation of a plate's rotation");
    float bite PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Depth the plate presses into the sheet");
    float ghost PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Film a second, faint image leaves, from set-off or a roller's last turn");
    packed_float2 ghost_offset MEANING("Place of the ghost from the picture, meters");
    Film_variation mottle MEANING("Clouds in a solid");
    Film_variation streaks MEANING("Lines from rollers, squeegees or the grain of a block");
    Film_variation chatter MEANING("Ridges a gouge leaves standing in cleared ground");
    float dryness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sheet the thin streaks and hollows of a dry brush or roller leave bare");
    Ink_wash wash MEANING("Pools of thin ink in place of an even film");
    Ink_splatter splatter MEANING("Drops thrown beside the picture");
} Print_press;

typedef struct Paper_stock {
    metal_sampled_spectrum reflectance MEANING("Reflectance of the bare sheet");
    packed_float3 density MEANING("Optical density of the stock's own dye in red, green and blue light, 0 for the sheet as measured");
    float scattering PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Mean distance light travels sideways inside the sheet") USUAL(3.0e-5F, 1.5e-4F);
    float tooth PARAMETER(parameter_unit_meter, 0.0F, 0.0005F, "Standard deviation of the surface's height");
    float tooth_size PARAMETER(parameter_unit_meter, 1.0e-5F, 0.01F, "Distance between fibers, crests or wires");
    float fiber_aspect PARAMETER(parameter_unit_one, 1.0F, 32.0F, "Length of a fiber at the surface over its width");
    float formation PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Standard deviation of tone from the clumping of fibers");
    float formation_size PARAMETER(parameter_unit_meter, 1.0e-4F, 0.1F, "Size of one clump");
    float fleck_spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Mean distance between dark fibers and shives, 0 for none");
    float fleck_length PARAMETER(parameter_unit_meter, 1.0e-5F, 0.05F, "Length of a dark fiber");
    float fleck_depth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light a dark fiber takes away");
    float roughness PARAMETER(parameter_unit_one, 0.02F, 1.0F, "Roughness of the bare sheet");
    float show_through PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the print on the back that is seen");
    float relaxation PARAMETER(parameter_unit_meter, 0.0001F, 0.5F, "Distance from a crease to where the sheet lies flat again") USUAL(0.005F, 0.08F);
} Paper_stock;

typedef struct Print_process {
    Print_plate plates[print_limit_plates];
    uint32_t count PARAMETER(parameter_unit_one, 1.0F, 8.0F, "Plates in print order, first ink lowest");
    float texel_size PARAMETER(parameter_unit_meter, 1.0e-7F, 0.1F, "Width of sheet one pixel shows");
    uint32_t seed MEANING("Draw of one sheet from the run");
    packed_float2 center MEANING("Place on the sheet the middle of this picture shows, meters, for a print rendered in windows");
    Print_separation separation;
    Print_press press;
    Paper_stock stock;
} Print_process;

typedef struct Halftone {
    metal_table_texture first MEANING("Films of the first four plates over every color, as `separation_table` solves them");
    metal_table_texture second MEANING("Films of the plates beyond four");
    metal_table_texture inks MEANING("Solved inks and the register of their plates, as `ink_films` writes them");
    metal_table_texture thresholds MEANING("Screens of all plates one below another, as `screen_thresholds` writes them");
    packed_float2 corner MEANING("Place on the sheet of the picture's first corner, meters");
    Print_process process;
} Halftone;

static_assert(sizeof(Halftone) == 3272U && alignof(Halftone) == 8U && __builtin_offsetof(Halftone, process) == 40U);
static_assert(ink_table_width == ink_table_bands + 1U);
static_assert(sizeof(Print_plate) == 364U && alignof(Print_plate) == 4U);
static_assert(sizeof(Print_separation) == 24U && sizeof(Film_variation) == 16U);
static_assert(sizeof(Print_press) == 144U && __builtin_offsetof(Print_press, mottle) == 56U && __builtin_offsetof(Print_press, wash) == 108U);
static_assert(sizeof(Paper_stock) == 132U && alignof(Paper_stock) == 4U);
static_assert(sizeof(Print_process) == 3232U && __builtin_offsetof(Print_process, count) == 2912U && __builtin_offsetof(Print_process, stock) == 3100U);

// --- [PROCESSES]

PRESET Print_process print_process_offset = {
    .plates =
        {{.ink = ink_offset_black, .screen = {.ruling = 175.0F, .angle = 0.785398F, .least_dot = 0.02F, .lattice = screen_lattice_square, .mark = screen_mark_chain}},
            {.ink = ink_offset_cyan, .screen = {.ruling = 175.0F, .angle = 0.261799F, .least_dot = 0.02F, .lattice = screen_lattice_square, .mark = screen_mark_chain}},
            {.ink = ink_offset_magenta, .screen = {.ruling = 175.0F, .angle = 1.308997F, .least_dot = 0.02F, .lattice = screen_lattice_square, .mark = screen_mark_chain}},
            {.ink = ink_offset_yellow, .screen = {.ruling = 175.0F, .least_dot = 0.02F, .lattice = screen_lattice_square, .mark = screen_mark_chain}}},
    .count = 4U,
    .texel_size = 5.0e-5F,
    .separation = {.black_replacement = 0.6F, .ink_limit = 3.2F, .gain_compensation = 1.0F, .trap = 5e-5F},
    .press =
        {.film = 1.0e-6F,
            .roughness = 0.35F,
            .spread = 5e-6F,
            .raggedness = 1.5e-6F,
            .rim = 1.5e-5F,
            .rim_gain = 0.08F,
            .starvation = 0.002F,
            .misregistration = 2.5e-5F,
            .skew = 5e-5F,
            .mottle = {.amount = 0.02F, .width = 0.0006F, .length = 0.0006F}},
    .stock = {
        .reflectance = reflectance_coated_paper,
        .scattering = 4e-5F,
        .tooth = 1e-6F,
        .tooth_size = 6e-5F,
        .fiber_aspect = 3.0F,
        .formation = 0.004F,
        .formation_size = 0.003F,
        .roughness = 0.35F,
        .relaxation = 0.02F
    }
};

PRESET Print_process print_process_newsprint = {
    .plates =
        {{.ink = ink_newsprint_black, .screen = {.ruling = 85.0F, .angle = 0.785398F, .least_dot = 0.04F, .lattice = screen_lattice_square, .mark = screen_mark_euclidean}},
            {.ink = ink_newsprint_cyan, .screen = {.ruling = 85.0F, .angle = 0.261799F, .least_dot = 0.04F, .lattice = screen_lattice_square, .mark = screen_mark_euclidean}},
            {.ink = ink_newsprint_magenta, .screen = {.ruling = 85.0F, .angle = 1.308997F, .least_dot = 0.04F, .lattice = screen_lattice_square, .mark = screen_mark_euclidean}},
            {.ink = ink_newsprint_yellow, .screen = {.ruling = 85.0F, .least_dot = 0.04F, .lattice = screen_lattice_square, .mark = screen_mark_euclidean}}},
    .count = 4U,
    .texel_size = 5.0e-5F,
    .separation = {.black_replacement = 0.7F, .ink_limit = 2.4F, .gain_compensation = 0.6F},
    .press =
        {.film = 1.5e-6F,
            .roughness = 0.9F,
            .spread = 1.8e-5F,
            .raggedness = 1.4e-5F,
            .starvation = 0.04F,
            .misregistration = 0.00012F,
            .skew = 0.0004F,
            .ghost = 0.03F,
            .ghost_offset = {0.0003F, 0.0011F},
            .mottle = {.amount = 0.12F, .width = 0.0005F, .length = 0.0005F},
            .streaks = {.amount = 0.03F, .width = 0.004F, .length = 0.4F, .angle = 1.570796F}},
    .stock = {
        .reflectance = reflectance_gray_board,
        .scattering = 0.0001F,
        .tooth = 6e-6F,
        .tooth_size = 0.00011F,
        .fiber_aspect = 3.0F,
        .formation = 0.035F,
        .formation_size = 0.0012F,
        .fleck_spacing = 0.0041F,
        .fleck_length = 6.0e-4F,
        .fleck_depth = 0.6F,
        .roughness = 0.95F,
        .show_through = 0.05F,
        .relaxation = 0.03F
    }
};

PRESET Print_process print_process_risograph = {
    .plates =
        {{.ink = ink_risograph_yellow, .screen = {.ruling = 150.0F, .lattice = {.columns = 52U, .aspect = 1.0F}, .grain = screen_grain_stochastic}},
            {.ink = ink_risograph_fluorescent_pink, .screen = {.ruling = 150.0F, .lattice = {.columns = 52U, .aspect = 1.0F}, .grain = screen_grain_stochastic}},
            {.ink = ink_risograph_blue, .screen = {.ruling = 150.0F, .lattice = {.columns = 52U, .aspect = 1.0F}, .grain = screen_grain_stochastic}}},
    .count = 3U,
    .texel_size = 5.0e-5F,
    .separation = {.key = ~0U, .ink_limit = 2.6F, .gain_compensation = 0.5F},
    .press =
        {.film = 4.0e-6F,
            .roughness = 0.9F,
            .spread = 8e-6F,
            .raggedness = 1e-5F,
            .starvation = 0.05F,
            .misregistration = 0.00035F,
            .skew = 0.001F,
            .ghost = 0.015F,
            .ghost_offset = {0.0F, 0.02F},
            .mottle = {.amount = 0.09F, .width = 0.0004F, .length = 0.0005F},
            .streaks = {.amount = 0.05F, .width = 0.0015F, .length = 0.15F, .angle = 1.570796F}},
    .stock = {
        .reflectance = reflectance_office_paper,
        .scattering = 8e-5F,
        .tooth = 8e-6F,
        .tooth_size = 0.00013F,
        .fiber_aspect = 3.0F,
        .formation = 0.02F,
        .formation_size = 0.002F,
        .fleck_spacing = 0.011F,
        .fleck_length = 7.0e-4F,
        .fleck_depth = 0.6F,
        .roughness = 0.95F,
        .relaxation = 0.02F
    }
};

PRESET Print_process print_process_screen_print = {
    .plates =
        {{.ink = ink_hansa_yellow, .screen = {.ruling = 45.0F, .angle = 0.392699F, .least_dot = 0.05F, .lattice = screen_lattice_square, .mark = screen_mark_chain}},
            {.ink = ink_pyrrole_red, .screen = {.ruling = 45.0F, .angle = 0.916298F, .least_dot = 0.05F, .lattice = screen_lattice_square, .mark = screen_mark_chain}},
            {.ink = ink_phthalo_blue, .screen = {.ruling = 45.0F, .angle = 1.439897F, .least_dot = 0.05F, .lattice = screen_lattice_square, .mark = screen_mark_chain}},
            {.ink = ink_carbon_black, .screen = {.ruling = 45.0F, .angle = 1.178097F, .least_dot = 0.05F, .lattice = screen_lattice_square, .mark = screen_mark_chain}}},
    .count = 4U,
    .texel_size = 5.0e-5F,
    .separation = {.key = 3U, .black_replacement = 0.8F, .ink_limit = 3.0F, .gain_compensation = 0.8F},
    .press =
        {.film = 1.2e-5F,
            .roughness = 0.6F,
            .spread = 1.2e-5F,
            .raggedness = 6e-6F,
            .rim = 6e-5F,
            .rim_gain = 0.12F,
            .starvation = 0.003F,
            .misregistration = 0.0002F,
            .skew = 0.0004F,
            .mottle = {.amount = 0.03F, .width = 0.0015F, .length = 0.0015F},
            .streaks = {.amount = 0.04F, .width = 0.002F, .length = 0.3F, .angle = 1.570796F}},
    .stock = {
        .reflectance = reflectance_natural_paper,
        .scattering = 7e-5F,
        .tooth = 9e-6F,
        .tooth_size = 0.00016F,
        .fiber_aspect = 3.0F,
        .formation = 0.012F,
        .formation_size = 0.003F,
        .roughness = 0.9F,
        .relaxation = 0.03F
    }
};

PRESET Print_process print_process_letterpress = {
    .plates =
        {{.ink = ink_pyrrole_red, .screen = {.tool = 8.0e-5F}},
            {.ink = ink_carbon_black, .screen = {.ruling = 110.0F, .angle = 0.785398F, .least_dot = 0.05F, .lattice = screen_lattice_square, .mark = screen_mark_euclidean}}},
    .count = 2U,
    .texel_size = 5.0e-5F,
    .separation = {.key = 1U, .black_replacement = 0.9F, .ink_limit = 2.0F, .gain_compensation = 0.6F},
    .press =
        {.film = 4.0e-6F,
            .roughness = 0.5F,
            .spread = 2e-5F,
            .raggedness = 1e-5F,
            .rim = 7e-5F,
            .rim_gain = 0.35F,
            .starvation = 0.025F,
            .misregistration = 0.00012F,
            .skew = 0.0005F,
            .bite = 0.00014F,
            .mottle = {.amount = 0.09F, .width = 0.0007F, .length = 0.0007F}},
    .stock = {
        .reflectance = reflectance_natural_paper,
        .scattering = 9e-5F,
        .tooth = 1.6e-5F,
        .tooth_size = 0.00024F,
        .fiber_aspect = 3.0F,
        .formation = 0.015F,
        .formation_size = 0.004F,
        .fleck_spacing = 0.011F,
        .fleck_length = 7.0e-4F,
        .fleck_depth = 0.6F,
        .roughness = 0.95F,
        .relaxation = 0.05F
    }
};

PRESET Print_process print_process_engraving = {
    .plates =
        {{.ink = ink_vine_black, .screen = {.ruling = 60.0F, .angle = 0.4363323F, .least_dot = 0.04F, .relief = 2.2e-3F, .tool = 6.0e-4F, .lattice = screen_lattice_square, .mark = screen_mark_line}}},
    .count = 1U,
    .texel_size = 5.0e-5F,
    .separation = {.black_replacement = 1.0F, .ink_limit = 1.0F, .gain_compensation = 0.8F},
    .press = {.film = 1.2e-5F, .roughness = 0.5F, .spread = 6.0e-6F, .raggedness = 8.0e-6F, .starvation = 0.004F, .mottle = {.amount = 0.12F, .width = 4.0e-4F, .length = 4.0e-4F}},
    .stock = {
        .reflectance = reflectance_cream_paper,
        .scattering = 8.0e-5F,
        .tooth = 8.0e-6F,
        .tooth_size = 1.6e-4F,
        .fiber_aspect = 3.0F,
        .formation = 0.02F,
        .formation_size = 3.0e-3F,
        .roughness = 0.95F,
        .relaxation = 0.03F
    }
};

PRESET Print_process print_process_mezzotint = {
    .plates = {{.ink = ink_bone_black, .screen = {.ruling = 115.0F, .lattice = {.columns = 23U, .aspect = 1.0F}, .grain = screen_grain_mezzotint}}},
    .count = 1U,
    .texel_size = 5.0e-5F,
    .separation = {.black_replacement = 1.0F, .ink_limit = 1.0F, .gain_compensation = 0.8F},
    .press = {.film = 6.0e-6F, .roughness = 0.8F, .spread = 1.5e-5F, .raggedness = 1.5e-5F, .starvation = 0.004F, .mottle = {.amount = 0.2F, .width = 5.0e-4F, .length = 5.0e-4F}},
    .stock = {
        .reflectance = reflectance_cream_paper,
        .scattering = 1.0e-4F,
        .tooth = 1.0e-5F,
        .tooth_size = 2.0e-4F,
        .fiber_aspect = 3.0F,
        .formation = 0.02F,
        .formation_size = 3.0e-3F,
        .roughness = 0.95F,
        .relaxation = 0.03F
    }
};

PRESET Print_process print_process_linocut = {
    .plates = {{.ink = ink_yellow_ochre, .screen = {.tool = 7.0e-4F}}, {.ink = ink_phthalo_green, .screen = {.tool = 6.0e-4F}}, {.ink = ink_carbon_black, .screen = {.tool = 5.0e-4F}}},
    .count = 3U,
    .texel_size = 5.0e-5F,
    .separation = {.key = 2U, .black_replacement = 1.0F, .ink_limit = 3.0F},
    .press =
        {.film = 9.0e-6F,
            .roughness = 0.5F,
            .spread = 3e-5F,
            .raggedness = 2.5e-5F,
            .rim = 0.00022F,
            .rim_gain = 0.3F,
            .starvation = 0.07F,
            .misregistration = 0.0005F,
            .skew = 0.002F,
            .bite = 4e-5F,
            .mottle = {.amount = 0.2F, .width = 0.0005F, .length = 0.0005F},
            .chatter = {.amount = 0.035F, .width = 0.0007F, .length = 0.009F, .angle = 0.5F}},
    .stock = {
        .reflectance = reflectance_cream_paper,
        .scattering = 9e-5F,
        .tooth = 1.8e-5F,
        .tooth_size = 0.00026F,
        .fiber_aspect = 3.0F,
        .formation = 0.03F,
        .formation_size = 0.003F,
        .fleck_spacing = 0.0063F,
        .fleck_length = 9.0e-4F,
        .fleck_depth = 0.6F,
        .roughness = 0.95F,
        .relaxation = 0.03F
    }
};

PRESET Print_process print_process_woodblock = {
    .plates =
        {{.ink = ink_gamboge, .screen = {.tool = 5.0e-4F}},
            {.ink = ink_indigo, .screen = {.tool = 5.0e-4F}},
            {.ink = ink_prussian_blue, .screen = {.tool = 4.0e-4F}},
            {.ink = ink_lampblack, .screen = {.tool = 2.5e-4F}}},
    .count = 4U,
    .texel_size = 5.0e-5F,
    .separation = {.key = 3U, .black_replacement = 0.9F, .ink_limit = 3.0F},
    .press =
        {.film = 2.0e-6F,
            .roughness = 0.95F,
            .spread = 3e-5F,
            .raggedness = 4e-5F,
            .starvation = 0.04F,
            .misregistration = 0.0003F,
            .skew = 0.0008F,
            .bite = 2e-5F,
            .mottle = {.amount = 0.12F, .width = 0.0012F, .length = 0.0012F},
            .streaks = {.amount = 0.22F, .width = 0.0006F, .length = 0.05F, .angle = 0.02F}},
    .stock = {
        .reflectance = reflectance_cream_paper,
        .scattering = 0.00013F,
        .tooth = 1.4e-5F,
        .tooth_size = 0.0003F,
        .fiber_aspect = 3.0F,
        .formation = 0.05F,
        .formation_size = 0.0025F,
        .fleck_spacing = 0.005F,
        .fleck_length = 1.6e-3F,
        .fleck_depth = 0.6F,
        .roughness = 1.0F,
        .relaxation = 0.05F
    }
};

PRESET Print_process print_process_thermal = {
    .plates = {{.ink = ink_thermal_black, .screen = {.ruling = 203.0F, .lattice = {.columns = 52U, .aspect = 1.0F}, .grain = screen_grain_stochastic}}},
    .count = 1U,
    .texel_size = 5.0e-5F,
    .separation = {.black_replacement = 1.0F, .ink_limit = 1.0F, .gain_compensation = 0.6F},
    .press =
        {.film = 1.0e-6F,
            .roughness = 0.4F,
            .spread = 4e-6F,
            .raggedness = 6e-6F,
            .starvation = 0.01F,
            .mottle = {.amount = 0.06F, .width = 0.0003F, .length = 0.0003F},
            .streaks = {.amount = 0.08F, .width = 0.0005F, .length = 0.3F, .angle = 1.570796F}},
    .stock = {
        .reflectance = reflectance_white_board,
        .scattering = 5e-5F,
        .tooth = 2e-6F,
        .tooth_size = 8e-5F,
        .fiber_aspect = 3.0F,
        .formation = 0.012F,
        .formation_size = 0.002F,
        .roughness = 0.4F,
        .relaxation = 0.01F
    }
};

PRESET Print_process print_process_photocopy = {
    .plates = {{.ink = ink_toner_black, .screen = {.tool = 3.0e-5F}}},
    .count = 1U,
    .texel_size = 5.0e-5F,
    .separation = {.black_replacement = 1.0F, .ink_limit = 1.0F},
    .press = {.film = 8.0e-6F, .roughness = 0.45F, .spread = 6e-6F, .raggedness = 1.4e-5F, .starvation = 0.01F, .mottle = {.amount = 0.08F, .width = 0.0004F, .length = 0.0004F}},
    .stock = {
        .reflectance = reflectance_office_paper,
        .scattering = 7e-5F,
        .tooth = 5e-6F,
        .tooth_size = 0.00011F,
        .fiber_aspect = 3.0F,
        .formation = 0.02F,
        .formation_size = 0.0025F,
        .roughness = 0.9F,
        .relaxation = 0.02F
    }
};

PRESET Print_process print_process_dot_matrix = {
    .plates = {{.ink = ink_ribbon_black, .screen = {.ruling = 72.0F, .lattice = {.columns = 52U, .aspect = 1.0F}, .grain = screen_grain_stochastic}}},
    .count = 1U,
    .texel_size = 5.0e-5F,
    .separation = {.black_replacement = 1.0F, .ink_limit = 1.0F, .gain_compensation = 0.6F},
    .press =
        {.film = 2.0e-6F,
            .roughness = 0.9F,
            .spread = 1e-5F,
            .raggedness = 1.6e-5F,
            .rim = 5e-5F,
            .rim_gain = 0.2F,
            .starvation = 0.12F,
            .bite = 2.5e-5F,
            .mottle = {.amount = 0.25F, .width = 0.0009F, .length = 0.0009F},
            .streaks = {.amount = 0.1F, .width = 0.0028F, .length = 0.2F}},
    .stock = {
        .reflectance = reflectance_white_board,
        .scattering = 8e-5F,
        .tooth = 6e-6F,
        .tooth_size = 0.00012F,
        .fiber_aspect = 3.0F,
        .formation = 0.03F,
        .formation_size = 0.0025F,
        .roughness = 0.95F,
        .relaxation = 0.02F
    }
};

#ifdef __METAL_VERSION__

struct Plate_films {
    float4 first;
    float4 second;

    auto operator[](const uint plate) const -> float { return plate < 4U ? first[plate] : second[plate - 4U]; }

    template <typename Curve>
    auto mapped(const Curve curve) const -> Plate_films {
        return {curve(first), curve(second)};
    }

    friend auto dot(const Plate_films a, const Plate_films b) -> float { return metal::dot(a.first, b.first) + metal::dot(a.second, b.second); }

    auto total() const -> float { return metal::dot(first, float4(1.0F)) + metal::dot(second, float4(1.0F)); }
};

template <typename Level>
static inline auto films_of(const Level level) -> Plate_films {
    return {float4(level(0U), level(1U), level(2U), level(3U)), float4(level(4U), level(5U), level(6U), level(7U))};
}

struct Printed_light {
    Band_spectrum passed;
    Band_spectrum front;
    Band_spectrum back;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OVERPRINTS]

template <typename Table>
static inline auto solved_ink(const Table inks, const uint plate) -> Ink_layer {
    const auto band = [&](const uint column) { return inks.read(uint2(column, plate)); };
    return {{band(0U), band(1U)}, {band(2U), band(3U)}};
}

static inline auto solid_darkness(const Ink_layer ink) -> float {
    const auto over_white = [](const float4 passed, const float4 turned) { return turned + safe_div(passed * passed, 1.0F - turned); };
    return 1.0F - metal::dot(ink.passed.mapped(ink.reflected, over_white).color(), float3(1.0F / 3.0F));
}

static inline auto dot_contrast(const Print_screen screen, const Paper_stock stock) -> float {
    return screen.ruling > 0.0F ? metal::exp(-math_tau * stock.scattering * screen.ruling / meters_per_inch) : 0.0F;
}

static inline auto unresolved_contrast(const Print_screen screen, const Paper_stock stock, const float texel) -> float {
    return dot_contrast(screen, stock) * (1.0F - screen_resolved(screen.ruling / meters_per_inch * texel));
}

template <typename Layer, typename Contrast>
static inline auto printed_layers(const uint count, const Layer layer, const Contrast contrast, const Plate_films near, const Plate_films wide) -> Printed_light {
    const auto over = [&](const uint plate, const Printed_light held) {
        const auto covered = [&] {
            const Ink_layer ink = layer(plate);
            const Ink_layer here = filmed(ink, near[plate]);
            const Ink_layer around = filmed(ink, wide[plate]);
            const float share = metal::saturate(near[plate]);
            const float apart = contrast(plate) * share * (1.0F - share);
            const Band_spectrum returned = product(here.passed, around.passed) + ink.passed.mapped([&](const float4 passed) { return apart * (1.0F - passed) * (1.0F - passed); });
            const Band_spectrum bounces = product(held.front, here.reflected).mapped([](const float4 reflection) { return 1.0F / metal::max(1.0F - reflection, FLT_EPSILON); });
            const Band_spectrum upper = product(returned, bounces);
            const Band_spectrum lower = product(held.passed, bounces);
            return Printed_light{product(upper, lower), here.reflected + product(upper, held.front), held.back + product(lower, here.reflected)};
        };
        return near[plate] > 0.0F || wide[plate] > 0.0F ? covered() : held;
    };
    return fold(Steps<print_limit_plates>(count), Printed_light{1.0F, 0.0F, 0.0F}, over);
}

static inline auto printed_reflectance(const Band_spectrum paper, const Printed_light light) -> Band_spectrum {
    const Band_spectrum again = product(paper, light.back).mapped([](const float4 returned) { return 1.0F / metal::max(1.0F - returned, FLT_EPSILON); });
    return light.front + product(product(paper, again), light.passed);
}

template <typename Layer, typename Contrast>
static inline auto printed_reflectance(const Band_spectrum paper, const uint count, const Layer layer, const Contrast contrast, const Plate_films near, const Plate_films wide) -> Band_spectrum {
    return printed_reflectance(paper, printed_layers(count, layer, contrast, near, wide));
}

template <typename Stock>
static inline auto sheet_bands(const Stock& stock) -> Band_spectrum {
    return product(sampled_bands(stock.reflectance), Band_spectrum::reflecting(metal::exp10(-float3(stock.density))));
}

// --- [VARIATION]

static inline auto varied(const Film_variation variation, const float2 point, const float texel, const uint field) -> float {
    const float2 along = rotation(-variation.angle) * point;
    const auto drawn = [&] { return gradient_noise(along / float2(variation.length, variation.width), field) / noise_deviation * noise_visibility(texel / variation.width); };
    return variation.amount > 0.0F ? drawn() : 0.0F;
}

static inline auto roughened(const float2 point, const float size, const float texel, const uint field, const float falloff = 0.8F) -> float {
    constexpr uint octaves = 7U;
    const float4 sums = fold(Steps<octaves>(), float4(0.0F), [&](const uint octave, const float4 held) {
        const float finer = metal::exp2(float(octave));
        const float weight = metal::exp2(-falloff * float(octave));
        const float seen = noise_visibility(texel * finer / size);
        return held + float4(seen > 0.0F ? weight * seen * gradient_noise(point * finer / size, branch(field, octave)) : 0.0F, weight * weight, 0.0F, 0.0F);
    });
    return sums.x / (noise_deviation * metal::sqrt(sums.y));
}

static inline auto tide_mark(const float distance, const float width) -> float { return metal::exp(-metal::abs(distance) / width); }

static inline auto share_below(const float share, const float level, const float grains_per_texel) -> float {
    const float seen = noise_visibility(grains_per_texel);
    const float width = metal::sqrt(1.0F - seen * seen + grains_per_texel * grains_per_texel);
    return share <= 0.0F ? 0.0F : share >= 1.0F ? 1.0F : normal_survival((level * seen - normal_quantile(share)) / metal::max(width, FLT_EPSILON));
}

static inline auto film_share(const float darkness, const float film) -> float {
    const float passed = 1.0F - metal::clamp(darkness, 0x1p-10F, 1.0F - 0x1p-10F);
    return film < 1.0F ? (1.0F - metal::powr(passed, metal::max(film, 0.0F))) / (1.0F - passed) : film;
}

static inline auto washed(const Ink_wash wash, const float2 point, const float texel, const uint field) -> float {
    constexpr uint most_layers = 6U;
    const float least = normal_quantile(1.0F - wash.share);
    const auto pooled = [&](const uint layer, const float held) {
        const uint own = branch(field, layer);
        const float inside = (roughened(point, wash.size, texel, branch(own, 0U), 1.6F) - least) * wash.size;
        const float film = 1.0F + wash.pooling * roughened(point, 2.0F * wash.size, texel, branch(own, 1U)) + wash.tide * tide_mark(inside, wash.tide_width);
        return held + metal::max(film, 0.0F) * shape_coverage(-inside, texel);
    };
    return wash.share > 0.0F ? fold(Steps<most_layers>(wash.layers), 0.0F, pooled) : 1.0F;
}

template <typename Mark>
static inline auto strewn_marks(const Boolean_model law, const float2 point, const float texel, const uint field, const Mark mark) -> float {
    const auto painted = [&](const float held, const Boolean_element<2> element) {
        return metal::max(held, mark(float2(element.local[0].value, element.local[1].value) * element.radius, element.radius, element.draw));
    };
    const auto merged = [](const float held, const float drawn, const Boolean_level level) { return metal::max(held, drawn * level.seen + level.covered().value); };
    return boolean_fold<2>(law, Surface_location{float3(point, 0.0F), float3(texel, 0.0F, 0.0F), float3(0.0F, texel, 0.0F)}, field, 0.0F, painted, merged);
}

static inline auto specks(const Boolean_model law, const float2 point, const float texel, const uint field) -> float {
    return strewn_marks(law, point, texel, field, [&](const float2 offset, const float radius, const float4 drawn) {
        const float angle = metal::precise::atan2(offset.y, offset.x) + math_tau * drawn.y;
        const float outline = 1.0F + 0.3F * metal::cos(2.0F * angle) + 0.15F * metal::cos(5.0F * angle + math_tau * drawn.z);
        return shape_coverage(metal::length(offset) - 0.69F * radius * outline, texel);
    });
}

static inline auto hairs(const Boolean_model law, const float2 point, const float texel, const uint field, const float thickness) -> float {
    return strewn_marks(law, point, texel, field, [&](const float2 offset, const float radius, const float4 drawn) {
        const float2 along = rotation(math_tau * drawn.y) * offset;
        const float bend = (2.0F * drawn.z - 1.0F) / radius;
        const float distance = metal::abs(along.y - bend * along.x * along.x * (1.0F + along.x / radius)) * metal::rsqrt(1.0F + 4.0F * bend * bend * along.x * along.x);
        return drawn.w * outline_coverage(distance, thickness, texel) * shape_coverage(metal::abs(along.x) - radius, texel);
    });
}

static inline auto tooth_of(const thread Paper_stock& stock, const float2 point, const float texel, const uint seed) -> Dual<2> {
    constexpr uint directions = 3U;
    const uint field = pcg(uint3(seed, 0U, 1U)).x;
    const float seen = noise_visibility(texel / stock.tooth_size);
    const auto strand = [&](const uint index, const Dual<2> held) {
        const metal::float2x2 frame = rotation(M_PI_F * float(index) / float(directions));
        const float2 size(stock.tooth_size * stock.fiber_aspect, stock.tooth_size);
        const float4 noise = gradient_noise_slope(float2(frame * point / size), branch(field, index));
        return held + Dual<2>(noise.w, metal::transpose(frame) * (noise.xy / size));
    };
    return seen > 0.0F ? fold(Steps<directions>(), Dual<2>(0.0F), strand) * Dual<2>(seen / (noise_deviation * metal::sqrt(float(directions)))) : Dual<2>(0.0F);
}

// --- [SEPARATION]

static inline auto spread_tone(const Print_screen screen, const float tone, const float spread) -> float {
    return metal::saturate(tone + spread * screen.ruling / meters_per_inch * dot_perimeter(tone));
}

static inline auto curved(const Plate_curve curve, const float tone) -> float {
    return curve.full > curve.onset ? metal::powr(metal::saturate((tone - curve.onset) / (curve.full - curve.onset)), metal::exp2(-curve.lift)) : tone;
}

template <typename Table>
static inline auto separated(const float3 color, const Table first, const Table second) -> Plate_films {
    const float3 at = metal::sqrt(metal::saturate(color)) * float(separation_table_side - 1U);
    const uint3 low = uint3(metal::min(metal::floor(at), float(separation_table_side - 2U)));
    const auto looked = [&](const Table table) {
        const auto corner = [&](const uint3 step) { return table.read(uint2(low.x + step.x + separation_table_side * (low.y + step.y), low.z + step.z)); };
        return table_missing(table) ? float4(0.0F) : tetrahedral(at - float3(low), corner);
    };
    return {looked(first), looked(second)};
}

// --- [REGISTER]

static inline auto plate_register(const constant Print_plate& plate, const constant Print_press& press, const uint field) -> float3 {
    const float4 drawn = normal_draws(int4(0), field);
    return float3(float2(plate.offset) + press.misregistration * drawn.xy, plate.turn + press.skew * drawn.z);
}

static inline auto registered(const float2 point, const float4 placed, const float stretch) -> float2 { return rotation(-placed.w) * (point - placed.yz) / (1.0F + stretch); }

// --- [HALFTONE]

template <typename Table>
static inline auto halftone_from(const float4 color, const float2 point, const device Halftone& halftone, const Table first, const Table second, const Table inks, const Table thresholds) -> float4 {
    const device Print_process& process = halftone.process;
    const float texel = process.texel_size;
    const float2 place = point * texel + float2(halftone.corner);
    const Plate_films tones = separated(color.rgb, first, second);
    const auto struck = [&](const uint index) {
        const Print_screen screen = process.plates[index].screen;
        const auto printed = [&] {
            const float2 at = registered(place, inks.read(uint2(ink_table_bands, index)), process.plates[index].stretch);
            const auto order = [&](const Screen_place cell) { return tile_order(thresholds, index, screen, cell); };
            const float edge = screened_edge(screen, order, at, {tones[index], float2(0.0F)}, texel, branch(process.seed, index), {float2(0.0F), metal::float2x2(0.0F)});
            const float share = screened_coverage(screen, edge, edge * texel - process.press.spread, process.press.spread, texel, texel);
            return float2(share, metal::mix(spread_tone(screen, tones[index], process.press.spread), share, dot_contrast(screen, process.stock)));
        };
        return index < process.count ? printed() : float2(0.0F);
    };
    const metal::array<float2, print_limit_plates> films{{struck(0U), struck(1U), struck(2U), struck(3U), struck(4U), struck(5U), struck(6U), struck(7U)}};
    const auto gathered = [&](const uint side) { return films_of([&](const uint plate) { return films[plate][side]; }); };
    const Band_spectrum light = printed_reflectance(
        sheet_bands(process.stock),
        process.count,
        [&](const uint plate) { return solved_ink(inks, plate); },
        [&](const uint plate) { return unresolved_contrast(process.plates[plate].screen, process.stock, texel); },
        gathered(0U),
        gathered(1U));
    return float4(light.color(), color.a);
}

static inline auto halftone_applied(const float4 color, const float2 point, const device Halftone& halftone) -> float4 {
    return halftone_from(color, point, halftone, halftone.first, halftone.second, halftone.inks, halftone.thresholds);
}

#endif
