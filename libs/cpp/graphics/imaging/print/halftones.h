#pragma once

#include "graphics/imaging/analysis/stripes.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/random/sequences.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) Print_limit { print_limit_reach = 4U, print_limit_footprint = 16U } Print_limit;

typedef enum __attribute__((enum_extensibility(closed))) Diffusion_tile {
    diffusion_tile_rows = 32U,
    diffusion_tile_apron = 16U,
    diffusion_tile_height = diffusion_tile_rows - diffusion_tile_apron,
    diffusion_tile_width = 64U,
    diffusion_tile_span = diffusion_tile_width + 2U * diffusion_tile_apron
} Diffusion_tile;

typedef enum __attribute__((enum_extensibility(closed))) Screen_tile { screen_tile_side = 256U, screen_tile_fields = 8U } Screen_tile;

enum { screen_constant_upright = 1 };

#ifdef __METAL_VERSION__
constexpr constant float meters_per_inch = 0.0254F;
constexpr constant float depth_of_solid = 16.0F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [MARKS]

typedef enum __attribute__((enum_extensibility(closed))) Mark_outline : uint32_t { mark_outline_ellipse, mark_outline_box, mark_outline_star, mark_outline_cross, mark_outline_heart } Mark_outline;

typedef struct SUBJECT(pattern) Screen_mark {
    Mark_outline outline MEANING("Shape every mark of the screen has, unless a picture gives it");
    packed_float2 size PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Width and height of a full mark in pitches") USUAL(0.2F, 4.0F);
    packed_float2 growth PARAMETER(parameter_unit_one, 0.0F, 4.0F, "How width and height follow the tone, 0 for a fixed measure and 1 for even growth") USUAL(0.0F, 1.0F);
    float turn PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Turn of a mark from the rows");
    float sides PARAMETER(parameter_unit_one, 3.0F, 24.0F, "Points of a star, whose inset 0 gives a triangle, diamond or polygon");
    float inset PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Depth of the notches of a star or cross as a share of its size");
    float roundness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Round part of the corners, 1 turning a long box into a dash with round ends");
    float ring PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Size of an outline that thickens with the tone, 0 for a mark that grows");
    float joining PARAMETER(parameter_unit_one, 0.0F, 1.0F, "0 lets marks overlap where they meet, 1 closes the paper between them as the same mark, light and dark alike");
    float crossing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the tones a second set across the first prints in, 0 for one set");
} Screen_mark;

typedef struct SUBJECT(pattern) Screen_lattice {
    uint32_t columns PARAMETER(parameter_unit_one, 1.0F, 256.0F, "Marks along a side of the threshold tile, after which the screen repeats. For grain the tile's side over the distance between grains")
        USUAL(4.0F, 32.0F);
    float aspect PARAMETER(parameter_unit_one, 0.1F, 10.0F, "Distance between rows in pitches, 0.866 with half a pitch of stagger for a hexagonal screen");
    float stagger PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Shift of each row along the last, in pitches");
} Screen_lattice;

typedef struct SUBJECT(pattern) Screen_sequence {
    float dispersion PARAMETER(parameter_unit_one, 0.0F, 1.0F, "0 grows all marks together, 1 prints full marks that multiply. Between them both happen");
    float disorder PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Order in which marks start, 0 for the even order of a dither matrix and 1 for chance");
    float jitter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Farthest shift of a mark from its place, in pitches");
    uint32_t seed SEED("Order marks start in and the way each strays");
} Screen_sequence;

typedef struct SUBJECT(variation) Screen_grain {
    float dot PARAMETER(parameter_unit_one, 0.0F, 32.0F, "Diameter of one grain in texels of the threshold tile, 0 for marks on a lattice") USUAL(1.0F, 8.0F);
    float spacing PARAMETER(parameter_unit_one, 1.0F, 8.0F, "Reach over which grains repel, in grain diameters") USUAL(1.5F, 3.0F);
    float elongation PARAMETER(parameter_unit_one, 1.0F, 8.0F, "Length of a grain over its width");
    float angle PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction of long grains");
    uint32_t rounds PARAMETER(parameter_unit_one, 1.0F, 32.0F, "Times the grains push each other apart, 1 for grains that clump by chance as those of a crayon do");
    uint32_t seed SEED("Set of grains");
} Screen_grain;

// --- [ROWS]

typedef enum __attribute__((enum_extensibility(closed))) Screen_layout : uint32_t {
    screen_layout_rows,
    screen_layout_rings,
    screen_layout_rays,
    screen_layout_form MEANING("Rows solved along the form of the picture, straight where no solved field is bound")
} Screen_layout;

typedef struct SUBJECT(pattern) Screen_wave {
    float amplitude PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height of the waves the rows run in");
    float length PARAMETER(parameter_unit_meter, 1.0e-5F, 1.0F, "Distance from crest to crest");
    float sharpness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "0 for round waves, 1 for a zigzag");
} Screen_wave;

typedef struct SUBJECT(variation) Screen_wander {
    float amplitude PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of a row from its place");
    float size PARAMETER(parameter_unit_meter, 1.0e-5F, 1.0F, "Distance between bends");
} Screen_wander;

typedef struct SUBJECT(pattern) Print_screen {
    float ruling PARAMETER(parameter_unit_one, 0.0F, 10000.0F, "Marks along an inch, 0 for a plate cut by hand") USUAL(30.0F, 200.0F);
    float angle PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction of the rows of marks, from the form where they follow it");
    packed_float2 phase PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Shift of the screen in marks") USUAL(-0.5F, 0.5F);
    Screen_layout layout MEANING("Straight rows, rings around the center, rays from it, or rows along the form");
    packed_float2 center PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Place on the sheet rings and rays start from") USUAL(-0.2F, 0.2F);
    uint32_t arms PARAMETER(parameter_unit_one, 0.0F, 720.0F, "Rays around the center, or arms of the spiral rings wind into, 0 for closed rings");
    float least_dot PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Smallest dot and hole the plate holds as a share of a cell. Lighter tones keep the size and drop whole dots");
    float relief PARAMETER(parameter_unit_meter, -0.01F, 0.01F, "Shift of a row from the darkest tone to the lightest, which engraves form into lines");
    float tool PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Radius of the knife or gouge that rounds a hand-cut edge");
    float bend PARAMETER(parameter_unit_one, -10.0F, 10.0F, "Share of the shifts in the picture of bends the screen follows");
    Screen_wave wave;
    Screen_wander wander;
    Screen_lattice lattice;
    Screen_mark mark;
    Screen_sequence sequence;
    Screen_grain grain;
    uint32_t field PARAMETER(parameter_unit_one, 0.0F, 7.0F, "Solved field the rows follow. Plates with one number share its rows, their beginnings and their ends");
    int32_t run PARAMETER(
        parameter_unit_one, -16, 16, "Whole marks of that field one mark of this plate runs over, which with the rows it rises gives an exact rational angle. 0 and 0 for the field's own marks");
    int32_t rise PARAMETER(parameter_unit_one, -16, 16, "Whole rows of that field it rises over");
    packed_float2 crowding LANES("rows", "marks") PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Share of the tone that rows, and marks in a row along the form, take by moving closer. 0 for an even ruling, 1 along a row for dots of one size that slide");
} Print_screen;

typedef struct SUBJECT(pattern) Plate_diffusion {
    float jitter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Random part of the threshold, which breaks up worms") USUAL(0.0F, 0.4F);
    float clustering PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Pull of a printed dot on its neighbors, which joins single dots into grains");
    uint32_t seed SEED("Random part of the thresholds");
    int32_t first_column SUPPLIED("Dot of the whole sheet the first texel holds. Whole tiles apart, two windows diffuse alike");
    int32_t first_row SUPPLIED("Row of that dot");
    uint32_t sizes PARAMETER(parameter_unit_one, 1.0F, 15.0F, "Sizes of dot the device lays down");
} Plate_diffusion;

typedef struct SUBJECT(pattern) Print_raster {
    packed_float2 resolution LANES("across", "down") PARAMETER(parameter_unit_one, 0.0F, 10000.0F, "Addressable dots along an inch, 0 without a print head") USUAL(72.0F, 1200.0F);
    float dot PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width of the mark one dot leaves");
    float roundness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "0 for the square elements of a thermal head, 1 for pins, drops and beams");
    float coalescence PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Distance over which touching marks run together");
    float dropout PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of elements across the head that no longer print");
    float wander PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Standard deviation of a mark from its place");
    uint32_t band PARAMETER(parameter_unit_one, 0.0F, 512.0F, "Rows one pass of the head prints");
    float banding PARAMETER(parameter_unit_meter, -0.001F, 0.001F, "Error of the sheet's advance between passes");
    uint32_t seed SEED("Dead elements and the way each mark strays");
} Print_raster;

static_assert(sizeof(Screen_mark) == 48U && sizeof(Screen_lattice) == 12U && sizeof(Screen_sequence) == 16U && sizeof(Screen_grain) == 24U);
static_assert(sizeof(Print_screen) == 188U && alignof(Print_screen) == 4U && __builtin_offsetof(Print_screen, wave) == 48U && __builtin_offsetof(Print_screen, grain) == 144U);
static_assert(sizeof(Plate_diffusion) == 24U && alignof(Plate_diffusion) == 4U);
static_assert(sizeof(Print_raster) == 40U && alignof(Print_raster) == 4U);
static_assert(__builtin_offsetof(Print_raster, band) == 28U && __builtin_offsetof(Print_raster, seed) == 36U);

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
PRESET Screen_mark screen_mark_ring = {.outline = mark_outline_ellipse, .size = {1.0F, 1.0F}, .growth = {1.0F, 1.0F}, .ring = 0.6F};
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

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wold-style-cast"

static inline Stripes screen_stripes(const Print_screen screen, const float texel_size, const uint32_t lane) {
    const float turned = (float)(screen.run * screen.run + screen.rise * screen.rise);
    const float marks = screen.ruling * texel_size / 0.0254F;
    const Stripes rows = {
        .spacing = screen.lattice.aspect * __builtin_sqrtf(turned > 0.0F ? turned : 1.0F) / marks,
        .pitch = 1.0F / screen.lattice.aspect,
        .stagger = screen.lattice.stagger,
        .angle = screen.angle,
        .hand = 0.0F,
        .following = 1.0F,
        .crowding = screen.crowding,
        .middle = 0.5F,
        .reach = 4.0F,
        .tone = {lane == 0U ? 1.0F : 0.0F, lane == 1U ? 1.0F : 0.0F, lane == 2U ? 1.0F : 0.0F, lane == 3U ? 1.0F : 0.0F},
        .ground = 0.0F,
        .slack = 0.0F,
        .interval = 0.0F,
        .level = 0U
    };
    return rows;
}

static inline packed_float2 screen_wave(const Print_screen screen, const uint32_t which) {
    const float turn = screen.angle + (screen.run != 0 || screen.rise != 0 ? __builtin_atan2f((float)screen.rise, (float)screen.run) : 0.0F);
    const float marks = screen.ruling / 0.0254F;
    const float rows = marks / screen.lattice.aspect;
    const float lean = screen.lattice.stagger * rows;
    const bool lined = !(screen.mark.growth.x > 0.0F) && !(screen.mark.crossing > 0.0F);
    const bool hexagonal = marks * marks + (rows - lean) * (rows - lean) < 1.5F * rows * rows;
    const bool across = lined || which == 1U || (which == 2U && !hexagonal);
    const float along = across ? 0.0F : marks;
    const float up = across ? rows : which == 0U ? -lean : rows - lean;
    const packed_float2 wave = {along * __builtin_cosf(turn) - up * __builtin_sinf(turn), along * __builtin_sinf(turn) + up * __builtin_cosf(turn)};
    return wave;
}

static inline float screen_beat(const packed_float2 wave, const packed_float2 other) {
    return __builtin_fminf(__builtin_hypotf(wave.x - other.x, wave.y - other.y), __builtin_hypotf(wave.x + other.x, wave.y + other.y));
}

static inline float screen_closest_beat(const packed_float2 wave, const Print_screen other) {
    return __builtin_fminf(screen_beat(wave, screen_wave(other, 0U)), __builtin_fminf(screen_beat(wave, screen_wave(other, 1U)), screen_beat(wave, screen_wave(other, 2U))));
}

MEANING("Meters from repeat to repeat of the figure two screens make where both print. Under two pitches the eye finds none, and two screens of one ruling and angle have one without "
        "end") static inline float
imaging_screen_figure(const Print_screen first, const Print_screen second) {
    const float beat =
        __builtin_fminf(screen_closest_beat(screen_wave(first, 0U), second), __builtin_fminf(screen_closest_beat(screen_wave(first, 1U), second), screen_closest_beat(screen_wave(first, 2U), second)));
    return 1.0F / beat;
}

MEANING("Angle between two screens of one ruling whose figure repeats after so many meters") static inline float imaging_screen_turn(const float ruling, const float figure) {
    return 2.0F * __builtin_asinf(__builtin_fminf(0.0127F / (ruling * figure), 1.0F));
}

#pragma clang diagnostic pop
#endif

#ifdef __METAL_VERSION__

struct Plate_tone {
    float level;
    float2 slope;
};

struct Sheet_window {
    float2 center;
    float2 extent;

    auto operator()(const float2 place) const -> float2 { return (place - center) / extent + 0.5F; }

    auto place(const uint2 position, const float texel) const -> float2 { return shading::sample_position(position) * texel - 0.5F * extent + center; }
};

struct Screen_bend {
    float2 shift;
    metal::float2x2 rates;
    Solved_rows rows;
};

struct Screen_place {
    float2 cell;
    float2 along;
    float2 across;
};

struct Screen_axes {
    float2 local;
    float2 right;
    float2 up;
    float2 rates;
    float2 middle;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ROWS]

static inline auto screen_heading(const Print_screen screen) -> int2 { return screen.run == 0 && screen.rise == 0 ? int2(1, 0) : int2(screen.run, screen.rise); }

static inline auto screen_place(const Print_screen screen, const float2 point, const Plate_tone tone, const uint field, const Screen_bend bend) -> Screen_place {
    const float frequency = screen.ruling / meters_per_inch;
    const bool followed = screen.layout == screen_layout_form && metal::any(bend.rows.place.across != 0.0F);
    const auto straight = [&] {
        const float2 turn = bearing(screen.angle);
        const float2 side(-turn.y, turn.x);
        const float2 offset = point - float2(screen.center) - bend.shift;
        return Screen_axes{
            float2(metal::dot(offset, turn), metal::dot(offset, side)), turn - bend.rates * turn, side - bend.rates * side, frequency / float2(1.0F, screen.lattice.aspect), float2(0.0F)
        };
    };
    const auto solved = [&] {
        const Ruled_place place = bend.rows.place.turned(screen_heading(screen));
        const float2 along = place.along + screen.lattice.stagger * place.across;
        const float2 rates(metal::length(along), metal::length(place.across));
        return Screen_axes{float2(place.cell.x + screen.lattice.stagger * place.cell.y, place.cell.y) / rates, along / rates.x, place.across / rates.y, rates, float2(0.5F)};
    };
    const Screen_axes axes = followed ? solved() : straight();
    const auto waved = [&] {
        const float phase = axes.local.x / screen.wave.length;
        const float folded = metal::fract(phase) - 0.5F;
        const float2 round(metal::cospi(2.0F * phase), -math_tau * metal::sinpi(2.0F * phase));
        const float2 sharp(4.0F * metal::abs(folded) - 1.0F, metal::copysign(4.0F, folded));
        return screen.wave.amplitude * metal::mix(round, sharp, screen.wave.sharpness) / float2(1.0F, screen.wave.length);
    };
    const auto wandered = [&] {
        const float4 noise = gradient_noise<float4>(float2((followed ? point : axes.local) / screen.wander.size), field) * screen.wander.amplitude;
        const float2 slope = noise.xy / screen.wander.size;
        return float3(noise.w, followed ? slope : slope.x * axes.right + slope.y * axes.up);
    };
    const float2 wave = screen.wave.amplitude > 0.0F ? waved() : float2(0.0F);
    const float3 wander = screen.wander.amplitude > 0.0F ? wandered() : float3(0.0F);
    const float2 swung = axes.up + axes.right * wave.y + wander.yz - screen.relief * tone.slope;
    const float2 plane(axes.local.x, axes.local.y + wave.x + wander.x + screen.relief * (0.5F - tone.level));
    const auto wound = [&] {
        const float radius = metal::length(plane);
        const float turns = metal::precise::atan2(plane.y, plane.x) / math_tau;
        const float2 outward = safe_div(plane.x * axes.right + plane.y * swung, float2(radius));
        const float2 around = safe_div(plane.x * swung - plane.y * axes.right, float2(math_tau * radius * radius));
        const float arms = float(screen.arms);
        const float ring = radius * frequency / screen.lattice.aspect - arms * turns;
        const float count = metal::max(1.0F, metal::rint(math_tau * (metal::floor(ring) + 0.5F) * screen.lattice.aspect));
        return screen.layout == screen_layout_rays ? Screen_place{{radius * frequency, turns * arms}, outward * frequency, around * arms}
                                                   : Screen_place{{turns * count, ring}, around * count, outward * frequency / screen.lattice.aspect - around * arms};
    };
    const bool centered = screen.layout == screen_layout_rings || screen.layout == screen_layout_rays;
    const Screen_place laid = centered ? wound() : Screen_place{plane * axes.rates, axes.right * axes.rates.x, swung * axes.rates.y};
    return {float2(laid.cell.x - screen.lattice.stagger * laid.cell.y, laid.cell.y) + float2(screen.phase) + axes.middle, laid.along - screen.lattice.stagger * laid.across, laid.across};
}

// --- [THRESHOLD_TILES]

static inline auto mark_distance(const Screen_mark mark, const float2 extent, const float2 at) -> float {
    const float narrow = metal::min(extent.x, extent.y);
    const float radius = mark.roundness * narrow;
    switch (mark.outline) {
    case mark_outline_ellipse:
        return (metal::length(at / extent) - 1.0F) * narrow;
    case mark_outline_box:
        return rounded_box(extent, radius)(at.x, at.y).distance;
    case mark_outline_star:
        return star_polygon(extent, mark.sides, mark.inset, mark.roundness)(at.x, at.y).distance;
    case mark_outline_cross:
        return cross_bars(extent, (1.0F - mark.inset) * narrow, (1.0F - mark.inset) * radius)(at.x, at.y).distance;
    case mark_outline_heart:
        return heart(extent)(at.x, at.y).distance;
    }
}

static inline auto mark_growth(const Screen_mark mark, const float2 at) -> float {
    constexpr float largest = 4.0F;
    constexpr uint halvings = 14U;
    const float2 full = 0.5F * float2(mark.size);
    const auto halved = [&](const uint, const float2 held) {
        const float middle = 0.5F * (held.x + held.y);
        return mark_distance(mark, full * metal::powr(float2(middle), float2(mark.growth)), at) > 0.0F ? float2(middle, held.y) : float2(held.x, middle);
    };
    const auto grown = [&] {
        const float beyond = mark_distance(mark, full * metal::powr(float2(largest), float2(mark.growth)), at);
        return beyond > 0.0F ? largest + beyond : fold(Steps<halvings>(), float2(0.0F, largest), halved).y;
    };
    return mark.ring > 0.0F ? 2.0F * metal::abs(mark_distance(mark, full * mark.ring, at)) : grown();
}

template <typename Growth>
static inline auto marks_order(const Print_screen screen, const float2 cell, const Growth growth) -> float {
    constexpr uint reach = 2U;
    constexpr uint span = 2U * reach + 1U;
    const Screen_lattice lattice = screen.lattice;
    const Screen_sequence sequence = screen.sequence;
    const int columns = int(lattice.columns);
    const uint doublings = lattice.columns > 1U ? 32U - metal::clz(lattice.columns - 1U) : 0U;
    const float grown = metal::mix(1.0F / float(lattice.columns * lattice.columns), 1.0F, 1.0F - sequence.dispersion);
    const float2 home = metal::floor(cell);
    const auto sized = [&](const float2 offset) {
        const float2 placed(offset.x + lattice.stagger * offset.y, lattice.aspect * offset.y);
        const auto turned = [&](const float turn) { return growth(rotation(-turn) * placed); };
        const float first = turned(screen.mark.turn);
        return screen.mark.crossing > 0.0F ? metal::min(first, turned(screen.mark.turn + 0.5F * M_PI_F) + 1.0F - screen.mark.crossing) : first;
    };
    const float2 nearest = fold(Steps<span * span>(), float2(INFINITY), [&](const uint index, const float2 held) {
        const float2 at = home + float2(uint2(index % span, index / span)) - float(reach);
        const int2 own = (int2(at) % columns + columns) % columns;
        const float4 drawn = unit_draws(int4(own, 0, 0), sequence.seed);
        const float place = metal::mix(bayer_threshold(uint2(own), doublings), drawn.z, sequence.disorder);
        const float mark = sized(cell - at - 0.5F - sequence.jitter * (2.0F * drawn.xy - 1.0F));
        const float hole = screen.mark.joining > 0.0F ? sized(cell - at) : 0.0F;
        return metal::min(held, float2(sequence.dispersion * (place + float(mark > 1.0F)) + grown * mark, hole));
    });
    return nearest.x - screen.mark.joining * grown * nearest.y;
}

template <typename Table>
static inline auto tile_order(const Table thresholds, const uint plate, const Print_screen screen, const Screen_place place) -> float3 {
    constexpr int side = int(screen_tile_side);
    const float2 at = metal::fract(place.cell / float(screen.lattice.columns)) * float(side) - 0.5F;
    const int2 low = int2(metal::floor(at));
    const float2 share = at - float2(low);
    const auto corner = [&](const int2 step) { return thresholds.read(uint2(((low + step) & (side - 1)) + int2(0, side * int(plate)))).x; };
    const float4 levels(corner(int2(0, 0)), corner(int2(1, 0)), corner(int2(0, 1)), corner(int2(1, 1)));
    const float2 rows = metal::mix(levels.xz, levels.yw, share.x);
    const float2 slope(metal::mix(levels.y - levels.x, levels.w - levels.z, share.y), rows.y - rows.x);
    return float3(metal::mix(rows.x, rows.y, share.y), slope * float(side) / float(screen.lattice.columns));
}

// --- [EDGES]

static inline auto dot_perimeter(const float tone) -> float {
    const float share = metal::min(tone, 1.0F - tone);
    return 2.0F * metal::sqrt(M_PI_F * metal::max(share, 0.0F));
}

static inline auto ruled_tone(const float tone, const float spread, const float ratio) -> float {
    const float printed = metal::saturate(tone + spread * dot_perimeter(tone));
    const float gain = spread * ratio * metal::sqrt(M_PI_F);
    const auto light = [&] {
        const float side = metal::sqrt(gain * gain + printed) - gain;
        return side * side;
    };
    const auto dark = [&] {
        const float hole = metal::sqrt(gain * gain + 1.0F - printed) + gain;
        return 1.0F - hole * hole;
    };
    return printed <= 0.0F || printed >= 1.0F ? printed : printed <= 0.5F + M_SQRT2_F * gain ? light() : metal::max(dark(), 0.5F);
}

static inline auto edge_density(const Print_screen screen, const float2 along, const float2 across) -> float {
    const bool lined = screen.mark.growth.x == 0.0F && screen.mark.crossing == 0.0F && screen.grain.dot == 0.0F;
    return lined ? metal::length(across) : metal::sqrt(0.5F * (metal::length_squared(along) + metal::length_squared(across)));
}

static inline auto screen_resolved(const float cells_per_texel) -> float { return 1.0F - metal::smoothstep(0.25F, 0.5F, cells_per_texel); }

static inline auto held_tone(const Print_screen screen, const float2 cell, const float tone, const uint field) -> float {
    const bool dark = tone > 0.5F;
    const float share = dark ? 1.0F - tone : tone;
    const auto thinned = [&] {
        const float2 owner = dark ? metal::rint(cell) : metal::floor(cell);
        const float kept = unit_draws(int4(int2(owner), int(dark), 0), field).x * screen.least_dot < share ? screen.least_dot : 0.0F;
        return dark ? 1.0F - kept : kept;
    };
    return share < screen.least_dot ? thinned() : tone;
}

static inline auto mark_edge(const Print_screen screen, const float order, const float held, const float slope, const float pitch) -> float {
    const bool dark = held > 0.5F;
    const float share = dark ? 1.0F - held : held;
    const float depth = dark ? 1.0F - order : order;
    const float axes = screen.grain.dot > 0.0F ? 2.0F : metal::clamp(screen.mark.growth.x + screen.mark.growth.y, 1.0F, 2.0F);
    const auto radius = [&](const float area) { return pitch * (axes > 1.0F ? metal::sqrt(metal::max(area, 0.0F) * M_1_PI_F) : 0.5F * area); };
    const float half_width = radius(share);
    const float out = safe_div(axes * depth, slope, INFINITY);
    const float away = metal::min(out, radius(depth));
    const float covered = metal::saturate(metal::min(away + 0.5F, half_width) - metal::max(away - 0.5F, -half_width)) * (axes > 1.0F ? 2.0F * half_width : 1.0F);
    const float distance = depth > 0.0F && metal::isfinite(out) ? metal::clamp(out * (1.0F - metal::powr(share / depth, 1.0F / axes)), -pitch, pitch) : metal::copysign(pitch, depth - share);
    const float outside = half_width >= 0.5F ? distance : covered > 0.0F ? 0.5F - covered : metal::max(0.5F, away - half_width);
    return dark ? -outside : outside;
}

static inline auto cut_edge(const Plate_tone tone, const float radius, const float texel) -> float {
    const float mean = 0.5F - tone.level;
    const float reach = metal::max(radius / texel, 0.5F);
    const float ratio = metal::min(safe_div(metal::abs(mean), metal::length(tone.slope) * texel * reach, INFINITY), 1.0e+4F);
    const float within = ratio * metal::powr(1.0F + metal::powr(ratio, 1.4F), -1.0F / 1.4F);
    return metal::copysign(reach, mean) * (mean == 0.0F ? 0.0F : metal::abs(mean) > 0.499F && radius > 0.5F * texel ? depth_of_solid : within);
}

template <typename Threshold>
static inline auto screened_edge(
    const Print_screen screen, const Threshold threshold, const float2 point, const Plate_tone tone, const float texel, const uint field, const Screen_bend bend, const float allowed) -> float {
    const bool ruled = screen.mark.growth.x == 0.0F && screen.mark.crossing == 0.0F && metal::all(screen_heading(screen) == int2(1, 0));
    const auto screened = [&] {
        const Screen_place place = screen_place(screen, point, tone, field, bend);
        const float cells = metal::max(metal::length(place.along), metal::length(place.across)) * texel;
        const float resolved = screen_resolved(cells);
        const float frequency = screen.ruling / meters_per_inch;
        const float row = frequency / screen.lattice.aspect;
        const float ratio = edge_density(screen, place.along, place.across) / edge_density(screen, float2(frequency, -screen.lattice.stagger * row), float2(0.0F, row));
        const bool even = allowed == 0.0F || metal::abs(ratio - 1.0F) < 1.0e-3F;
        const float level = even ? tone.level : ruled_tone(tone.level, allowed * frequency, ratio);
        const auto edge = [&] {
            const float pitch = 1.0F / cells;
            const float held = held_tone(screen, place.cell, ruled ? bend.rows.evened(level) : level, field);
            const float3 order = threshold(place);
            const float slope = metal::length(order.y * place.along + order.z * place.across) * texel;
            return held <= 0.0F ? pitch : held >= 1.0F ? -pitch : mark_edge(screen, order.x, held, slope, pitch);
        };
        const float mean = 0.5F - metal::mix(tone.level, level, screen_resolved(frequency * texel));
        return resolved > 0.0F ? metal::mix(mean, edge(), resolved) : mean;
    };
    return screen.ruling > 0.0F ? screened() : cut_edge(tone, screen.tool, texel);
}

static inline auto screened_coverage(const Print_screen screen, const float edge, const float inside, const float gained, const float texel, const float band) -> float {
    const float cells = screen.ruling / meters_per_inch * texel;
    const float tone = 0.5F - edge;
    const float mean = metal::saturate(tone + gained / texel * cells * dot_perimeter(metal::saturate(tone)));
    return metal::mix(mean, shape_coverage(inside, band), screen_resolved(cells));
}

// --- [MARKS]

static inline auto raster_pitch(const Print_raster raster) -> float2 { return meters_per_inch / float2(raster.resolution); }

template <typename Printed>
static inline auto marks_edge(const Print_raster raster, const float2 point, const uint2 extent, const Printed printed) -> float4 {
    const float2 pitch = raster_pitch(raster);
    const float radius = 0.5F * raster.dot;
    const float2 needed = metal::ceil((radius + raster.coalescence + raster.wander) / pitch);
    const int2 reach = int2(metal::select(float2(0.0F), metal::min(needed, float(print_limit_reach)), needed > 0.0F));
    const int2 home = int2(metal::floor(point / pitch));
    const int2 side = 2 * reach + 1;
    const auto nearer = [&](const uint index, const float4 held) {
        const int2 at = home + int2(int(index) % side.x, int(index) / side.x) - reach;
        const auto marked = [&] {
            const float2 drawn = raster.wander > 0.0F ? raster.wander * normal_draws(int4(at, 0, 0), raster.seed).xy : float2(0.0F);
            const float pass = raster.band > 0U ? raster.banding * 2.0F * metal::fract(0.5F * metal::floor(float(at.y) / float(raster.band))) : 0.0F;
            const bool works = raster.dropout == 0.0F || unit_draws(int4(at.x, 0, 1, 0), raster.seed).x >= raster.dropout;
            const float2 center = (float2(at) + 0.5F) * pitch + drawn + float2(0.0F, pass);
            const float2 offset = point - center;
            const float4 on = printed(uint2(at));
            const float4 sizes = radius * metal::sqrt(on);
            const float4 corner = sizes * (1.0F - raster.roundness);
            const float4 beside = metal::abs(offset.x) - corner;
            const float4 above = metal::abs(offset.y) - corner;
            const float4 right = metal::max(beside, 0.0F);
            const float4 up = metal::max(above, 0.0F);
            const float4 distance = metal::sqrt(right * right + up * up) + metal::min(metal::max(beside, above), 0.0F) - sizes * raster.roundness;
            const float4 overlap = metal::max(raster.coalescence - metal::abs(held - distance), 0.0F);
            const float4 joined = metal::min(held, distance) - overlap * overlap * safe_div(0.25F, raster.coalescence);
            return metal::select(held, joined, on > 0.0F && works);
        };
        return metal::all(at >= 0 && uint2(at) < extent) ? marked() : held;
    };
    return fold(Steps<(2U * print_limit_reach + 1U) * (2U * print_limit_reach + 1U)>(uint(side.x * side.y)), float4(metal::max(pitch.x, pitch.y)), nearer);
}

#endif
