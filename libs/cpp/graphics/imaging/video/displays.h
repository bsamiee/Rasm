#pragma once

#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

enum { display_aperture_capacity = 16, display_opening_limit = 6 * display_aperture_capacity, display_subfield_limit = 12, display_supply_lanes = 32, display_constant_halo_axis = 0 };

// --- [MASK]

typedef struct SUBJECT(light) Display_aperture {
    packed_float2 center PARAMETER(parameter_unit_one, -100.0F, 100.0F, "Middle of the opening in pitches from a corner of the tile") LANES("right", "down") USUAL(0.0F, 1.5F);
    packed_float2 half_extent PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Half its width and height in pitches") LANES("width", "height") USUAL(0.0F, 0.5F);
    packed_float3 light COLOR("Share of the red, green and blue drive it passes, 0 for white");
    float corner PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Rounding of its corners in pitches, the smaller half extent making a disc");
    float angle PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Turn of the opening");
} Display_aperture;

typedef struct SUBJECT(pattern) Display_layout {
    float aspect PARAMETER(parameter_unit_one, 0.01F, 100.0F, "Height of the tile that repeats over its width");
    float slant PARAMETER(parameter_unit_radian, -1.0F, 1.0F, "Lean of the tile, which slants digits");
    packed_float2 triad PARAMETER(parameter_unit_one, -100.0F, 100.0F, "Step in pitches from each red opening to its green one and on to its blue one, 0 for single openings") LANES("right", "down")
        USUAL(-1.0F, 1.0F);
    packed_float2 cells PARAMETER(parameter_unit_one, 0.0F, 4096.0F, "Picture cells across and down a tile whose openings come from a picture of it, 0 for one") LANES("across", "down")
        USUAL(0.0F, 64.0F);
    uint32_t staggered MEANING("1 where a second set of the openings sits half a tile across and half a tile down");
    uint32_t indexed MEANING("1 where texels of the picture drive the openings of a tile in order, a row of tiles to a row of texels");
    uint32_t count MEANING("Openings or triads in the tile, 0 for an even surface. A picture bound for the tile takes their place, for a mask of any other shape");
    Display_aperture apertures[display_aperture_capacity];
} Display_layout;

typedef struct SUBJECT(color) Display_primaries {
    packed_float2 red PARAMETER(parameter_unit_one, -1.0F, 1.0F, "CIE 1931 xy of a full red drive, 0 for a display of one color") LANES("x", "y") USUAL(0.0F, 0.85F);
    packed_float2 green PARAMETER(parameter_unit_one, -1.0F, 1.0F, "CIE 1931 xy of a full green drive") LANES("x", "y") USUAL(0.0F, 0.85F);
    packed_float2 blue PARAMETER(parameter_unit_one, -1.0F, 1.0F, "CIE 1931 xy of a full blue drive") LANES("x", "y") USUAL(0.0F, 0.85F);
    packed_float2 white PARAMETER(parameter_unit_one, -1.0F, 1.0F, "CIE 1931 xy of white, or of the one color") LANES("x", "y") USUAL(0.0F, 0.85F);
} Display_primaries;

// --- [HOUSING]

typedef struct SUBJECT(light) Display_glass {
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Thickness of the faceplate, whose inner reflections make a halo");
    float index PARAMETER(parameter_unit_one, 1.0F, 2.5F, "Refractive index");
    float coating PARAMETER(parameter_unit_radian, 0.0F, 1.5707964F, "Spread an etched or coated face gives reflections");
    float reflectance PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Room light the unlit screen returns behind its face, whose own reflection follows from the index");
} Display_glass;

typedef struct SUBJECT(form) Display_face {
    packed_float2 size PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Width and height of the picture") LANES("width", "height") USUAL(0.005F, 3.0F);
    packed_float2 curvature PARAMETER(parameter_unit_per_meter, -100.0F, 100.0F, "Inverse radius of the face, 0 flat and less than 0 hollow") LANES("across", "down") USUAL(0.0F, 2.0F);
    float corner PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Radius of the picture corners");
    float bezel PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of the frame, which reflects the picture");
    packed_float3 frame COLOR("Color of the frame, linear Rec.709");
    float gloss PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light the frame reflects");
    Display_glass glass;
} Display_face;

typedef struct SUBJECT(pattern) Display_wall {
    uint32_t columns MEANING("Faces side by side, 0 or 1 for one alone");
    uint32_t rows MEANING("Faces above each other");
    packed_float2 gap PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Room between neighboring pictures, which holds their frames. 0 for the cabinets of a seamless wall") LANES("across", "down")
        USUAL(0.0F, 0.1F);
    float continued PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that room the picture runs on behind");
    float level PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Deviation of brightness between faces in stops") USUAL(0.0F, 0.3F);
    float tint PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of each color between faces") USUAL(0.0F, 0.1F);
    uint32_t repeated MEANING("1 where every face shows the whole picture");
    uint32_t seed SEED("Draw of those differences and of bad cells");
} Display_wall;

typedef struct SUBJECT(light) Display_screen {
    Display_face face;
    Display_wall wall;
    float rate PARAMETER(parameter_unit_hertz, 0.0F, 10000.0F, "Whole pictures shown each second, both fields of an interlaced one among them") USUAL(24.0F, 240.0F);
    float leak PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light that passes a mask or a dark cell");
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of the tile of openings");
    packed_float3 life PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "White light after which each color gives 1/e of what it did, 0 for one that never fades") LANES("red", "green", "blue")
        USUAL(1.0F, 50.0F);
    Display_layout layout;
} Display_screen;

// --- [BEAM]

typedef struct SUBJECT(light) Display_phosphor {
    packed_float3 decay PARAMETER(parameter_unit_second, 0.0F, 100.0F, "Time each color glows on until it falls to 1/e, 0 for light that ends with its drive") LANES("red", "green", "blue")
        USUAL(0.0F, 0.1F);
    Display_primaries primaries;
} Display_phosphor;

typedef struct SUBJECT(age) Display_magnet {
    packed_float2 center PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Middle of the magnetized part of the mask from the middle of the face") LANES("right", "down") USUAL(-0.3F, 0.3F);
    float radius PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance over which its pull falls to 1/e, 0 for a mask free of it");
    float shift PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Colors the beams land beside their own at its middle, 1 the next one of the mask");
} Display_magnet;

typedef struct SUBJECT(form) Display_beam {
    uint32_t lines MEANING("Lines the beam draws down the picture, 0 for a display of cells");
    uint32_t fields MEANING("Passes the beam takes over a picture, 2 where it is interlaced");
    packed_float2 overscan PARAMETER(parameter_unit_one, -1.0F, 10.0F, "Share of the face the beam sweeps past its edges, -1 collapsed to a line or a dot") LANES("across", "down") USUAL(-0.1F, 0.1F);
    packed_float2 spot PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Diameter of the beam at 5% of its peak, for the faintest and for white light") LANES("faintest", "white") USUAL(0.0001F, 0.003F);
    packed_float2 red PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Landing error of the red beam at the middle of the face") LANES("right", "down") USUAL(-0.002F, 0.002F);
    packed_float2 blue PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Landing error of the blue beam at the middle of the face") LANES("right", "down") USUAL(-0.002F, 0.002F);
    Display_magnet magnet;
    float misconvergence PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Growth of those errors out to the corners") USUAL(0.0F, 8.0F);
    float backscatter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light that returns from the faceplate to the phosphor") USUAL(0.0F, 0.2F);
    float haze PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light the face scatters in front of the mask") USUAL(0.0F, 0.1F);
    float swelling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Growth of the picture under a white screen, as the supply gives way to the beam") USUAL(0.0F, 0.06F);
    float loosening PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Growth of the spot with it") USUAL(0.0F, 0.8F);
    float supply_time PARAMETER(parameter_unit_second, 0.0F, 10.0F, "Time the supply takes to follow the beam, short enough to bend the sides beside a bright bar") USUAL(0.0005F, 0.1F);
} Display_beam;

// --- [CELLS]

typedef struct SUBJECT(light) Display_backlight {
    uint32_t columns MEANING("Zones across that dim apart, 0 for a light that never dims");
    uint32_t rows MEANING("Zones down that dim apart");
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of brightness over the face") USUAL(0.0F, 0.15F);
    float patch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Size of the patches it varies by");
    float edge_glow PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light that leaks in at the edges of a dark picture against white") USUAL(0.0F, 0.03F);
    float edge_width PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance over which that glow falls to 1/e");
} Display_backlight;

typedef struct SUBJECT(motion) Display_response {
    packed_float3 rise PARAMETER(parameter_unit_second, 0.0F, 10.0F, "Time each color takes to brighten by 1 - 1/e") LANES("red", "green", "blue") USUAL(0.0F, 0.15F);
    packed_float3 fall PARAMETER(parameter_unit_second, 0.0F, 10.0F, "Time each color takes to darken to 1/e") LANES("red", "green", "blue") USUAL(0.0F, 0.15F);
    float interval PARAMETER(parameter_unit_second, 0.0F, 10.0F, "Time since the state before");
    float overdrive PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Share of a change a cell is driven past its target by, which leaves a bright or dark edge behind a moving one") USUAL(0.0F, 1.0F);
    float residue PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the last picture that stays however long the new one stands, as in ink") USUAL(0.0F, 0.1F);
} Display_response;

typedef struct SUBJECT(light) Display_cells {
    float emission PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Light of its own a lit cell shows, 0 for a panel lit by the room");
    packed_float2 core PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its light a lit cell gives from a bright middle, a die behind its lens, and the size of that middle over the cell")
        LANES("light", "size");
    float levels PARAMETER(parameter_unit_one, 0.0F, 65536.0F, "Steps each cell shows, 0 without limit");
    float gamma PARAMETER(parameter_unit_one, 0.1F, 10.0F, "Exponent from an even step to light");
    float falloff PARAMETER(parameter_unit_one, 0.0F, 32.0F, "Exponent of the cosine a cell dims by off axis");
    float wash PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Contrast lost at a grazing view");
    uint32_t subfields MEANING("Pulses of doubling length a cell gives its light in, as plasma and mirrors do, 0 for steady light");
    uint32_t sequence MEANING("Rounds of red, green and blue in one picture, as through a color wheel, 0 where all three shine together");
    float dither PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a step cells are switched by from picture to picture to reach levels between");
    float stuck PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of cells stuck dark or lit") USUAL(0.0F, 0.0001F);
    uint32_t scan MEANING("Rows that share a driver and light in turn, 0 or 1 where every row holds its light");
    uint32_t reflective MEANING("1 where cells switch the room light that a reflector returns");
    packed_float3 reflector COLOR("Room light returned between cells, linear Rec.709");
    packed_float3 dye PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Share of it a dark cell lets through, or an unlit emissive cell returns") LANES("red", "green", "blue") USUAL(0.0F, 1.0F);
    float gap PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Glass between cells and reflector, across which cells cast shadows");
    float penumbra PARAMETER(parameter_unit_radian, 0.0F, 1.5F, "Radius of the light that casts them");
    float capsule PARAMETER(parameter_unit_meter, 0.0F, 1e-3F, "Diameter of ink capsules, whose outlines the cells take, 0 for sharp cells");
    float speckle PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of shade between capsules of a middle gray");
    Display_backlight backlight;
    Display_response response MEANING("How fast its cells follow");
} Display_cells;

// --- [PROJECTION]

typedef struct SUBJECT(form) Display_projection {
    float distance PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Distance from the lens to the wall, 0 for a face looked at itself");
    packed_float2 aim PARAMETER(parameter_unit_radian, -1.5F, 1.5F, "Turn of the projector away from square to the wall") LANES("upright axis", "level axis") USUAL(-0.6F, 0.6F);
    float falloff PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light lost at the corners of the picture") USUAL(0.0F, 0.4F);
    float softness PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Blur of the lens in widths of a cell") USUAL(0.0F, 4.0F);
    float fringe PARAMETER(parameter_unit_one, -0.1F, 0.1F, "Growth of the red picture and shrinkage of the blue one") USUAL(-0.004F, 0.004F);
    packed_float3 wall COLOR("Color of the wall, linear Rec.709");
    float gain PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Light the wall sends back against a matte white one");
} Display_projection;

// --- [MACHINES]

typedef struct imaging_display {
    Display_screen screen;
    Display_phosphor phosphor MEANING("Colors of its light and how long each lasts. Filters and diodes state the colors alone");
    Display_beam beam MEANING("Beam that draws the picture line by line, as in a tube");
    Display_cells cells MEANING("Cells that hold the picture in place of a beam, as in a panel, an LED wall, paper or a digital projector");
    Display_projection projection MEANING("Lens and wall of a projector, for a tube as well as for cells");
} imaging_display;

// --- [VIEWING]

typedef struct SUBJECT(form) Display_view {
    float distance PARAMETER(parameter_unit_meter, 1e-3F, 1e4F, "Distance from the eye to the face");
    float zoom PARAMETER(parameter_unit_one, 1e-3F, 1e4F, "Picture height as a share of the view height");
    packed_float2 center PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Point of the face in the middle of the view, from its center") LANES("right", "down") USUAL(-1.0F, 1.0F);
    packed_float2 tilt PARAMETER(parameter_unit_radian, -1.5707964F, 1.5707964F, "Turn of the display before the eye") LANES("upright axis", "level axis") USUAL(-1.0F, 1.0F);
    float photosite PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Width in pixels of the window each sample gathers light through, less than 1 letting fine cells beat and 2 a low-pass filter");
    float focus PARAMETER(parameter_unit_meter, 0.0F, 1e4F, "Distance of the plane in focus from the eye, 0 for the middle of the view");
    float aperture PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Diameter of the lens opening, 0 where everything is in focus") USUAL(0.0F, 0.05F);
    float ambient PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Light of the room on the face against picture white");
    packed_float3 lamp PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Direction of a lamp from the face") LANES("right", "up", "toward the viewer");
    float lamp_radius PARAMETER(parameter_unit_radian, 0.0F, 1.5707964F, "Radius of the lamp");
    float lamp_light PARAMETER(parameter_unit_one, 0.0F, 1e6F, "Light of the lamp against picture white");
    float exposure PARAMETER(parameter_unit_one, -20.0F, 20.0F, "Stops the view is exposed by, less than 0 for a close view of bright cells");
    float headroom PARAMETER(parameter_unit_one, 1.0F, 100.0F, "Brightest light the output shows against picture white");
    float spill PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light above that level spread between cells, 1 keeping brightness and 0 clipping it");
    float opening PARAMETER(parameter_unit_second, -10.0F, 10.0F, "Time the shutter opens after the top line lights");
    float shutter PARAMETER(parameter_unit_second, 0.0F, 1.0F, "Time the shutter stays open, 0 for an eye that sees no flicker");
    float readout PARAMETER(parameter_unit_second, 0.0F, 1.0F, "Delay of a rolling shutter from the top of the view to its bottom");
    uint32_t refresh MEANING("Pictures shown since the start, which dither over frames counts");
} Display_view;

static_assert(sizeof(Display_aperture) == 36U && alignof(Display_aperture) == 4U);
static_assert(sizeof(Display_layout) == 612U && alignof(Display_layout) == 4U);
static_assert(sizeof(Display_primaries) == 32U && alignof(Display_primaries) == 4U);
static_assert(sizeof(Display_glass) == 16U && alignof(Display_glass) == 4U);
static_assert(sizeof(Display_face) == 56U && alignof(Display_face) == 4U);
static_assert(sizeof(Display_wall) == 36U && alignof(Display_wall) == 4U);
static_assert(sizeof(Display_screen) == 728U && alignof(Display_screen) == 4U);
static_assert(sizeof(Display_view) == 88U && alignof(Display_view) == 4U);
static_assert(sizeof(Display_response) == 36U && alignof(Display_response) == 4U);
static_assert(sizeof(Display_phosphor) == 44U && alignof(Display_phosphor) == 4U);
static_assert(sizeof(Display_beam) == 80U && alignof(Display_beam) == 4U);
static_assert(sizeof(Display_backlight) == 24U && alignof(Display_backlight) == 4U);
static_assert(sizeof(Display_cells) == 152U && alignof(Display_cells) == 4U);
static_assert(sizeof(Display_projection) == 40U && alignof(Display_projection) == 4U);
static_assert(sizeof(imaging_display) == 1044U && alignof(imaging_display) == 4U);

// --- [VALUES] --------------------------------------------------------------------------

PRESET Display_view display_view_front = {.distance = 2.0F, .zoom = 1.0F, .photosite = 1.5F, .lamp = {-0.4F, 0.6F, 0.7F}, .lamp_radius = 0.1F, .headroom = 1.0F, .spill = 1.0F};

// --- [LAYOUTS]

PRESET Display_layout display_layout_aperture_grille = {.aspect = 1.0F, .triad = {1.0F / 3.0F, 0.0F}, .count = 1U, .apertures = {{.center = {1.0F / 6.0F, 0.5F}, .half_extent = {0.125F, 0.5F}}}};

PRESET Display_layout display_layout_slot_mask = {
    .aspect = 0.5F, .triad = {1.0F / 6.0F, 0.0F}, .staggered = 1U, .count = 1U, .apertures = {{.center = {1.0F / 12.0F, 0.25F}, .half_extent = {0.0645F, 0.215F}, .corner = 0.03F}}
};

PRESET Display_layout display_layout_dot_mask = {
    .aspect = 1.7320508F, .triad = {-0.5F, -1.7320508F / 6.0F}, .staggered = 1U, .count = 1U, .apertures = {{.center = {0.5F, 1.7320508F / 6.0F}, .half_extent = {0.24F, 0.24F}, .corner = 0.24F}}
};

PRESET Display_layout display_layout_stripe = {.aspect = 1.0F, .triad = {1.0F / 3.0F, 0.0F}, .count = 1U, .apertures = {{.center = {1.0F / 6.0F, 0.5F}, .half_extent = {0.135F, 0.44F}}}};

PRESET Display_layout display_layout_light_emitting_diodes = {
    .aspect = 1.0F, .triad = {0.0F, 0.13F}, .count = 1U, .apertures = {{.center = {0.5F, 0.37F}, .half_extent = {0.1F, 0.045F}, .corner = 0.012F}}
};

PRESET Display_layout display_layout_dots = {.aspect = 1.017F, .count = 1U, .apertures = {{.center = {0.5F, 0.5085F}, .half_extent = {0.455F, 0.455F}}}};

PRESET Display_layout display_layout_ribs = {
    .aspect = 1.0F, .triad = {1.0F / 3.0F, 0.0F}, .count = 1U, .apertures = {{.center = {1.0F / 6.0F, 0.5F}, .half_extent = {0.125F, 0.46F}, .corner = 0.02F}}
};

PRESET Display_layout display_layout_mirrors = {.aspect = 1.0F, .count = 1U, .apertures = {{.center = {0.5F, 0.5F}, .half_extent = {0.47F, 0.47F}}}};

PRESET Display_layout display_layout_paper = {.aspect = 1.0F, .count = 1U, .apertures = {{.center = {0.5F, 0.5F}, .half_extent = {0.5F, 0.5F}}}};

PRESET Display_layout display_layout_pentile_diamond = {
    .aspect = 1.0F,
    .staggered = 1U,
    .count = 4U,
    .apertures = {
        {.center = {0.15F, 0.15F}, .half_extent = {0.098F, 0.098F}, .light = {1.0F, 0.0F, 0.0F}, .corner = 0.02F, .angle = 0.7853982F},
        {.center = {0.65F, 0.15F}, .half_extent = {0.105F, 0.105F}, .light = {0.0F, 0.0F, 1.0F}, .corner = 0.02F, .angle = 0.7853982F},
        {.center = {0.4F, 0.4F}, .half_extent = {0.062F, 0.078F}, .light = {0.0F, 1.0F, 0.0F}, .corner = 0.062F},
        {.center = {0.9F, 0.4F}, .half_extent = {0.062F, 0.078F}, .light = {0.0F, 1.0F, 0.0F}, .corner = 0.062F}
    }
};

PRESET Display_layout display_layout_seven_segments = {
    .aspect = 1.4F,
    .slant = 0.17F,
    .indexed = 1U,
    .count = 8U,
    .apertures = {
        {.center = {0.5F, 0.22F}, .half_extent = {0.19F, 0.042F}, .corner = 0.019F},
        {.center = {0.735F, 0.46F}, .half_extent = {0.042F, 0.19F}, .corner = 0.019F},
        {.center = {0.735F, 0.94F}, .half_extent = {0.042F, 0.19F}, .corner = 0.019F},
        {.center = {0.5F, 1.18F}, .half_extent = {0.19F, 0.042F}, .corner = 0.019F},
        {.center = {0.265F, 0.94F}, .half_extent = {0.042F, 0.19F}, .corner = 0.019F},
        {.center = {0.265F, 0.46F}, .half_extent = {0.042F, 0.19F}, .corner = 0.019F},
        {.center = {0.5F, 0.7F}, .half_extent = {0.19F, 0.042F}, .corner = 0.019F},
        {.center = {0.9F, 1.19F}, .half_extent = {0.05F, 0.05F}, .corner = 0.05F}
    }
};

PRESET Display_layout display_layout_fourteen_segments = {
    .aspect = 1.4F,
    .slant = 0.12F,
    .indexed = 1U,
    .count = 15U,
    .apertures = {
        {.center = {0.5F, 0.2F}, .half_extent = {0.21F, 0.034F}, .corner = 0.01F},
        {.center = {0.755F, 0.45F}, .half_extent = {0.034F, 0.21F}, .corner = 0.01F},
        {.center = {0.755F, 0.95F}, .half_extent = {0.034F, 0.21F}, .corner = 0.01F},
        {.center = {0.5F, 1.2F}, .half_extent = {0.21F, 0.034F}, .corner = 0.01F},
        {.center = {0.245F, 0.95F}, .half_extent = {0.034F, 0.21F}, .corner = 0.01F},
        {.center = {0.245F, 0.45F}, .half_extent = {0.034F, 0.21F}, .corner = 0.01F},
        {.center = {0.385F, 0.7F}, .half_extent = {0.095F, 0.034F}, .corner = 0.01F},
        {.center = {0.615F, 0.7F}, .half_extent = {0.095F, 0.034F}, .corner = 0.01F},
        {.center = {0.5F, 0.45F}, .half_extent = {0.034F, 0.19F}, .corner = 0.01F},
        {.center = {0.5F, 0.95F}, .half_extent = {0.034F, 0.19F}, .corner = 0.01F},
        {.center = {0.375F, 0.45F}, .half_extent = {0.034F, 0.17F}, .corner = 0.01F, .angle = -0.359F},
        {.center = {0.625F, 0.45F}, .half_extent = {0.034F, 0.17F}, .corner = 0.01F, .angle = 0.359F},
        {.center = {0.375F, 0.95F}, .half_extent = {0.034F, 0.17F}, .corner = 0.01F, .angle = 0.359F},
        {.center = {0.625F, 0.95F}, .half_extent = {0.034F, 0.17F}, .corner = 0.01F, .angle = -0.359F},
        {.center = {0.92F, 1.2F}, .half_extent = {0.045F, 0.045F}, .corner = 0.045F}
    }
};

// --- [COLORS]

PRESET Display_primaries display_primaries_rec709 = {.red = {0.64F, 0.33F}, .green = {0.3F, 0.6F}, .blue = {0.15F, 0.06F}, .white = {0.3127F, 0.329F}};

PRESET Display_primaries display_primaries_p3 = {.red = {0.68F, 0.32F}, .green = {0.265F, 0.69F}, .blue = {0.15F, 0.06F}, .white = {0.3127F, 0.329F}};

PRESET Display_phosphor display_phosphor_smpte_c = {
    .decay = {4.3e-4F, 6e-5F, 3e-5F}, .primaries = {.red = {0.63F, 0.34F}, .green = {0.31F, 0.595F}, .blue = {0.155F, 0.07F}, .white = {0.3127F, 0.329F}}
};
PRESET Display_phosphor display_phosphor_ebu = {.decay = {4.3e-4F, 6e-5F, 3e-5F}, .primaries = {.red = {0.64F, 0.33F}, .green = {0.29F, 0.6F}, .blue = {0.15F, 0.06F}, .white = {0.3127F, 0.329F}}};
PRESET Display_phosphor display_phosphor_p22 = {.decay = {4.3e-4F, 6e-5F, 3e-5F}, .primaries = {.red = {0.625F, 0.34F}, .green = {0.28F, 0.605F}, .blue = {0.155F, 0.07F}, .white = {0.3127F, 0.329F}}};
PRESET Display_phosphor display_phosphor_p1 = {.decay = {0.0104F, 0.0104F, 0.0104F}, .primaries = {.white = {0.218F, 0.712F}}};
PRESET Display_phosphor display_phosphor_p3 = {.decay = {5.6e-3F, 5.6e-3F, 5.6e-3F}, .primaries = {.white = {0.523F, 0.469F}}};
PRESET Display_phosphor display_phosphor_p4 = {.decay = {8e-5F, 8e-5F, 8e-5F}, .primaries = {.white = {0.265F, 0.285F}}};
PRESET Display_phosphor display_phosphor_p39 = {.decay = {0.065F, 0.065F, 0.065F}, .primaries = {.white = {0.223F, 0.698F}}};

// --- [GLASS]

PRESET Display_glass display_glass_tinted = {.thickness = 0.012F, .index = 1.54F, .reflectance = 0.03F};
PRESET Display_glass display_glass_clear = {.thickness = 0.012F, .index = 1.54F, .reflectance = 0.07F};
PRESET Display_glass display_glass_etched = {.thickness = 0.009F, .index = 1.54F, .coating = 0.035F, .reflectance = 0.05F};
PRESET Display_glass display_glass_cover = {.index = 1.52F, .reflectance = 0.008F};
PRESET Display_glass display_glass_matte = {.index = 1.52F, .coating = 0.12F, .reflectance = 0.01F};

// --- [TUBES]

PRESET imaging_display display_tube_pvm_20m4u = {
    .screen =
        {.face = {.size = {0.386F, 0.2895F}, .curvature = {1.11F, 0.0F}, .corner = 0.004F, .bezel = 0.02F, .frame = {0.03F, 0.03F, 0.032F}, .gloss = 0.06F, .glass = display_glass_tinted},
            .rate = 29.97F,
            .pitch = 3.1e-4F,
            .layout = display_layout_aperture_grille},
    .phosphor = display_phosphor_smpte_c,
    .beam = {
        .lines = 480U,
        .fields = 2U,
        .spot = {4.5e-4F, 9.5e-4F},
        .red = {2e-5F, 0.0F},
        .blue = {-2e-5F, 0.0F},
        .misconvergence = 3.0F,
        .backscatter = 0.03F,
        .haze = 0.02F,
        .swelling = 0.004F,
        .loosening = 0.05F,
        .supply_time = 0.004F
    }
};

PRESET imaging_display display_tube_gdm_fw900 = {
    .screen =
        {.face = {.size = {0.4821F, 0.3082F}, .corner = 0.003F, .bezel = 0.015F, .frame = {0.12F, 0.12F, 0.13F}, .gloss = 0.05F, .glass = display_glass_tinted},
            .rate = 85.0F,
            .pitch = 2.5e-4F,
            .layout = display_layout_aperture_grille},
    .phosphor = display_phosphor_p22,
    .beam = {
        .lines = 1200U,
        .spot = {2.5e-4F, 3.8e-4F},
        .red = {1e-5F, 0.0F},
        .blue = {-1e-5F, 0.0F},
        .misconvergence = 4.0F,
        .backscatter = 0.02F,
        .haze = 0.012F,
        .swelling = 0.002F,
        .loosening = 0.03F,
        .supply_time = 0.004F
    }
};

PRESET imaging_display display_tube_1084s = {
    .screen =
        {.face = {.size = {0.27F, 0.2F}, .curvature = {1.33F, 1.33F}, .corner = 0.012F, .bezel = 0.02F, .frame = {0.55F, 0.52F, 0.45F}, .gloss = 0.05F, .glass = display_glass_etched},
            .rate = 59.94F,
            .pitch = 8.4e-4F,
            .layout = display_layout_slot_mask},
    .phosphor = display_phosphor_ebu,
    .beam = {
        .lines = 240U,
        .spot = {5e-4F, 1.1e-3F},
        .red = {5e-5F, 3e-5F},
        .blue = {-5e-5F, -2e-5F},
        .misconvergence = 4.0F,
        .backscatter = 0.05F,
        .haze = 0.04F,
        .swelling = 0.02F,
        .loosening = 0.25F,
        .supply_time = 0.006F
    }
};

PRESET imaging_display display_tube_ibm_5153 = {
    .screen =
        {.face = {.size = {0.245F, 0.18F}, .curvature = {1.67F, 1.67F}, .corner = 0.012F, .bezel = 0.025F, .frame = {0.5F, 0.47F, 0.4F}, .gloss = 0.05F, .glass = display_glass_etched},
            .rate = 59.92F,
            .pitch = 4.3e-4F,
            .layout = display_layout_dot_mask},
    .phosphor = display_phosphor_p22,
    .beam = {
        .lines = 200U,
        .spot = {4e-4F, 8e-4F},
        .red = {8e-5F, 5e-5F},
        .blue = {-7e-5F, -4e-5F},
        .misconvergence = 4.0F,
        .backscatter = 0.05F,
        .haze = 0.04F,
        .swelling = 0.02F,
        .loosening = 0.25F,
        .supply_time = 0.006F
    }
};

PRESET imaging_display display_tube_television_27_inch = {
    .screen =
        {.face = {.size = {0.549F, 0.411F}, .curvature = {0.91F, 0.91F}, .corner = 0.025F, .bezel = 0.03F, .frame = {0.012F, 0.012F, 0.013F}, .gloss = 0.08F, .glass = display_glass_clear},
            .rate = 29.97F,
            .pitch = 1.5e-3F,
            .layout = display_layout_slot_mask},
    .phosphor = display_phosphor_p22,
    .beam = {
        .lines = 480U,
        .fields = 2U,
        .spot = {7e-4F, 1.5e-3F},
        .red = {1e-4F, 1e-4F},
        .blue = {-8e-5F, -1e-4F},
        .misconvergence = 8.0F,
        .backscatter = 0.06F,
        .haze = 0.05F,
        .swelling = 0.035F,
        .loosening = 0.45F,
        .supply_time = 0.005F
    }
};

PRESET imaging_display display_tube_delta_gun = {
    .screen =
        {.face = {.size = {0.404F, 0.303F}, .curvature = {1.54F, 1.54F}, .corner = 0.045F, .bezel = 0.03F, .frame = {0.08F, 0.045F, 0.025F}, .gloss = 0.06F, .glass = display_glass_clear},
            .rate = 29.97F,
            .pitch = 6e-4F,
            .layout = display_layout_dot_mask},
    .phosphor = display_phosphor_p22,
    .beam = {
        .lines = 480U,
        .fields = 2U,
        .spot = {7e-4F, 1.8e-3F},
        .red = {2.5e-4F, 1.5e-4F},
        .blue = {-2e-4F, -1.2e-4F},
        .misconvergence = 4.0F,
        .backscatter = 0.09F,
        .haze = 0.06F,
        .swelling = 0.05F,
        .loosening = 0.6F,
        .supply_time = 0.008F
    }
};

PRESET imaging_display display_tube_macintosh = {
    .screen =
        {.face = {.size = {0.178F, 0.119F}, .curvature = {2.0F, 2.0F}, .corner = 0.006F, .bezel = 0.02F, .frame = {0.52F, 0.49F, 0.42F}, .gloss = 0.05F, .glass = display_glass_clear}, .rate = 60.15F},
    .phosphor = display_phosphor_p4,
    .beam = {.lines = 342U, .spot = {3e-4F, 4.5e-4F}, .backscatter = 0.05F, .haze = 0.03F, .swelling = 0.015F, .loosening = 0.2F, .supply_time = 0.004F}
};

PRESET imaging_display display_tube_ibm_5151 = {
    .screen =
        {.face = {.size = {0.224F, 0.15F}, .curvature = {1.67F, 1.67F}, .corner = 0.01F, .bezel = 0.025F, .frame = {0.5F, 0.47F, 0.4F}, .gloss = 0.05F, .glass = display_glass_etched}, .rate = 50.0F},
    .phosphor = display_phosphor_p39,
    .beam = {.lines = 350U, .spot = {3e-4F, 5e-4F}, .backscatter = 0.05F, .haze = 0.04F, .swelling = 0.02F, .loosening = 0.25F, .supply_time = 0.005F}
};

PRESET imaging_display display_tube_amber_terminal = {
    .screen =
        {.face = {.size = {0.224F, 0.15F}, .curvature = {1.67F, 1.67F}, .corner = 0.01F, .bezel = 0.025F, .frame = {0.3F, 0.28F, 0.24F}, .gloss = 0.05F, .glass = display_glass_etched}, .rate = 60.0F},
    .phosphor = display_phosphor_p3,
    .beam = {.lines = 240U, .spot = {3.5e-4F, 6e-4F}, .backscatter = 0.05F, .haze = 0.04F, .swelling = 0.025F, .loosening = 0.3F, .supply_time = 0.005F}
};

// --- [EMISSIVE]

PRESET imaging_display display_panel_desktop_lcd = {
    .screen =
        {.face = {.size = {0.5314F, 0.2989F}, .bezel = 0.012F, .frame = {0.02F, 0.02F, 0.02F}, .gloss = 0.04F, .glass = display_glass_matte},
            .rate = 60.0F,
            .leak = 0.001F,
            .pitch = 2.768e-4F,
            .layout = display_layout_stripe},
    .phosphor = {.primaries = display_primaries_rec709},
    .cells = {
        .emission = 1.0F,
        .levels = 256.0F,
        .gamma = 2.2F,
        .falloff = 1.5F,
        .wash = 0.25F,
        .backlight = {.unevenness = 0.04F, .patch = 0.12F, .edge_glow = 0.006F, .edge_width = 0.02F},
        .response = {.rise = {0.004F, 0.004F, 0.004F}, .fall = {0.006F, 0.006F, 0.006F}, .overdrive = 0.2F}
    }
};

PRESET imaging_display display_panel_iphone_4 = {
    .screen =
        {.face = {.size = {0.0499F, 0.0749F}, .bezel = 0.004F, .frame = {0.01F, 0.01F, 0.01F}, .gloss = 0.04F, .glass = display_glass_cover},
            .rate = 60.0F,
            .leak = 0.001F,
            .pitch = 7.79e-5F,
            .layout = display_layout_stripe},
    .phosphor = {.primaries = display_primaries_rec709},
    .cells = {.emission = 1.0F, .levels = 256.0F, .gamma = 2.2F, .falloff = 1.5F, .wash = 0.03F, .response = {.rise = {0.009F, 0.009F, 0.009F}, .fall = {0.011F, 0.011F, 0.011F}}}
};

PRESET imaging_display display_panel_pixel_2 = {
    .screen =
        {.face = {.size = {0.0622F, 0.1106F}, .bezel = 0.004F, .frame = {0.02F, 0.02F, 0.02F}, .gloss = 0.04F, .glass = display_glass_cover},
            .rate = 60.0F,
            .pitch = 1.152e-4F,
            .layout = display_layout_pentile_diamond},
    .phosphor = {.primaries = display_primaries_p3},
    .cells = {.emission = 1.0F, .levels = 256.0F, .gamma = 2.2F, .falloff = 0.6F}
};

PRESET imaging_display display_panel_light_wall = {
    .screen = {.face = {.size = {1.28F, 0.72F}, .glass = {.index = 1.52F, .reflectance = 0.015F}}, .rate = 3840.0F, .pitch = 4e-3F, .layout = display_layout_light_emitting_diodes},
    .phosphor = {.primaries = {.red = {0.7F, 0.299F}, .green = {0.172F, 0.746F}, .blue = {0.13F, 0.075F}, .white = {0.3127F, 0.329F}}},
    .cells = {.emission = 1.0F, .core = {0.5F, 0.5F}, .levels = 16384.0F, .gamma = 2.8F, .falloff = 1.2F, .scan = 16U, .reflector = {0.012F, 0.012F, 0.012F}, .dye = {4.0F, 4.0F, 4.0F}}
};

PRESET imaging_display display_panel_television_lcd = {
    .screen =
        {.face = {.size = {1.21F, 0.68F}, .bezel = 0.01F, .frame = {0.02F, 0.02F, 0.02F}, .gloss = 0.05F, .glass = display_glass_matte},
            .rate = 60.0F,
            .leak = 0.0004F,
            .pitch = 3.15e-4F,
            .layout = display_layout_stripe},
    .phosphor = {.primaries = display_primaries_p3},
    .cells = {
        .emission = 1.0F,
        .levels = 256.0F,
        .gamma = 2.2F,
        .falloff = 2.0F,
        .wash = 0.4F,
        .dither = 1.0F,
        .backlight = {.columns = 16U, .rows = 9U, .unevenness = 0.05F, .patch = 0.2F},
        .response = {.rise = {0.005F, 0.005F, 0.005F}, .fall = {0.008F, 0.008F, 0.008F}, .overdrive = 0.25F}
    }
};

PRESET imaging_display display_panel_plasma = {
    .screen =
        {.face = {.size = {0.922F, 0.519F}, .bezel = 0.035F, .frame = {0.015F, 0.015F, 0.015F}, .gloss = 0.08F, .glass = {.thickness = 0.003F, .index = 1.52F, .reflectance = 0.03F}},
            .rate = 60.0F,
            .leak = 0.0006F,
            .pitch = 9.0e-4F,
            .life = {7.0F, 6.0F, 3.5F},
            .layout = display_layout_ribs},
    .phosphor = {.primaries = display_primaries_rec709},
    .cells = {.emission = 1.0F, .levels = 256.0F, .gamma = 1.0F, .falloff = 0.4F, .subfields = 10U, .dither = 1.0F}
};

PRESET imaging_display display_panel_projector_mirrors = {
    .screen = {.face = {.size = {2.4F, 1.35F}}, .rate = 60.0F, .leak = 0.0012F, .pitch = 1.875e-3F, .layout = display_layout_mirrors},
    .phosphor = {.primaries = display_primaries_rec709},
    .cells = {.emission = 1.0F, .levels = 256.0F, .gamma = 2.2F, .sequence = 4U, .dither = 1.0F},
    .projection = {.distance = 3.2F, .falloff = 0.2F, .softness = 0.35F, .wall = {0.78F, 0.77F, 0.74F}, .gain = 1.0F}
};

PRESET imaging_display display_panel_projector_crystals = {
    .screen =
        {.face = {.size = {2.0F, 1.5F}},
            .rate = 60.0F,
            .leak = 0.003F,
            .pitch = 1.953e-3F,
            .layout = {.aspect = 1.0F, .count = 1U, .apertures = {{.center = {0.5F, 0.5F}, .half_extent = {0.42F, 0.42F}}}}},
    .phosphor = {.primaries = display_primaries_rec709},
    .cells = {.emission = 1.0F, .levels = 256.0F, .gamma = 2.2F},
    .projection = {.distance = 3.0F, .falloff = 0.3F, .softness = 0.5F, .fringe = 0.0012F, .wall = {0.78F, 0.77F, 0.74F}, .gain = 1.0F}
};

PRESET imaging_display display_panel_digits_red = {
    .screen =
        {.face = {.size = {0.0762F, 0.01778F}, .bezel = 0.004F, .frame = {0.02F, 0.02F, 0.02F}, .gloss = 0.04F, .glass = display_glass_cover},
            .rate = 60.0F,
            .pitch = 0.0127F,
            .layout = display_layout_seven_segments},
    .phosphor = {.primaries = {.white = {0.697F, 0.303F}}},
    .cells = {.emission = 1.0F, .falloff = 0.8F, .reflector = {0.01F, 0.008F, 0.008F}, .dye = {5.0F, 4.0F, 4.0F}}
};

PRESET imaging_display display_panel_fluorescent = {
    .screen =
        {.face = {.size = {0.08F, 0.007F}, .bezel = 0.004F, .frame = {0.02F, 0.02F, 0.02F}, .gloss = 0.04F, .glass = display_glass_cover},
            .rate = 60.0F,
            .pitch = 5e-3F,
            .layout = display_layout_fourteen_segments},
    .phosphor = {.primaries = {.white = {0.235F, 0.405F}}},
    .cells = {.emission = 1.0F, .falloff = 0.3F, .reflector = {0.01F, 0.01F, 0.01F}, .dye = {12.0F, 13.0F, 12.0F}}
};

// --- [REFLECTIVE]

PRESET imaging_display display_panel_game_boy = {
    .screen =
        {.face = {.size = {0.047F, 0.043F}, .bezel = 0.006F, .frame = {0.19F, 0.2F, 0.22F}, .gloss = 0.02F, .glass = {.index = 1.52F}},
            .rate = 59.73F,
            .leak = 0.1F,
            .pitch = 2.937e-4F,
            .layout = display_layout_dots},
    .cells = {
        .levels = 4.0F,
        .gamma = 1.0F,
        .wash = 0.35F,
        .reflective = 1U,
        .reflector = {0.42F, 0.45F, 0.1F},
        .dye = {0.05F, 0.11F, 0.07F},
        .gap = 7e-4F,
        .penumbra = 0.12F,
        .response = {.rise = {0.05F, 0.05F, 0.05F}, .fall = {0.09F, 0.09F, 0.09F}}
    }
};

PRESET imaging_display display_panel_calculator = {
    .screen =
        {.face = {.size = {0.0889F, 0.01778F}, .bezel = 0.004F, .frame = {0.02F, 0.02F, 0.02F}, .gloss = 0.04F, .glass = {.index = 1.52F}},
            .leak = 0.03F,
            .pitch = 0.0127F,
            .layout = display_layout_seven_segments},
    .cells = {.wash = 0.2F, .reflective = 1U, .reflector = {0.42F, 0.46F, 0.37F}, .dye = {0.03F, 0.035F, 0.03F}, .gap = 8e-4F, .penumbra = 0.1F}
};

PRESET imaging_display display_panel_carta = {
    .screen = {.face = {.size = {0.0908F, 0.1226F}, .bezel = 0.01F, .frame = {0.03F, 0.03F, 0.03F}, .gloss = 0.01F, .glass = {.index = 1.52F}}, .pitch = 8.47e-5F, .layout = display_layout_paper},
    .cells = {
        .levels = 16.0F,
        .gamma = 2.0F,
        .reflective = 1U,
        .reflector = {0.44F, 0.445F, 0.42F},
        .dye = {0.066F, 0.067F, 0.066F},
        .capsule = 4e-5F,
        .speckle = 0.08F,
        .response = {.rise = {0.12F, 0.12F, 0.12F}, .fall = {0.12F, 0.12F, 0.12F}, .residue = 0.03F}
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wold-style-cast"

static inline Display_view display_view_shown(Display_view view, const float rate, const double seconds) {
    const double pictures = (seconds + (double)view.opening) * (double)rate;
    const uint32_t whole = pictures < 1.0 ? 0U : pictures < 4294967295.0 ? (uint32_t)pictures : 0xFFFFFFFFU;
    view.opening = rate > 0.0F ? (float)((pictures - (double)whole) / (double)rate) : view.opening;
    view.refresh += whole;
    return view;
}

static inline imaging_display imaging_display_fitted(imaging_display display, const float width, const float height) {
    display.screen.face.size.x = display.screen.face.size.y * width / __builtin_fmaxf(height, 1e-30F);
    return display;
}

static inline Display_view imaging_display_view(const imaging_display display) {
    const packed_float3 reflector = display.cells.reflector;
    const float returned = __builtin_fmaxf(reflector.x, __builtin_fmaxf(reflector.y, reflector.z));
    Display_view view = display_view_front;
    view.ambient = display.cells.emission > 0.0F || returned <= 0.0F ? view.ambient : 1.0F / returned;
    return view;
}

#pragma clang diagnostic pop

#else

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"

namespace display {

// --- [WINDOWS]

struct Footprint {
    float2 center;
    float2 extent;
};

template <typename T>
static inline auto risen(const T at) -> T {
    const T held = metal::clamp(at, -1.0F, 1.0F);
    return held * (1.0F + held * held * (0.5F * metal::abs(held) - 1.0F));
}

template <typename T>
static inline auto crossed(const T offset, const T reach, const T width) -> T {
    return risen((offset + reach) / width) - risen((offset - reach) / width);
}

// --- [MASK]

struct Opening {
    Display_aperture aperture;
    uint order;
    float2 home;
    float4 passed;

    auto rounding() const -> float { return metal::min3(aperture.corner, aperture.half_extent[0], aperture.half_extent[1]); }

    auto area() const -> float { return 4.0F * aperture.half_extent[0] * aperture.half_extent[1] - (4.0F - M_PI_F) * rounding() * rounding(); }

    auto reach() const -> float2 { return aperture.angle != 0.0F ? float2(metal::length(float2(aperture.half_extent))) : float2(aperture.half_extent); }

    auto covered(const float2 offset, const float2 width) const -> float {
        const float2 half_extent = aperture.half_extent;
        const auto boxed = [&] {
            const float2 share = crossed(offset, half_extent, width);
            return share.x * share.y * area() / (4.0F * half_extent.x * half_extent.y);
        };
        const auto edged = [&] {
            const float2 local = offset * rotation(aperture.angle);
            return 0.5F - risen(rounded_box(half_extent, rounding())(local.x, local.y).distance / metal::max(width.x, width.y));
        };
        const bool shaped = rounding() > 0.0F || aperture.angle != 0.0F;
        const float coarse = shaped ? metal::smoothstep(0.5F, 2.0F, metal::max(width.x, width.y) / metal::min(half_extent.x, half_extent.y)) : 1.0F;
        return coarse < 1.0F ? metal::mix(edged(), boxed(), coarse) : boxed();
    }
};

struct No_tile {
    auto bound() const -> bool { return false; }

    auto operator()(const float2, const float2) const -> float4 { return float4(1.0F); }
};

struct Pictured_tile {
    metal::texture2d<float> picture;

    auto bound() const -> bool { return !metal::is_null_texture(picture); }

    auto operator()(const float2 place, const float2 extent) const -> float4 {
        constexpr metal::sampler repeating(metal::coord::normalized, metal::address::repeat, metal::filter::linear, metal::mip_filter::linear, metal::max_anisotropy(8));
        const float3 passed = picture.sample(repeating, place, metal::gradient2d(float2(extent.x, 0.0F), float2(0.0F, extent.y))).rgb;
        return float4(passed, metal::max3(passed.r, passed.g, passed.b));
    }
};

template <typename Screen, typename Tile>
struct Mask {
    Screen screen;
    Tile tile;

    auto extent() const -> float2 { return float2(1.0F, screen->layout.aspect); }

    template <typename State, typename Step>
    auto fold_openings(const State start, const Step step) const -> State {
        const auto layout = &screen->layout;
        const float2 triad = layout->triad;
        const bool split = metal::any(triad != 0.0F);
        const uint3 counts(split ? 3U : 1U, layout->staggered != 0U ? 2U : 1U, Steps<display_aperture_capacity>(layout->count).count);
        return fold(Steps<display_opening_limit>(counts.x * counts.y * counts.z), start, [&](const uint index, const State held) {
            const uint lane = index % counts.x;
            const uint row = index / counts.x % counts.y;
            const uint order = index / (counts.x * counts.y);
            const Display_aperture aperture = layout->apertures[order];
            const float3 light = aperture.light;
            const float3 passed = split ? float3(lane == 0U, lane == 1U, lane == 2U) : metal::any(light > 0.0F) ? light : float3(1.0F);
            const float2 home = float2(aperture.center) + float(lane) * triad + 0.5F * float(row) * extent();
            return step(held, Opening{aperture, order, home, float4(passed, 1.0F)});
        });
    }

    auto open() const -> float4 {
        const auto opened = [&](const float4 held, const Opening opening) { return held + opening.passed * (opening.area() / extent().y); };
        return tile.bound() ? tile(float2(0.5F), float2(1.0F)) : screen->layout.count > 0U ? fold_openings(float4(0.0F), opened) : float4(1.0F);
    }

    template <typename Light>
    [[gnu::always_inline]] auto operator()(const Footprint seen, const float2 core, const Light light) const -> float3 {
        const auto layout = &screen->layout;
        const float pitch = screen->pitch;
        const float2 size = extent();
        const auto pictured = [&] {
            const float2 cell = size * pitch / metal::max(float2(layout->cells), 1.0F);
            return light(tile(seen.center / (size * pitch), seen.extent / (size * pitch)), Footprint{(metal::floor(seen.center / cell) + 0.5F) * cell, metal::max(cell, seen.extent)});
        };
        const float2 texel = size / float2(float(layout->count), 1.0F);
        const float2 width = metal::min(seen.extent / pitch, size);
        const float lean = metal::tan(layout->slant);
        const float2 point = float2(seen.center.x + lean * seen.center.y, seen.center.y) / pitch;
        const auto opened = [&](const float3 openings, const Opening opening) {
            const float2 reach = opening.reach() + width;
            const float2 first = metal::ceil((point - opening.home - reach) / size);
            const uint2 counts = uint2(metal::clamp(metal::floor((point - opening.home + reach) / size) - first + 1.0F, 0.0F, 3.0F));
            return fold(Steps<9U>(counts.x * counts.y), openings, [&](const uint corner, const float3 held) {
                const float2 cell = first + float2(uint2(corner % counts.x, corner / counts.x));
                const float2 center = opening.home + cell * size;
                const float covered = opening.covered(point - center, width);
                const auto lit = [&] {
                    const Footprint driven = layout->indexed != 0U
                                                 ? Footprint{(cell * size + float2(float(opening.order) + 0.5F, 0.5F) * texel) * pitch, texel * pitch}
                                                 : Footprint{float2(center.x - lean * center.y, center.y) * pitch, metal::max(2.0F * pitch * float2(opening.aperture.half_extent), seen.extent)};
                    const auto middle = [&] { return opening.covered((point - center) / core.y, width / core.y) / (core.y * core.y); };
                    return (core.x > 0.0F ? metal::mix(covered, middle(), core.x) : covered) * light(opening.passed, driven);
                };
                return covered > 0.0F ? held + lit() : held;
            });
        };
        const bool even = (layout->count == 0U && !tile.bound()) || metal::all(seen.extent >= size * pitch);
        return even ? light(open(), Footprint{seen.center, metal::max(seen.extent, size * pitch)}) : tile.bound() ? pictured() : fold_openings(float3(0.0F), opened);
    }
};

template <typename Screen, typename Tile>
Mask(Screen, Tile) -> Mask<Screen, Tile>;

// --- [COLORS]

static inline auto monochrome(const Display_primaries primaries) -> bool { return primaries.red[1] <= 0.0F; }

static inline auto colored(const Display_primaries primaries, const float3 drive) -> float3 {
    const auto mixed = [&] { return primary_matrix(primaries.red, primaries.green, primaries.blue, primaries.white) * drive; };
    const float3 light = monochrome(primaries) ? tristimulus(primaries.white) * luminance(drive) : mixed();
    const float3 shown = metal::max(transform(rec709_gamut.from_xyz) * light, 0.0F);
    return shown * safe_div(light.y, luminance(shown));
}

static inline auto unworn(const packed_float3 life, const float3 dose) -> float3 {
    const float3 years = life;
    return metal::select(float3(1.0F), metal::exp(-dose / metal::max(years, FLT_MIN)), years > 0.0F);
}

// --- [GEOMETRY]

struct Sight {
    float2 point;
    float2 step;
    float3 toward;
    float3 normal;
    float down;
    float blur;

    auto footprint(const Display_face face, const Display_view view) const -> Footprint {
        const float2 sharp = step * view.photosite;
        return {point + 0.5F * float2(face.size), metal::sqrt(sharp * sharp + blur * blur)};
    }

    auto upright() const -> float { return metal::saturate(metal::dot(toward, normal)); }
};

struct Wall_face {
    float2 first;
    float2 span;
    float2 center;
    float3 light;
    uint2 index;

    auto place(const float2 point) const -> float2 { return (first + point) / span; }
};

[[gnu::always_inline]] static inline auto sighted(const Display_face face, const float tall, const Display_view view, const float2 center, const float2 pixel, const float2 output) -> Sight {
    const float2 turn = bearing(view.tilt[0]);
    const float2 nod = bearing(view.tilt[1]);
    const float3 forward(nod.x * turn.y, -nod.y, nod.x * turn.x);
    const float3 right(turn.x, 0.0F, -turn.y);
    const float3 below = metal::cross(forward, right);
    const float scale = tall / (view.zoom * output.y * view.distance);
    const float2 image = (pixel - 0.5F * output) * scale;
    const float3 eye = forward * view.distance + float3(center, 0.0F);
    const float3 ray = right * image.x + below * image.y - forward;
    const auto traced = [&](const int axis) { return Dual<2>(ray[axis], scale * float2(right[axis], below[axis])); };
    const float2 bend = face.curvature;
    const Dual<2> a = 0.5F * bend.x * traced(0) * traced(0) + 0.5F * bend.y * traced(1) * traced(1);
    const Dual<2> b = traced(2) + eye.x * bend.x * traced(0) + eye.y * bend.y * traced(1);
    const float c = eye.z + 0.5F * metal::dot(eye.xy * eye.xy, bend);
    const Dual<2> root = b * b - 4.0F * c * a;
    const Dual<2> reach = 2.0F * c / (sqrt(max(root, 0.0F)) - b);
    const auto met = [&](const int axis) { return eye[axis] + reach * traced(axis); };
    const auto unrolled = [](const Dual<2> along, const float curvature) { return along + curvature * curvature / 6.0F * along * along * along; };
    const Dual<2> across = unrolled(met(0), bend.x);
    const Dual<2> down = unrolled(met(1), bend.y);
    const float3 normal = metal::normalize(float3(bend.x * met(0).value, bend.y * met(1).value, 1.0F));
    const float2 point = root.value > 0.0F ? float2(across.value, down.value) : float2(INFINITY);
    const float blur = view.aperture * metal::abs(reach.value / (view.focus > 0.0F ? view.focus : view.distance) - 1.0F);
    return {point, float2(metal::length(across.slope), metal::length(down.slope)), -metal::normalize(ray), normal, pixel.y / output.y, blur};
}

static inline auto halo_radius(const Display_glass glass) -> float { return 2.0F * glass.thickness / metal::sqrt(glass.index * glass.index - 1.0F); }

// --- [WALLS]

static inline auto faces(const Display_wall wall) -> uint2 { return metal::max(uint2(wall.columns, wall.rows), 1U); }

static inline auto pictures(const Display_wall wall) -> uint2 { return wall.repeated != 0U ? uint2(1U) : faces(wall); }

static inline auto wall_index(const Display_face face, const Display_wall wall, const float2 point) -> uint2 {
    const float2 count = float2(faces(wall));
    return uint2(metal::clamp(metal::floor(point / (float2(face.size) + float2(wall.gap)) + 0.5F * count), 0.0F, count - 1.0F));
}

[[gnu::always_inline]] static inline auto wall_face(const Display_face face, const Display_wall wall, const uint2 at) -> Wall_face {
    const float2 count = float2(faces(wall));
    const float2 size = face.size;
    const float2 pitch = size + float2(wall.gap);
    const float2 index = float2(at);
    const float2 behind = wall.continued * float2(wall.gap);
    const float4 draws = normal_draws(int2(at), branch(wall.seed, 0U));
    const float3 light = metal::exp2(wall.level * draws.x) * metal::max(1.0F + wall.tint * draws.yzw, 0.0F);
    const bool whole = wall.repeated != 0U;
    return {whole ? float2(0.0F) : index * (size + behind), whole ? size : count * (size + behind) - behind, (index + 0.5F - 0.5F * count) * pitch, light, at};
}

// --- [EMISSION]

static inline auto brightest(const Display_view view) -> float { return view.headroom * metal::exp2(-view.exposure); }

static inline auto shutter(const Display_view view, const float rate, const float down) -> float2 { return rate * float2(view.opening + view.readout * down, view.shutter); }

static inline auto emitted(const float3 energy, const float3 prior, const float3 decay, const float duty, const float3 phase, const float2 window, const float peak) -> float3 {
    const float3 fall = metal::max(decay, FLT_EPSILON);
    const auto given = [&](const float3 light, const float3 time, const bool begun) {
        const float3 held = metal::clamp(light / peak - fall, duty, 1.0F);
        const float3 since = time - held;
        const float3 ended = metal::floor(since) + 1.0F;
        const float3 started = begun ? -expm1(-ended / fall) : float3(1.0F);
        const float3 stored = metal::exp(-metal::fract(since) / fall) * started / -expm1(-1.0F / fall);
        return light / (held + fall) * (held * metal::floor(time) + metal::min(metal::fract(time), held) + fall * (ended - stored));
    };
    const auto until = [&](const float3 time) {
        const float3 begun = metal::max(time, 0.0F);
        return given(prior, time, false) - given(prior, begun, true) + given(energy, begun, true);
    };
    const float3 start = window.x - phase;
    return window.y > 0.0F ? (until(start + window.y) - until(start)) / window.y : energy;
}

static inline auto kept(const float3 even, const float3 cells, const float3 open, const Display_view view) -> float3 {
    const float spare = brightest(view) / metal::max(metal::max3(even.r, even.g, even.b), FLT_MIN) - 1.0F;
    const float needed = 1.0F / metal::min3(open.r, open.g, open.b) - 1.0F;
    return metal::mix(even, cells, metal::mix(1.0F, metal::saturate(spare / metal::max(needed, FLT_EPSILON)), view.spill));
}

// --- [HOUSING]

static inline auto lamp(const Display_view view) -> float3 { return metal::normalize(float3(view.lamp) * float3(1.0F, -1.0F, 1.0F)); }

static inline auto mirrored(const Display_glass glass, const Display_view view, const Sight sight) -> float {
    const float away = metal::precise::acos(metal::clamp(metal::dot(metal::reflect(-sight.toward, sight.normal), lamp(view)), -1.0F, 1.0F));
    const float spread = metal::max(glass.coating, FLT_EPSILON);
    const float past = metal::max(away - view.lamp_radius, 0.0F) / spread;
    const float lamp_area = view.lamp_radius * view.lamp_radius;
    const float shining = view.lamp_light * metal::exp(-past * past) * lamp_area / (lamp_area + spread * spread);
    return dielectric_fresnel(sight.upright(), glass.index) * (view.ambient + shining);
}

// --- [BEAM]

struct Beam {
    float3 energy;
    float3 radius;
};

template <uint Most, typename State, typename Step>
static inline auto fold_reached(const float2 reached, const float count, const State start, const Step step) -> State {
    const float2 ends = metal::clamp(float2(metal::floor(reached.x), metal::ceil(reached.y)), 0.0F, count);
    const float stride = metal::max(metal::ceil((ends.y - ends.x) / float(Most)), 1.0F);
    const auto stepped = [&](const uint index, const State held) { return step(held, ends.x + (float(index) + 0.5F) * stride, stride); };
    return fold(Steps<Most>(metal::ceil((ends.y - ends.x) / stride)), start, stepped);
}

template <typename Display>
struct Raster {
    Display display;
    float2 load;

    auto swept() const -> float2 { return metal::max(1.0F + float2(display->beam.overscan) + display->beam.swelling * load, 1.0F / float(display->beam.lines)) * float2(display->screen.face.size); }

    auto gathered() const -> float {
        const float2 gain = float2(display->screen.face.size) / swept();
        return gain.x * gain.y;
    }

    auto spot(const float3 light) const -> float3 {
        constexpr float edge = 0.865F;
        return (1.0F + display->beam.loosening * load.x) * 0.5F / edge * metal::mix(float3(display->beam.spot[0]), float3(display->beam.spot[1]), metal::sqrt(metal::max(light, 0.0F)));
    }

    auto landing(const float2 point, const uint axis) const -> float3 {
        const float2 across = 2.0F * point / float2(display->screen.face.size);
        return float3(display->beam.red[axis], 0.0F, display->beam.blue[axis]) * metal::fma(display->beam.misconvergence, 0.5F * metal::length_squared(across), 1.0F);
    }

    auto reach(const float3 error) const -> float {
        const float3 stray = metal::abs(error) + metal::max(spot(float3(0.0F)), spot(float3(1.0F)));
        return metal::max3(stray.x, stray.y, stray.z);
    }

    auto strayed(const float3 light, const float2 point) const -> float3 {
        const Display_magnet magnet = display->beam.magnet;
        const float2 away = (point - float2(magnet.center)) / metal::max(magnet.radius, FLT_EPSILON);
        const float share = magnet.shift * metal::exp(-metal::length_squared(away));
        return metal::mix(light, share < 0.0F ? light.gbr : light.brg, metal::min(metal::abs(share), 1.0F));
    }

    template <typename Read, typename Older, typename Masked>
    [[gnu::always_inline]] auto light(const Display_view view, const Sight sight, const Read landed_at, const Older older, const float3 glow, const Masked mask) const -> float3 {
        const auto screen = &display->screen;
        const float2 size = screen->face.size;
        const Footprint seen = sight.footprint(screen->face, view);
        const float height = metal::max(seen.extent.y, FLT_EPSILON * size.y);
        const float lines = float(display->beam.lines);
        const float fields = float(metal::max(display->beam.fields, 1U));
        const float pitch = swept().y / lines;
        const float limit = brightest(view);
        const float place = seen.center.y - 0.5F * (size.y - swept().y);
        const float3 error = landing(sight.point, 1U);
        const float around = metal::max(reach(error), pitch / limit) + height;
        const float3 drawn = fold_reached<64U>((place + float2(-around, around)) / pitch, lines, float3(0.0F), [&](const float3 held, const float line, const float count) {
            const Footprint at{float2(seen.center.x / size.x, line / lines), float2(seen.extent.x / size.x, 0.0F)};
            const float phase = (metal::fmod(metal::floor(line), fields) + at.center.y) / fields;
            const Beam landed = landed_at(at);
            const float3 decay = screen->rate * float3(display->phosphor.decay);
            const float3 light = emitted(gathered() * landed.energy, gathered() * older(at, landed), decay, 0.0F, float3(phase), shutter(view, screen->rate, sight.down), limit);
            const float3 radius = metal::max(landed.radius, light * pitch / limit);
            const float3 width = metal::sqrt(radius * radius + height * height);
            const float3 away = metal::min(metal::abs(place - error - line * pitch) / width, 1.0F);
            return held + light * (count * pitch) * (1.0F + away * away * (2.0F * away - 3.0F)) / width;
        });
        const float3 struck = strayed(metal::mix(drawn, glow, display->beam.backscatter), sight.point);
        const float3 open = metal::max(mask.open().rgb, FLT_EPSILON);
        const float3 holes = mask(seen, float2(0.0F), [](const float4 passed, const Footprint) { return passed.rgb; }) / open;
        return colored(display->phosphor.primaries, metal::mix(kept(struck, struck * metal::mix(holes, 1.0F, screen->leak), open, view), glow, display->beam.haze));
    }
};

template <typename Display>
Raster(Display, float2) -> Raster<Display>;

// --- [CELLS]

static inline auto quantized(const float3 light, const float levels, const float gamma, const float shift = 0.0F) -> float3 {
    const float steps = levels - 1.0F;
    return levels > 1.0F ? metal::powr(metal::clamp(metal::rint(metal::powr(metal::saturate(light), 1.0F / gamma) * steps + shift), 0.0F, steps) / steps, gamma) : light;
}

static inline auto pulsed(const float3 now, const float3 prior, const float3 decay, const uint subfields, const float2 window) -> float3 {
    constexpr float lit_share = 0.6F;
    const Steps<display_subfield_limit> pulses(subfields);
    const float whole = float((1U << pulses.count) - 1U);
    const uint3 lit = uint3(metal::rint(metal::saturate(now) * whole));
    const uint3 before = uint3(metal::rint(metal::saturate(prior) * whole));
    return fold(pulses, float3(0.0F), [&](const uint index, const float3 held) {
        const float share = float(1U << index) / whole;
        const float start = (1.0F - lit_share) * float(index + 1U) / float(pulses.count) + lit_share * (share - 1.0F / whole);
        const auto given = [&](const uint3 level) { return share * float3((level >> index) & 1U); };
        return held + emitted(given(lit), given(before), decay, lit_share * share, float3(start), window, INFINITY);
    });
}

template <typename Display, typename Masked, typename Read, typename Zones>
[[gnu::always_inline]] static inline auto cell_light(const Display display, const Display_view view, const Sight sight, const Wall_face face, const Masked mask, const Read read, const Zones zones)
    -> float3 {
    const auto screen = &display->screen;
    const auto cells = &display->cells;
    const bool indexed = screen->layout.indexed != 0U;
    const float2 size = screen->face.size;
    const float2 tile = float2(1.0F, screen->layout.aspect) * screen->pitch;
    const Footprint seen = sight.footprint(screen->face, view);
    const float upright = sight.upright();
    const float washed = cells->wash * (1.0F - upright * upright);
    const Display_backlight backlight = cells->backlight;
    const float zone = cells->emission > 0.0F ? zones(face.place(seen.center)) : 1.0F;
    const auto working = [&](const float3 drive, const Footprint cell) {
        const float4 draws = unit_draws(int4(int2(metal::floor(cell.center / tile)), int2(face.index)), branch(screen->wall.seed, 1U));
        const float2 share = metal::min(tile / cell.extent, 1.0F);
        return metal::mix(drive, float3(draws.w > 0.5F), share.x * share.y * float3(draws.xyz < cells->stuck));
    };
    const auto registered = [&](const Footprint cell, const bool older) {
        const float fringe = display->projection.fringe;
        const auto grown = [&](const float growth) { return read(face, Footprint{(cell.center - 0.5F * size) / (1.0F + growth) + 0.5F * size, cell.extent}, older); };
        const float3 light = read(face, cell, older);
        return fringe != 0.0F ? float3(grown(fringe).r, light.g, grown(-fringe).b) : light;
    };
    const auto state = [&](const Footprint cell, const bool older) {
        const float3 given = registered(cell, older);
        const float3 light = zone < 1.0F ? metal::min(given, zone) : given;
        const float3 drive = monochrome(display->phosphor.primaries) ? float3(luminance(light)) : light;
        const uint2 cycle = uint2(view.refresh, view.refresh >> 1U) & 1U;
        const float shift = cells->dither > 0.0F ? cells->dither * (bayer_threshold(uint2(int2(metal::floor(cell.center / tile))) + cycle, 1U) - 0.5F) : 0.0F;
        const float3 level = quantized(drive, cells->levels, cells->gamma, shift);
        return metal::mix(cells->stuck > 0.0F ? working(level, cell) : level, float3(0.5F), washed);
    };
    const auto glowing = [&] {
        const float2 window = shutter(view, screen->rate, sight.down);
        const float3 decay = screen->rate * float3(display->phosphor.decay);
        const float rows = float(metal::max(cells->scan, 1U));
        const float rounds = float(metal::max(cells->sequence, 1U));
        const float3 turn = cells->sequence > 0U ? float3(0.0F, 1.0F, 2.0F) / 3.0F : float3(0.0F);
        const auto lit = [&](const float4 passed, const Footprint cell) {
            const float3 now = state(cell, false);
            const float3 before = window.y > 0.0F ? state(cell, true) : now;
            const float phase = metal::fract(metal::floor(safe_div(cell.center.y, tile.y)) / rows);
            const auto pulses = [&] { return pulsed(now, before, decay, cells->subfields, window); };
            const auto steady = [&] { return emitted(now, before, rounds * decay, cells->sequence > 0U ? 1.0F / 3.0F : 1.0F / rows, turn + phase, window * rounds, INFINITY); };
            return passed.rgb * (cells->subfields > 0U && window.y > 0.0F ? pulses() : steady());
        };
        const float3 resolved = mask(seen, float2(cells->core), lit);
        const auto spread = [&] {
            const float3 open = metal::max(mask.open().rgb, FLT_EPSILON);
            return kept(lit(float4(1.0F), Footprint{seen.center, metal::max(seen.extent, tile)}), resolved / open, open, view);
        };
        const float2 inset = metal::min(seen.center, size - seen.center);
        const float edge = backlight.edge_width > 0.0F ? backlight.edge_glow * metal::exp(-metal::max(metal::min(inset.x, inset.y), 0.0F) / backlight.edge_width) : 0.0F;
        const auto uneven = [&] { return 1.0F + backlight.unevenness * gradient_noise(seen.center / backlight.patch + 17.0F * float2(face.index), branch(screen->wall.seed, 2U)); };
        const float even = backlight.unevenness > 0.0F && backlight.patch > 0.0F ? metal::max(uneven(), 0.0F) : 1.0F;
        const float3 light = metal::mix(indexed ? resolved : spread(), zone, screen->leak) + edge;
        return cells->emission * even * metal::powr(upright, cells->falloff) * colored(display->phosphor.primaries, light);
    };
    const auto returned = [&] {
        const auto shade = [&](const float4 passed, const float3 held) { return passed.w - (cells->reflective != 0U ? passed.rgb * metal::mix(held, 1.0F, screen->leak) : float3(0.0F)); };
        const auto dimmed = [&](const float3 covered) { return 1.0F - covered * (1.0F - float3(cells->dye)); };
        const auto celled = [&](const Footprint at) { return mask(at, float2(0.0F), [&](const float4 passed, const Footprint cell) { return shade(passed, state(cell, false)); }); };
        const auto inked = [&] {
            const auto capsule = Cells<>{{}, 1.0F, 0.0F}(placed(seen.center / cells->capsule));
            const float2 middle = seen.center + cells->capsule * capsule.first.from;
            const float3 tone = shade(float4(1.0F), state(Footprint{(metal::floor(middle / tile) + 0.5F) * tile, tile}, false));
            return metal::saturate(tone + 4.0F * tone * (1.0F - tone) * cells->speckle * normal_quantile(capsule.draws(0U).x));
        };
        const auto shadowed = [&] {
            const float3 toward = lamp(view);
            const float blur = 2.0F * cells->gap * metal::tan(cells->penumbra);
            return dimmed(celled({seen.center - cells->gap * toward.xy / metal::max(toward.z, FLT_EPSILON), metal::sqrt(seen.extent * seen.extent + blur * blur)}));
        };
        const float grained = cells->capsule > 0.0F ? 1.0F - metal::smoothstep(0.5F, 1.5F, metal::max(seen.extent.x, seen.extent.y) / cells->capsule) : 0.0F;
        const float3 covered = metal::mix(grained < 1.0F ? celled(seen) : float3(0.0F), grained > 0.0F ? inked() : float3(0.0F), grained);
        return view.ambient * float3(cells->reflector) * dimmed(covered) * (cells->gap > 0.0F ? shadowed() : float3(1.0F));
    };
    return (cells->emission > 0.0F ? glowing() : float3(0.0F)) + (metal::any(float3(cells->reflector) > 0.0F) ? returned() : float3(0.0F));
}

// --- [PROJECTION]

struct Beamed {
    Sight sight;
    float light;
};

[[gnu::always_inline]] static inline auto projected(const Display_projection projection, const Display_face face, const float pitch, const Sight seen) -> Beamed {
    const float2 turn = bearing(projection.aim[0]);
    const float2 nod = bearing(projection.aim[1]);
    const float3 forward(nod.x * turn.y, -nod.y, nod.x * turn.x);
    const float3 right(turn.x, 0.0F, -turn.y);
    const float3 below = metal::cross(forward, right);
    const float3 ray = float3(seen.point, 0.0F) - projection.distance * forward;
    const float depth = -metal::dot(ray, forward);
    const float far = metal::length(ray);
    const float scale = projection.distance / metal::max(depth, FLT_EPSILON);
    const float2 point = scale * float2(metal::dot(ray, right), metal::dot(ray, below));
    const float2 reach = 2.0F * point / float2(face.size);
    const float outside = metal::max(metal::abs(reach.x), metal::abs(reach.y));
    const float arriving = scale * scale * far * metal::max(-ray.z / far, 0.0F) / metal::max(depth, FLT_EPSILON) * (1.0F - 0.5F * projection.falloff * metal::min(metal::length_squared(reach), 2.0F));
    const float blur = metal::length(float2(scale * seen.blur, projection.softness * pitch));
    return {Sight{point, scale * seen.step, seen.toward, seen.normal, seen.down, blur}, depth > 0.0F && outside < 1.0F ? arriving : 0.0F};
}

// --- [VIEWS]

template <typename Display, typename Light, typename Glow, typename Surface>
[[gnu::always_inline]] static inline auto seen(const Display display, const Display_view view, const float2 pixel, const float2 output, const Light light, const Glow glow, const Surface surface)
    -> float4 {
    const Display_face face = display->screen.face;
    const Display_wall wall = display->screen.wall;
    const Display_projection projection = display->projection;
    const float2 center = view.center;
    const Display_face flat = with<&Display_face::curvature>(face, packed_float2(0.0F));
    const auto direct = [&] {
        const float2 count = float2(faces(wall));
        const float tall = count.y * (face.size[1] + wall.gap[1]) - wall.gap[1];
        const Wall_face shown = wall_face(face, wall, metal::any(count > 1.0F) ? wall_index(face, wall, sighted(flat, tall, view, center, pixel, output).point) : uint2(0U));
        const Sight sight = sighted(face, tall, view, center - shown.center, pixel, output);
        const Dual<2> outside = rounded_box(0.5F * float2(face.size), face.corner)(Dual<2>::variable(sight.point.x, 0), Dual<2>::variable(sight.point.y, 1)).distance;
        const float edge = metal::max(sight.step.x, sight.step.y) + sight.blur;
        const bool met = metal::all(metal::isfinite(sight.point));
        const float inside = met ? metal::saturate(0.5F - outside.value / edge) : 0.0F;
        const auto framed = [&] {
            const float fading = metal::saturate(1.0F - outside.value / face.bezel);
            const float3 reflected = display->screen.layout.indexed != 0U ? float3(0.0F) : fading * fading * glow(sight.point - 2.0F * outside.value * outside.slope, shown);
            return metal::saturate(0.5F - (outside.value - face.bezel) / edge) * float4(float3(face.frame) * view.ambient + (face.gloss + float3(face.frame)) * reflected, 1.0F);
        };
        const auto lit = [&] { return float4(shown.light, 1.0F) * light(sight, shown) + float4(float3(view.ambient * face.glass.reflectance + mirrored(face.glass, view, sight)), 0.0F); };
        return metal::mix(met && inside < 1.0F && face.bezel > 0.0F ? framed() : float4(0.0F), inside > 0.0F ? lit() : float4(0.0F), inside);
    };
    const auto cast = [&] {
        const Sight sight = sighted(flat, face.size[1], view, center, pixel, output);
        const Beamed beamed = projected(projection, face, display->screen.pitch, sight);
        const float3 arriving = beamed.light > 0.0F ? beamed.light * light(beamed.sight, wall_face(face, wall, uint2(0U))).rgb : float3(0.0F);
        const float3 returned = float3(projection.wall) * surface(pixel / output) * (view.ambient + projection.gain * arriving);
        return metal::all(metal::isfinite(sight.point)) ? float4(returned, 1.0F) : float4(0.0F);
    };
    const float4 color = projection.distance > 0.0F ? cast() : direct();
    return float4(metal::exp2(view.exposure) * color.rgb, color.a);
}

}

#endif
