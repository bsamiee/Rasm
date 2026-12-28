#pragma once

#include "graphics/shading/parameter.h"

// --- [VALUES] --------------------------------------------------------------------------

enum : int32_t {
    appearance_most_colors = 8,
    appearance_most_octaves = 6,
    appearance_least_side = 16,
    appearance_echo_side = 128,
    appearance_lightness_steps = 24,
    appearance_chroma_steps = 32,
    appearance_turns = 24,
    appearance_sides = appearance_most_colors + 1,
    appearance_comparison_workspace = 2 * appearance_sides * appearance_sides + 10 * appearance_sides + 4 * appearance_most_colors
};

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Appearance_color {
    packed_float3 lab MEANING("Oklab lightness, green to red and blue to yellow");
    float share MEANING("Share of the picture near this color");
} Appearance_color;

typedef struct Appearance_octave {
    float contrast MEANING("Deviation of lightness at this size, as a share of the mean lightness");
    float chroma MEANING("Deviation of color at this size, as a share of the mean lightness");
    float sparsity MEANING("Mean over deviation, 0.8 for noise and less for edges and specks");
    float asymmetry MEANING("Above 0 for light marks on a dark ground, below 0 for dark ones");
    float persistence MEANING("Correlation of contrast here with contrast twice the size, high along edges");
    packed_float2 direction MEANING("Second moment of the slopes. Its length says how much one direction leads");
    packed_float2 crossing MEANING("Fourth moment of the slopes. Its length says how square the pattern is");
    float regularity MEANING("Highest echo of the pattern away from itself, near 1 for a repeat");
} Appearance_octave;

typedef struct Appearance_measurement {
    Appearance_color colors MEANING("Colors by falling share")[appearance_most_colors];
    Appearance_octave octaves MEANING("Statistics from the finest size up, each twice the last")[appearance_most_octaves];
    uint32_t color_count;
    uint32_t octave_count MEANING("0 for colors stated without a picture");
    float finest MEANING("Wavelength of the first octave as a share of the width of the picture");
    float width PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Real width of the picture, 0 when unknown");
} Appearance_measurement;

typedef struct Appearance_comparison {
    float stops PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Usual difference of exposure between the pictures, 0 to compare colors as they stand") USUAL(0.0F, 2.0F);
    float tint PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Usual difference of tint between the lamps, as a share of one cone's response") USUAL(0.0F, 0.4F);
    float unmatched PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Share of each picture that may go without a match, such as mortar or a window") USUAL(0.0F, 0.5F);
    uint32_t turning MEANING("1 to find the turn that brings the patterns together, 0 to compare them as they stand");
} Appearance_comparison;

typedef struct Appearance_color_difference {
    float distance MEANING("0 for the same colors, 1 for two unrelated materials");
    packed_float3 light MEANING("Light on the second picture over light on the first, in stops for each cone");
    float matches MEANING("Share of the picture in each pair of colors, by rows of the first picture")[appearance_most_colors * appearance_most_colors];
} Appearance_color_difference;

typedef struct Appearance_texture_difference {
    float distance MEANING("0 for the same pattern, 1 for two unrelated materials");
    uint32_t compared MEANING("Octaves both pictures hold, 0 when either has no texture");
    float octaves MEANING("Octaves by which the second pattern is coarser. The binary logarithm of the first width in meters when that width is unknown");
    float turn PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Turn that brings the first pattern onto the second");
    float contrast MEANING("Octaves by which the second picture has more contrast");
    float chroma MEANING("Octaves by which its color varies more");
    float edges MEANING("Difference in how sharp and how sided the marks are");
    float direction MEANING("Difference in how the pattern runs, after the turn");
    float regularity MEANING("How much more regular the second pattern is");
} Appearance_texture_difference;

typedef struct Appearance_difference {
    Appearance_color_difference color;
    Appearance_texture_difference texture;
} Appearance_difference;

static_assert(sizeof(Appearance_color) == 16U && alignof(Appearance_color) == 4U);
static_assert(sizeof(Appearance_octave) == 40U && alignof(Appearance_octave) == 4U);
static_assert(sizeof(Appearance_measurement) == 384U && alignof(Appearance_measurement) == 4U);
static_assert(sizeof(Appearance_comparison) == 16U && alignof(Appearance_comparison) == 4U);
static_assert(sizeof(Appearance_color_difference) == 272U && alignof(Appearance_color_difference) == 4U);
static_assert(sizeof(Appearance_texture_difference) == 36U && alignof(Appearance_texture_difference) == 4U);
static_assert(sizeof(Appearance_difference) == 308U && alignof(Appearance_difference) == 4U);

#ifndef __METAL_VERSION__
#pragma clang unsafe_buffer_usage begin
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wold-style-cast"
#ifdef __cplusplus
extern "C" {
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COLORS]

static inline packed_float3 appearance_cones(const packed_float3 rgb) {
    const packed_float3 cones = {
        __builtin_cbrtf(__builtin_fmaxf(0.4122214708F * rgb.x + 0.5363325363F * rgb.y + 0.0514459929F * rgb.z, 0.0F)),
        __builtin_cbrtf(__builtin_fmaxf(0.2119034982F * rgb.x + 0.6806995451F * rgb.y + 0.1073969566F * rgb.z, 0.0F)),
        __builtin_cbrtf(__builtin_fmaxf(0.0883024619F * rgb.x + 0.2817188376F * rgb.y + 0.6299787005F * rgb.z, 0.0F))
    };
    return cones;
}

static inline packed_float3 appearance_lab(const packed_float3 cones) {
    const packed_float3 lab = {
        0.2104542553F * cones.x + 0.7936177850F * cones.y - 0.0040720468F * cones.z,
        1.9779984951F * cones.x - 2.4285922050F * cones.y + 0.4505937099F * cones.z,
        0.0259040371F * cones.x + 0.7827717662F * cones.y - 0.8086757660F * cones.z
    };
    return lab;
}

static inline packed_float3 appearance_lit(const packed_float3 lab, const packed_float3 light) {
    const packed_float3 cones = {
        light.x * (lab.x + 0.3963377774F * lab.y + 0.2158037573F * lab.z),
        light.y * (lab.x - 0.1055613458F * lab.y - 0.0638541728F * lab.z),
        light.z * (lab.x - 0.0894841775F * lab.y - 1.2914855480F * lab.z)
    };
    return appearance_lab(cones);
}

static inline float appearance_apart(const packed_float3 first, const packed_float3 second) {
    const float lightness = first.x - second.x;
    const float red = 2.0F * (first.y - second.y);
    const float yellow = 2.0F * (first.z - second.z);
    return __builtin_sqrtf(lightness * lightness + red * red + yellow * yellow);
}

static inline int32_t appearance_step(const float value, const int32_t steps) {
    const float held = __builtin_fmaxf(0.0F, __builtin_fminf(value, 1.0F));
    const int32_t step = (int32_t)(held * (float)steps);
    return step < steps ? step : steps - 1;
}

static inline int32_t appearance_nearest(const Appearance_color* _Nonnull const colors, const int32_t count, const packed_float3 lab) {
    int32_t nearest = 0;
    float least = __FLT_MAX__;
    for (int32_t at = 0; at < count; at++) {
        const float apart = appearance_apart(colors[at].lab, lab);
        nearest = apart < least ? at : nearest;
        least = apart < least ? apart : least;
    }
    return nearest;
}

static inline int32_t appearance_binned(const float* _Nonnull const planes, const int32_t count, Appearance_color* _Nonnull const bins) {
    const int32_t steps = appearance_lightness_steps * appearance_chroma_steps * appearance_chroma_steps;
    const Appearance_color none = {{0.0F, 0.0F, 0.0F}, 0.0F};
    for (int32_t at = 0; at < steps; at++) {
        bins[at] = none;
    }
    for (int32_t at = 0; at < count; at++) {
        const packed_float3 lab = {planes[at], planes[count + at], planes[2 * count + at]};
        const float share = planes[3 * count + at];
        const int32_t red = appearance_step(1.25F * lab.y + 0.5F, appearance_chroma_steps);
        const int32_t yellow = appearance_step(1.25F * lab.z + 0.5F, appearance_chroma_steps);
        const int32_t bin = (appearance_step(lab.x, appearance_lightness_steps) * appearance_chroma_steps + red) * appearance_chroma_steps + yellow;
        const Appearance_color held = bins[bin];
        const Appearance_color grown = {{held.lab.x + share * lab.x, held.lab.y + share * lab.y, held.lab.z + share * lab.z}, held.share + share};
        bins[bin] = grown;
    }
    int32_t kept = 0;
    for (int32_t at = 0; at < steps; at++) {
        const Appearance_color held = bins[at];
        const float share = held.share > 0.0F ? held.share : 1.0F;
        const Appearance_color mean = {{held.lab.x / share, held.lab.y / share, held.lab.z / share}, held.share};
        bins[kept] = mean;
        kept = held.share > 0.0F ? kept + 1 : kept;
    }
    return kept;
}

static inline int32_t appearance_farthest(const Appearance_color* _Nonnull const bins, const int32_t count, const Appearance_color* _Nonnull const colors, const int32_t held) {
    int32_t farthest = 0;
    float most = -1.0F;
    for (int32_t at = 0; at < count; at++) {
        const float apart = held > 0 ? appearance_apart(colors[appearance_nearest(colors, held, bins[at].lab)].lab, bins[at].lab) : 1.0F;
        const float worth = bins[at].share * apart * apart;
        farthest = worth > most ? at : farthest;
        most = worth > most ? worth : most;
    }
    return farthest;
}

static inline int32_t appearance_gathered(const Appearance_color* _Nonnull const bins, const int32_t count, Appearance_color* _Nonnull const colors, Appearance_color* _Nonnull const sums) {
    const Appearance_color none = {{0.0F, 0.0F, 0.0F}, 0.0F};
    const int32_t rounds = 12;
    const float alike = 0.03F;
    int32_t held = 0;
    while (held < appearance_most_colors && held < count) {
        colors[held] = bins[appearance_farthest(bins, count, colors, held)];
        held++;
    }
    for (int32_t round = 0; round < rounds; round++) {
        for (int32_t at = 0; at < held; at++) {
            sums[at] = none;
        }
        for (int32_t at = 0; at < count; at++) {
            const Appearance_color bin = bins[at];
            const int32_t near = appearance_nearest(colors, held, bin.lab);
            const Appearance_color sum = sums[near];
            const Appearance_color grown = {{sum.lab.x + bin.share * bin.lab.x, sum.lab.y + bin.share * bin.lab.y, sum.lab.z + bin.share * bin.lab.z}, sum.share + bin.share};
            sums[near] = grown;
        }
        for (int32_t at = 0; at < held; at++) {
            const Appearance_color sum = sums[at];
            const float share = sum.share > 0.0F ? sum.share : 1.0F;
            const Appearance_color mean = {{sum.lab.x / share, sum.lab.y / share, sum.lab.z / share}, sum.share};
            colors[at] = sum.share > 0.0F ? mean : colors[at];
            colors[at].share = sum.share;
        }
    }
    int32_t from = held;
    while (from > 0) {
        int32_t into = 0;
        from = 0;
        float least = alike;
        for (int32_t at = 1; at < held; at++) {
            const int32_t near = appearance_nearest(colors, at, colors[at].lab);
            const float apart = appearance_apart(colors[near].lab, colors[at].lab);
            into = apart < least ? near : into;
            from = apart < least ? at : from;
            least = apart < least ? apart : least;
        }
        if (from > 0) {
            const Appearance_color one = colors[into];
            const Appearance_color other = colors[from];
            const float share = one.share + other.share;
            const float mix = share > 0.0F ? other.share / share : 0.0F;
            const Appearance_color both = {{one.lab.x + mix * (other.lab.x - one.lab.x), one.lab.y + mix * (other.lab.y - one.lab.y), one.lab.z + mix * (other.lab.z - one.lab.z)}, share};
            colors[into] = both;
            held--;
            colors[from] = colors[held];
        }
    }
    return held;
}

static inline int32_t appearance_ranked(Appearance_color* _Nonnull const colors, const int32_t count) {
    float total = 0.0F;
    for (int32_t at = 0; at < count; at++) {
        total = total + colors[at].share;
        for (int32_t place = at; place > 0 && colors[place].share > colors[place - 1].share; place--) {
            const Appearance_color larger = colors[place];
            colors[place] = colors[place - 1];
            colors[place - 1] = larger;
        }
    }
    int32_t kept = 0;
    for (int32_t at = 0; at < count; at++) {
        colors[at].share = total > 0.0F ? colors[at].share / total : 0.0F;
        kept = colors[at].share > 0.0F ? kept + 1 : kept;
    }
    return kept;
}

// --- [OCTAVES]

static inline int32_t appearance_mirrored(const int32_t at, const int32_t count) { return at < 0 ? -at : at >= count ? 2 * count - 2 - at : at; }

static inline void appearance_smoothed(const float* _Nonnull const source, float* _Nonnull const across, float* _Nonnull const target, const int32_t columns, const int32_t rows) {
    for (int32_t row = 0; row < rows; row++) {
        const float* const line = source + row * columns;
        for (int32_t at = 0; at < columns; at++) {
            const float near = line[appearance_mirrored(at - 1, columns)] + line[appearance_mirrored(at + 1, columns)];
            const float far = line[appearance_mirrored(at - 2, columns)] + line[appearance_mirrored(at + 2, columns)];
            across[row * columns + at] = 0.375F * line[at] + 0.25F * near + 0.0625F * far;
        }
    }
    for (int32_t row = 0; row < rows; row++) {
        const float* const above = across + appearance_mirrored(row - 1, rows) * columns;
        const float* const below = across + appearance_mirrored(row + 1, rows) * columns;
        const float* const higher = across + appearance_mirrored(row - 2, rows) * columns;
        const float* const lower = across + appearance_mirrored(row + 2, rows) * columns;
        const float* const line = across + row * columns;
        for (int32_t at = 0; at < columns; at++) {
            target[row * columns + at] = 0.375F * line[at] + 0.25F * (above[at] + below[at]) + 0.0625F * (higher[at] + lower[at]);
        }
    }
}

static inline float appearance_split(float* _Nonnull const plane, float* _Nonnull const band, float* _Nonnull const across, const int32_t columns, const int32_t rows) {
    appearance_smoothed(plane, across, band, columns, rows);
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
    return power / (float)(columns * rows);
}

static inline Appearance_octave appearance_formed(const float* _Nonnull const band, const int32_t columns, const int32_t rows, const float power) {
    const float deviation = __builtin_sqrtf(power) + __FLT_EPSILON__;
    float size = 0.0F;
    float cube = 0.0F;
    float energy = 0.0F;
    packed_float2 direction = {0.0F, 0.0F};
    packed_float2 crossing = {0.0F, 0.0F};
    for (int32_t row = 0; row < rows - 1; row++) {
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
    const float count = (float)((rows - 1) * (columns - 1));
    const float share = energy > 0.0F ? 1.0F / energy : 0.0F;
    const Appearance_octave formed = {deviation, 0.0F, size / count, __builtin_tanhf(cube / count), 0.0F, {direction.x * share, direction.y * share}, {crossing.x * share, crossing.y * share}, 0.0F};
    return formed;
}

static inline float appearance_persistence(const float* _Nonnull const fine, const int32_t stride, const float* _Nonnull const coarse, const int32_t columns, const int32_t rows) {
    float ones = 0.0F;
    float others = 0.0F;
    float squares = 0.0F;
    float other_squares = 0.0F;
    float products = 0.0F;
    for (int32_t row = 0; row < rows; row++) {
        const float* const line = fine + 2 * row * stride;
        for (int32_t at = 0; at < columns; at++) {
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
    const float count = (float)(columns * rows);
    const float spread = (squares - ones * ones / count) * (other_squares - others * others / count);
    return spread > 0.0F ? (products - ones * others / count) / __builtin_sqrtf(spread) : 0.0F;
}

static inline void appearance_transformed(float* _Nonnull const waves, float* _Nonnull const turned, const int32_t side) {
    for (int32_t row = 0; row < side; row++) {
        float* source = waves + 2 * row * side;
        float* target = turned;
        for (int32_t span = side / 2, stride = 1; span > 0; span = span / 2, stride = stride * 2) {
            for (int32_t wave = 0; wave < span; wave++) {
                const float angle = -3.1415927F * (float)wave / (float)span;
                const float cosine = __builtin_cosf(angle);
                const float sine = __builtin_sinf(angle);
                for (int32_t at = 0; at < stride; at++) {
                    const int32_t even = 2 * (at + stride * wave);
                    const int32_t odd = even + 2 * stride * span;
                    const int32_t sum = 2 * (at + 2 * stride * wave);
                    const int32_t rest = sum + 2 * stride;
                    const float real = source[even] - source[odd];
                    const float imaginary = source[even + 1] - source[odd + 1];
                    target[sum] = source[even] + source[odd];
                    target[sum + 1] = source[even + 1] + source[odd + 1];
                    target[rest] = real * cosine - imaginary * sine;
                    target[rest + 1] = real * sine + imaginary * cosine;
                }
            }
            float* const last = source;
            source = target;
            target = last;
        }
        for (int32_t at = 0; at < 2 * side; at++) {
            waves[2 * row * side + at] = source[at];
        }
    }
    for (int32_t row = 0; row < side; row++) {
        for (int32_t at = row + 1; at < side; at++) {
            const int32_t one = 2 * (row * side + at);
            const int32_t other = 2 * (at * side + row);
            const packed_float2 held = {waves[one], waves[one + 1]};
            waves[one] = waves[other];
            waves[one + 1] = waves[other + 1];
            waves[other] = held.x;
            waves[other + 1] = held.y;
        }
    }
}

static inline float appearance_regularity(const float* _Nonnull const band, const int32_t columns, const int32_t rows, float* _Nonnull const waves) {
    const int32_t near = 6;
    int32_t side = appearance_echo_side;
    while (side > columns || side > rows) {
        side = side / 2;
    }
    const float* const corner = band + (rows - side) / 2 * columns + (columns - side) / 2;
    float mean = 0.0F;
    for (int32_t at = 0; at < side * side; at++) {
        mean = mean + corner[at / side * columns + at % side];
    }
    mean = mean / (float)(side * side);
    for (int32_t at = 0; at < side * side; at++) {
        waves[2 * at] = corner[at / side * columns + at % side] - mean;
        waves[2 * at + 1] = 0.0F;
    }
    float* const line = waves + 2 * side * side;
    appearance_transformed(waves, line, side);
    appearance_transformed(waves, line, side);
    for (int32_t at = 0; at < side * side; at++) {
        waves[2 * at] = waves[2 * at] * waves[2 * at] + waves[2 * at + 1] * waves[2 * at + 1];
        waves[2 * at + 1] = 0.0F;
    }
    appearance_transformed(waves, line, side);
    appearance_transformed(waves, line, side);
    float loudest = 0.0F;
    for (int32_t at = 0; at < side * side; at++) {
        const int32_t right = at % side < side / 2 ? at % side : side - at % side;
        const int32_t down = at / side < side / 2 ? at / side : side - at / side;
        loudest = right * right + down * down > near * near ? __builtin_fmaxf(loudest, waves[2 * at]) : loudest;
    }
    return waves[0] > 0.0F ? loudest / waves[0] : 0.0F;
}

// --- [MEASUREMENT]

static inline uint32_t appearance_workspace(const uint32_t columns, const uint32_t rows) {
    const int32_t bins = 4 * (appearance_lightness_steps * appearance_chroma_steps * appearance_chroma_steps + 2 * appearance_most_colors);
    const int32_t waves = 2 * (appearance_echo_side + 1) * appearance_echo_side;
    return 7U * columns * rows + (uint32_t)(bins > waves ? bins : waves);
}

static inline packed_float4 appearance_leveled(const packed_float4* _Nonnull const pixels, float* _Nonnull const planes, const int32_t count) {
    packed_float4 sum = {0.0F, 0.0F, 0.0F, 0.0F};
    for (int32_t at = 0; at < count; at++) {
        const packed_float4 pixel = pixels[at];
        const float share = __builtin_fabsf(pixel.x + pixel.y + pixel.z) <= __FLT_MAX__ ? pixel.w : 0.0F;
        const packed_float3 rgb = {share > 0.0F ? pixel.x : 0.0F, share > 0.0F ? pixel.y : 0.0F, share > 0.0F ? pixel.z : 0.0F};
        const packed_float3 lab = appearance_lab(appearance_cones(rgb));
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
    const packed_float4 mean = {sum.x / covered, sum.y / covered, sum.z / covered, sum.w / (float)count};
    return mean;
}

static inline void appearance_centered(float* _Nonnull const planes, const int32_t count, const packed_float4 mean) {
    const float level = 1.0F / __builtin_fmaxf(mean.x, 0.1F);
    for (int32_t at = 0; at < count; at++) {
        const float share = planes[3 * count + at] * level;
        planes[at] = share * (planes[at] - mean.x);
        planes[count + at] = share * (planes[count + at] - mean.y);
        planes[2 * count + at] = share * (planes[2 * count + at] - mean.z);
    }
}

static inline Appearance_measurement appearance_measured(const packed_float4* _Nonnull const pixels, const uint32_t columns, const uint32_t rows, const float width, float* _Nonnull const workspace) {
    const int32_t count = (int32_t)(columns * rows);
    float* const planes = workspace;
    float* const across = planes + 4 * count;
    float* const shared = across + 3 * count;
    Appearance_color* const colors = (Appearance_color*)(void*)shared;
    Appearance_color* const bins = colors + 2 * appearance_most_colors;
    Appearance_measurement measured = {};
    measured.finest = 4.0F / (float)columns;
    measured.width = width;
    const packed_float4 mean = appearance_leveled(pixels, planes, count);
    const int32_t kept = mean.w > 0.0F ? appearance_ranked(colors, appearance_gathered(bins, appearance_binned(planes, count, bins), colors, colors + appearance_most_colors)) : 0;
    for (int32_t at = 0; at < kept; at++) {
        measured.colors[at] = colors[at];
    }
    measured.color_count = (uint32_t)kept;
    appearance_centered(planes, count, mean);
    float* band = across + count;
    float* finer = band + count;
    int32_t width_left = (int32_t)columns;
    int32_t height_left = (int32_t)rows;
    int32_t octave = 0;
    while (kept > 0 && octave < appearance_most_octaves && width_left >= appearance_least_side && height_left >= appearance_least_side) {
        const float red = appearance_split(planes + count, band, across, width_left, height_left);
        const float yellow = appearance_split(planes + 2 * count, band, across, width_left, height_left);
        const float power = appearance_split(planes, band, across, width_left, height_left);
        Appearance_octave formed = appearance_formed(band, width_left, height_left, power);
        formed.contrast = __builtin_sqrtf(power / mean.w);
        formed.chroma = __builtin_sqrtf((red + yellow) / mean.w);
        formed.regularity = appearance_regularity(band, width_left, height_left, shared);
        if (octave > 0) {
            const float persistence = appearance_persistence(finer, (int32_t)columns >> (octave - 1), band, width_left, height_left);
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
    measured.octave_count = (uint32_t)octave;
    return measured;
}

// --- [COMPARING_COLORS]

static inline float appearance_moved(const Appearance_color* _Nonnull const lit,
    const Appearance_measurement* _Nonnull const first,
    const Appearance_measurement* _Nonnull const second,
    const float unmatched,
    float* _Nonnull const flow) {
    const int32_t sides = appearance_sides;
    const float nothing = 1.0e-6F;
    const float refused = 8.0F;
    const int32_t rows = (int32_t)first->color_count;
    const int32_t columns = (int32_t)second->color_count;
    float* const costs = flow + sides * sides;
    float* const left = costs + sides * sides;
    float* const level = left + 2 * sides;
    float* const reached = level + 2 * sides;
    int32_t* const through = (int32_t*)(void*)(reached + 2 * sides);
    int32_t* const settled = through + 2 * sides;
    for (int32_t at = 0; at < sides * sides; at++) {
        const int32_t row = at / sides;
        const int32_t column = at % sides;
        flow[at] = 0.0F;
        costs[at] = row < rows && column < columns ? appearance_apart(lit[row].lab, second->colors[column].lab) : row == rows && column == columns ? refused : 0.0F;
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

static inline packed_float3 appearance_solved(const packed_float3 first, const packed_float3 second, const packed_float3 third, const packed_float3 sum) {
    const packed_float3 across = {second.y * third.z - second.z * third.y, second.z * third.x - second.x * third.z, second.x * third.y - second.y * third.x};
    const float scale = 1.0F / (first.x * across.x + first.y * across.y + first.z * across.z);
    const packed_float3 next = {third.y * first.z - third.z * first.y, third.z * first.x - third.x * first.z, third.x * first.y - third.y * first.x};
    const packed_float3 last = {first.y * second.z - first.z * second.y, first.z * second.x - first.x * second.z, first.x * second.y - first.y * second.x};
    const packed_float3 solved = {
        scale * (sum.x * across.x + sum.y * next.x + sum.z * last.x), scale * (sum.x * across.y + sum.y * next.y + sum.z * last.y), scale * (sum.x * across.z + sum.y * next.z + sum.z * last.z)
    };
    return solved;
}

static inline float appearance_joined(const packed_float3 first, const packed_float3 second) { return first.x * second.x + 4.0F * (first.y * second.y + first.z * second.z); }

static inline packed_float3 appearance_light(
    const Appearance_measurement* _Nonnull const first, const Appearance_measurement* _Nonnull const second, const float* _Nonnull const flow, const Appearance_comparison comparison) {
    const float noise = 0.04F;
    const float exposure = noise * 3.0F / (__builtin_fmaxf(comparison.stops, 1.0e-3F) * 0.6931472F);
    const float tint = noise * 3.0F / __builtin_fmaxf(comparison.tint, 1.0e-3F);
    const float own = tint * tint;
    const float shared = (exposure * exposure / 3.0F - own) / 3.0F;
    packed_float3 one = {own + shared, shared, shared};
    packed_float3 two = {shared, own + shared, shared};
    packed_float3 three = {shared, shared, own + shared};
    packed_float3 sum = {own + 3.0F * shared, own + 3.0F * shared, own + 3.0F * shared};
    for (int32_t row = 0; row < (int32_t)first->color_count; row++) {
        const packed_float3 lab = first->colors[row].lab;
        const packed_float3 red = {1.0F, 0.0F, 0.0F};
        const packed_float3 green = {0.0F, 1.0F, 0.0F};
        const packed_float3 blue = {0.0F, 0.0F, 1.0F};
        const packed_float3 x = appearance_lit(lab, red);
        const packed_float3 y = appearance_lit(lab, green);
        const packed_float3 z = appearance_lit(lab, blue);
        for (int32_t column = 0; column < (int32_t)second->color_count; column++) {
            const float share = flow[row * appearance_sides + column];
            const packed_float3 target = second->colors[column].lab;
            one.x = one.x + share * appearance_joined(x, x);
            one.y = one.y + share * appearance_joined(x, y);
            one.z = one.z + share * appearance_joined(x, z);
            two.y = two.y + share * appearance_joined(y, y);
            two.z = two.z + share * appearance_joined(y, z);
            three.z = three.z + share * appearance_joined(z, z);
            sum.x = sum.x + share * appearance_joined(x, target);
            sum.y = sum.y + share * appearance_joined(y, target);
            sum.z = sum.z + share * appearance_joined(z, target);
        }
    }
    two.x = one.y;
    three.x = one.z;
    three.y = two.z;
    const packed_float3 solved = appearance_solved(one, two, three, sum);
    const packed_float3 light = {__builtin_fmaxf(solved.x, 0.1F), __builtin_fmaxf(solved.y, 0.1F), __builtin_fmaxf(solved.z, 0.1F)};
    return light;
}

static inline Appearance_color_difference appearance_recolored(
    const Appearance_measurement* _Nonnull const first, const Appearance_measurement* _Nonnull const second, const Appearance_comparison comparison, float* _Nonnull const workspace) {
    const float typical = 0.11F;
    const int32_t rows = (int32_t)first->color_count;
    const int32_t columns = (int32_t)second->color_count;
    const int32_t rounds = comparison.stops > 0.0F || comparison.tint > 0.0F ? 2 : 0;
    Appearance_color* const lit = (Appearance_color*)(void*)workspace;
    float* const flow = workspace + 4 * appearance_most_colors;
    packed_float3 light = {1.0F, 1.0F, 1.0F};
    float apart = 0.0F;
    for (int32_t row = 0; row < rows; row++) {
        for (int32_t column = 0; column < columns; column++) {
            flow[row * appearance_sides + column] = first->colors[row].share * second->colors[column].share;
        }
    }
    for (int32_t round = 0; round < rounds || round == 0; round++) {
        light = rounds > 0 ? appearance_light(first, second, flow, comparison) : light;
        for (int32_t row = 0; row < rows; row++) {
            const Appearance_color held = {appearance_lit(first->colors[row].lab, light), first->colors[row].share};
            lit[row] = held;
        }
        apart = appearance_moved(lit, first, second, comparison.unmatched, flow);
    }
    Appearance_color_difference found = {};
    found.light.x = 3.0F * __builtin_log2f(light.x);
    found.light.y = 3.0F * __builtin_log2f(light.y);
    found.light.z = 3.0F * __builtin_log2f(light.z);
    const float stops = (found.light.x + found.light.y + found.light.z) / 3.0F;
    const float cast = __builtin_fmaxf(__builtin_fabsf(found.light.x - stops), __builtin_fmaxf(__builtin_fabsf(found.light.y - stops), __builtin_fabsf(found.light.z - stops)));
    found.distance = (apart + 0.04F * __builtin_fabsf(stops) + 0.1F * cast) / typical;
    for (int32_t row = 0; row < rows; row++) {
        for (int32_t column = 0; column < columns; column++) {
            found.matches[row * appearance_most_colors + column] = flow[row * appearance_sides + column];
        }
    }
    return found;
}

// --- [COMPARING_TEXTURE]

static inline packed_float2 appearance_against(const packed_float2 one, const packed_float2 other) {
    const packed_float2 joined = {one.x * other.x + one.y * other.y, one.y * other.x - one.x * other.y};
    return joined;
}

static inline Appearance_octave appearance_between(const Appearance_measurement* _Nonnull const picture, const float place) {
    const int32_t last = (int32_t)picture->octave_count - 1;
    const float held = __builtin_fmaxf(0.0F, __builtin_fminf(place, (float)last));
    const int32_t below = (int32_t)held;
    const Appearance_octave one = picture->octaves[below];
    const Appearance_octave other = picture->octaves[below < last ? below + 1 : last];
    const float share = held - (float)below;
    const Appearance_octave mixed = {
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

static inline float appearance_shown(const Appearance_measurement* _Nonnull const first, const Appearance_measurement* _Nonnull const second, const int32_t at, const float place) {
    const float seen = 0.012F;
    const float reach = 0.35F;
    const float one = first->octaves[at].contrast;
    const float other = appearance_between(second, place).contrast;
    return place >= -reach && place <= (float)second->octave_count - 1.0F + reach ? __builtin_sqrtf(one / (one + seen) * (other / (other + seen))) : -1.0F;
}

static inline Appearance_texture_difference appearance_aligned(
    const Appearance_measurement* _Nonnull const first, const Appearance_measurement* _Nonnull const second, const float shift, const uint32_t turning) {
    const float seen = 0.012F;
    const float typical = 1.5F;
    const int32_t octaves = (int32_t)first->octave_count;
    packed_float2 along = {0.0F, 0.0F};
    packed_float2 square = {0.0F, 0.0F};
    for (int32_t at = 0; at < octaves; at++) {
        const float share = __builtin_fmaxf(appearance_shown(first, second, at, (float)at + shift), 0.0F);
        const Appearance_octave other = appearance_between(second, (float)at + shift);
        const packed_float2 lean = appearance_against(other.direction, first->octaves[at].direction);
        const packed_float2 cross = appearance_against(other.crossing, first->octaves[at].crossing);
        along.x = along.x + share * lean.x;
        along.y = along.y + share * lean.y;
        square.x = square.x + share * cross.x;
        square.y = square.y + share * cross.y;
    }
    const packed_float2 step = {__builtin_cosf(6.2831853F / (float)appearance_turns), __builtin_sinf(6.2831853F / (float)appearance_turns)};
    packed_float2 trial = {1.0F, 0.0F};
    packed_float2 turned = trial;
    float best = -__FLT_MAX__;
    int32_t turn = 0;
    for (int32_t at = 0; at < (turning != 0U ? appearance_turns : 1); at++) {
        const packed_float2 twice = {trial.x * trial.x - trial.y * trial.y, 2.0F * trial.x * trial.y};
        const packed_float2 next = {trial.x * step.x - trial.y * step.y, trial.x * step.y + trial.y * step.x};
        const float agreed = along.x * trial.x + along.y * trial.y + square.x * twice.x + square.y * twice.y;
        turned = agreed > best ? trial : turned;
        turn = agreed > best ? at : turn;
        best = agreed > best ? agreed : best;
        trial = next;
    }
    const packed_float2 doubled = {turned.x * turned.x - turned.y * turned.y, 2.0F * turned.x * turned.y};
    Appearance_texture_difference found = {};
    float compared = 0.0F;
    float weight = 0.0F;
    float varied = 0.0F;
    float regular = 0.0F;
    for (int32_t at = 0; at < octaves; at++) {
        const float shown = appearance_shown(first, second, at, (float)at + shift);
        const float counted = shown >= 0.0F ? 1.0F : 0.0F;
        const float share = __builtin_fmaxf(shown, 0.0F);
        const Appearance_octave one = first->octaves[at];
        const Appearance_octave other = appearance_between(second, (float)at + shift);
        const packed_float2 lean = appearance_against(other.direction, turned);
        const packed_float2 cross = appearance_against(other.crossing, doubled);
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
    found.compared = (uint32_t)compared;
    found.contrast = each * found.contrast;
    found.chroma = each * found.chroma;
    found.edges = every * found.edges;
    found.direction = every * found.direction;
    found.regularity = every * found.regularity;
    found.turn = 3.1415927F * (float)turn / (float)appearance_turns;
    found.distance = (__builtin_fabsf(found.contrast) / 0.56F + each * varied / 0.215F + 3.0F * found.edges + 2.0F * found.direction + every * regular) / (8.0F * typical)
                     + (1.0F - compared / (float)octaves) / typical;
    return found;
}

// --- [COMPARISON]

static inline Appearance_texture_difference appearance_retextured(const Appearance_measurement* _Nonnull const first, const Appearance_measurement* _Nonnull const second, const uint32_t turning) {
    const float octave = 0.33F;
    const int32_t steps = 4;
    const float width = first->width > 0.0F && second->width > 0.0F ? first->width : 0.0F;
    const float offset = __builtin_log2f(second->finest / first->finest * (width > 0.0F ? second->width / width : 1.0F));
    const int32_t reach = first->octave_count > 0U && second->octave_count > 0U ? steps * (appearance_most_octaves - 1) : -1;
    Appearance_texture_difference found = {};
    for (int32_t at = -reach; at <= reach; at++) {
        const float shift = (float)at / (float)steps;
        Appearance_texture_difference tried = appearance_aligned(first, second, shift - offset, turning);
        tried.octaves = width > 0.0F || second->width <= 0.0F ? shift : shift + __builtin_log2f(second->width);
        tried.distance = width > 0.0F ? tried.distance + octave * __builtin_fabsf(shift) : tried.distance;
        found = tried.compared > 0U && (found.compared == 0U || tried.distance < found.distance) ? tried : found;
    }
    return found;
}

static inline Appearance_difference appearance_difference(
    const Appearance_measurement* _Nonnull const first, const Appearance_measurement* _Nonnull const second, const Appearance_comparison comparison, float* _Nonnull const workspace) {
    const Appearance_difference found = {appearance_recolored(first, second, comparison, workspace), appearance_retextured(first, second, comparison.turning)};
    return found;
}

#ifdef __cplusplus
}
#endif
#pragma clang diagnostic pop
#pragma clang unsafe_buffer_usage end
#endif
