#pragma once

#include "graphics/imaging/color/luminance.h"
#include "graphics/imaging/color/measures.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifndef __METAL_VERSION__
#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { measured_tile_side = 64, measured_group_side = 16, measured_columns = 7, measured_part_words = 28 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Sample_region {
    int32_t left;
    int32_t top;
    int32_t right;
    int32_t bottom;
} Sample_region;

typedef enum __attribute__((enum_extensibility(closed))) imaging_measurement_role : uint32_t {
    imaging_measurement_role_picture,
    imaging_measurement_role_other MEANING("Picture a difference is taken against, with the extent of the first"),
    imaging_measurement_role_selection MEANING("Share of each pixel that counts, in red, from a picture of any size"),
    imaging_measurement_role_ranks MEANING("Limits of the bands, a texel for each share. Found in the picture where the caller holds none"),
    imaging_measurement_role_readings MEANING("A row for each reading, with the columns of Measured_column or the one it names"),
    imaging_measurement_role_followed MEANING("The same table, held steady over time")
} imaging_measurement_role;

typedef enum __attribute__((enum_extensibility(closed))) imaging_reading : uint32_t {
    imaging_reading_measures MEANING("The four measures, one to a lane. A pixel that lacks one of them, as a gray lacks a hue, is left out"),
    imaging_reading_turns MEANING(
        "Cosine and sine of the first measure, which goes around once from 0 to 1 as a hue does, then the third and the fourth. The direction of the mean is the mean hue, and "
        "its length says how far the hues agree"),
    imaging_reading_clipping MEANING("1 for each channel outside the limits, then 1 where any is"),
    imaging_reading_difference MEANING("Greatest error of a channel against the second picture, sum of the three errors, sum of their squares, sum of the squares of the second picture"),
    imaging_reading_slope MEANING("Rise of the first measure to the right and up, each times the length of the slope, that length squared, and the steeper of the two rises. The first two over the "
                                  "third are the slope weighed by its own length")
} imaging_reading;

typedef enum __attribute__((enum_extensibility(closed))) Measured_band : uint32_t {
    measured_band_none,
    measured_band_limits MEANING("The ranged measure from the low limit to the high one, or all but what lies between them where the low one is above"),
    measured_band_ranks MEANING("The same with both limits read from the first row of the table of ranks")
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
    imaging_reading reading;
    imaging_measures measures;
    imaging_measure ranged MEANING("Measure a band and the power of the weight are taken of. A pixel that lacks it is left out");
    metal_pixel_alpha alpha MEANING("How the pictures hold color. Every measure is taken from straight color");
    Light_weights light;
    uint32_t stops MEANING("1 for the base-2 logarithm of every lane that is no cosine or sine");
    float floor MEANING("Least value a logarithm is taken of");
    packed_float2 limits MEANING("A channel is clipped below the first and from the second on");
    Sample_region region MEANING("Pixels measured");
    Sample_region center MEANING("Pixels that keep their whole weight");
    float surround MEANING("Share of the weight taken from the rest of the region");
    Measured_band band;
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
    uint32_t row MEANING("Row of the table this reading takes");
    Measured_column column MEANING("Column written alone, its last lane replaced by the weight, where the table is one texel wide");
} Imaging_measured;

typedef struct Imaging_followed {
    float elapsed MEANING("Seconds since the last frame, 0 or less to take the new readings at once");
    float rise MEANING("Seconds to cover 63% of a rise");
    float fall MEANING("Seconds to cover 63% of a fall");
    float least MEANING("Least value held");
    float most MEANING("Greatest value held");
    uint32_t picture MEANING("1 for a picture of any size whose alpha is its weight, 0 for a table of readings");
} Imaging_followed;

#ifndef __METAL_VERSION__
typedef struct imaging_measurement {
    const Imaging_measured* _Nonnull rows MEANING("Readings of one picture, each into the row of its place in this list");
    size_t row_count;
    const float* _Nullable shares MEANING(
        "Shares of the pixels of the first reading, by the measure it ranges over, from 0 for the least to 1 for the greatest. The ranks of a band name their places here");
    size_t share_count;
    const Imaging_followed* _Nullable followed MEANING("Null for the readings of this frame alone");
    uint32_t single MEANING("1 for a table one texel wide, which holds the column each reading names with its weight in alpha. 0 for every column");
} imaging_measurement;
#endif

static_assert(sizeof(Sample_region) == 16U && alignof(Sample_region) == 4U);
static_assert(sizeof(Imaging_measured) == 144U && alignof(Imaging_measured) == 4U);
static_assert(sizeof(Imaging_followed) == 24U && alignof(Imaging_followed) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
[[gnu::nothrow]] MEANING("Passes that read a picture into a table of means, spreads, extremes and places, and hold that table steady over time") size_t
    imaging_measurement_plan(const imaging_measurement* _Nonnull measurement, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

static inline uint32_t measured_tiles(const uint32_t side) { return side == 0U ? 1U : (side + measured_tile_side - 1U) / measured_tile_side; }

static inline uint32_t measured_scratch_bytes(const uint32_t width, const uint32_t height) { return (4U + measured_tiles(width) * measured_tiles(height) * measured_part_words) * 4U; }

#ifdef __cplusplus
}
#endif
#endif
