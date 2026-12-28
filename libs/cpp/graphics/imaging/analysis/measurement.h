#pragma once

#include "graphics/imaging/color/luminance.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { measured_tile_side = 64, measured_group_side = 16, measured_columns = 7, measured_part_words = 28 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Sample_region {
    int32_t left;
    int32_t top;
    int32_t right;
    int32_t bottom;
} Sample_region;

typedef enum __attribute__((enum_extensibility(closed))) Measured_quantity : uint32_t {
    measured_quantity_color MEANING("Red, green, blue and light"),
    measured_quantity_light MEANING("Light, greatest channel, least channel and the spread between those two"),
    measured_quantity_clipping MEANING("1 for each channel outside the limits, then 1 where any is"),
    measured_quantity_difference MEANING("Greatest error of a channel against the second picture, sum of the three errors, sum of their squares, sum of the squares of the second picture"),
    measured_quantity_slope MEANING("Rise of light to the right and up, each times the length of the slope, that length squared, and the steeper of the two rises. The first two over the third are "
                                    "the slope weighed by its own length")
} Measured_quantity;

typedef enum __attribute__((enum_extensibility(closed))) Measured_band : uint32_t {
    measured_band_none,
    measured_band_limits MEANING("Light from the least to the greatest stated"),
    measured_band_ranks MEANING("Light between two texels of the first row of the table of ranks")
} Measured_band;

typedef enum __attribute__((enum_extensibility(closed))) Measured_column : uint32_t {
    measured_column_mean,
    measured_column_deviation MEANING("Standard deviation of each lane"),
    measured_column_least,
    measured_column_greatest,
    measured_column_amount MEANING("Weight, pixels with any weight, and the share of the region's pixels they are"),
    measured_column_place MEANING("Middle of the weight across and down, then its deviation across and down, in shares of the picture"),
    measured_column_peak MEANING("Place across and down of the greatest first lane, in shares of the picture, its value and its weight")
} Measured_column;

typedef struct Imaging_measured {
    Measured_quantity quantity;
    metal_pixel_alpha alpha MEANING("How the pictures hold color. Every quantity is taken from straight light");
    Light_weights light MEANING("Light of a pixel");
    uint32_t greatest MEANING("1 to take the greatest channel as the light of a pixel in place of those shares");
    uint32_t stops MEANING("1 for the base-2 logarithm of every lane");
    float floor MEANING("Least value a logarithm is taken of, and least light a band starts from");
    packed_float2 limits MEANING("A channel is clipped below the first and from the second on");
    Sample_region region MEANING("Pixels measured");
    Sample_region center MEANING("Pixels that keep their whole weight");
    float surround MEANING("Share of the weight taken from the rest of the region");
    Measured_band band;
    float low;
    float high;
    uint32_t low_rank MEANING("Texel of the table that holds the least light kept");
    uint32_t high_rank;
    uint32_t excess MEANING("1 to weigh light by how far it stands above the least kept");
    float gain MEANING("Weight of a pixel whose powers are both 1. 0 with an offset of 0 counts every pixel alike");
    float light_power MEANING("Exponent of the light in the weight, 0 to leave it out");
    float chroma_power MEANING("Exponent of the spread between the channels, 0 to leave it out");
    float offset MEANING("Weight added to every pixel. A sum below 0 counts as 0");
    uint32_t coverage MEANING("1 to weigh a pixel by its coverage, 0 to count alike every pixel with any");
    uint32_t row MEANING("Row of the table this reading takes");
    Measured_column column MEANING("Column written alone, its last lane replaced by the weight, where the table is one texel wide");
} Imaging_measured;

typedef struct Imaging_followed {
    float elapsed MEANING("Seconds since the last frame, 0 or less to take the new readings at once");
    float rise MEANING("Seconds to cover 63% of a rise");
    float fall MEANING("Seconds to cover 63% of a fall");
    float least MEANING("Least value held");
    float most MEANING("Greatest value held");
} Imaging_followed;

static_assert(sizeof(Sample_region) == 16U && alignof(Sample_region) == 4U);
static_assert(sizeof(Imaging_measured) == 128U && alignof(Imaging_measured) == 4U);
static_assert(sizeof(Imaging_followed) == 20U && alignof(Imaging_followed) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
static inline uint32_t measured_tiles(const uint32_t side) { return side == 0U ? 1U : (side + measured_tile_side - 1U) / measured_tile_side; }

static inline uint32_t measured_scratch_bytes(const uint32_t width, const uint32_t height) { return (4U + measured_tiles(width) * measured_tiles(height) * measured_part_words) * 4U; }
#endif
