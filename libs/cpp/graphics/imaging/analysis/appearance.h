#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/primitives.h"

#ifndef __METAL_VERSION__
#include <stddef.h>
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : int32_t {
    imaging_appearance_most_colors = 8,
    imaging_appearance_most_octaves = 6,
    imaging_appearance_least_side = 16,
    imaging_appearance_echo_side = 128,
    imaging_appearance_lightness_steps = 24,
    imaging_appearance_chroma_steps = 32,
    imaging_appearance_bins = imaging_appearance_lightness_steps * imaging_appearance_chroma_steps * imaging_appearance_chroma_steps,
    imaging_appearance_turns = 24,
    imaging_appearance_sides = imaging_appearance_most_colors + 1,
    imaging_appearance_comparison_workspace = 2 * imaging_appearance_sides * imaging_appearance_sides + 10 * imaging_appearance_sides + 4 * imaging_appearance_most_colors
};

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct imaging_appearance_color {
    packed_float3 lab MEANING("Oklab lightness, green to red and blue to yellow");
    float share MEANING("Share of the picture near this color");
} imaging_appearance_color;

typedef struct imaging_appearance_octave {
    float contrast MEANING("Deviation of lightness at this size, as a share of the mean lightness");
    float chroma MEANING("Deviation of color at this size, as a share of the mean lightness");
    float sparsity MEANING("Mean over deviation, 0.8 for noise and less for edges and specks");
    float asymmetry MEANING("Above 0 for light marks on a dark ground, below 0 for dark ones");
    float persistence MEANING("Correlation of contrast here with contrast twice the size, high along edges");
    packed_float2 direction MEANING("Second moment of the slopes. Its length says how much one direction leads");
    packed_float2 crossing MEANING("Fourth moment of the slopes. Its length says how square the pattern is");
    float regularity MEANING("Highest echo of the pattern away from itself, near 1 for a repeat");
} imaging_appearance_octave;

typedef struct imaging_appearance_measurement {
    imaging_appearance_color colors MEANING("Colors by falling share")[imaging_appearance_most_colors];
    imaging_appearance_octave octaves MEANING("Statistics from the finest size up, each twice the last")[imaging_appearance_most_octaves];
    uint32_t color_count;
    uint32_t octave_count MEANING("0 for colors stated without a picture");
    float finest MEANING("Wavelength of the first octave as a share of the width of the picture");
    float width PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Real width of the picture, 0 when unknown");
} imaging_appearance_measurement;

typedef struct imaging_appearance_comparison {
    float stops PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Usual difference of exposure between the pictures, 0 to compare colors as they stand") USUAL(0.0F, 2.0F);
    float tint PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Usual difference of tint between the lamps, as a share of one cone's response") USUAL(0.0F, 0.4F);
    float unmatched PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Share of each picture that may go without a match, such as mortar or a window") USUAL(0.0F, 0.5F);
    uint32_t turning MEANING("1 to find the turn that brings the patterns together, 0 to compare them as they stand");
} imaging_appearance_comparison;

typedef struct imaging_appearance_color_difference {
    float distance MEANING("0 for the same colors, 1 for two unrelated materials");
    packed_float3 light MEANING("Light on the second picture over light on the first, in stops for each cone");
    float matches MEANING("Share of the picture in each pair of colors, by rows of the first picture")[imaging_appearance_most_colors * imaging_appearance_most_colors];
} imaging_appearance_color_difference;

typedef struct imaging_appearance_texture_difference {
    float distance MEANING("0 for the same pattern, 1 for two unrelated materials");
    uint32_t compared MEANING("Octaves both pictures hold, 0 when either has no texture");
    float octaves MEANING("Octaves by which the second pattern is coarser. The binary logarithm of the first width in meters when that width is unknown");
    float turn PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Turn that brings the first pattern onto the second");
    float contrast MEANING("Octaves by which the second picture has more contrast");
    float chroma MEANING("Octaves by which its color varies more");
    float edges MEANING("Difference in how sharp and how sided the marks are");
    float direction MEANING("Difference in how the pattern runs, after the turn");
    float regularity MEANING("How much more regular the second pattern is");
} imaging_appearance_texture_difference;

typedef struct imaging_appearance_difference {
    imaging_appearance_color_difference color;
    imaging_appearance_texture_difference texture;
} imaging_appearance_difference;

static_assert(sizeof(imaging_appearance_color) == 16U && alignof(imaging_appearance_color) == 4U);
static_assert(sizeof(imaging_appearance_octave) == 40U && alignof(imaging_appearance_octave) == 4U);
static_assert(sizeof(imaging_appearance_measurement) == 384U && alignof(imaging_appearance_measurement) == 4U);
static_assert(sizeof(imaging_appearance_comparison) == 16U && alignof(imaging_appearance_comparison) == 4U);
static_assert(sizeof(imaging_appearance_color_difference) == 272U && alignof(imaging_appearance_color_difference) == 4U);
static_assert(sizeof(imaging_appearance_texture_difference) == 36U && alignof(imaging_appearance_texture_difference) == 4U);
static_assert(sizeof(imaging_appearance_difference) == 308U && alignof(imaging_appearance_difference) == 4U);
static_assert(imaging_appearance_echo_side * imaging_appearance_echo_side <= imaging_appearance_bins);

#ifndef __METAL_VERSION__
#pragma clang unsafe_buffer_usage begin
#ifdef __cplusplus
extern "C" {
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COLORS]

static inline packed_float3 imaging_appearance_lit(const packed_float3 lab, const packed_float3 light) {
    const packed_float3 cones = shading_cones_of_oklab(lab);
    const packed_float3 lit = {light.x * cones.x, light.y * cones.y, light.z * cones.z};
    return shading_oklab_of_cones(lit);
}

static inline int32_t imaging_appearance_step(const float value, const int32_t steps) {
    return STATIC_CAST(int32_t, __builtin_fminf(__builtin_fmaxf(value, 0.0F) * STATIC_CAST(float, steps), STATIC_CAST(float, steps - 1)));
}

static inline imaging_appearance_color imaging_appearance_grown(const imaging_appearance_color held, const imaging_appearance_color more) {
    const imaging_appearance_color grown = {{held.lab.x + more.share * more.lab.x, held.lab.y + more.share * more.lab.y, held.lab.z + more.share * more.lab.z}, held.share + more.share};
    return grown;
}

static inline imaging_appearance_color imaging_appearance_averaged(const imaging_appearance_color sum) {
    const float share = sum.share > 0.0F ? sum.share : 1.0F;
    const imaging_appearance_color mean = {{sum.lab.x / share, sum.lab.y / share, sum.lab.z / share}, sum.share};
    return mean;
}

static inline int32_t imaging_appearance_nearest(const imaging_appearance_color* _Nonnull const colors, const int32_t count, const packed_float3 lab) {
    int32_t nearest = 0;
    float least = __FLT_MAX__;
    for (int32_t at = 0; at < count; at++) {
        const float apart = shading_oklab_difference(colors[at].lab, lab);
        nearest = apart < least ? at : nearest;
        least = apart < least ? apart : least;
    }
    return nearest;
}

static inline int32_t imaging_appearance_binned(const float* _Nonnull const planes, const ptrdiff_t count, imaging_appearance_color* _Nonnull const bins) {
    const imaging_appearance_color none = {{0.0F, 0.0F, 0.0F}, 0.0F};
    for (int32_t at = 0; at < imaging_appearance_bins; at++) {
        bins[at] = none;
    }
    for (ptrdiff_t at = 0; at < count; at++) {
        const imaging_appearance_color pixel = {{planes[at], planes[count + at], planes[2 * count + at]}, planes[3 * count + at]};
        const int32_t red = imaging_appearance_step(1.25F * pixel.lab.y + 0.5F, imaging_appearance_chroma_steps);
        const int32_t yellow = imaging_appearance_step(1.25F * pixel.lab.z + 0.5F, imaging_appearance_chroma_steps);
        const int32_t bin = (imaging_appearance_step(pixel.lab.x, imaging_appearance_lightness_steps) * imaging_appearance_chroma_steps + red) * imaging_appearance_chroma_steps + yellow;
        bins[bin] = imaging_appearance_grown(bins[bin], pixel);
    }
    int32_t kept = 0;
    for (int32_t at = 0; at < imaging_appearance_bins; at++) {
        const float share = bins[at].share;
        bins[kept] = imaging_appearance_averaged(bins[at]);
        kept = share > 0.0F ? kept + 1 : kept;
    }
    return kept;
}

MEANING("Up to 8 colors that stand for a list of them, by falling share of the whole. Sums has room for as many") static inline int32_t imaging_appearance_gathered(
    const imaging_appearance_color* _Nonnull const bins, const int32_t count, imaging_appearance_color* _Nonnull const colors, imaging_appearance_color* _Nonnull const sums) {
    const imaging_appearance_color none = {{0.0F, 0.0F, 0.0F}, 0.0F};
    const int32_t rounds = 12;
    const float alike = 0.03F;
    int32_t held = 0;
    while (held < imaging_appearance_most_colors && held < count) {
        int32_t farthest = 0;
        float most = -1.0F;
        for (int32_t at = 0; at < count; at++) {
            const float apart = held > 0 ? shading_oklab_difference(colors[imaging_appearance_nearest(colors, held, bins[at].lab)].lab, bins[at].lab) : 1.0F;
            const float worth = bins[at].share * apart * apart;
            farthest = worth > most ? at : farthest;
            most = worth > most ? worth : most;
        }
        colors[held] = bins[farthest];
        held++;
    }
    for (int32_t round = 0; round < rounds; round++) {
        for (int32_t at = 0; at < held; at++) {
            sums[at] = none;
        }
        for (int32_t at = 0; at < count; at++) {
            const int32_t near = imaging_appearance_nearest(colors, held, bins[at].lab);
            sums[near] = imaging_appearance_grown(sums[near], bins[at]);
        }
        for (int32_t at = 0; at < held; at++) {
            colors[at] = sums[at].share > 0.0F ? imaging_appearance_averaged(sums[at]) : colors[at];
            colors[at].share = sums[at].share;
        }
    }
    int32_t from = held;
    while (from > 0) {
        int32_t into = 0;
        from = 0;
        float least = alike;
        for (int32_t at = 1; at < held; at++) {
            const int32_t near = imaging_appearance_nearest(colors, at, colors[at].lab);
            const float apart = shading_oklab_difference(colors[near].lab, colors[at].lab);
            into = apart < least ? near : into;
            from = apart < least ? at : from;
            least = apart < least ? apart : least;
        }
        if (from > 0) {
            colors[into] = imaging_appearance_averaged(imaging_appearance_grown(imaging_appearance_grown(none, colors[into]), colors[from]));
            held--;
            colors[from] = colors[held];
        }
    }
    float total = 0.0F;
    for (int32_t at = 0; at < held; at++) {
        total = total + colors[at].share;
        for (int32_t place = at; place > 0 && colors[place].share > colors[place - 1].share; place--) {
            const imaging_appearance_color larger = colors[place];
            colors[place] = colors[place - 1];
            colors[place - 1] = larger;
        }
    }
    int32_t kept = 0;
    for (int32_t at = 0; at < held; at++) {
        colors[at].share = total > 0.0F ? colors[at].share / total : 0.0F;
        kept = colors[at].share > 0.0F ? kept + 1 : kept;
    }
    return kept;
}

// --- [OCTAVES]

static inline ptrdiff_t imaging_appearance_mirrored(const ptrdiff_t at, const ptrdiff_t count) { return at < 0 ? -at : at >= count ? 2 * count - 2 - at : at; }

static inline void imaging_appearance_smoothed(const float* _Nonnull const source, float* _Nonnull const target, const ptrdiff_t columns, const ptrdiff_t rows, const ptrdiff_t upright) {
    const ptrdiff_t stride = upright != 0 ? columns : 1;
    const ptrdiff_t length = upright != 0 ? rows : columns;
    for (ptrdiff_t row = 0; row < rows; row++) {
        for (ptrdiff_t column = 0; column < columns; column++) {
            const ptrdiff_t place = upright != 0 ? row : column;
            const float* const held = source + row * columns + column;
            const float near = held[(imaging_appearance_mirrored(place - 1, length) - place) * stride] + held[(imaging_appearance_mirrored(place + 1, length) - place) * stride];
            const float far = held[(imaging_appearance_mirrored(place - 2, length) - place) * stride] + held[(imaging_appearance_mirrored(place + 2, length) - place) * stride];
            target[row * columns + column] = 0.375F * held[0] + 0.25F * near + 0.0625F * far;
        }
    }
}

static inline float imaging_appearance_split(float* _Nonnull const plane, float* _Nonnull const band, float* _Nonnull const across, const int32_t columns, const int32_t rows) {
    imaging_appearance_smoothed(plane, across, columns, rows, 0);
    imaging_appearance_smoothed(across, band, columns, rows, 1);
    float power = 0.0F;
    for (int32_t row = 0; row < rows; row++) {
        float sum = 0.0F;
        for (int32_t at = 0; at < columns; at++) {
            const int32_t place = row * columns + at;
            const float low = band[place];
            const float high = plane[place] - low;
            band[place] = high;
            sum = sum + high * high;
            across[place] = low;
        }
        power = power + sum;
    }
    const int32_t half = columns / 2;
    for (int32_t row = 0; row < rows / 2; row++) {
        for (int32_t at = 0; at < half; at++) {
            plane[row * half + at] = across[2 * row * columns + 2 * at];
        }
    }
    return power / STATIC_CAST(float, columns* rows);
}

static inline imaging_appearance_octave imaging_appearance_formed(const float* _Nonnull const band, const int32_t columns, const int32_t rows, const float power) {
    const float deviation = __builtin_sqrtf(power) + __FLT_EPSILON__;
    float size = 0.0F;
    float cube = 0.0F;
    float energy = 0.0F;
    packed_float2 direction = {0.0F, 0.0F};
    packed_float2 crossing = {0.0F, 0.0F};
    for (ptrdiff_t row = 0; row < rows - 1; row++) {
        const float* const line = band + row * columns;
        const float* const next = line + columns;
        float sizes = 0.0F;
        float cubes = 0.0F;
        for (int32_t at = 0; at < columns - 1; at++) {
            const float value = line[at] / deviation;
            const float right = line[at + 1] - line[at] + next[at + 1] - next[at];
            const float down = next[at] - line[at] + next[at + 1] - line[at + 1];
            const float along = right * right - down * down;
            const float aside = 2.0F * right * down;
            const float steep = right * right + down * down;
            const float gentle = steep > 0.0F ? 1.0F / steep : 0.0F;
            sizes = sizes + __builtin_fabsf(value);
            cubes = cubes + value * value * value;
            energy = energy + steep;
            direction.x = direction.x + along;
            direction.y = direction.y + aside;
            crossing.x = crossing.x + (along * along - aside * aside) * gentle;
            crossing.y = crossing.y + 2.0F * along * aside * gentle;
        }
        size = size + sizes;
        cube = cube + cubes;
    }
    const float count = STATIC_CAST(float, (rows - 1) * (columns - 1));
    const float share = energy > 0.0F ? 1.0F / energy : 0.0F;
    const imaging_appearance_octave formed = {
        deviation, 0.0F, size / count, __builtin_tanhf(cube / count), 0.0F, {direction.x * share, direction.y * share}, {crossing.x * share, crossing.y * share}, 0.0F
    };
    return formed;
}

static inline float imaging_appearance_persistence(const float* _Nonnull const fine, const int32_t stride, const float* _Nonnull const coarse, const int32_t columns, const int32_t rows) {
    float ones = 0.0F;
    float others = 0.0F;
    float squares = 0.0F;
    float other_squares = 0.0F;
    float products = 0.0F;
    for (ptrdiff_t row = 0; row < rows; row++) {
        const float* const line = fine + 2 * row * stride;
        for (ptrdiff_t at = 0; at < columns; at++) {
            const float* const cell = line + 2 * at;
            const float one = 0.25F * (__builtin_fabsf(cell[0]) + __builtin_fabsf(cell[1]) + __builtin_fabsf(cell[stride]) + __builtin_fabsf(cell[stride + 1]));
            const float other = __builtin_fabsf(coarse[row * columns + at]);
            ones = ones + one;
            others = others + other;
            squares = squares + one * one;
            other_squares = other_squares + other * other;
            products = products + one * other;
        }
    }
    const float count = STATIC_CAST(float, columns* rows);
    const float spread = (squares - ones * ones / count) * (other_squares - others * others / count);
    return spread > 0.0F ? (products - ones * others / count) / __builtin_sqrtf(spread) : 0.0F;
}

static inline void imaging_appearance_transform(float* _Nonnull const waves, float* _Nonnull const spare, const ptrdiff_t side) {
    float* source = waves;
    float* target = spare;
    for (int32_t axis = 0; axis < 2; axis++) {
        for (ptrdiff_t span = side / 2, stride = side; span > 0; span = span / 2, stride = stride * 2) {
            for (ptrdiff_t wave = 0; wave < span; wave++) {
                const float angle = -3.1415927F * STATIC_CAST(float, wave) / STATIC_CAST(float, span);
                const float cosine = __builtin_cosf(angle);
                const float sine = __builtin_sinf(angle);
                for (ptrdiff_t at = 0; at < stride; at++) {
                    const ptrdiff_t even = 2 * (at + stride * wave);
                    const ptrdiff_t odd = even + 2 * stride * span;
                    const ptrdiff_t sum = 2 * (at + 2 * stride * wave);
                    const ptrdiff_t rest = sum + 2 * stride;
                    const float real = source[even] - source[odd];
                    const float imaginary = source[even + 1] - source[odd + 1];
                    target[sum] = source[even] + source[odd];
                    target[sum + 1] = source[even + 1] + source[odd + 1];
                    target[rest] = real * cosine - imaginary * sine;
                    target[rest + 1] = real * sine + imaginary * cosine;
                }
            }
            float* const read = source;
            source = target;
            target = read;
        }
        for (ptrdiff_t at = 0; at < side * side; at++) {
            const ptrdiff_t turned = 2 * (at % side * side + at / side);
            target[turned] = source[2 * at];
            target[turned + 1] = source[2 * at + 1];
        }
        float* const upright = source;
        source = target;
        target = upright;
    }
}

static inline float imaging_appearance_regularity(const float* _Nonnull const band, const int32_t columns, const int32_t rows, float* _Nonnull const waves) {
    const ptrdiff_t near = 6;
    ptrdiff_t side = imaging_appearance_echo_side;
    while (side > columns || side > rows) {
        side = side / 2;
    }
    const float* const corner = band + (rows - side) / 2 * columns + (columns - side) / 2;
    float mean = 0.0F;
    for (ptrdiff_t at = 0; at < side * side; at++) {
        mean = mean + corner[at / side * columns + at % side];
    }
    mean = mean / STATIC_CAST(float, side* side);
    for (ptrdiff_t at = 0; at < side * side; at++) {
        waves[2 * at] = corner[at / side * columns + at % side] - mean;
        waves[2 * at + 1] = 0.0F;
    }
    float* const spare = waves + 2 * side * side;
    imaging_appearance_transform(waves, spare, side);
    for (ptrdiff_t at = 0; at < side * side; at++) {
        waves[2 * at] = waves[2 * at] * waves[2 * at] + waves[2 * at + 1] * waves[2 * at + 1];
        waves[2 * at + 1] = 0.0F;
    }
    imaging_appearance_transform(waves, spare, side);
    float loudest = 0.0F;
    for (ptrdiff_t at = 0; at < side * side; at++) {
        const ptrdiff_t right = at % side < side / 2 ? at % side : side - at % side;
        const ptrdiff_t down = at / side < side / 2 ? at / side : side - at / side;
        loudest = right * right + down * down > near * near ? __builtin_fmaxf(loudest, waves[2 * at]) : loudest;
    }
    return waves[0] > 0.0F ? loudest / waves[0] : 0.0F;
}

// --- [MEASUREMENT]

static inline uint64_t imaging_appearance_workspace(const uint32_t columns, const uint32_t rows) {
    const uint64_t color = STATIC_CAST(uint64_t, sizeof(imaging_appearance_color) / sizeof(float));
    return STATIC_CAST(uint64_t, 7U) * columns * rows + color * (imaging_appearance_bins + 2U * imaging_appearance_most_colors);
}

static inline packed_float4 imaging_appearance_leveled(const packed_float4* _Nonnull const pixels, float* _Nonnull const planes, const ptrdiff_t count) {
    packed_float4 sum = {0.0F, 0.0F, 0.0F, 0.0F};
    for (ptrdiff_t at = 0; at < count; at++) {
        const packed_float4 pixel = pixels[at];
        const float share = __builtin_fabsf(pixel.x + pixel.y + pixel.z) <= __FLT_MAX__ ? pixel.w : 0.0F;
        const packed_float3 rgb = {share > 0.0F ? pixel.x : 0.0F, share > 0.0F ? pixel.y : 0.0F, share > 0.0F ? pixel.z : 0.0F};
        const packed_float3 lab = shading_oklab_of_cones(shading_oklab_cones(rgb));
        planes[at] = lab.x;
        planes[count + at] = lab.y;
        planes[2 * count + at] = lab.z;
        planes[3 * count + at] = share;
        sum.x = sum.x + share * lab.x;
        sum.y = sum.y + share * lab.y;
        sum.z = sum.z + share * lab.z;
        sum.w = sum.w + share;
    }
    const float covered = sum.w > 0.0F ? sum.w : 1.0F;
    const packed_float4 mean = {sum.x / covered, sum.y / covered, sum.z / covered, sum.w / STATIC_CAST(float, count)};
    return mean;
}

static inline void imaging_appearance_centered(float* _Nonnull const planes, const ptrdiff_t count, const packed_float4 mean) {
    const float level = 1.0F / __builtin_fmaxf(mean.x, 0.1F);
    for (ptrdiff_t at = 0; at < count; at++) {
        const float share = planes[3 * count + at] * level;
        planes[at] = share * (planes[at] - mean.x);
        planes[count + at] = share * (planes[count + at] - mean.y);
        planes[2 * count + at] = share * (planes[2 * count + at] - mean.z);
    }
}

static inline imaging_appearance_measurement imaging_appearance_measured(
    const packed_float4* _Nonnull const pixels, const uint32_t columns, const uint32_t rows, const float width, float* _Nonnull const workspace) {
    imaging_appearance_measurement measured = {};
    if (columns == 0U || rows == 0U) {
        return measured;
    }
    const ptrdiff_t count = STATIC_CAST(ptrdiff_t, columns) * STATIC_CAST(ptrdiff_t, rows);
    float* const planes = workspace;
    float* const across = planes + 4 * count;
    float* const shared = across + 3 * count;
    void* const room = shared;
    imaging_appearance_color* const colors = STATIC_CAST(imaging_appearance_color*, room);
    imaging_appearance_color* const bins = colors + 2 * STATIC_CAST(ptrdiff_t, imaging_appearance_most_colors);
    measured.finest = 4.0F / STATIC_CAST(float, columns);
    measured.width = width;
    const packed_float4 mean = imaging_appearance_leveled(pixels, planes, count);
    const int32_t kept = mean.w > 0.0F ? imaging_appearance_gathered(bins, imaging_appearance_binned(planes, count, bins), colors, colors + imaging_appearance_most_colors) : 0;
    for (int32_t at = 0; at < kept; at++) {
        measured.colors[at] = colors[at];
    }
    measured.color_count = STATIC_CAST(uint32_t, kept);
    imaging_appearance_centered(planes, count, mean);
    float* band = across + count;
    float* finer = band + count;
    int32_t width_left = STATIC_CAST(int32_t, columns);
    int32_t height_left = STATIC_CAST(int32_t, rows);
    int32_t octave = 0;
    while (kept > 0 && octave < imaging_appearance_most_octaves && width_left >= imaging_appearance_least_side && height_left >= imaging_appearance_least_side) {
        const float red = imaging_appearance_split(planes + count, band, across, width_left, height_left);
        const float yellow = imaging_appearance_split(planes + 2 * count, band, across, width_left, height_left);
        const float power = imaging_appearance_split(planes, band, across, width_left, height_left);
        imaging_appearance_octave formed = imaging_appearance_formed(band, width_left, height_left, power);
        formed.contrast = __builtin_sqrtf(power / mean.w);
        formed.chroma = __builtin_sqrtf((red + yellow) / mean.w);
        formed.regularity = imaging_appearance_regularity(band, width_left, height_left, shared);
        if (octave > 0) {
            const float persistence = imaging_appearance_persistence(finer, STATIC_CAST(int32_t, columns >> STATIC_CAST(uint32_t, octave - 1)), band, width_left, height_left);
            measured.octaves[octave - 1].persistence = persistence;
            formed.persistence = persistence;
        }
        measured.octaves[octave] = formed;
        float* const last = finer;
        finer = band;
        band = last;
        width_left = width_left / 2;
        height_left = height_left / 2;
        octave++;
    }
    measured.octave_count = STATIC_CAST(uint32_t, octave);
    return measured;
}

// --- [COLOR_COMPARISON]

static inline float imaging_appearance_moved(const imaging_appearance_color* _Nonnull const lit,
    const imaging_appearance_measurement* _Nonnull const first,
    const imaging_appearance_measurement* _Nonnull const second,
    const float unmatched,
    float* _Nonnull const flow) {
    const int32_t sides = imaging_appearance_sides;
    const float nothing = 1.0e-6F;
    const float refused = 8.0F;
    const int32_t rows = STATIC_CAST(int32_t, first->color_count);
    const int32_t columns = STATIC_CAST(int32_t, second->color_count);
    const ptrdiff_t cells = STATIC_CAST(ptrdiff_t, sides) * sides;
    const ptrdiff_t nodes = 2 * STATIC_CAST(ptrdiff_t, sides);
    float* const costs = flow + cells;
    float* const left = costs + cells;
    float* const level = left + nodes;
    float* const reached = level + nodes;
    void* const room = reached + nodes;
    int32_t* const through = STATIC_CAST(int32_t*, room);
    int32_t* const settled = through + nodes;
    for (int32_t at = 0; at < sides * sides; at++) {
        const int32_t row = at / sides;
        const int32_t column = at % sides;
        flow[at] = 0.0F;
        costs[at] = row < rows && column < columns ? shading_oklab_difference(lit[row].lab, second->colors[column].lab) : row == rows && column == columns ? refused : 0.0F;
    }
    for (int32_t at = 0; at < sides; at++) {
        left[at] = at < rows ? first->colors[at].share : at == rows ? unmatched : 0.0F;
        left[sides + at] = at < columns ? second->colors[at].share : at == columns ? unmatched : 0.0F;
        level[at] = 0.0F;
        level[sides + at] = 0.0F;
    }
    int32_t last = sides;
    for (int32_t step = 0; last >= sides && step < 4 * sides * sides; step++) {
        for (int32_t at = 0; at < 2 * sides; at++) {
            reached[at] = at < sides && left[at] > nothing ? 0.0F : __FLT_MAX__;
            through[at] = -1;
            settled[at] = 0;
        }
        last = 0;
        while (last >= 0 && last < sides) {
            float least = __FLT_MAX__;
            int32_t node = -1;
            for (int32_t at = 0; at < 2 * sides; at++) {
                node = settled[at] == 0 && reached[at] < least ? at : node;
                least = settled[at] == 0 && reached[at] < least ? reached[at] : least;
            }
            last = node < 0 ? -1 : node >= sides && left[node] > nothing ? node : 0;
            for (int32_t at = 0; last == 0 && at < sides; at++) {
                const int32_t other = node < sides ? sides + at : at;
                const int32_t row = node < sides ? node : at;
                const int32_t column = node < sides ? at : node - sides;
                const int32_t cell = row * sides + column;
                const float cost = node < sides ? costs[cell] : -costs[cell];
                const float farther =
                    row > rows || column > columns || settled[other] > 0 || (node >= sides && flow[cell] <= nothing) ? __FLT_MAX__ : least + __builtin_fmaxf(cost + level[node] - level[other], 0.0F);
                through[other] = farther < reached[other] ? node : through[other];
                reached[other] = farther < reached[other] ? farther : reached[other];
            }
            if (node >= 0) {
                settled[node] = 1;
            }
        }
        if (last >= sides) {
            for (int32_t at = 0; at < 2 * sides; at++) {
                level[at] = level[at] + __builtin_fminf(reached[at], reached[last]);
            }
            float moved = left[last];
            int32_t start = last;
            while (through[start] >= 0) {
                const int32_t before = through[start];
                moved = start < sides ? __builtin_fminf(moved, flow[start * sides + before - sides]) : moved;
                start = before;
            }
            moved = __builtin_fminf(moved, left[start]);
            left[start] = left[start] - moved;
            left[last] = left[last] - moved;
            for (int32_t node = last; through[node] >= 0; node = through[node]) {
                const int32_t before = through[node];
                const int32_t cell = node < sides ? node * sides + before - sides : before * sides + node - sides;
                flow[cell] = node < sides ? flow[cell] - moved : flow[cell] + moved;
            }
        }
    }
    float total = 0.0F;
    for (int32_t at = 0; at < sides * sides; at++) {
        total = at / sides < rows && at % sides < columns ? total + flow[at] * costs[at] : total;
    }
    return total / (1.0F - unmatched);
}

static inline packed_float3 imaging_appearance_light(const imaging_appearance_measurement* _Nonnull const first,
    const imaging_appearance_measurement* _Nonnull const second,
    const float* _Nonnull const flow,
    const imaging_appearance_comparison comparison) {
    const float noise = 0.04F;
    const float exposure = noise * 3.0F / (__builtin_fmaxf(comparison.stops, 1.0e-3F) * 0.6931472F);
    const float tint = noise * 3.0F / __builtin_fmaxf(comparison.tint, 1.0e-3F);
    const float own = tint * tint;
    const float shared = (exposure * exposure / 3.0F - own) / 3.0F;
    const float whole = own + 3.0F * shared;
    const packed_float3 red = {1.0F, 0.0F, 0.0F};
    const packed_float3 green = {0.0F, 1.0F, 0.0F};
    const packed_float3 blue = {0.0F, 0.0F, 1.0F};
    packed_float3 sides[4] = {red, green, blue, red};
    float equations[12] = {own + shared, shared, shared, whole, shared, own + shared, shared, whole, shared, shared, own + shared, whole};
    for (int32_t row = 0; row < STATIC_CAST(int32_t, first->color_count); row++) {
        sides[0] = imaging_appearance_lit(first->colors[row].lab, red);
        sides[1] = imaging_appearance_lit(first->colors[row].lab, green);
        sides[2] = imaging_appearance_lit(first->colors[row].lab, blue);
        for (int32_t column = 0; column < STATIC_CAST(int32_t, second->color_count); column++) {
            const float share = flow[row * imaging_appearance_sides + column];
            sides[3] = second->colors[column].lab;
            for (int32_t at = 0; at < 12; at++) {
                const packed_float3 one = sides[at / 4];
                const packed_float3 other = sides[at % 4];
                equations[at] = equations[at] + share * (one.x * other.x + 4.0F * (one.y * other.y + one.z * other.z));
            }
        }
    }
    for (ptrdiff_t pivot = 0; pivot < 3; pivot++) {
        for (ptrdiff_t row = 0; row < 3; row++) {
            const float share = row == pivot ? 0.0F : equations[4 * row + pivot] / equations[5 * pivot];
            for (ptrdiff_t column = pivot; column < 4; column++) {
                equations[4 * row + column] = equations[4 * row + column] - share * equations[4 * pivot + column];
            }
        }
    }
    const packed_float3 light = {__builtin_fmaxf(equations[3] / equations[0], 0.1F), __builtin_fmaxf(equations[7] / equations[5], 0.1F), __builtin_fmaxf(equations[11] / equations[10], 0.1F)};
    return light;
}

static inline imaging_appearance_color_difference imaging_appearance_recolored(const imaging_appearance_measurement* _Nonnull const first,
    const imaging_appearance_measurement* _Nonnull const second,
    const imaging_appearance_comparison comparison,
    float* _Nonnull const workspace) {
    const float typical = 0.11F;
    const int32_t rows = STATIC_CAST(int32_t, first->color_count);
    const int32_t columns = STATIC_CAST(int32_t, second->color_count);
    const int32_t rounds = comparison.stops > 0.0F || comparison.tint > 0.0F ? 2 : 0;
    void* const room = workspace;
    imaging_appearance_color* const lit = STATIC_CAST(imaging_appearance_color*, room);
    float* const flow = workspace + 4 * STATIC_CAST(ptrdiff_t, imaging_appearance_most_colors);
    packed_float3 light = {1.0F, 1.0F, 1.0F};
    float apart = 0.0F;
    for (int32_t row = 0; row < rows; row++) {
        for (int32_t column = 0; column < columns; column++) {
            flow[row * imaging_appearance_sides + column] = first->colors[row].share * second->colors[column].share;
        }
    }
    for (int32_t round = 0; round < rounds || round == 0; round++) {
        light = rounds > 0 ? imaging_appearance_light(first, second, flow, comparison) : light;
        for (int32_t row = 0; row < rows; row++) {
            const imaging_appearance_color held = {imaging_appearance_lit(first->colors[row].lab, light), first->colors[row].share};
            lit[row] = held;
        }
        apart = imaging_appearance_moved(lit, first, second, comparison.unmatched, flow);
    }
    imaging_appearance_color_difference found = {};
    found.light.x = 3.0F * __builtin_log2f(light.x);
    found.light.y = 3.0F * __builtin_log2f(light.y);
    found.light.z = 3.0F * __builtin_log2f(light.z);
    const float stops = (found.light.x + found.light.y + found.light.z) / 3.0F;
    const float cast = __builtin_fmaxf(__builtin_fabsf(found.light.x - stops), __builtin_fmaxf(__builtin_fabsf(found.light.y - stops), __builtin_fabsf(found.light.z - stops)));
    found.distance = (apart + 0.04F * __builtin_fabsf(stops) + 0.1F * cast) / typical;
    for (int32_t row = 0; row < rows; row++) {
        for (int32_t column = 0; column < columns; column++) {
            found.matches[row * imaging_appearance_most_colors + column] = flow[row * imaging_appearance_sides + column];
        }
    }
    return found;
}

// --- [TEXTURE_COMPARISON]

static inline packed_float2 imaging_appearance_against(const packed_float2 one, const packed_float2 other) {
    const packed_float2 joined = {one.x * other.x + one.y * other.y, one.y * other.x - one.x * other.y};
    return joined;
}

static inline imaging_appearance_octave imaging_appearance_between(const imaging_appearance_measurement* _Nonnull const picture, const float place) {
    const int32_t last = STATIC_CAST(int32_t, picture->octave_count) - 1;
    const float held = __builtin_fmaxf(0.0F, __builtin_fminf(place, STATIC_CAST(float, last)));
    const int32_t below = STATIC_CAST(int32_t, held);
    const imaging_appearance_octave one = picture->octaves[below];
    const imaging_appearance_octave other = picture->octaves[below < last ? below + 1 : last];
    const float share = held - STATIC_CAST(float, below);
    const imaging_appearance_octave mixed = {
        one.contrast + share * (other.contrast - one.contrast),
        one.chroma + share * (other.chroma - one.chroma),
        one.sparsity + share * (other.sparsity - one.sparsity),
        one.asymmetry + share * (other.asymmetry - one.asymmetry),
        one.persistence + share * (other.persistence - one.persistence),
        {one.direction.x + share * (other.direction.x - one.direction.x), one.direction.y + share * (other.direction.y - one.direction.y)},
        {one.crossing.x + share * (other.crossing.x - one.crossing.x), one.crossing.y + share * (other.crossing.y - one.crossing.y)},
        one.regularity + share * (other.regularity - one.regularity)
    };
    return mixed;
}

static inline float imaging_appearance_shown(
    const imaging_appearance_measurement* _Nonnull const first, const imaging_appearance_measurement* _Nonnull const second, const int32_t at, const float place) {
    const float seen = 0.012F;
    const float reach = 0.35F;
    const float one = first->octaves[at].contrast;
    const float other = imaging_appearance_between(second, place).contrast;
    return place >= -reach && place <= STATIC_CAST(float, second->octave_count) - 1.0F + reach ? __builtin_sqrtf(one / (one + seen) * (other / (other + seen))) : -1.0F;
}

static inline imaging_appearance_texture_difference imaging_appearance_aligned(
    const imaging_appearance_measurement* _Nonnull const first, const imaging_appearance_measurement* _Nonnull const second, const float shift, const uint32_t turning) {
    const float seen = 0.012F;
    const float typical = 1.5F;
    const int32_t octaves = STATIC_CAST(int32_t, first->octave_count);
    packed_float2 along = {0.0F, 0.0F};
    packed_float2 square = {0.0F, 0.0F};
    for (int32_t at = 0; at < octaves; at++) {
        const float share = __builtin_fmaxf(imaging_appearance_shown(first, second, at, STATIC_CAST(float, at) + shift), 0.0F);
        const imaging_appearance_octave other = imaging_appearance_between(second, STATIC_CAST(float, at) + shift);
        const packed_float2 lean = imaging_appearance_against(other.direction, first->octaves[at].direction);
        const packed_float2 cross = imaging_appearance_against(other.crossing, first->octaves[at].crossing);
        along.x = along.x + share * lean.x;
        along.y = along.y + share * lean.y;
        square.x = square.x + share * cross.x;
        square.y = square.y + share * cross.y;
    }
    const packed_float2 step = {__builtin_cosf(6.2831853F / STATIC_CAST(float, imaging_appearance_turns)), __builtin_sinf(6.2831853F / STATIC_CAST(float, imaging_appearance_turns))};
    packed_float2 trial = {1.0F, 0.0F};
    packed_float2 turned = trial;
    float best = -__FLT_MAX__;
    int32_t turn = 0;
    for (int32_t at = 0; at < (turning != 0U ? imaging_appearance_turns : 1); at++) {
        const packed_float2 twice = {trial.x * trial.x - trial.y * trial.y, 2.0F * trial.x * trial.y};
        const packed_float2 next = {trial.x * step.x - trial.y * step.y, trial.x * step.y + trial.y * step.x};
        const float agreed = along.x * trial.x + along.y * trial.y + square.x * twice.x + square.y * twice.y;
        turned = agreed > best ? trial : turned;
        turn = agreed > best ? at : turn;
        best = agreed > best ? agreed : best;
        trial = next;
    }
    const packed_float2 doubled = {turned.x * turned.x - turned.y * turned.y, 2.0F * turned.x * turned.y};
    imaging_appearance_texture_difference found = {};
    float compared = 0.0F;
    float weight = 0.0F;
    float varied = 0.0F;
    float regular = 0.0F;
    for (int32_t at = 0; at < octaves; at++) {
        const float shown = imaging_appearance_shown(first, second, at, STATIC_CAST(float, at) + shift);
        const float counted = shown >= 0.0F ? 1.0F : 0.0F;
        const float share = __builtin_fmaxf(shown, 0.0F);
        const imaging_appearance_octave one = first->octaves[at];
        const imaging_appearance_octave other = imaging_appearance_between(second, STATIC_CAST(float, at) + shift);
        const packed_float2 lean = imaging_appearance_against(other.direction, turned);
        const packed_float2 cross = imaging_appearance_against(other.crossing, doubled);
        const float chroma = __builtin_log2f((other.chroma + seen) / (one.chroma + seen));
        const float marks =
            __builtin_fabsf(other.sparsity - one.sparsity) / 0.038F + __builtin_fabsf(other.asymmetry - one.asymmetry) / 0.41F + __builtin_fabsf(other.persistence - one.persistence) / 0.17F;
        const float run = __builtin_hypotf(lean.x - one.direction.x, lean.y - one.direction.y) / 0.26F + __builtin_hypotf(cross.x - one.crossing.x, cross.y - one.crossing.y) / 0.23F;
        compared = compared + counted;
        weight = weight + share;
        varied = varied + counted * __builtin_fabsf(chroma);
        regular = regular + share * __builtin_fabsf(other.regularity - one.regularity) / 0.15F;
        found.contrast = found.contrast + counted * __builtin_log2f((other.contrast + seen) / (one.contrast + seen));
        found.chroma = found.chroma + counted * chroma;
        found.edges = found.edges + share * marks / 3.0F;
        found.direction = found.direction + share * run / 2.0F;
        found.regularity = found.regularity + share * (other.regularity - one.regularity);
    }
    const float each = 1.0F / __builtin_fmaxf(compared, 1.0F);
    const float every = 1.0F / __builtin_fmaxf(weight, 1.0e-6F);
    found.compared = STATIC_CAST(uint32_t, compared);
    found.contrast = each * found.contrast;
    found.chroma = each * found.chroma;
    found.edges = every * found.edges;
    found.direction = every * found.direction;
    found.regularity = every * found.regularity;
    found.turn = 3.1415927F * STATIC_CAST(float, turn) / STATIC_CAST(float, imaging_appearance_turns);
    found.distance = (__builtin_fabsf(found.contrast) / 0.56F + each * varied / 0.215F + 3.0F * found.edges + 2.0F * found.direction + every * regular) / (8.0F * typical)
                     + (1.0F - compared / STATIC_CAST(float, octaves)) / typical;
    return found;
}

// --- [COMPARISON]

static inline imaging_appearance_texture_difference imaging_appearance_retextured(
    const imaging_appearance_measurement* _Nonnull const first, const imaging_appearance_measurement* _Nonnull const second, const uint32_t turning) {
    imaging_appearance_texture_difference found = {};
    if (first->octave_count == 0U || second->octave_count == 0U || !(first->finest > 0.0F && second->finest > 0.0F)) {
        return found;
    }
    const float octave = 0.33F;
    const int32_t steps = 4;
    const float width = first->width > 0.0F && second->width > 0.0F ? first->width : 0.0F;
    const float offset = __builtin_log2f(second->finest / first->finest * (width > 0.0F ? second->width / width : 1.0F));
    const int32_t reach = steps * (imaging_appearance_most_octaves - 1);
    for (int32_t at = -reach; at <= reach; at++) {
        const float shift = STATIC_CAST(float, at) / STATIC_CAST(float, steps);
        imaging_appearance_texture_difference tried = imaging_appearance_aligned(first, second, shift - offset, turning);
        tried.octaves = width > 0.0F || second->width <= 0.0F ? shift : shift + __builtin_log2f(second->width);
        tried.distance = width > 0.0F ? tried.distance + octave * __builtin_fabsf(shift) : tried.distance;
        found = tried.compared > 0U && (found.compared == 0U || tried.distance < found.distance) ? tried : found;
    }
    return found;
}

static inline imaging_appearance_difference imaging_appearance_difference_of(const imaging_appearance_measurement* _Nonnull const first,
    const imaging_appearance_measurement* _Nonnull const second,
    const imaging_appearance_comparison comparison,
    float* _Nonnull const workspace) {
    const imaging_appearance_difference found = {imaging_appearance_recolored(first, second, comparison, workspace), imaging_appearance_retextured(first, second, comparison.turning)};
    return found;
}

#ifdef __cplusplus
}
#endif
#pragma clang unsafe_buffer_usage end
#endif
