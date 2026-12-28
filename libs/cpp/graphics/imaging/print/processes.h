#pragma once

#include "graphics/shading/color/spectra.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/substances.h"
#include "halftones.h"
#include "inks.h"
#include "paper.h"
#include "variation.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PRESS]

typedef struct SUBJECT(pattern) Ink_wash {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sheet one wash of thin ink reaches, 0 for a full film");
    float size PARAMETER(parameter_unit_meter, 1.0e-4F, 1.0F, "Width of a pool");
    uint32_t layers PARAMETER(parameter_unit_one, 1.0F, 6.0F, "Washes laid one over another");
    float pooling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the film inside a pool");
    float tide PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Film pigment leaves where a pool dries, as a share of its thickness");
    float tide_width PARAMETER(parameter_unit_meter, 1.0e-5F, 0.05F, "Width of that line");
} Ink_wash;

typedef struct SUBJECT(age) Feed_roller {
    float lift PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the wet film of earlier plates the roller lifts at each later pass and lays down one turn on, 0 for none");
    float place PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Middle of its track across the sheet");
    float width PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of its track");
    float circumference PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length of sheet one turn covers");
} Feed_roller;

typedef struct SUBJECT(variation) Print_press {
    float film PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Thickness of the dry film of a solid, 0 for a die that carries no ink") USUAL(5.0e-7F, 3.0e-5F);
    float depth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a tone the depth of the film carries in place of its area, 0 for dots of one film and near 1 for photogravure");
    float land PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Share of every tone the plate keeps bare, as the resin dust of an aquatint or a photogravure does");
    float roughness PARAMETER(parameter_unit_one, 0.02F, 1.0F, "Roughness of the dry film, low for gloss");
    float absorbed PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Share of the dry film that soaks into the sheet, where it adds no height and leaves the finish of the sheet. 0 for ink that dries on top");
    float spread PARAMETER(parameter_unit_meter, -0.0002F, 0.001F, "Creep of ink past the plate's edge, the cause of dot gain") USUAL(0.0F, 4.0e-5F);
    float raggedness PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Standard deviation of an edge along the fibers it meets");
    float rim PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Distance inside an edge where squeezed ink gathers");
    float rim_gain PARAMETER(parameter_unit_one, -1.0F, 4.0F, "Film added at that distance, as a share of its thickness");
    float gap PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Distance inside an edge of the pale line a relief plate leaves behind its squeezed rim");
    float gap_loss PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the film missing in that line, 0 for none");
    float bite PARAMETER(parameter_unit_meter, -0.0005F, 0.002F, "Depth the plate presses into the sheet, below 0 where paper is drawn up into an engraved line") USUAL(-0.0001F, 0.0002F);
    float starvation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a solid the ink fails to reach in the hollows of the sheet");
    float dryness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sheet the thin streaks and hollows of a dry brush or roller leave bare");
    float wear PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Loss of a worn plate's edges");
    float misregistration PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Standard deviation of the plate from register");
    float skew PARAMETER(parameter_unit_radian, 0.0F, 0.05F, "Standard deviation of the plate's rotation");
    packed_float2 slur PARAMETER(parameter_unit_meter, -0.01F, 0.01F, "Smear of every mark where sheet and plate slip, across and down") LANES("right", "down") USUAL(-0.0002F, 0.0002F);
    float ghost PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Film a second, faint image leaves, from set-off or a roller's last turn");
    packed_float2 ghost_offset PARAMETER(parameter_unit_meter, -0.5F, 0.5F, "Place of the ghost from the picture") LANES("right", "down") USUAL(-0.02F, 0.02F);
    Feed_roller feed MEANING("Rubber roller that pulls the sheet through and tracks ink that never dried, as on a stencil duplicator");
    Film_variation mottle MEANING("Clouds in a solid");
    Film_variation streaks MEANING("Lines from rollers, squeegees or the grain of a block");
    Film_variation chatter MEANING("Ridges a gouge leaves standing in cleared ground");
    Ink_wash wash MEANING("Pools of thin ink in place of an even film");
    Scattered_marks splatter MEANING("Drops thrown beside the picture");
} Print_press;

// --- [PLATES]

typedef enum __attribute__((enum_extensibility(closed))) Plate_source : uint32_t {
    plate_source_color MEANING("Solved from the colors of the picture"),
    plate_source_inks MEANING("Wherever a plate solved from color prints, for an underbase or a varnish over the inks"),
    plate_source_artwork MEANING("Its channel of the artwork, for a spot varnish, a foil or a die"),
    plate_source_sheet MEANING("The whole sheet, for a flood coat")
} Plate_source;

typedef enum __attribute__((enum_extensibility(closed))) Plate_exposure : uint32_t {
    plate_exposure_own MEANING("The plate where it landed"),
    plate_exposure_ghost MEANING("Its ghost"),
    plate_exposure_track MEANING("What the feed roller carried on by one turn")
} Plate_exposure;

enum { plate_constant_exposure = 0 };

typedef struct SUBJECT(tone) Plate_curve {
    float onset PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Tone the plate begins to print at");
    float full PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Tone it prints solid at, 0 to leave the tones as they are");
    float lift PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Halvings of the exponent between them, above 0 for darker middle tones");
} Plate_curve;

typedef struct SUBJECT(tone) Print_plate {
    Print_ink ink;
    Print_screen screen;
    Print_press press MEANING("Unit this plate prints on, its film and its faults");
    uint32_t run PARAMETER(parameter_unit_one, 0.0F, 31.0F, "Trip of the sheet through the press in which the plate prints. Inks of one trip meet wet, and dry before the next");
    Plate_source tones MEANING("Where the tones of the plate come from");
    uint32_t channel PARAMETER(parameter_unit_one, 0.0F, 31.0F, "Channel of the artwork the plate prints, four to a plane");
    uint32_t shared PARAMETER(parameter_unit_one, 0.0F, 32.0F, "Plates solved from color that hold one number here print one separation, as a double hit does. 0 for a separation of its own");
    float neutral PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a neutral mixture this plate prints in place of the colors, 0 for a color ink");
    Plate_curve curve;
    float growth PARAMETER(parameter_unit_meter, -0.005F, 0.005F, "Growth of every shape on the plate, below 0 for an underbase held back from the edges of its colors") USUAL(-0.0005F, 0.0003F);
    packed_float2 offset PARAMETER(parameter_unit_meter, -0.05F, 0.05F, "Shift of the plate from register") LANES("right", "down") USUAL(-0.001F, 0.001F);
    float turn PARAMETER(parameter_unit_radian, -0.1F, 0.1F, "Rotation of the plate from register");
    float stretch PARAMETER(parameter_unit_one, -0.1F, 0.1F, "Growth of the printed picture as a share of the plate's length");
} Print_plate;

// --- [SETTER]

typedef enum __attribute__((flag_enum)) Setter_flags : uint32_t {
    setter_flags_none = 0U,
    setter_flags_mirrored MEANING("Wrong reading, for film exposed emulsion down") = 1U << 0U,
    setter_flags_reversed MEANING("Clear where ink prints, for a negative") = 1U << 1U
} Setter_flags;

typedef struct SUBJECT(age) Plate_marks {
    float distance PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance of the marks from the trimmed edge, which keeps them out of the bleed") USUAL(0.002F, 0.006F);
    float length PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Length of a crop mark, 0 for none") USUAL(0.003F, 0.01F);
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width of the line of a mark") USUAL(5.0e-5F, 2.0e-4F);
    float target PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Radius of the register target in the middle of each side, 0 for none") USUAL(0.002F, 0.005F);
    float wedge PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Side of one patch of the tone wedge below the sheet, 0 for none") USUAL(0.004F, 0.008F);
    float label PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Height of the plate's name above the sheet, 0 for none") USUAL(0.003F, 0.008F);
} Plate_marks;

typedef struct SUBJECT(tone) Plate_setter {
    float resolution PARAMETER(parameter_unit_one, 1.0F, 25400.0F, "Dots the setter exposes along an inch") USUAL(1200.0F, 4000.0F);
    packed_float2 trim PARAMETER(parameter_unit_meter, 0.0F, 20.0F, "Width and height the sheet is cut to, in the middle of the plate") LANES("width", "height") USUAL(0.05F, 1.2F);
    float margin PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Width of plate around the trimmed sheet, which holds the bleed and the marks") USUAL(0.005F, 0.02F);
    uint32_t first_column MEANING("Dot of the whole plate at the left of this image, in eights");
    uint32_t first_row;
    Setter_flags flags;
    Plate_marks marks;
} Plate_setter;

typedef struct Plate_extent {
    uint32_t columns MEANING("Dots across the plate. An image of it holds eight to a byte, the first in the highest bit");
    uint32_t rows;
} Plate_extent;

// --- [PROCESS]

typedef struct SUBJECT(tone) Print_separation {
    float ink_limit PARAMETER(parameter_unit_one, 0.5F, 32.0F, "Most ink on one spot, in full films. Black takes over from the colors where it binds") USUAL(1.8F, 3.4F);
    float gain_compensation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of each unit's dot gain the plates allow for. 0 prints dark, as copy shops and fanzines do");
    float absolute PARAMETER(parameter_unit_one, 0.0F, 1.0F, "0 moves white to the paper and black to the darkest ink, 1 matches colors in absolute light");
    float trap PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Reach of a lighter ink under a darker neighbor");
    float economy PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Weight of saving ink against matching color. Higher values print with fewer inks") USUAL(1.0e-5F, 0.01F);
} Print_separation;

typedef struct SUBJECT(tone) Print_process {
    uint32_t count PARAMETER(parameter_unit_one, 1.0F, 32.0F, "Plates in print order, first ink lowest. Their rows follow this record in the same buffer");
    float texel_size PARAMETER(parameter_unit_meter, 1.0e-7F, 0.1F, "Width of sheet one pixel shows");
    packed_float2 center PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Place on the sheet the middle of this image shows, for a print drawn in windows") LANES("right", "down");
    packed_float2 place PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Middle of the picture handed in, from the middle of the sheet. It can be one part of the print") LANES("right", "down");
    packed_float2 size PARAMETER(parameter_unit_meter, 0.0F, 20.0F, "Width and height that picture covers") LANES("width", "height");
    metal_seed_parameters paper MEANING("Draw of the sheet. Its numbers add to the seed of the tooth, so a drawing on a tooth with that seed finds the same hollows");
    metal_seed_parameters registration MEANING("Draw of where every plate lands. Held through a clip, or drawn again at each impression as hand printing does");
    metal_seed_parameters screen MEANING("Draw of chance in the screens");
    metal_seed_parameters press MEANING("Draw of clouds, streaks, starvation, washes and drops");
    Print_separation separation;
    Paper_stock stock;
} Print_process;

typedef enum __attribute__((enum_extensibility(closed))) Separation_table {
    separation_table_coarsest MEANING("Colors along a side of the first table. Each next one doubles its steps and starts from the last") = 3U,
    separation_table_side = 33U
} Separation_table;

typedef struct SUBJECT(tone) Halftone {
    metal_table_texture films MEANING("Tones of the plates over every color, 33 rows for each four plates, as `imaging_separation_table` solves them");
    metal_table_texture inks MEANING("Solved inks, as `imaging_ink_table` writes them");
    metal_table_texture thresholds MEANING("Screens of all plates one below another, as `imaging_screen_thresholds` writes them");
    packed_float2 corner PARAMETER(parameter_unit_meter, -20.0F, 20.0F, "Place on the sheet of the picture's first corner") LANES("right", "down");
    Print_process process MEANING("The plates follow it");
} Halftone;

static_assert(sizeof(Ink_wash) == 24U && sizeof(Feed_roller) == 16U);
static_assert(sizeof(Print_press) == 236U && alignof(Print_press) == 4U && __builtin_offsetof(Print_press, mottle) == 104U && __builtin_offsetof(Print_press, wash) == 152U);
static_assert(sizeof(Print_plate) == sizeof(Print_ink) + sizeof(Print_screen) + sizeof(Print_press) + 52U && alignof(Print_plate) == 4U);
static_assert(sizeof(Plate_curve) == 12U && sizeof(Plate_marks) == 24U && sizeof(Plate_setter) == 52U && __builtin_offsetof(Plate_setter, marks) == 28U);
static_assert(sizeof(Print_separation) == 20U && alignof(Print_separation) == 4U);
static_assert(sizeof(Print_process) % 16U == 0U && sizeof(Print_process) == 52U + 4U * sizeof(metal_seed_parameters) + sizeof(Paper_stock));
static_assert(sizeof(Halftone) == 32U + sizeof(Print_process) && alignof(Halftone) == 8U && sizeof(Halftone) % 16U == 0U && __builtin_offsetof(Halftone, process) == 32U);

#ifdef __METAL_VERSION__

// --- [LAYERS]

struct Printed_light {
    Band_spectrum passed;
    Band_spectrum front;
    Band_spectrum back;
};

struct Wet_ink {
    uint run = 0U;
    float refused = 0.0F;

    auto beneath(const device Print_plate& plate) const -> float { return plate.run == run ? refused : 0.0F; }

    auto taken(const device Print_plate& plate) const -> float { return 1.0F - beneath(plate); }

    auto under(const device Print_plate& plate, const float inked) const -> Wet_ink { return {plate.run, metal::max(beneath(plate), plate.ink.refusal * metal::saturate(inked))}; }
};

struct Laid_inks {
    Printed_light light{1.0F, 0.0F, 0.0F};
    Wet_ink wet{};
};

struct Plate_films {
    float4 share;
    float4 film;

    auto operator[](const uint plate) const -> float2 { return float2(share[plate], film[plate]); }

    friend auto operator+(const Plate_films a, const Plate_films b) -> Plate_films { return {a.share + b.share, a.film + b.film}; }

    friend auto operator*(const Plate_films films, const float amount) -> Plate_films { return {films.share * amount, films.film * amount}; }
};

struct Print_place {
    Plate_films near;
    Plate_films wide;
};

struct Print_face {
    Printed_light light;
    float3 facing;
    float3 edge;
    float mirrored;
    float scatter;
    float roughness;
};

#endif

// --- [VALUES] --------------------------------------------------------------------------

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

// --- [OPERATIONS] ----------------------------------------------------------------------

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wold-style-cast"

static inline Plate_extent plate_extent(const Plate_setter setter) {
    const float dots = setter.resolution / 0.0254F;
    const float columns = __builtin_ceilf((setter.trim.x + 2.0F * setter.margin) * dots);
    const float rows = __builtin_ceilf((setter.trim.y + 2.0F * setter.margin) * dots);
    const Plate_extent extent = {.columns = (uint32_t)columns, .rows = (uint32_t)rows};
    return extent;
}

#pragma clang diagnostic pop

#ifdef __METAL_VERSION__

// --- [JOB]

static inline auto print_plates(const device Print_process& process) -> const device Print_plate* { return reinterpret_cast<const device Print_plate*>(&process + 1); }

static inline auto print_groups(const device Print_process& process) -> uint { return (metal::min(process.count, uint(plate_limit_count)) + 3U) / 4U; }

template <typename State, typename Look, typename Step>
[[gnu::always_inline]] static inline auto fold_plates(const device Print_process& process, const State start, const Look look, const Step step) -> State {
    return fold(Steps<(plate_limit_count + 3U) / 4U>(print_groups(process)), start, [&](const uint group, const State held) {
        const auto seen = look(group);
        return fold(Steps<4U>(metal::subsat(process.count, 4U * group)), held, [&](const uint lane, const State under) { return step(4U * group + lane, lane, seen, under); });
    });
}

static inline auto picture_place(const device Print_process& process, const float2 point) -> float2 { return (point - float2(process.place)) / float2(process.size) + 0.5F; }

template <typename Stock>
static inline auto sheet_bands(const Stock& stock) -> Band_spectrum {
    return Band_spectrum::sampled(stock.reflectance) * Band_spectrum::reflecting(metal::exp10(-float3(stock.dye)));
}

static inline auto dot_contrast(const Print_screen screen, const float spread) -> float { return screen.ruling > 0.0F ? metal::exp(-math_tau * spread * screen.ruling / meters_per_inch) : 0.0F; }

static inline auto unresolved_contrast(const Print_screen screen, const float spread, const float texel) -> float {
    return dot_contrast(screen, spread) * (1.0F - screen_resolved(screen.ruling / meters_per_inch * texel));
}

// --- [TONES]

static inline auto area_tone(const device Print_press& press, const float tone) -> float {
    const auto deepened = [&] { return tone > 0.0F ? metal::powr(metal::saturate(tone), 1.0F - press.depth) : 0.0F; };
    return (1.0F - press.land) * (press.depth > 0.0F ? deepened() : tone);
}

static inline auto edge_film(const device Print_press& press, const float inside) -> float {
    constexpr float breadth = 0.32F;
    const float inset = safe_div(inside, press.rim);
    const float squeezed = inset > 0.0F ? press.rim_gain * inset * metal::exp(1.0F - inset) : 0.0F;
    const auto starved = [&] {
        const float away = (inside / press.gap - 1.0F) / breadth;
        return press.gap_loss * metal::exp(-0.5F * away * away);
    };
    return squeezed - (press.gap > 0.0F && press.gap_loss > 0.0F ? starved() : 0.0F);
}

static inline auto edge_reach(const device Print_press& press) -> float { return metal::max(press.rim_gain != 0.0F ? 5.0F * press.rim : 0.0F, press.gap_loss > 0.0F ? 2.2F * press.gap : 0.0F); }

static inline auto tone_film(const device Print_press& press, const float tone) -> float { return press.depth > 0.0F ? metal::powr(metal::saturate(tone), press.depth) : 1.0F; }

static inline auto washed(const Ink_wash wash, const float2 point, const float texel, const uint field) -> float2 {
    constexpr uint most_layers = 6U;
    const float least = normal_quantile(1.0F - wash.share);
    const auto pooled = [&](const uint layer, const float2 held) {
        const uint own = branch(field, layer);
        const float inside = (roughened(point, wash.size, texel, branch(own, 0U), 1.6F) - least) * wash.size;
        const float film = 1.0F + wash.pooling * roughened(point, 2.0F * wash.size, texel, branch(own, 1U)) + wash.tide * tide_mark(inside, wash.tide_width);
        const float reached = shape_coverage(-inside, texel);
        return float2(1.0F - (1.0F - held.x) * (1.0F - reached), held.y + metal::max(film, 0.0F) * reached);
    };
    return wash.share > 0.0F ? fold(Steps<most_layers>(wash.layers), float2(0.0F), pooled) : float2(1.0F);
}

static inline auto curved(const Plate_curve curve, const float tone) -> float {
    return curve.full > curve.onset ? metal::powr(metal::saturate((tone - curve.onset) / (curve.full - curve.onset)), metal::exp2(-curve.lift)) : tone;
}

static inline auto spread_tone(const Print_screen screen, const float tone, const float spread) -> float {
    return metal::saturate(tone + spread * screen.ruling / meters_per_inch * dot_perimeter(tone));
}

// --- [LAYERS]

static inline auto ink_over(const Printed_light held, const Ink_layer ink, const float2 near, const float2 wide, const float contrast) -> Printed_light {
    const auto laid = [&](const float2 film) { return filmed(ink, metal::saturate(film.x), safe_div(film.y, film.x)); };
    const Ink_layer here = laid(near);
    const Ink_layer around = laid(wide);
    const float apart = contrast * near.x * (1.0F - near.x);
    const Band_spectrum returned = here.passed * around.passed + ink.passed.mapped([&](const float4 passed) { return apart * (1.0F - passed) * (1.0F - passed); });
    const Band_spectrum bounces = (held.front * here.reflected).mapped([](const float4 reflection) { return 1.0F / metal::max(1.0F - reflection, FLT_EPSILON); });
    const Band_spectrum upper = returned * bounces;
    const Band_spectrum lower = held.passed * bounces;
    return {upper * lower, here.reflected + upper * held.front, held.back + lower * here.reflected};
}

static inline auto printed_reflectance(const Band_spectrum paper, const Printed_light light) -> Band_spectrum {
    const Band_spectrum again = (paper * light.back).mapped([](const float4 returned) { return 1.0F / metal::max(1.0F - returned, FLT_EPSILON); });
    return light.front + paper * again * light.passed;
}

// --- [REGISTER]

static inline auto plate_place(const device Print_process& process, const uint index, const float2 point) -> float2 {
    const device Print_plate& plate = print_plates(process)[index];
    const bool strays = plate.press.misregistration > 0.0F || plate.press.skew > 0.0F;
    const float4 drawn = strays ? normal_draws(int4(0), branch(seeded(process.registration), index)) : float4(0.0F);
    const float2 shift = float2(plate.offset) + plate.press.misregistration * drawn.xy;
    return rotation(-plate.turn - plate.press.skew * drawn.z) * (point - shift) / (1.0F + plate.stretch);
}

// --- [EXPOSURE]

static inline auto screen_bend(const metal::texture2d<float, metal::access::sample> bends, const float2 size, const float2 point) -> Screen_bend {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const auto bent = [&] {
        const float2 step = size / float2(texture_extent(bends));
        const auto shift = [&](const float2 offset) { return bends.sample(smooth, (point + offset) / size + 0.5F).xy; };
        const float2 across = (shift(float2(step.x, 0.0F)) - shift(float2(-step.x, 0.0F))) / (2.0F * step.x);
        const float2 down = (shift(float2(0.0F, step.y)) - shift(float2(0.0F, -step.y))) / (2.0F * step.y);
        return Screen_bend{shift(float2(0.0F)), metal::float2x2(float2(across.x, down.x), float2(across.y, down.y)), {}};
    };
    return metal::is_null_texture(bends) ? Screen_bend{float2(0.0F), metal::float2x2(0.0F), {}} : bent();
}

template <typename Fields>
static inline auto screen_rows(const Print_screen screen, const Fields stripes, const Fields waves, const float2 size, const float2 point) -> Solved_rows {
    const uint field = metal::min(screen.field, uint(screen_tile_fields) - 1U);
    return screen.layout == screen_layout_form && !metal::is_null_texture(stripes[field]) ? solved_rows(stripes[field], waves[field], point / size + 0.5F, 1.0F / size, screen.lattice.stagger)
                                                                                          : Solved_rows{};
}

template <typename Table, typename Tone>
static inline auto exposed_edge(const device Print_plate& plate,
    const Table thresholds,
    const uint index,
    const Tone tone,
    const float2 point,
    const float texel,
    const uint field,
    const Screen_bend bend,
    const float compensation) -> float {
    const Print_screen screen = plate.screen;
    const auto laid = [&](const float2 at) { return area_tone(plate.press, tone(at)); };
    const auto rounded = [&](const float radius) {
        constexpr uint taps = 32U;
        const float4 sums = fold(Steps<taps>(), float4(0.0F), [&](const uint tap, const float4 held) {
            const float2 step = fibonacci_point(tap, taps).disc();
            const float weight = 1.0F - metal::length_squared(step);
            const float level = laid(point + step * radius);
            return held + float4(level, level * step, 1.0F) * weight;
        });
        return Plate_tone{sums.x / sums.w, sums.yz / sums.w * 6.0F / radius};
    };
    const Plate_tone held = screen.tool > 0.5F * texel ? rounded(screen.tool) : Plate_tone{laid(point), float2(0.0F)};
    const auto order = [&](const Screen_place place) { return tile_order(thresholds, index, screen, place); };
    const float edge = screened_edge(screen, order, point, held, texel, field, {bend.shift * screen.bend, bend.rates * screen.bend, bend.rows}, compensation * plate.press.spread);
    const float reach = edge_reach(plate.press);
    const auto deeper = [&] {
        const float level = rounded(reach).level;
        const float share = level > 0.999F ? depth_of_solid : 1.0F - metal::sqrt(metal::saturate(2.0F - 2.0F * level));
        return -metal::max(share * reach / texel, metal::max(screen.tool / texel, 0.5F));
    };
    return screen.ruling == 0.0F && held.level > 0.999F && reach > metal::max(screen.tool, 0.5F * texel) ? deeper() : edge;
}

// --- [HALFTONE]

template <typename Table>
static inline auto separated(const float3 color, const Table films, const uint side, const uint group) -> float4 {
    const float3 at = metal::sqrt(metal::saturate(color)) * float(side - 1U);
    const uint3 low = uint3(metal::min(metal::floor(at), float(side - 2U)));
    return tetrahedral(at - float3(low), [&](const uint3 step) { return films.read(uint2(low.x + step.x + side * (low.y + step.y), side * group + low.z + step.z)); });
}

static inline auto halftone_applied(const float4 color, const float2 point, const device Halftone& halftone) -> float4 {
    const device Print_process& process = halftone.process;
    const device Print_plate* const plates = print_plates(process);
    const float texel = process.texel_size;
    const float2 place = point * texel + float2(halftone.corner);
    const uint chance = seeded(process.screen);
    const auto struck = [&](const uint index, const float tone, const Laid_inks held) {
        const device Print_plate& plate = plates[index];
        const Print_screen screen = plate.screen;
        const float spread = plate.press.spread;
        const float2 at = plate_place(process, index, place);
        const float edge = exposed_edge(
            plate,
            halftone.thresholds,
            index,
            [&](const float2) { return tone; },
            at,
            texel,
            branch(chance, index),
            Screen_bend{float2(0.0F), metal::float2x2(0.0F), {}},
            process.separation.gain_compensation);
        const float share = screened_coverage(screen, edge, edge * texel - spread, spread, texel, texel);
        const float around = metal::mix(spread_tone(screen, area_tone(plate.press, tone), spread), share, dot_contrast(screen, process.stock.spread));
        const float laid = tone_film(plate.press, tone);
        const float film = laid * held.wet.taken(plate);
        const auto over = [&] {
            return ink_over(held.light, solved_ink(halftone.inks, index), float2(share, share * film), float2(around, around * film), unresolved_contrast(screen, process.stock.spread, texel));
        };
        return Laid_inks{share > 0.0F || around > 0.0F ? over() : held.light, held.wet.under(plate, share * laid)};
    };
    const auto toned = [&](const uint group) { return separated(color.rgb, halftone.films, separation_table_side, group); };
    const Printed_light light =
        fold_plates(process, Laid_inks{}, toned, [&](const uint index, const uint lane, const float4 tones, const Laid_inks under) { return struck(index, tones[lane], under); }).light;
    return float4(printed_reflectance(sheet_bands(process.stock), light).color(), color.a);
}

// --- [FACES]

template <typename Texture>
static inline auto plate_films(const Texture impressions, const metal::sampler filter, const float2 uv, const uint group, const uint groups) -> Plate_films {
    return {impressions.sample(filter, uv, group), impressions.sample(filter, uv, group + groups)};
}

template <typename Table, typename Look>
static inline auto print_face(const device Print_process& process, const Table inks, const Look look) -> Print_face {
    const device Print_plate* const plates = print_plates(process);
    const float texel = process.texel_size;
    const float spread = process.stock.spread;
    const auto inked = [&](const uint index, const Print_place place, const Print_face held) {
        const device Print_plate& plate = plates[index];
        const float2 near = place.near[index % 4U];
        const float2 wide = place.wide[index % 4U];
        const auto covered = [&] {
            const Ink_layer ink = solved_ink(inks, index);
            const float contrast = unresolved_contrast(plate.screen, spread, texel);
            const float own = near.x * plate.ink.metal.cover;
            const float4 facing = inks.read(uint2(ink_table_facing, index));
            const float4 edge = inks.read(uint2(ink_table_edge, index));
            const Band_spectrum through = filmed(ink, near.x, safe_div(near.y, near.x)).passed;
            const float3 tint = (through * through).color();
            const float beneath = held.mirrored * (1.0F - own);
            return Print_face{
                ink_over(held.light, ink, near, wide, contrast),
                held.facing * tint + facing.rgb * own,
                held.edge * tint + edge.rgb * own,
                beneath + own,
                safe_div(held.scatter * beneath + edge.w * own, beneath + own),
                metal::mix(held.roughness, metal::saturate(plate.press.roughness), near.x * (1.0F - plate.press.absorbed))
            };
        };
        return near.x > 0.0F || wide.x > 0.0F ? covered() : held;
    };
    const auto laid = [&](const uint index, const uint, const Print_place place, const Print_face under) { return inked(index, place, under); };
    return fold_plates(process, Print_face{{1.0F, 0.0F, 0.0F}, float3(0.0F), float3(0.0F), 0.0F, 0.0F, process.stock.roughness}, look, laid);
}

#endif
