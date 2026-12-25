#pragma once

#include "screens.h"
#ifdef __METAL_VERSION__
#include "../../shading/dual.h"
#include "../../shading/gradient_noise.h"
#include "../../shading/perceptual.h"
#include "../../shading/pigment.h"
#include "../../shading/sampling.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

typedef enum Separation_table { separation_table_side = 33U, separation_table_rounds = 24U } Separation_table;

#ifdef __METAL_VERSION__
constexpr constant float binder_index = 1.5F;
constexpr constant float separation_stiffness = 1.0E-4F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [INKS]

typedef struct Print_ink {
    packed_float3 solid MEANING("Color of one full film over white paper, linear Rec.709");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 0.99F, "Share of light the film itself turns back, near 0 for process inks and above 0.5 for covering ones");
    float film PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Thickness of the dry film") USUAL(5.0E-7F, 3.0E-5F);
    float roughness PARAMETER(parameter_unit_one, 0.02F, 1.0F, "Roughness of the dry film, low for gloss");
} Print_ink;

typedef struct Print_plate {
    Print_ink ink;
    Print_screen screen;
    packed_float2 offset MEANING("Shift of the plate from register, meters");
    float turn PARAMETER(parameter_unit_radian, -0.1F, 0.1F, "Rotation of the plate from register");
    float stretch PARAMETER(parameter_unit_one, 0.9F, 1.1F, "Length of the printed picture over the plate's");
} Print_plate;

typedef struct Print_separation {
    uint32_t key MEANING("Plate that replaces neutral mixtures, or the plate limit for none");
    float black_replacement PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a neutral mixture the key plate prints in its place");
    float ink_limit PARAMETER(parameter_unit_one, 0.5F, 8.0F, "Most ink on one spot, in full films") USUAL(1.8F, 3.4F);
    float gain_compensation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the press's dot gain the plates allow for. 0 prints dark, as copy shops and fanzines do");
    float adaptation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "0 matches colors in absolute light, 1 moves white to the paper and black to the darkest ink");
    float trap PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Reach of a lighter ink under a darker neighbor");
} Print_separation;

// --- [PRESSES]

typedef struct Film_variation {
    float amount PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the film as a share of its thickness");
    float width PARAMETER(parameter_unit_meter, 1.0E-5F, 1.0F, "Distance between changes across the direction");
    float length PARAMETER(parameter_unit_meter, 1.0E-5F, 10.0F, "Distance between changes along the direction");
    float angle PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction the pattern runs in");
} Film_variation;

typedef struct Print_press {
    float spread PARAMETER(parameter_unit_meter, -0.0002F, 0.001F, "Creep of ink past the plate's edge, the cause of dot gain") USUAL(0.0F, 4.0E-5F);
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
} Print_press;

typedef struct Paper_stock {
    packed_float3 color MEANING("Color of the bare sheet, linear Rec.709");
    float scattering PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Mean distance light travels sideways inside the sheet") USUAL(3.0E-5F, 1.5E-4F);
    float tooth PARAMETER(parameter_unit_meter, 0.0F, 0.0005F, "Standard deviation of the surface's height");
    float tooth_size PARAMETER(parameter_unit_meter, 1.0E-5F, 0.01F, "Distance between fibers, crests or wires");
    float fiber_aspect PARAMETER(parameter_unit_one, 1.0F, 32.0F, "Length of a fiber at the surface over its width");
    float formation PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Standard deviation of tone from the clumping of fibers");
    float formation_size PARAMETER(parameter_unit_meter, 1.0E-4F, 0.1F, "Size of one clump");
    float fleck_spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Mean distance between dark fibers and shives, 0 for none");
    float fleck_length PARAMETER(parameter_unit_meter, 1.0E-5F, 0.05F, "Length of a dark fiber");
    float fleck_depth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light a dark fiber takes away");
    float roughness PARAMETER(parameter_unit_one, 0.02F, 1.0F, "Roughness of the bare sheet");
    float show_through PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the print on the back that is seen");
    float relaxation PARAMETER(parameter_unit_meter, 0.0001F, 0.5F, "Distance from a crease to where the sheet lies flat again") USUAL(0.005F, 0.08F);
} Paper_stock;

typedef struct Print_process {
    Print_plate plates[print_limit_plates];
    uint32_t count PARAMETER(parameter_unit_one, 1.0F, 8.0F, "Plates in print order, first ink lowest");
    float texel_size PARAMETER(parameter_unit_meter, 1.0E-7F, 0.1F, "Width of sheet one pixel shows");
    uint32_t seed MEANING("Draw of one sheet from the run");
    Print_separation separation;
    Print_press press;
    Paper_stock stock;
} Print_process;

static_assert(sizeof(Print_ink) == 24U && alignof(Print_ink) == 4U);
static_assert(sizeof(Print_plate) == 72U && alignof(Print_plate) == 4U);
static_assert(sizeof(Print_separation) == 24U && sizeof(Film_variation) == 16U);
static_assert(sizeof(Print_press) == 96U && __builtin_offsetof(Print_press, mottle) == 48U);
static_assert(sizeof(Paper_stock) == 60U && alignof(Paper_stock) == 4U);
static_assert(sizeof(Print_process) == 768U && __builtin_offsetof(Print_process, count) == 576U && __builtin_offsetof(Print_process, stock) == 708U);

// --- [PROCESSES]

PRESET Print_process print_process_offset = {.plates = {{.ink = {.solid = {0.0243F, 0.0239F, 0.0231F}, .opacity = 0.02F, .film = 1E-6F, .roughness = 0.35F}, .screen = {.ruling = 175.0F, .angle = 0.785398F, .least_dot = 0.02F}, .stretch = 1.0F},
            {.ink = {.solid = {0.0015F, 0.3535F, 0.772F}, .opacity = 0.02F, .film = 1E-6F, .roughness = 0.35F}, .screen = {.ruling = 175.0F, .angle = 0.261799F, .least_dot = 0.02F}, .stretch = 1.0F},
            {.ink = {.solid = {0.7977F, 0.004F, 0.2162F}, .opacity = 0.02F, .film = 1E-6F, .roughness = 0.35F}, .screen = {.ruling = 175.0F, .angle = 1.308997F, .least_dot = 0.02F}, .stretch = 1.0F},
            {.ink = {.solid = {1.0F, 0.8512F, 0.0015F}, .opacity = 0.02F, .film = 1E-6F, .roughness = 0.35F}, .screen = {.ruling = 175.0F, .least_dot = 0.02F}, .stretch = 1.0F}},
    .count = 4U,
    .texel_size = 5.0E-5F,
    .separation = {.key = 0U, .black_replacement = 0.6F, .ink_limit = 3.2F, .gain_compensation = 1.0F, .adaptation = 1.0F, .trap = 5E-5F},
    .press = {.spread = 5E-6F, .raggedness = 1.5E-6F, .rim = 1.5E-5F, .rim_gain = 0.08F, .starvation = 0.002F, .misregistration = 2.5E-5F, .skew = 5E-5F, .mottle = {.amount = 0.02F, .width = 0.0006F, .length = 0.0006F}},
    .stock = {.color = {0.8702F, 0.8725F, 0.9412F}, .scattering = 4E-5F, .tooth = 1E-6F, .tooth_size = 6E-5F, .fiber_aspect = 3.0F, .formation = 0.004F, .formation_size = 0.003F, .roughness = 0.35F, .relaxation = 0.02F}};

PRESET Print_process print_process_newsprint = {.plates = {{.ink = {.solid = {0.1598F, 0.1472F, 0.1356F}, .opacity = 0.05F, .film = 1.5E-6F, .roughness = 0.9F}, .screen = {.ruling = 85.0F, .angle = 0.785398F, .least_dot = 0.04F}, .stretch = 1.0F},
            {.ink = {.solid = {0.0261F, 0.5025F, 0.8377F}, .opacity = 0.05F, .film = 1.5E-6F, .roughness = 0.9F}, .screen = {.ruling = 85.0F, .angle = 0.261799F, .least_dot = 0.04F}, .stretch = 1.0F},
            {.ink = {.solid = {0.8934F, 0.1917F, 0.4243F}, .opacity = 0.05F, .film = 1.5E-6F, .roughness = 0.9F}, .screen = {.ruling = 85.0F, .angle = 1.308997F, .least_dot = 0.04F}, .stretch = 1.0F},
            {.ink = {.solid = {1.0F, 0.8842F, 0.137F}, .opacity = 0.05F, .film = 1.5E-6F, .roughness = 0.9F}, .screen = {.ruling = 85.0F, .least_dot = 0.04F}, .stretch = 1.0F}},
    .count = 4U,
    .texel_size = 5.0E-5F,
    .separation = {.key = 0U, .black_replacement = 0.7F, .ink_limit = 2.4F, .gain_compensation = 0.6F, .adaptation = 1.0F},
    .press = {.spread = 1.8E-5F, .raggedness = 1.4E-5F, .starvation = 0.04F, .misregistration = 0.00012F, .skew = 0.0004F, .ghost = 0.03F, .ghost_offset = {0.0003F, 0.0011F}, .mottle = {.amount = 0.12F, .width = 0.0005F, .length = 0.0005F}, .streaks = {.amount = 0.03F, .width = 0.004F, .length = 0.4F, .angle = 1.570796F}},
    .stock = {.color = {0.6158F, 0.6021F, 0.5661F}, .scattering = 0.0001F, .tooth = 6E-6F, .tooth_size = 0.00011F, .fiber_aspect = 3.0F, .formation = 0.035F, .formation_size = 0.0012F, .fleck_spacing = 0.0041F, .fleck_length = 6.0E-4F, .fleck_depth = 0.6F, .roughness = 0.95F, .show_through = 0.05F, .relaxation = 0.03F}};

PRESET Print_process print_process_risograph = {.plates = {{.ink = {.solid = {1.0F, 0.807F, 0.0015F}, .opacity = 0.04F, .film = 4E-6F, .roughness = 0.9F}, .screen = {.ruling = 300.0F}, .stretch = 1.0F},
            {.ink = {.solid = {1.0F, 0.0648F, 0.4342F}, .opacity = 0.04F, .film = 4E-6F, .roughness = 0.9F}, .screen = {.ruling = 300.0F}, .stretch = 1.0F},
            {.ink = {.solid = {0.0015F, 0.1878F, 0.521F}, .opacity = 0.04F, .film = 4E-6F, .roughness = 0.9F}, .screen = {.ruling = 300.0F}, .stretch = 1.0F}},
    .count = 3U,
    .texel_size = 5.0E-5F,
    .separation = {.key = print_limit_plates, .black_replacement = 0.0F, .ink_limit = 2.6F, .gain_compensation = 0.5F, .adaptation = 1.0F},
    .press = {.spread = 8E-6F, .raggedness = 1E-5F, .starvation = 0.05F, .misregistration = 0.00035F, .skew = 0.001F, .ghost = 0.015F, .ghost_offset = {0.0F, 0.02F}, .mottle = {.amount = 0.16F, .width = 0.0012F, .length = 0.0016F}, .streaks = {.amount = 0.05F, .width = 0.0015F, .length = 0.15F, .angle = 1.570796F}},
    .stock = {.color = {0.8963F, 0.8528F, 0.7595F}, .scattering = 8E-5F, .tooth = 8E-6F, .tooth_size = 0.00013F, .fiber_aspect = 3.0F, .formation = 0.02F, .formation_size = 0.002F, .fleck_spacing = 0.011F, .fleck_length = 7.0E-4F, .fleck_depth = 0.6F, .roughness = 0.95F, .relaxation = 0.02F}};

PRESET Print_process print_process_screen_print = {.plates = {{.ink = {.solid = {1.0F, 0.68F, 0.01F}, .opacity = 0.35F, .film = 1.2E-5F, .roughness = 0.6F}, .screen = {.ruling = 45.0F, .angle = 0.392699F, .least_dot = 0.05F}, .stretch = 1.0F},
            {.ink = {.solid = {0.8F, 0.03F, 0.05F}, .opacity = 0.4F, .film = 1.2E-5F, .roughness = 0.6F}, .screen = {.ruling = 45.0F, .angle = 0.916298F, .least_dot = 0.05F}, .stretch = 1.0F},
            {.ink = {.solid = {0.002F, 0.2F, 0.42F}, .opacity = 0.4F, .film = 1.2E-5F, .roughness = 0.6F}, .screen = {.ruling = 45.0F, .angle = 1.439897F, .least_dot = 0.05F}, .stretch = 1.0F},
            {.ink = {.solid = {0.013F, 0.012F, 0.015F}, .opacity = 0.5F, .film = 1.4E-5F, .roughness = 0.6F}, .screen = {.ruling = 45.0F, .angle = 1.178097F, .least_dot = 0.05F}, .stretch = 1.0F}},
    .count = 4U,
    .texel_size = 5.0E-5F,
    .separation = {.key = 3U, .black_replacement = 0.8F, .ink_limit = 3.0F, .gain_compensation = 0.8F, .adaptation = 1.0F},
    .press = {.spread = 1.2E-5F, .raggedness = 6E-6F, .rim = 6E-5F, .rim_gain = 0.12F, .starvation = 0.003F, .misregistration = 0.0002F, .skew = 0.0004F, .mottle = {.amount = 0.03F, .width = 0.0015F, .length = 0.0015F}, .streaks = {.amount = 0.04F, .width = 0.002F, .length = 0.3F, .angle = 1.570796F}},
    .stock = {.color = {0.8963F, 0.8628F, 0.8095F}, .scattering = 7E-5F, .tooth = 9E-6F, .tooth_size = 0.00016F, .fiber_aspect = 3.0F, .formation = 0.012F, .formation_size = 0.003F, .roughness = 0.9F, .relaxation = 0.03F}};

PRESET Print_process print_process_letterpress = {.plates = {{.ink = {.solid = {0.6939F, 0.0561F, 0.0242F}, .opacity = 0.12F, .film = 4E-6F, .roughness = 0.55F}, .screen = {.tool = 8E-5F}, .stretch = 1.0F},
            {.ink = {.solid = {0.02F, 0.018F, 0.02F}, .opacity = 0.08F, .film = 4E-6F, .roughness = 0.5F}, .screen = {.ruling = 110.0F, .angle = 0.785398F, .least_dot = 0.05F}, .stretch = 1.0F}},
    .count = 2U,
    .texel_size = 5.0E-5F,
    .separation = {.key = 1U, .black_replacement = 0.9F, .ink_limit = 2.0F, .gain_compensation = 0.6F, .adaptation = 1.0F},
    .press = {.spread = 2E-5F, .raggedness = 1E-5F, .rim = 7E-5F, .rim_gain = 0.35F, .starvation = 0.025F, .misregistration = 0.00012F, .skew = 0.0005F, .bite = 0.00014F, .mottle = {.amount = 0.09F, .width = 0.0007F, .length = 0.0007F}},
    .stock = {.color = {0.8963F, 0.8528F, 0.7595F}, .scattering = 9E-5F, .tooth = 1.6E-5F, .tooth_size = 0.00024F, .fiber_aspect = 3.0F, .formation = 0.015F, .formation_size = 0.004F, .fleck_spacing = 0.011F, .fleck_length = 7.0E-4F, .fleck_depth = 0.6F, .roughness = 0.95F, .relaxation = 0.05F}};

PRESET Print_process print_process_engraving = {.plates = {{.ink = {.solid = {0.03F, 0.045F, 0.04F}, .opacity = 0.1F, .film = 1.2E-5F, .roughness = 0.5F}, .screen = {.ruling = 60.0F, .angle = 0.4363323F, .least_dot = 0.04F, .relief = 2.2E-3F, .tool = 6.0E-4F}, .stretch = 1.0F}},
    .count = 1U,
    .texel_size = 5.0E-5F,
    .separation = {.key = 0U, .black_replacement = 1.0F, .ink_limit = 1.0F, .gain_compensation = 0.8F, .adaptation = 1.0F},
    .press = {.spread = 6.0E-6F, .raggedness = 8.0E-6F, .starvation = 0.004F, .mottle = {.amount = 0.12F, .width = 4.0E-4F, .length = 4.0E-4F}},
    .stock = {.color = {0.8632F, 0.8113F, 0.6845F}, .scattering = 8.0E-5F, .tooth = 8.0E-6F, .tooth_size = 1.6E-4F, .fiber_aspect = 3.0F, .formation = 0.02F, .formation_size = 3.0E-3F, .roughness = 0.95F, .relaxation = 0.03F}};

PRESET Print_process print_process_mezzotint = {.plates = {{.ink = {.solid = {0.022F, 0.018F, 0.016F}, .opacity = 0.05F, .film = 6.0E-6F, .roughness = 0.8F}, .screen = {.ruling = 5.0F}, .stretch = 1.0F}},
    .count = 1U,
    .texel_size = 5.0E-5F,
    .separation = {.key = 0U, .black_replacement = 1.0F, .ink_limit = 1.0F, .gain_compensation = 0.8F, .adaptation = 1.0F},
    .press = {.spread = 1.5E-5F, .raggedness = 1.5E-5F, .starvation = 0.004F, .mottle = {.amount = 0.2F, .width = 5.0E-4F, .length = 5.0E-4F}},
    .stock = {.color = {0.8632F, 0.8113F, 0.6845F}, .scattering = 1.0E-4F, .tooth = 1.0E-5F, .tooth_size = 2.0E-4F, .fiber_aspect = 3.0F, .formation = 0.02F, .formation_size = 3.0E-3F, .roughness = 0.95F, .relaxation = 0.03F}};

PRESET Print_process print_process_linocut = {.plates = {{.ink = {.solid = {0.72F, 0.42F, 0.09F}, .opacity = 0.15F, .film = 9E-6F, .roughness = 0.5F}, .screen = {.tool = 0.0007F}, .stretch = 1.0F},
            {.ink = {.solid = {0.05F, 0.19F, 0.17F}, .opacity = 0.15F, .film = 9E-6F, .roughness = 0.5F}, .screen = {.tool = 0.0006F}, .stretch = 1.0F},
            {.ink = {.solid = {0.022F, 0.02F, 0.026F}, .opacity = 0.15F, .film = 1E-5F, .roughness = 0.45F}, .screen = {.tool = 0.0005F}, .stretch = 1.0F}},
    .count = 3U,
    .texel_size = 5.0E-5F,
    .separation = {.key = 2U, .black_replacement = 1.0F, .ink_limit = 3.0F, .gain_compensation = 0.0F, .adaptation = 1.0F},
    .press = {.spread = 3E-5F, .raggedness = 2.5E-5F, .rim = 0.00022F, .rim_gain = 0.3F, .starvation = 0.07F, .misregistration = 0.0005F, .skew = 0.002F, .bite = 4E-5F, .mottle = {.amount = 0.2F, .width = 0.0005F, .length = 0.0005F}, .chatter = {.amount = 0.035F, .width = 0.0007F, .length = 0.009F, .angle = 0.5F}},
    .stock = {.color = {0.8963F, 0.8228F, 0.6795F}, .scattering = 9E-5F, .tooth = 1.8E-5F, .tooth_size = 0.00026F, .fiber_aspect = 3.0F, .formation = 0.03F, .formation_size = 0.003F, .fleck_spacing = 0.0063F, .fleck_length = 9.0E-4F, .fleck_depth = 0.6F, .roughness = 0.95F, .relaxation = 0.03F}};

PRESET Print_process print_process_woodblock = {.plates = {{.ink = {.solid = {0.86F, 0.66F, 0.36F}, .opacity = 0.03F, .film = 2E-6F, .roughness = 0.95F}, .screen = {.tool = 0.0005F}, .stretch = 1.0F},
            {.ink = {.solid = {0.34F, 0.47F, 0.5F}, .opacity = 0.03F, .film = 2E-6F, .roughness = 0.95F}, .screen = {.tool = 0.0005F}, .stretch = 1.0F},
            {.ink = {.solid = {0.03F, 0.09F, 0.23F}, .opacity = 0.03F, .film = 2E-6F, .roughness = 0.95F}, .screen = {.tool = 0.0004F}, .stretch = 1.0F},
            {.ink = {.solid = {0.035F, 0.04F, 0.06F}, .opacity = 0.03F, .film = 2E-6F, .roughness = 0.95F}, .screen = {.tool = 0.00025F}, .stretch = 1.0F}},
    .count = 4U,
    .texel_size = 5.0E-5F,
    .separation = {.key = 3U, .black_replacement = 0.9F, .ink_limit = 3.0F, .gain_compensation = 0.0F, .adaptation = 1.0F},
    .press = {.spread = 3E-5F, .raggedness = 4E-5F, .starvation = 0.04F, .misregistration = 0.0003F, .skew = 0.0008F, .bite = 2E-5F, .mottle = {.amount = 0.12F, .width = 0.0012F, .length = 0.0012F}, .streaks = {.amount = 0.22F, .width = 0.0006F, .length = 0.05F, .angle = 0.02F}},
    .stock = {.color = {0.8632F, 0.7913F, 0.6445F}, .scattering = 0.00013F, .tooth = 1.4E-5F, .tooth_size = 0.0003F, .fiber_aspect = 3.0F, .formation = 0.05F, .formation_size = 0.0025F, .fleck_spacing = 0.005F, .fleck_length = 1.6E-3F, .fleck_depth = 0.6F, .roughness = 1.0F, .relaxation = 0.05F}};

PRESET Print_process print_process_thermal = {.plates = {{.ink = {.solid = {0.05F, 0.047F, 0.062F}, .opacity = 0.02F, .film = 1E-6F, .roughness = 0.4F}, .screen = {.ruling = 203.0F}, .stretch = 1.0F}},
    .count = 1U,
    .texel_size = 5.0E-5F,
    .separation = {.key = 0U, .black_replacement = 1.0F, .ink_limit = 1.0F, .gain_compensation = 0.6F, .adaptation = 1.0F},
    .press = {.spread = 4E-6F, .raggedness = 6E-6F, .starvation = 0.01F, .mottle = {.amount = 0.06F, .width = 0.0003F, .length = 0.0003F}, .streaks = {.amount = 0.08F, .width = 0.0005F, .length = 0.3F, .angle = 1.570796F}},
    .stock = {.color = {0.8796F, 0.8714F, 0.8388F}, .scattering = 5E-5F, .tooth = 2E-6F, .tooth_size = 8E-5F, .fiber_aspect = 3.0F, .formation = 0.012F, .formation_size = 0.002F, .roughness = 0.4F, .relaxation = 0.01F}};

PRESET Print_process print_process_photocopy = {.plates = {{.ink = {.solid = {0.026F, 0.025F, 0.024F}, .opacity = 0.05F, .film = 8E-6F, .roughness = 0.45F}, .stretch = 1.0F}},
    .count = 1U,
    .texel_size = 5.0E-5F,
    .separation = {.key = 0U, .black_replacement = 1.0F, .ink_limit = 1.0F, .gain_compensation = 0.0F, .adaptation = 1.0F},
    .press = {.spread = 6E-6F, .raggedness = 1.4E-5F, .starvation = 0.01F, .mottle = {.amount = 0.08F, .width = 0.0004F, .length = 0.0004F}},
    .stock = {.color = {0.8396F, 0.8414F, 0.8588F}, .scattering = 7E-5F, .tooth = 5E-6F, .tooth_size = 0.00011F, .fiber_aspect = 3.0F, .formation = 0.02F, .formation_size = 0.0025F, .roughness = 0.9F, .relaxation = 0.02F}};

PRESET Print_process print_process_dot_matrix = {.plates = {{.ink = {.solid = {0.09F, 0.085F, 0.11F}, .opacity = 0.02F, .film = 2E-6F, .roughness = 0.9F}, .screen = {.ruling = 72.0F}, .stretch = 1.0F}},
    .count = 1U,
    .texel_size = 5.0E-5F,
    .separation = {.key = 0U, .black_replacement = 1.0F, .ink_limit = 1.0F, .gain_compensation = 0.6F, .adaptation = 1.0F},
    .press = {.spread = 1E-5F, .raggedness = 1.6E-5F, .rim = 5E-5F, .rim_gain = 0.2F, .starvation = 0.12F, .bite = 2.5E-5F, .mottle = {.amount = 0.25F, .width = 0.0009F, .length = 0.0009F}, .streaks = {.amount = 0.1F, .width = 0.0028F, .length = 0.2F}},
    .stock = {.color = {0.8596F, 0.8714F, 0.8388F}, .scattering = 8E-5F, .tooth = 6E-6F, .tooth_size = 0.00012F, .fiber_aspect = 3.0F, .formation = 0.03F, .formation_size = 0.0025F, .roughness = 0.95F, .relaxation = 0.02F}};

#ifdef __METAL_VERSION__

struct Plate_films {
    float4 first;
    float4 second;

    auto operator[](const uint plate) const -> float { return plate < 4U ? first[plate] : second[plate - 4U]; }

    template <typename Curve>
    auto mapped(const Curve curve) const -> Plate_films {
        return {curve(first), curve(second)};
    }

    auto total() const -> float { return metal::dot(first, float4(1.0F)) + metal::dot(second, float4(1.0F)); }
};

struct Ink_layer {
    Band_spectrum passed;
    Band_spectrum reflected;
};

struct Printed_light {
    Band_spectrum near;
    Band_spectrum wide;
    Band_spectrum turned;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SPECTRA]

static inline auto product(const Band_spectrum a, const Band_spectrum b) -> Band_spectrum {
    return a.mapped(b, [](const float4 x, const float4 y) { return x * y; });
}

static inline auto layer_passed(const float4 absorption, const float4 scattering) -> float4 {
    const float4 depth = metal::sqrt(absorption * (absorption + 2.0F * scattering));
    const float4 growth = metal::select(metal::sinh(depth) / metal::max(depth, FLT_MIN), float4(1.0F), depth < metal::sqrt(FLT_EPSILON));
    return 1.0F / (metal::cosh(depth) + (absorption + scattering) * growth);
}

static inline auto ink_layer(const Print_ink ink) -> Ink_layer {
    const float scattering = ink.opacity / (1.0F - ink.opacity);
    const auto over_white = [&](const float4 absorption) { return layer_reflectance(absorption, float4(scattering), float4(1.0F)); };
    const auto absorbing = [&](const float4 solid) {
        const auto halved = [&](const uint, const metal::float2x4 bounds) {
            const float4 middle = metal::exp2(0.5F * (bounds[0] + bounds[1]));
            const bool4 light = over_white(middle) > solid;
            const float4 at = metal::log2(middle);
            return metal::float2x4(metal::select(bounds[0], at, light), metal::select(at, bounds[1], light));
        };
        const metal::float2x4 found = fold(0U, separation_table_rounds, 1U, metal::float2x4(float4(-16.0F), float4(6.0F)), halved);
        return metal::exp2(0.5F * (found[0] + found[1]));
    };
    const Band_spectrum absorption = Band_spectrum::reflecting(float3(ink.solid)).mapped(absorbing);
    return {absorption.mapped([&](const float4 depth) { return layer_passed(depth, float4(scattering)); }),
        absorption.mapped([&](const float4 depth) { return layer_reflectance(depth, float4(scattering), float4(0.0F)); })};
}

static inline auto filmed(const Ink_layer ink, const float film) -> Ink_layer {
    const float share = metal::min(film, 1.0F);
    const float depth = metal::max(film, 1.0F);
    const auto deeper = [&](const float4 passed) { return depth > 1.0F ? metal::powr(passed, depth) : passed; };
    return {ink.passed.mapped([&](const float4 passed) { return metal::mix(float4(1.0F), deeper(passed), share); }),
        ink.reflected.mapped([&](const float4 turned) { return share * (1.0F - deeper(1.0F - turned)); })};
}

template <typename Layer>
static inline auto printed_reflectance(const Band_spectrum paper, const uint count, const Layer layer, const Plate_films near, const Plate_films wide) -> Band_spectrum {
    const auto over = [&](const uint plate, const Printed_light held) {
        const auto covered = [&] {
            const Ink_layer ink = layer(plate);
            const Ink_layer here = filmed(ink, near[plate]);
            const Ink_layer around = filmed(ink, wide[plate]);
            const Band_spectrum twice = product(here.passed, here.passed);
            return Printed_light{product(held.near, here.passed), product(held.wide, around.passed), here.reflected + product(twice, held.turned)};
        };
        return near[plate] > 0.0F || wide[plate] > 0.0F ? covered() : held;
    };
    const Printed_light light = fold(0U, metal::min(count, uint(print_limit_plates)), 1U, Printed_light{1.0F, 1.0F, 0.0F}, over);
    const Band_spectrum returned = product(paper, light.turned).mapped([](const float4 again) { return 1.0F / (1.0F - again); });
    return light.turned + product(product(paper, returned), product(light.near, light.wide));
}

// --- [VARIATION]

static inline auto neutral_darkness(const Print_ink ink) -> float { return 1.0F - metal::dot(float3(ink.solid), float3(1.0F / 3.0F)); }

static inline auto varied(const Film_variation variation, const float2 point, const float texel, const uint field) -> float {
    const float2 along = rotation(-variation.angle) * point;
    const auto drawn = [&] { return gradient_noise(along / float2(variation.length, variation.width), field) / noise_deviation * noise_visibility(texel / variation.width); };
    return variation.amount > 0.0F ? drawn() : 0.0F;
}

static inline auto share_below(const float share, const float level, const float size, const float texel) -> float {
    const float seen = noise_visibility(texel / size);
    const float width = metal::sqrt(1.0F - seen * seen + metal::pow(texel / size, 2.0F));
    return share <= 0.0F ? 0.0F : share >= 1.0F ? 1.0F : normal_survival((level * seen - normal_quantile(share)) / metal::max(width, FLT_EPSILON));
}

static inline auto film_share(const Print_ink ink, const float film) -> float {
    const float passed = metal::max(1.0F - neutral_darkness(ink), 0x1p-10F);
    return film < 1.0F ? (1.0F - metal::powr(passed, metal::max(film, 0.0F))) / (1.0F - passed) : film;
}

static inline auto tooth_of(const Paper_stock stock, const float2 point, const float texel, const uint seed) -> Dual<2> {
    constexpr uint directions = 3U;
    const uint field = pcg(uint3(seed, 0U, 1U)).x;
    const float seen = noise_visibility(texel / stock.tooth_size);
    const auto strand = [&](const uint index, const Dual<2> held) {
        const metal::float2x2 frame = rotation(M_PI_F * float(index) / float(directions));
        const float2 size(stock.tooth_size * stock.fiber_aspect, stock.tooth_size);
        const Gradient_sample sample = gradient_differential(float2(frame * point / size), branch(field, index));
        return held + Dual<2>(sample.value, metal::transpose(frame) * (sample.derivative.xy / size));
    };
    return seen > 0.0F ? fold(0U, directions, 1U, Dual<2>(0.0F), strand) * Dual<2>(seen / (noise_deviation * metal::sqrt(float(directions)))) : Dual<2>(0.0F);
}

// --- [SEPARATION]

static inline auto spread_tone(const Print_screen screen, const float tone, const float spread) -> float {
    return metal::saturate(tone + spread * screen.ruling / meters_per_inch * dot_perimeter(tone));
}

template <typename Read>
static inline auto tetrahedral(const float3 at, const Read read) -> float4 {
    const float3 base = metal::min(metal::floor(at), float(separation_table_side - 2U));
    const float3 share = at - base;
    const bool3 ahead(share.x >= share.y, share.y >= share.z, share.x >= share.z);
    const float3 first(ahead.x && ahead.z, !ahead.x && ahead.y, !ahead.y && !ahead.z);
    const float3 last(!ahead.x && !ahead.z, ahead.x && !ahead.y, ahead.y && ahead.z);
    const float high = metal::max3(share.x, share.y, share.z);
    const float low = metal::min3(share.x, share.y, share.z);
    const float middle = share.x + share.y + share.z - high - low;
    return read(base) * (1.0F - high) + read(base + first) * (high - middle) + read(base + 1.0F - last) * (middle - low) + read(base + 1.0F) * low;
}

// --- [REGISTER]

static inline auto registered(const Print_plate plate, const Print_press press, const float2 point, const uint field) -> float2 {
    const float4 drawn = press.misregistration > 0.0F || press.skew > 0.0F ? normal_draws(int4(0), field) : float4(0.0F);
    const float2 shift = float2(plate.offset) + press.misregistration * drawn.xy;
    return rotation(-(plate.turn + press.skew * drawn.z)) * (point - shift) / plate.stretch;
}

#endif
