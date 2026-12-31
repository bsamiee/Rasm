#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/imaging/analysis/stripes.h"
#include "graphics/imaging/analysis/structure_tensor.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_print_limit : uint32_t { imaging_print_limit_reach = 4U, imaging_print_limit_footprint = 16U } imaging_print_limit;

typedef enum __attribute__((enum_extensibility(closed))) imaging_screen_tile : uint32_t {
    imaging_screen_tile_side = 256U,
    imaging_screen_tile_width MEANING("Columns of the screens: those of a tile, then one with the order a mark starts at for each step of its share") = imaging_screen_tile_side + 1U,
    imaging_screen_tile_fields = 8U,
    imaging_screen_tile_limit MEANING("Most screens whose threshold tiles fit in one table") = STATIC_CAST(uint32_t, shading_grid_longest_side) / imaging_screen_tile_side
} imaging_screen_tile;

enum { imaging_screen_constant_upright = 1 };

#ifdef __METAL_VERSION__
constexpr constant float meters_per_inch = 0.0254F;
constexpr constant float depth_of_solid = 16.0F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

#ifdef __METAL_VERSION__

struct Plate_tone {
    float level;
    float2 slope;

    auto ruled(float gained, float ratio) const -> float;
    auto cut(float radius, float texel) const -> float;
};

struct Sheet_window {
    float2 center;
    float2 extent;

    auto operator()(const float2 place) const -> float2 { return (place - center) / extent + 0.5F; }

    auto place(const uint2 position, const float texel) const -> float2 { return graphics::shading::sample_position(position) * texel - 0.5F * extent + center; }
};

struct Screen_bend {
    float2 shift;
    metal::float2x2 rates;
    Solved_rows rows{};
    Stripe_numbers numbers{};
    Ruled_place swell MEANING("Waves counted along the rows, which start anew nowhere"){};
    float2 turn = float2(1.0F, 0.0F);
};

struct Screen_place {
    float2 cell;
    float2 along;
    float2 across;
};

struct Screen_name {
    int2 mark;
    float sense MEANING("-1 for a mark that lies half a turn around from what the rows here say") = 1.0F;
};

struct Screen_names {
    Stripe_numbers field;
    Screen_place place;
    int2 heading;
    float2 phase;

    auto followed() const -> bool { return metal::any(field.place.across != 0.0F); }

    auto operator()(const int2 mark, const float middle = 0.5F) const -> Screen_name {
        const auto counted = [&] {
            const Stripe_jump jump = field.beside(ruled_offset(place.along, place.across, float2(mark) + middle - place.cell));
            const int2 turned(heading.x * jump.added.x + heading.y * jump.added.y, heading.x * jump.added.y - heading.y * jump.added.x);
            return Screen_name{int(jump.sense) * mark + turned + int2(metal::rint((1.0F - jump.sense) * (phase + 0.5F - middle))), jump.sense};
        };
        return followed() ? counted() : Screen_name{mark};
    }

    auto parted() const -> bool {
        constexpr int reach = 2;
        const int2 home = int2(metal::floor(place.cell));
        return fold(Steps<9U>(), false, [&](const uint around, const bool held) {
            const int2 at = home + reach * (int2(uint2(around % 3U, around / 3U)) - 1);
            const Screen_name name = (*this)(at);
            return held || name.sense < 0.0F || metal::any(name.mark != at);
        });
    }
};

#endif

// --- [MARKS]

typedef enum __attribute__((enum_extensibility(closed))) imaging_mark_outline : uint32_t {
    imaging_mark_outline_ellipse,
    imaging_mark_outline_box,
    imaging_mark_outline_star,
    imaging_mark_outline_cross,
    imaging_mark_outline_heart
} imaging_mark_outline;

typedef struct SUBJECT(pattern) imaging_screen_mark {
    imaging_mark_outline outline MEANING("Shape selected in steps at the center of each mark, unless a picture supplies its silhouette");
    packed_float2 size PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Width and height of a full mark in pitches") USUAL(0.2F, 4.0F);
    packed_float2 growth PARAMETER(parameter_unit_one, 0.0F, 4.0F, "How width and height follow the tone, 0 for a fixed measure and 1 for even growth") USUAL(0.0F, 1.0F);
    float turn PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Turn of a mark from the rows") USUAL(-3.1415927F, 3.1415927F);
    float sides UNUSED_WHEN_ZERO PARAMETER(parameter_unit_one, 3.0F, 24.0F, "Points of a star, whose inset 0 gives a triangle, diamond or polygon");
    float inset PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Depth of the notches of a star or cross as a share of its size");
    float roundness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Round part of the corners, 1 turning a long box into a dash with round ends");
    float ring PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Size of an outline that thickens with the tone, 0 for a mark that grows");
    float joining PARAMETER(parameter_unit_one, 0.0F, 1.0F, "0 lets marks overlap where they meet, 1 closes the paper between them as the same mark, light and dark alike");
    float crossing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the tones a second set across the first prints in, 0 for one set");
    float lined_from PARAMETER(parameter_unit_one,
        0.0F,
        1.0F,
        "Share of its full size at which a mark stops growing and a line along its row carries the darker tones, 0 for marks alone. Round marks reach 0.56 at a tint of 25 %");

#ifdef __METAL_VERSION__
    auto distance(float2 extent, float2 at) const -> float;
    auto reached(float2 at) const -> float;
#endif
} imaging_screen_mark;

typedef struct SUBJECT(pattern) imaging_screen_lattice {
    uint32_t columns PARAMETER(parameter_unit_one, 1.0F, 256.0F, "Marks along a side of the threshold tile, after which the screen repeats. For grain the tile's side over the distance between grains")
        USUAL(4.0F, 32.0F);
    float aspect PARAMETER(parameter_unit_one, 0.1F, 10.0F, "Distance between rows in pitches, 0.866 with half a pitch of stagger for a hexagonal screen");
    float stagger PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Shift of each row along the last, in pitches");
} imaging_screen_lattice;

typedef struct SUBJECT(pattern) imaging_screen_sequence {
    float dispersion PARAMETER(parameter_unit_one, 0.0F, 1.0F, "0 grows all marks together, 1 prints full marks that multiply. Between them both happen");
    float disorder PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Order in which marks start, 0 for the even order of a dither matrix and 1 for chance");
    float jitter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Farthest shift of a mark from its place, in pitches");
    uint32_t seed SEED("Order marks start in and the way each strays");
} imaging_screen_sequence;

typedef struct SUBJECT(variation) imaging_screen_grain {
    float dot PARAMETER(parameter_unit_one, 0.0F, 32.0F, "Diameter of one grain in texels of the threshold tile, 0 for marks on a lattice") USUAL(1.0F, 8.0F);
    float spacing PARAMETER(parameter_unit_one, 1.0F, 8.0F, "Reach over which grains repel, in grain diameters") USUAL(1.5F, 3.0F);
    float elongation PARAMETER(parameter_unit_one, 1.0F, 8.0F, "Length of a grain over its width");
    float angle PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Direction of long grains") USUAL(-3.1415927F, 3.1415927F);
    uint32_t rounds PARAMETER(parameter_unit_one, 1.0F, 32.0F, "Times the grains push each other apart, 1 for grains that clump by chance as those of a crayon do");
    float rocking PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Strength of the rows a rocker leaves against that of the grains, 0 for none") USUAL(0.0F, 1.5F);
    float row PARAMETER(parameter_unit_one, 0.0F, 32.0F, "Distance between those rows in grain diameters") USUAL(1.0F, 4.0F);
    packed_float3 headings LANES("first", "second", "third") PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Directions the rocker went over the plate in, one after the other")
        USUAL(-3.1415927F, 3.1415927F);
    uint32_t seed SEED("Set of grains");
} imaging_screen_grain;

typedef struct SUBJECT(variation) imaging_screen_drops {
    float size PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Median diameter of a drop, 0 for a screen of marks or grain. The tone says how many fall, and a darker one adds drops and moves none")
        USUAL(0.0F, 5.0e-4F);
    float size_spread PARAMETER(parameter_unit_one, 0.0F, 1.5F, "Deviation of the logarithm of size");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of a drop's outline as a share of its radius") USUAL(0.0F, 0.3F);
    float clear PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Share of the area left clear between bursts of drops, 0 spreads them evenly");
    float burst PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Size of a burst") USUAL(1.0e-3F, 0.03F);
    uint32_t seed SEED("Draw of the drops");
} imaging_screen_drops;

typedef struct SUBJECT(variation) imaging_screen_mesh {
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Distance between the threads a thin stencil steps along, 0 for a stencil that bridges them") USUAL(0.0F, 1.0e-3F);
    float angle PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Direction of the threads its edges step across") USUAL(-3.1415927F, 3.1415927F);
    float facing PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Way out of a shape on the side that steps, the one the light undercut") USUAL(-3.1415927F, 3.1415927F);
    float both PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that step the other side takes too");
} imaging_screen_mesh;

// --- [ROWS]

typedef enum __attribute__((enum_extensibility(closed))) imaging_screen_layout : uint32_t {
    imaging_screen_layout_rows,
    imaging_screen_layout_rings,
    imaging_screen_layout_rays,
    imaging_screen_layout_form MEANING("Rows solved along the form of the picture, straight where no solved field is bound")
} imaging_screen_layout;

typedef struct SUBJECT(pattern) imaging_screen_wave {
    float amplitude PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height of the waves the rows run in");
    float length PARAMETER(parameter_unit_meter, 1.0e-5F, 1.0F, "Distance from crest to crest");
    float sharpness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "0 for round waves, 1 for a zigzag");
} imaging_screen_wave;

typedef struct SUBJECT(variation) imaging_screen_wander {
    float amplitude PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of a row from its place");
    float size PARAMETER(parameter_unit_meter, 1.0e-5F, 1.0F, "Distance between bends");
} imaging_screen_wander;

typedef struct SUBJECT(pattern) imaging_print_screen {
    float ruling PARAMETER(
        parameter_unit_one, 0.0F, 10000.0F, "Marks along an inch, 0 for a plate cut by hand. For drops an inch over the size that carries most of their ink, which a print works out from them")
        USUAL(30.0F, 200.0F);
    float angle PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Direction of the rows of marks, from the form where they follow it") USUAL(-3.1415927F, 3.1415927F);
    packed_float2 phase PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Shift of the screen in marks") USUAL(-0.5F, 0.5F);
    imaging_screen_layout layout MEANING("Straight rows, rings around the center, rays from it, or rows along the form");
    packed_float2 center PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Origin of the screen on the sheet, including the center of rings and rays") USUAL(-0.2F, 0.2F);
    uint32_t arms PARAMETER(parameter_unit_one, 0.0F, 720.0F, "Rays around the center, or arms of the spiral rings wind into, 0 for closed rings");
    float least_dot PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Smallest dot and hole the plate holds as a share of a cell. Lighter tones keep the size and drop whole dots");
    float relief PARAMETER(parameter_unit_meter, -0.01F, 0.01F, "Shift of a row from the darkest tone to the lightest, which engraves form into lines");
    float tool PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Radius of the knife or gouge that rounds a hand-cut edge");
    float bend PARAMETER(parameter_unit_one, -10.0F, 10.0F, "Share of the shifts in the picture of bends the screen follows");
    imaging_screen_wave wave UNUSED_WHEN_ZERO;
    imaging_screen_wander wander UNUSED_WHEN_ZERO;
    imaging_screen_lattice lattice UNUSED_WHEN_ZERO;
    imaging_screen_mark mark;
    imaging_screen_sequence sequence;
    imaging_screen_grain grain UNUSED_WHEN_ZERO;
    imaging_screen_drops drops;
    imaging_screen_mesh mesh MEANING("Threads of a stencil, which cut its edges into teeth");
    uint32_t field PARAMETER(parameter_unit_one, 0.0F, 7.0F, "Solved field the rows follow. Plates with one number share its rows, their beginnings and their ends");
    int32_t run PARAMETER(
        parameter_unit_one, -16, 16, "Whole marks of that field one mark of this plate runs over, which with the rows it rises gives an exact rational angle. 0 and 0 for the field's own marks");
    int32_t rise PARAMETER(parameter_unit_one, -16, 16, "Whole rows of that field it rises over");
    packed_float2 crowding LANES("rows", "marks") PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Share of the tone that rows, and marks in a row along the form, take by moving closer. 0 for an even ruling, 1 along a row for dots of one size that slide");

#ifdef __METAL_VERSION__
    auto heading() const -> int2 { return run == 0 && rise == 0 ? int2(1, 0) : int2(run, rise); }

    auto place(float2 point, Plate_tone tone, uint draw, const Screen_bend& bent) const -> Screen_place;
    auto density(float2 along, float2 across) const -> float;

    auto uneven() const -> bool {
        return grain.dot == 0.0F && (sequence.dispersion > 0.0F || sequence.jitter > 0.0F || mark.outline == imaging_mark_outline_star || mark.outline == imaging_mark_outline_heart);
    }

    template <typename Name>
    auto held(float2 cell, float tone, uint draw, Name name) const -> float;
    auto edge(float order, float tone, float slope, float pitch) const -> float;
    auto contrast(float scattered) const -> float;
    auto unresolved_contrast(float scattered, float texel) const -> float;
#endif
} imaging_print_screen;

typedef struct SUBJECT(pattern) imaging_print_raster {
    packed_float2 resolution LANES("across", "down") PARAMETER(parameter_unit_one, 0.0F, 10000.0F, "Addressable dots along an inch, 0 without a print head") USUAL(72.0F, 1200.0F);
    float dot PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width of the mark one dot leaves");
    float roundness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "0 for the square elements of a thermal head, 1 for pins, drops and beams");
    float coalescence PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Distance over which touching marks run together");
    float dropout PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the elements of the head that no longer print. Each leaves a line down the sheet, or across every pass of a head that travels");
    float wander PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Standard deviation of a mark from its place");
    uint32_t band PARAMETER(parameter_unit_one, 0.0F, 512.0F, "Rows one pass of a head that travels across the sheet prints, 0 for a head as wide as the sheet");
    uint32_t passes PARAMETER(parameter_unit_one, 0.0F, 32.0F, "Passes that print each row in turns, which hide a dead element behind the others. 0 or 1 for one") USUAL(1.0F, 8.0F);
    float banding PARAMETER(parameter_unit_meter, -0.001F, 0.001F, "Error of the sheet's advance between passes");
    uint32_t seed SEED("Dead elements and the way each mark strays");
    shading_kernel_origin origin SUPPLIED("Dot of the whole print at the first one of the raster handed in, which covers what a view shows");
} imaging_print_raster;

static_assert(sizeof(imaging_screen_mark) == 52U && sizeof(imaging_screen_lattice) == 12U && sizeof(imaging_screen_sequence) == 16U && sizeof(imaging_screen_grain) == 44U
              && sizeof(imaging_screen_drops) == 24U && sizeof(imaging_screen_mesh) == 16U);
static_assert(
    sizeof(imaging_print_screen) == 252U && alignof(imaging_print_screen) == 4U && __builtin_offsetof(imaging_print_screen, wave) == 48U && __builtin_offsetof(imaging_print_screen, grain) == 148U);
static_assert(sizeof(imaging_print_raster) == 52U && alignof(imaging_print_raster) == 4U);
static_assert(__builtin_offsetof(imaging_print_raster, band) == 28U && __builtin_offsetof(imaging_print_raster, seed) == 40U);

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline imaging_stripes imaging_screen_stripes(const imaging_print_screen screen, const float texel_size, const uint32_t lane) {
    const float turned = STATIC_CAST(float, screen.run* screen.run + screen.rise * screen.rise);
    const float marks = screen.ruling * texel_size / 0.0254F;
    const imaging_stripes rows = {
        .spacing = screen.lattice.aspect * __builtin_sqrtf(turned > 0.0F ? turned : 1.0F) / marks,
        .pitch = 1.0F / screen.lattice.aspect,
        .stagger = screen.lattice.stagger,
        .angle = screen.angle,
        .crowding = screen.crowding,
        .middle = 0.5F,
        .reach = 4.0F,
        .tone = {lane == 0U ? 1.0F : 0.0F, lane == 1U ? 1.0F : 0.0F, lane == 2U ? 1.0F : 0.0F, lane == 3U ? 1.0F : 0.0F},
        .ground = 0.0F,
        .course = {.following = 1.0F, .faint = imaging_structure_faint}
    };
    return rows;
}

static inline packed_float2 imaging_screen_wave_vector(const imaging_print_screen screen, const uint32_t which) {
    const float turn = screen.angle + (screen.run != 0 || screen.rise != 0 ? __builtin_atan2f(STATIC_CAST(float, screen.rise), STATIC_CAST(float, screen.run)) : 0.0F);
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

MEANING("Marks along an inch as a print draws them, which for drops follow from their size") static inline float imaging_screen_ruling(const imaging_print_screen screen) {
    const float spread = screen.drops.size_spread;
    return screen.drops.size > 0.0F ? 0.0254F / (screen.drops.size * __builtin_expf(spread * __builtin_fminf(2.0F * spread, 2.5F))) : screen.ruling;
}

MEANING("Meters from repeat to repeat of the figure two screens make where both print. Under two pitches the eye finds none, and two screens of one ruling and angle have one without "
        "end") static inline float
imaging_screen_figure(const imaging_print_screen first, const imaging_print_screen second) {
    float beat = INFINITY;
    for (uint32_t pair = 0U; pair < 9U; pair++) {
        const packed_float2 wave = imaging_screen_wave_vector(first, pair / 3U);
        const packed_float2 other = imaging_screen_wave_vector(second, pair % 3U);
        beat = __builtin_fminf(beat, __builtin_fminf(__builtin_hypotf(wave.x - other.x, wave.y - other.y), __builtin_hypotf(wave.x + other.x, wave.y + other.y)));
    }
    return 1.0F / beat;
}

MEANING("Angle between two screens of one ruling whose figure repeats after so many meters") static inline float imaging_screen_turn(const float ruling, const float figure) {
    return 2.0F * __builtin_asinf(__builtin_fminf(0.0127F / (ruling * figure), 1.0F));
}

#else

// --- [TYPES] ---------------------------------------------------------------------------

struct Mark_growth {
    imaging_screen_mark mark;
    metal::texture2d<float, metal::access::read> picture;

    auto operator()(const float2 at) const -> float;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ROWS]

inline auto imaging_print_screen::place(const float2 point, const Plate_tone tone, const uint draw, const Screen_bend& bent) const -> Screen_place {
    struct Axes {
        float2 local;
        float2 right;
        float2 up;
        float2 rates;
        float2 middle;
    };

    const float frequency = ruling / meters_per_inch;
    const bool followed = layout == imaging_screen_layout_form && metal::any(bent.rows.place.across != 0.0F);
    const auto straight = [&] {
        const float2 turn = bearing(angle);
        const float2 side(-turn.y, turn.x);
        const float2 offset = point - float2(center) - bent.shift;
        return Axes{float2(metal::dot(offset, turn), metal::dot(offset, side)), turn - bent.rates * turn, side - bent.rates * side, frequency / float2(1.0F, lattice.aspect), float2(0.0F)};
    };
    const auto solved = [&] {
        const Ruled_place laid = bent.rows.place.turned(heading());
        const float2 along = laid.along + lattice.stagger * laid.across;
        const float2 rates(metal::length(along), metal::length(laid.across));
        return Axes{float2(laid.cell.x + lattice.stagger * laid.cell.y, laid.cell.y) / rates, along / rates.x, laid.across / rates.y, rates, float2(0.5F)};
    };
    const Axes axes = followed ? solved() : straight();
    const auto waved = [&] {
        const bool counted = followed && metal::any(bent.swell.along != 0.0F);
        const float sense = metal::dot(bent.swell.along, axes.right) < 0.0F ? -1.0F : 1.0F;
        const float turns = counted ? sense * bent.swell.cell.x - 0.25F : axes.local.x / wave.length;
        const float folded = metal::fract(turns) - 0.5F;
        const float2 round = float2(1.0F, -math_tau) * bearing_pi(2.0F * turns);
        const float2 sharp(4.0F * metal::abs(folded) - 1.0F, metal::copysign(4.0F, folded));
        const float2 swung = wave.amplitude * metal::mix(round, sharp, wave.sharpness);
        return float3(swung.x, swung.y * (counted ? sense * bent.swell.along : axes.right / wave.length));
    };
    const auto wandered = [&] {
        const float2 site = followed ? (point - float2(center)) * rotation(bent.turn) : axes.local;
        const float4 noise = gradient_noise<float4>(site / wander.size, draw) * wander.amplitude;
        const float2 slope = noise.xy / wander.size;
        return float3(noise.w, followed ? slope : slope.x * axes.right + slope.y * axes.up);
    };
    const float3 swinging = wave.amplitude > 0.0F ? waved() : float3(0.0F);
    const float3 straying = wander.amplitude > 0.0F ? wandered() : float3(0.0F);
    const float2 swung = axes.up + swinging.yz + straying.yz - relief * (followed ? tone.slope * rotation(bent.turn) : tone.slope);
    const float2 plane(axes.local.x, axes.local.y + swinging.x + straying.x + relief * (0.5F - tone.level));
    const auto wound = [&] {
        const float radius = metal::length(plane);
        const float turns = metal::precise::atan2(plane.y, plane.x) / math_tau;
        const float2 outward = safe_div(plane.x * axes.right + plane.y * swung, float2(radius));
        const float2 around = safe_div(plane.x * swung - plane.y * axes.right, float2(math_tau * radius * radius));
        const float wound_arms = float(arms);
        const float ring = radius * frequency / lattice.aspect - wound_arms * turns;
        const float count = metal::max(1.0F, metal::rint(math_tau * (metal::floor(ring) + 0.5F) * lattice.aspect));
        return layout == imaging_screen_layout_rays ? Screen_place{{radius * frequency, turns * wound_arms}, outward * frequency, around * wound_arms}
                                                    : Screen_place{{turns * count, ring}, around * count, outward * frequency / lattice.aspect - around * wound_arms};
    };
    const bool centered = layout == imaging_screen_layout_rings || layout == imaging_screen_layout_rays;
    const Screen_place laid = centered ? wound() : Screen_place{plane * axes.rates, axes.right * axes.rates.x, swung * axes.rates.y};
    return {float2(laid.cell.x - lattice.stagger * laid.cell.y, laid.cell.y) + float2(phase) + axes.middle, laid.along - lattice.stagger * laid.across, laid.across};
}

// --- [THRESHOLD_TILES]

inline auto imaging_screen_mark::distance(const float2 extent, const float2 at) const -> float {
    const float narrow = metal::min(extent.x, extent.y);
    const float radius = roundness * narrow;
    switch (outline) {
    case imaging_mark_outline_ellipse:
        return (metal::length(at / extent) - 1.0F) * narrow;
    case imaging_mark_outline_box:
        return rounded_box(extent, radius)(at.x, at.y).distance;
    case imaging_mark_outline_star:
        return star_polygon(extent, metal::max(3.0F, sides), inset, roundness)(at.x, at.y).distance;
    case imaging_mark_outline_cross:
        return cross_bars(extent, (1.0F - inset) * narrow, (1.0F - inset) * radius)(at.x, at.y).distance;
    case imaging_mark_outline_heart:
        return heart(extent)(at.x, at.y).distance;
    }
}

inline auto imaging_screen_mark::reached(const float2 at) const -> float {
    constexpr float largest = 4.0F;
    constexpr uint halvings = 14U;
    const float2 full = 0.5F * float2(size);
    const auto beyond = [&](const float share) { return distance(full * metal::powr(float2(share), float2(growth)), at); };
    const auto grown = [&] {
        const float past = beyond(largest);
        return past > 0.0F ? largest + past : bisected<halvings>(Bisection<float>{0.0F, largest}, [&](const float share) { return beyond(share) > 0.0F; }).after;
    };
    return ring > 0.0F ? 2.0F * metal::abs(distance(full * ring, at)) : grown();
}

inline auto Mark_growth::operator()(const float2 at) const -> float {
    const auto pictured = [&] {
        const float2 place = at / float2(mark.size) + 0.5F;
        const bool inside = metal::all(place >= 0.0F && place <= 1.0F);
        return inside ? luminance(bilinear(picture, place * float2(texture_extent(picture)))) : 1.0F + metal::length(at);
    };
    return metal::is_null_texture(picture) ? mark.reached(at) : pictured();
}

template <uint Samples, typename Name, typename Shape>
[[gnu::always_inline]] static inline auto marks_order(
    const imaging_print_screen& screen, const float2 cell, const metal::texture2d<float, metal::access::read> picture, const Name& name, const Shape shape, const float step) {
    constexpr uint reach = 2U;
    constexpr uint span = 2U * reach + 1U;
    const imaging_screen_lattice lattice = screen.lattice;
    const imaging_screen_sequence sequence = screen.sequence;
    const int columns = int(metal::max(lattice.columns, 1U));
    const uint doublings = lattice.columns > 1U ? 32U - metal::clz(lattice.columns - 1U) : 0U;
    const float grown = metal::mix(1.0F / float(columns * columns), 1.0F, 1.0F - sequence.dispersion);
    const float2 home = metal::floor(cell);
    const auto empty = collected<Samples>([](const uint) { return float2(INFINITY); });
    const auto nearest = fold(Steps<span * span>(), empty, [&](const uint index, const auto held) __attribute__((always_inline)) {
        const float2 at = home + float2(uint2(index % span, index / span)) - float(reach);
        const Screen_name named = name(int2(at));
        const int2 own = (named.mark % columns + columns) % columns;
        const float4 drawn = unit_draws(int4(own, 0, 0), sequence.seed);
        const float place = metal::mix(bayer_threshold(uint2(own), doublings), drawn.z, sequence.disorder);
        const float2 middle = at + 0.5F + named.sense * sequence.jitter * (2.0F * drawn.xy - 1.0F);
        const Mark_growth growth{shape(middle), picture};
        const imaging_screen_mark mark = growth.mark;
        const auto sized = [&](const float2 offset) __attribute__((always_inline)) {
            const float2 placed = rotation(-mark.turn) * float2(offset.x + lattice.stagger * offset.y, lattice.aspect * offset.y);
            const float first = growth(placed);
            const float crossed = mark.crossing > 0.0F ? metal::min(first, growth(float2(placed.y, -placed.x)) + 1.0F - mark.crossing) : first;
            return mark.lined_from > 0.0F && crossed > mark.lined_from ? mark.lined_from + 2.0F * metal::abs(placed.y) : crossed;
        };
        const auto sample = [&](const uint lane) __attribute__((always_inline)) {
            const float2 here = cell + step * float2(float(lane == 1U), float(lane == 2U));
            const float level = sized(named.sense * (here - middle));
            const float hole = mark.joining > 0.0F ? sized(named.sense * (here - at)) : 0.0F;
            return metal::min(held[lane], float2(sequence.dispersion * (place + float(level > 1.0F)) + grown * level, hole));
        };
        return metal::all(float2(mark.size) > 0.0F) ? collected<Samples>(sample) : held;
    });
    return collected<Samples>([&](const uint lane) {
        const float2 pair = nearest[lane];
        return metal::isfinite(pair.x) ? pair.x - screen.mark.joining * grown * pair.y : FLT_MAX;
    });
}

template <typename Read>
static inline auto order_range(const Read held, const float order, const float tolerance = 0.0F) -> uint2 {
    const uint below = partition_point(0U, imaging_screen_tile_side, [&](const uint at) { return held(at) < order - tolerance; });
    const auto within = [&](const uint at) { return held(at) <= order + tolerance; };
    return uint2(below, below < imaging_screen_tile_side && within(below) ? partition_point(below + 1U, imaging_screen_tile_side, within) : below);
}

static inline auto order_share(const shading_texture_table thresholds, const uint plate, const float order) -> float {
    constexpr uint side = imaging_screen_tile_side;
    const auto held = [&](const uint at) { return thresholds.read(uint2(side, side * plate + at)).x; };
    const float alike = 0x1p-18F * (held(side - 1U) - held(0U));
    const uint2 range = order_range(held, order, alike);
    const uint below = range.x;
    const auto between = [&] { return float(below) - 0.5F + linearstep(held(below - 1U), held(below), order); };
    return metal::saturate((range.y > below ? 0.5F * float(below + range.y) : below > 0U && below < side ? between() : float(below)) / float(side));
}

template <typename Shape>
[[gnu::always_inline]] static inline auto named_order(
    const shading_texture_table thresholds, const uint plate, const imaging_print_screen& screen, const shading_texture_table picture, const Screen_names& names, const Shape shape) -> float3 {
    constexpr float step = 1.0F / 64.0F;
    const auto orders = marks_order<3U>(screen, names.place.cell, picture, names, shape, step);
    const float3 share = lanes_of<3, float>([&](const int lane) { return order_share(thresholds, plate, orders[uint(lane)]); });
    return float3(share.x, (share.yz - share.x) / step);
}

[[gnu::always_inline]] static inline auto tile_order(const shading_texture_table thresholds, const uint plate, const imaging_print_screen screen, const Screen_place place) -> float3 {
    constexpr int side = int(imaging_screen_tile_side);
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

inline auto Plate_tone::ruled(const float gained, const float ratio) const -> float {
    const float printed = metal::saturate(level + gained * dot_perimeter(level));
    const float gain = gained * ratio * metal::sqrt(M_PI_F);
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

inline auto imaging_print_screen::density(const float2 along, const float2 across) const -> float {
    const bool lined = mark.growth.x == 0.0F && mark.crossing == 0.0F && grain.dot == 0.0F;
    return lined ? metal::length(across) : metal::sqrt(0.5F * (metal::length_squared(along) + metal::length_squared(across)));
}

static inline auto screen_resolved(const float cells_per_texel) -> float { return 1.0F - metal::smoothstep(0.25F, 0.5F, cells_per_texel); }

inline auto imaging_print_screen::contrast(const float scattered) const -> float { return ruling > 0.0F ? metal::exp(-math_tau * scattered * ruling / meters_per_inch) : 0.0F; }

inline auto imaging_print_screen::unresolved_contrast(const float scattered, const float texel) const -> float {
    return contrast(scattered) * (1.0F - screen_resolved(ruling / meters_per_inch * texel));
}

template <typename Name>
inline auto imaging_print_screen::held(const float2 cell, const float tone, const uint draw, const Name name) const -> float {
    const bool dark = tone > 0.5F;
    const float share = dark ? 1.0F - tone : tone;
    const auto thinned = [&] {
        const int2 owner = name(int2(dark ? metal::rint(cell) : metal::floor(cell)), dark ? 0.0F : 0.5F).mark;
        const float kept = unit_draws(int4(owner, int(dark), 0), draw).x * least_dot < share ? least_dot : 0.0F;
        return dark ? 1.0F - kept : kept;
    };
    return share < least_dot ? thinned() : tone;
}

inline auto imaging_print_screen::edge(const float order, const float tone, const float slope, const float pitch) const -> float {
    const bool dark = tone > 0.5F;
    const float share = dark ? 1.0F - tone : tone;
    const float depth = dark ? 1.0F - order : order;
    const float axes = grain.dot > 0.0F ? 2.0F : metal::clamp(mark.growth.x + mark.growth.y, 1.0F, 2.0F);
    const auto radius = [&](const float area) { return pitch * (axes > 1.0F ? metal::sqrt(metal::max(area, 0.0F) * M_1_PI_F) : 0.5F * area); };
    const float half_width = radius(share);
    const float out = safe_div(axes * depth, slope, INFINITY);
    const float away = metal::min(out, radius(depth));
    const float covered = metal::saturate(metal::min(away + 0.5F, half_width) - metal::max(away - 0.5F, -half_width)) * (axes > 1.0F ? 2.0F * half_width : 1.0F);
    const float distance = depth > 0.0F && metal::isfinite(out) ? metal::clamp(out * (1.0F - metal::powr(share / depth, 1.0F / axes)), -pitch, pitch) : metal::copysign(pitch, depth - share);
    const float outside = half_width >= 0.5F ? distance : covered > 0.0F ? 0.5F - covered : metal::max(0.5F, away - half_width);
    return dark ? -outside : outside;
}

inline auto Plate_tone::cut(const float radius, const float texel) const -> float {
    const float mean = 0.5F - level;
    const float reach = metal::max(radius / texel, 0.5F);
    const float ratio = metal::min(safe_div(metal::abs(mean), metal::length(slope) * texel * reach, INFINITY), 1.0e+4F);
    const float within = ratio * metal::powr(1.0F + metal::powr(ratio, 1.4F), -1.0F / 1.4F);
    return metal::copysign(reach, mean) * (mean == 0.0F ? 0.0F : metal::abs(mean) > 0.499F && radius > 0.5F * texel ? depth_of_solid : within);
}

template <typename Threshold>
[[gnu::always_inline]] static inline auto screened_edge(
    const imaging_print_screen screen, const Threshold threshold, const float2 point, const Plate_tone tone, const float texel, const uint field, const Screen_bend bend, const float allowed)
    -> float {
    const bool ruled = screen.mark.growth.x == 0.0F && screen.mark.crossing == 0.0F && metal::all(screen.heading() == int2(1, 0));
    const auto screened = [&] {
        const Screen_place place = screen.place(point, tone, field, bend);
        const float cells = metal::max(metal::length(place.along), metal::length(place.across)) * texel;
        const float resolved = screen_resolved(cells);
        const float frequency = screen.ruling / meters_per_inch;
        const float row = frequency / screen.lattice.aspect;
        const float ratio = screen.density(place.along, place.across) / screen.density(float2(frequency, -screen.lattice.stagger * row), float2(0.0F, row));
        const bool even = allowed == 0.0F || metal::abs(ratio - 1.0F) < 1.0e-3F;
        const float level = even ? tone.level : tone.ruled(allowed * frequency, ratio);
        const auto edge = [&] {
            const float pitch = 1.0F / cells;
            const Screen_names names{bend.numbers, place, screen.heading(), float2(screen.phase)};
            const float held = screen.held(place.cell, ruled ? bend.rows.evened(level) : level, field, names);
            const float3 order = threshold(place, names);
            const float slope = metal::length(order.y * place.along + order.z * place.across) * texel;
            return held <= 0.0F ? pitch : held >= 1.0F ? -pitch : screen.edge(order.x, held, slope, pitch);
        };
        const float mean = 0.5F - metal::mix(tone.level, level, screen_resolved(frequency * texel));
        return resolved > 0.0F ? metal::mix(mean, edge(), resolved) : mean;
    };
    return screen.ruling > 0.0F ? screened() : tone.cut(screen.tool, texel);
}

[[gnu::always_inline]] static inline auto screened_coverage(const imaging_print_screen screen, const float edge, const float inside, const float gained, const float texel, const float band) -> float {
    const float cells = screen.ruling / meters_per_inch * texel;
    const float tone = 0.5F - edge;
    const float mean = metal::saturate(tone + gained / texel * cells * dot_perimeter(metal::saturate(tone)));
    return metal::mix(mean, shape_coverage(inside, band), screen_resolved(cells));
}

// --- [MARKS]

static inline auto raster_pitch(const imaging_print_raster raster) -> float2 { return meters_per_inch / float2(raster.resolution); }

template <typename Printed>
static inline auto marks_edge(const imaging_print_raster raster, const float2 point, const uint2 extent, const Printed printed) -> float4 {
    const float2 pitch = raster_pitch(raster);
    const float radius = 0.5F * raster.dot;
    const float2 needed = metal::ceil((radius + raster.coalescence + raster.wander) / pitch);
    const int2 reach = int2(metal::select(float2(0.0F), metal::min(needed, float(imaging_print_limit_reach)), needed > 0.0F));
    const int2 home = int2(metal::floor(point / pitch));
    const int2 side = 2 * reach + 1;
    const int2 first(int(raster.origin.x), int(raster.origin.y));
    const auto nearer = [&](const uint index, const float4 held) {
        const int2 at = home + int2(int(index) % side.x, int(index) / side.x) - reach;
        const auto marked = [&] {
            const float2 drawn = raster.wander > 0.0F ? raster.wander * normal_draws(int4(at, 0, 0), raster.seed).xy : float2(0.0F);
            const uint passes = metal::max(raster.passes, 1U);
            const uint row = uint(at.y) + uint(at.x) % passes * (raster.band / passes);
            const float pass = raster.band > 0U ? raster.banding * float(row / raster.band & 1U) : 0.0F;
            const uint element = raster.band > 0U ? row % raster.band : uint(at.x);
            const bool works = raster.dropout == 0.0F || unit_draws(int4(int(element), 0, 1, 0), raster.seed).x >= raster.dropout;
            const float2 center = (float2(at) + 0.5F) * pitch + drawn + float2(0.0F, pass);
            const float2 offset = point - center;
            const float4 on = printed(uint2(at - first));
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
        return metal::all(at >= first && at < first + int2(extent)) ? marked() : held;
    };
    return fold(Steps<(2U * imaging_print_limit_reach + 1U) * (2U * imaging_print_limit_reach + 1U)>(uint(side.x * side.y)), float4(metal::max(pitch.x, pitch.y)), nearer);
}

#endif
