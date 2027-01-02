#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/imaging/color/measures.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/pixel_format.h"
#include "graphics/shading/primitives.h"

#ifndef __METAL_VERSION__
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_measured_columns = 7 };

enum : uint32_t { imaging_measurement_row_limit = 1U << 14U, imaging_ranks_limit = 1U << 8U, imaging_palette_limit = 1U << 8U, imaging_palette_turn_limit = 1U << 6U };

enum : uint32_t { imaging_scope_limit = 8U, imaging_scope_planes = 4U, imaging_scope_most_marks = 256U, imaging_scope_most_bins = 65536U };

enum : uint32_t { imaging_tile_threads = 1U << 10U, imaging_tile_most_pixels = 1U << 27U, imaging_patch_most_taps = 64U, imaging_digest_words = 4U, imaging_whole_longest_side = 65535U };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [ROLES]

typedef enum __attribute__((enum_extensibility(open))) imaging_measurement_role : uint32_t {
    imaging_measurement_role_picture,
    imaging_measurement_role_other MEANING("Picture a difference is taken against, with the extent of the first, or whole and of any size where an alignment places it"),
    imaging_measurement_role_selection MEANING("Share of each pixel that counts, in red, from a picture of any size"),
    imaging_measurement_role_quantities
    MEANING("The first three lanes of the first reading, and its weight in alpha, at each pixel or at as many as the measurement samples. Ranks in lanes and palettes are taken from it"),
    imaging_measurement_role_readings MEANING("A row for each reading, with the columns of imaging_measured_column"),
    imaging_measurement_role_followed MEANING("The same table, held steady over time"),
    imaging_measurement_role_ranks
    MEANING("A texel for each share: the value or the lanes found there, and the number of pixels ranked in alpha. A band takes its limits from it, found in the picture where the caller holds none"),
    imaging_measurement_role_scores
    MEANING("For each pixel, the value of a normal distribution at the place it holds among all of them, for each lane of the first reading. Equals share the mean of the places they hold"),
    imaging_measurement_role_palette
    MEANING("Two rows with a texel for each color. The first holds the color and its share of the picture, the second the middle of its pixels across and down, in shares of the "
            "picture, and their weight in alpha"),
    imaging_measurement_role_entries MEANING("The colors alone, opaque, to paint a picture in. One that no pixel took is the color most of them took"),
    imaging_measurement_role_labels MEANING("For each pixel the place of its color in the palette and its own place in shares of the picture, below 0 in red where it does not count"),
    imaging_measurement_role_tallies MEANING("Buffer of the whole counts of every scope, one after the other, each plane by plane and row by row"),
    imaging_measurement_role_drawing MEANING("The first scope drawn from its counts"),
    imaging_measurement_role_counts MEANING("The whole counts of the first scope as a picture of its bins, a plane to a lane"),
    imaging_measurement_role_cells MEANING("For each pixel the bin of the first scope it falls in, a plane to a lane, below 0 where a plane does not count it"),
    imaging_measurement_role_tones MEANING("Level at the low and at the high share of each tile, in red and green, with 1 in alpha where a tile holds a pixel that counts"),
    imaging_measurement_role_patches MEANING("Mean of the first three lanes of the first reading in each patch, and the weight of its reads in alpha"),
    imaging_measurement_role_sums MEANING("The picture as it is stored, added up along its lines"),
    imaging_measurement_role_digest MEANING("Buffer of four words that tell the texels of one picture from those of another, whatever its reading"),
    imaging_measurement_role_score_values MEANING("Values that 1024 even steps of a score from -4 to 4 stand for, in one row, which leads scores back to what was measured"),
    imaging_measurement_role_beside MEANING("Drawing of the second scope, then its counts and its cells, and the same three for each scope after it, as imaging_scope_role names them")
} imaging_measurement_role;

// --- [READINGS]

typedef enum __attribute__((enum_extensibility(closed))) imaging_reading : uint32_t {
    imaging_reading_measures MEANING("The four measures, one to a lane. A pixel that lacks one of them, as a gray lacks a hue, is left out"),
    imaging_reading_turns
    MEANING("Cosine and sine of the first measure, which goes around once from 0 to 1 as a hue does, then the third and the fourth. The direction of the mean is the mean hue, and "
            "its length says how far the hues agree"),
    imaging_reading_clipping MEANING("1 for each channel outside the limits, then 1 where any is"),
    imaging_reading_difference MEANING("Greatest error of a channel against the second picture, sum of the three errors, sum of their squares, sum of the squares of the second picture"),
    imaging_reading_slope MEANING("Rise of the first measure to the right and up, each times the length of the slope, that length squared, and the steeper of the two rises. The first two over the "
                                  "third are the slope weighed by its own length. No pixel beyond the region or the selection is read, so a region gives what a crop of it does"),
    imaging_reading_errors MEANING("Error of each channel against the second picture, then the greatest amount of a channel in either")
} imaging_reading;

typedef enum __attribute__((enum_extensibility(closed))) imaging_measured_band : uint32_t {
    imaging_measured_band_none,
    imaging_measured_band_limits MEANING("The ranged measure from the low limit to the high one, or all but what lies between them where the low one is above"),
    imaging_measured_band_ranks MEANING("The same with both limits read from the first row of the table of ranks")
} imaging_measured_band;

typedef enum __attribute__((enum_extensibility(closed))) imaging_measured_column : uint32_t {
    imaging_measured_column_mean,
    imaging_measured_column_deviation MEANING("Standard deviation of each lane"),
    imaging_measured_column_least,
    imaging_measured_column_greatest,
    imaging_measured_column_amount MEANING("Weight, pixels with any weight, the share of the region's pixels they are, and the share of the region read so far, 1 once every part of a picture was"),
    imaging_measured_column_place MEANING("Middle of the weight across and down, then its deviation across and down, in shares of the picture"),
    imaging_measured_column_peak MEANING("Place across and down of the greatest first lane, in shares of the picture, its value and its weight")
} imaging_measured_column;

typedef struct imaging_measured {
    imaging_reading reading;
    imaging_measures measures;
    imaging_measure ranged MEANING("Measure a band and the power of the weight are taken of. A pixel that lacks it is left out");
    shading_color_alpha alpha MEANING("How the pictures hold color. Every measure is taken from straight color");
    imaging_light_weights light;
    uint32_t stops MEANING("1 for the base-2 logarithm of every lane that is no cosine or sine");
    float floor MEANING("Least value a logarithm is taken of");
    packed_float2 limits MEANING("A channel is clipped below the first and from the second on");
    shading_sample_region region MEANING("Pixels measured, counted over the whole picture, all 0 for every one");
    shading_sample_region center MEANING("Pixels that keep their whole weight, all 0 for every one");
    float surround MEANING("Share of the weight taken from the rest of the region");
    imaging_measured_band band;
    float low;
    float high;
    uint32_t low_rank MEANING("Texel of the table that holds the low limit");
    uint32_t high_rank;
    uint32_t excess MEANING("1 to weigh a pixel by how far it stands above the low limit");
    float gain MEANING("Weight of a pixel whose powers are both 1. 0 with an offset of 0 counts every pixel alike");
    float ranged_power MEANING("Exponent of the ranged measure in the weight, 0 to leave it out");
    float chroma_power MEANING("Exponent of the spread between the channels, 0 to leave it out");
    float offset MEANING("Weight added to every pixel. A sum below 0 counts as 0");
    uint32_t coverage MEANING("1 to weigh a pixel by its coverage, 0 to count alike every pixel with any");
    imaging_measured_column column MEANING("Column written alone, its last lane replaced by the weight, where the table is one texel wide");
} imaging_measured;

typedef struct imaging_followed {
    float elapsed MEANING("Seconds since the last frame, 0 or less to take the new readings at once");
    float rise MEANING("Seconds to cover 63% of a rise");
    float fall MEANING("Seconds to cover 63% of a fall");
    float least MEANING("Least value held");
    float most MEANING("Greatest value held");
    uint32_t picture MEANING("1 for a picture of any size whose alpha is its weight, 0 for a table of readings");
} imaging_followed;

// --- [RANKS]

typedef enum __attribute__((enum_extensibility(closed))) imaging_ranks_order : uint32_t {
    imaging_ranks_order_ranged MEANING("Pixels rank by the measure the first reading ranges over, as its bands do"),
    imaging_ranks_order_first MEANING("Pixels rank by the first lane of that reading"),
    imaging_ranks_order_greatest MEANING("Pixels rank by the greatest of its first three lanes")
} imaging_ranks_order;

// --- [PALETTES]

typedef struct imaging_palette {
    uint32_t count PARAMETER(parameter_unit_one, 1U, imaging_palette_limit, "Colors to find");
    uint32_t turns PARAMETER(parameter_unit_one,
        1U,
        imaging_palette_turn_limit,
        "Times each color moves to the mean of the pixels nearest it. It starts from the pixels at even steps of light, and where no pixel is nearest it, it goes to the one farthest from them all")
        USUAL(8U, 24U);
    uint32_t perceived MEANING("1 to compare colors as they are seen, in Oklab, 0 to compare them as they are stored");
    shading_color_gamut gamut MEANING("Primaries of the linear light the colors are seen in");
} imaging_palette;

// --- [SCOPES]

typedef enum __attribute__((enum_extensibility(closed))) imaging_scope_kind : uint32_t {
    imaging_scope_kind_histogram MEANING("Levels across in one row of bins, a plane for each lane"),
    imaging_scope_kind_waveform MEANING("Place in the picture across and levels up, a plane for each lane"),
    imaging_scope_kind_plane MEANING("Colors where a map puts them, as in a vectorscope or a chromaticity diagram, all in one plane")
} imaging_scope_kind;

typedef struct imaging_scope_levels {
    uint32_t stops MEANING("1 to lay a value out by its stops above the start, 0 by its amount above it, as for a picture held in a code");
    float start MEANING("Value at the low end, above 0 where levels are stops");
    float bins MEANING("Bins for each stop, or for each unit of a value");
    float toe MEANING("Stops given to what lies from 0 up to the start, laid out evenly");
} imaging_scope_levels;

typedef struct imaging_scope {
    imaging_scope_kind kind;
    uint32_t columns PARAMETER(parameter_unit_one, 1, imaging_scope_most_bins, "Bins across") USUAL(256, 1024);
    uint32_t rows PARAMETER(parameter_unit_one, 1, imaging_scope_most_bins, "Bins up, 1 for a histogram") USUAL(1, 1024);
    uint32_t planes PARAMETER(parameter_unit_one, 1, imaging_scope_planes, "Lanes counted, from the first on. 1 for a map");
    imaging_scope_levels levels;
    packed_float4x4 to_plane MEANING("Red, green, blue and 1 to a place on the plane, across and up from 0 to 1 after division by the last component");
    uint32_t seed SEED("Draw that rounds the weight of each pixel to whole counts, up or down by chance, so that the sum stays right");
    imaging_measured pixels MEANING("Pixels counted, what each plane counts of them and how often a pixel counts. A lane a pixel lacks leaves it out of that plane alone");
} imaging_scope;

typedef struct imaging_scope_mark {
    packed_float3 from MEANING("Color at one end, in the numbers the picture holds");
    packed_float3 to;
    packed_float2 from_place MEANING("Place in the picture of that color, in shares across and down");
    packed_float2 to_place;
    float width MEANING("Pixels across the line, or across the dot where both ends are one color");
    packed_float4 ink MEANING("Light it lays over the plot, premultiplied");
} imaging_scope_mark;

typedef struct imaging_scope_drawing {
    imaging_scope scope;
    float pixels MEANING("Pixels the picture was counted over");
    float gain MEANING("Height of a histogram bar or strength of a trace where the pixels spread evenly over the bins");
    float fill PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the ink laid under the curve of a histogram");
    float width MEANING("Pixels across the curve of a histogram");
    uint32_t apart MEANING("1 for a panel to each inked plane side by side, 0 to lay the planes over each other");
    uint32_t marks MEANING("Marks to draw, at most 256");
    packed_float4 inks MEANING("Light a full trace of each plane adds, premultiplied. One with no coverage leaves its plane out")[4];
    packed_float4 ground MEANING("Light behind the plot, premultiplied");
} imaging_scope_drawing;

// --- [CELLS]

typedef struct imaging_tiles {
    uint32_t columns PARAMETER(parameter_unit_one, 1, imaging_pixel_maximum_texture_side, "Tiles across the region of the first reading") USUAL(4, 32);
    uint32_t rows PARAMETER(parameter_unit_one, 1, imaging_pixel_maximum_texture_side, "Tiles down that region") USUAL(4, 32);
    float low PARAMETER(parameter_unit_one,
        0.0F,
        1.0F,
        "Share of the pixels of a tile below its low level. 0 with 1 for the high one gives the exact ends. Anything between finds one of 63 even steps of display code from "
        "black to white, which go on to 100 times its light");
    float high PARAMETER(parameter_unit_one, 0.0F, 1.0F, "The same for its high level");
} imaging_tiles;

typedef struct imaging_patches {
    packed_float4x4 homography MEANING("Place on the chart, from 0 to 1 across and down, to pixels");
    uint32_t columns PARAMETER(parameter_unit_one, 1, imaging_pixel_maximum_texture_side, "Patches along a row of the chart") USUAL(6, 14);
    uint32_t rows PARAMETER(parameter_unit_one, 1, imaging_pixel_maximum_texture_side, "Rows of patches") USUAL(4, 10);
    int32_t taps_across MEANING("Pixels read across the middle of a patch, at most 64");
    int32_t taps_down;
    packed_float2 sides MEANING("Pixels along the sides of the chart, right and down");
} imaging_patches;

// --- [SUMS]

typedef struct imaging_running_sum {
    uint32_t upright MEANING("1 to add down the columns, 0 to add along the rows");
    uint32_t exclusive MEANING("1 to leave a texel out of its own sum");
    uint32_t whole MEANING("1 for the sum of each line alone, one texel to a line and those past 16384 beside them, 0 for the sum up to each texel");
} imaging_running_sum;

// --- [MEASUREMENT]

typedef struct imaging_part {
    shading_kernel_origin origin SUPPLIED("Pixel of the whole picture at the first pixel of the one given");
    shading_kernel_origin whole SUPPLIED("Pixels of the whole picture, 0 where the one given is all of it");
    shading_sample_region counted SUPPLIED("Pixels of the whole this part answers for, all 0 for every one given. A slope needs its neighbors, so parts then overlap by a pixel "
                                           "at least and each counts its own");
} imaging_part;

#ifndef __METAL_VERSION__

typedef struct imaging_ranks {
    const float* _Nonnull COUNTED_BY(count) shares MEANING("Shares of the ranked pixels, from 0 for the least to 1 for the greatest. The ranks of a band name their places here");
    size_t count PARAMETER(parameter_unit_one, 1, imaging_ranks_limit, "Shares in the list");
    imaging_ranks_order order;
    uint32_t lanes MEANING("1 for the first three lanes of the pixel at each share, 0 for the value it ranks by");
} imaging_ranks;

typedef struct imaging_scope_view {
    imaging_scope_drawing drawing MEANING("Its pixels and marks follow from the region of the scope and the list below");
    const imaging_scope_mark* _Nullable COUNTED_BY(mark_count) marks MEANING("Graticule, skin line and gamut edges, drawn in order");
    size_t mark_count PARAMETER(parameter_unit_one, 0, imaging_scope_most_marks, "Marks in the list");
    uint32_t width MEANING("Pixels of the drawing");
    uint32_t height;
} imaging_scope_view;

typedef struct imaging_measurement {
    const imaging_measured* _Nonnull COUNTED_BY(row_count) rows
        MEANING("Readings of one picture, each into the row of its place in this list. Ranks, scores, palettes, tiles and patches are taken of the first");
    size_t row_count;
    uint32_t single MEANING("1 for a table one texel wide, which holds the column each reading names with its weight in alpha. 0 for every column");
    const imaging_followed* _Nullable followed;
    const imaging_ranks* _Nullable ranks;
    const imaging_palette* _Nullable palette;
    const imaging_scope_view* _Nullable COUNTED_BY(scope_count) scopes MEANING("Scopes of the picture, all counted as each pixel is read once");
    size_t scope_count;
    const imaging_tiles* _Nullable tiles;
    const imaging_patches* _Nullable patches;
    const imaging_running_sum* _Nullable sum;
    packed_float3x2 alignment MEANING("Place in the picture to place in the other one, both from 0 to 1, for differences and errors of what lies elsewhere there. All 0 for the same pixel");
    uint32_t samples MEANING("Most pixels the quantities, a palette and ranks in lanes are taken of, spread evenly over the picture, 0 for all. A picture and its parts take the same ones");
    imaging_part part MEANING("Place of a part of a picture too large to hold. Its stream holds one picture. Each part, in any order, is asked for the same and answers for all of them so far");
} imaging_measurement;

#endif

static_assert(sizeof(imaging_measured) == 140U && alignof(imaging_measured) == 4U);
static_assert(sizeof(imaging_followed) == 24U && alignof(imaging_followed) == 4U);
static_assert(__builtin_offsetof(imaging_palette, gamut) == 12U);
static_assert(sizeof(imaging_scope_levels) == 16U && sizeof(imaging_scope) == 240U && alignof(imaging_scope) == 4U && __builtin_offsetof(imaging_scope, pixels) == 100U);
static_assert(sizeof(imaging_scope_mark) == 60U && sizeof(imaging_scope_drawing) == 344U && alignof(imaging_scope_drawing) == 4U);
static_assert(sizeof(imaging_tiles) == 16U && sizeof(imaging_patches) == 88U && alignof(imaging_patches) == 4U);
static_assert(sizeof(imaging_running_sum) == 12U && alignof(imaging_running_sum) == 4U && sizeof(imaging_part) == 32U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

[[gnu::nothrow]]
MEANING("Passes that answer what a picture holds: readings and their course over time, ranks, scores, a palette, a scope, the tones of tiles, the patches of a chart and a digest. Only the "
        "roles asked for are worked out. A part of a picture answers all but its course over time, scores, tones of tiles and sums that run along a line. A palette and ranks in lanes then need "
        "samples, and any other rank is exact for a picture in halves and at most 1/2048 of itself too low for another")
size_t imaging_measurement_plan(const imaging_measurement* _Nonnull measurement, SCHEDULING_OUTPUT);

MEANING("Role of the drawing, the counts or the cells of a scope, by its place among the scopes from 0 and the role the first one has") static inline uint32_t imaging_scope_role(
    const uint32_t scope, const imaging_measurement_role role) {
    const uint32_t first = scope == 0U ? STATIC_CAST(uint32_t, imaging_measurement_role_drawing) : STATIC_CAST(uint32_t, imaging_measurement_role_beside) + 3U * (scope - 1U);
    return first + STATIC_CAST(uint32_t, role) - STATIC_CAST(uint32_t, imaging_measurement_role_drawing);
}

static inline uint64_t imaging_scope_bytes(const imaging_scope* _Nonnull scope) { return STATIC_CAST(uint64_t, scope->columns) * scope->rows * scope->planes * sizeof(uint32_t); }

static inline imaging_scope_mark imaging_scope_line(const packed_float3 from, const packed_float3 to, const float first_place, const float last_place, const float width, const packed_float4 ink) {
    const imaging_scope_mark mark = {.from = from, .to = to, .from_place = {first_place, first_place}, .to_place = {last_place, last_place}, .width = width, .ink = ink};
    return mark;
}

static inline imaging_scope_mark imaging_scope_level(const float level, const float width, const packed_float4 ink) {
    const packed_float3 gray = {level, level, level};
    return imaging_scope_line(gray, gray, 0.0F, 1.0F, width, ink);
}

static inline packed_float3 imaging_scope_corner(const uint32_t corner, const float level) {
    const uint32_t turn = corner % 6U;
    const packed_float3 color = {turn < 2U || turn == 5U ? level : 0.0F, turn >= 1U && turn <= 3U ? level : 0.0F, turn >= 3U ? level : 0.0F};
    return color;
}

static inline imaging_scope_mark imaging_scope_edge(const uint32_t side, const float level, const float width, const packed_float4 ink) {
    return imaging_scope_line(imaging_scope_corner(side, level), imaging_scope_corner(side + 1U, level), 0.5F, 0.5F, width, ink);
}

static inline imaging_scope_mark imaging_scope_skin(const float gray, const float width, const packed_float4 ink) {
    const float reach = 0.4F * gray / 0.5F;
    const packed_float3 neutral = {gray, gray, gray};
    const packed_float3 skin = {gray + 0.956F * reach, gray - 0.272F * reach, gray - 1.106F * reach};
    return imaging_scope_line(neutral, skin, 0.5F, 0.5F, width, ink);
}

#ifdef __cplusplus
}
#endif
#endif
