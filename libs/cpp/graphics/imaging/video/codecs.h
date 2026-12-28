#pragma once

#include "graphics/shading/motion.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_codec_limit : uint32_t {
    imaging_codec_limit_cell = 8U,
    imaging_codec_limit_macroblock = 16U,
    imaging_codec_limit_block = 64U
} imaging_codec_limit;

// --- [JPEG]

typedef enum __attribute__((enum_extensibility(closed))) Jpeg_limit : uint32_t { jpeg_limit_tile_width = 32U, jpeg_limit_tile_height = 16U, jpeg_limit_steps = 192U } Jpeg_limit;

typedef enum __attribute__((enum_extensibility(closed))) Jpeg_color_code : uint32_t {
    jpeg_color_code_luminance = 0x01U,
    jpeg_color_code_rgb = 0x03U,
    jpeg_color_code_cmyk = 0x04U,
    jpeg_color_code_ratio444 = 0x13U,
    jpeg_color_code_ycck = 0x14U,
    jpeg_color_code_ratio422 = 0x113U,
    jpeg_color_code_ratio411 = 0x213U,
    jpeg_color_code_ratio420 = 0x1113U,
    jpeg_color_code_ratio410 = 0x1213U
} Jpeg_color_code;

typedef struct SUBJECT(quality) Jpeg_parameters {
    int32_t quality PARAMETER(parameter_unit_one, 1, 100, "Quality on the scale of the Independent JPEG Group, which scales the steps. 50 takes them as they stand") USUAL(5, 95);
    Jpeg_color_code color MEANING("Planes from the lowest digit, then 1 for color differences, then halvings of their width and of their height");
    uint8_t steps
        MEANING("Quantization steps of a camera or a file, row by row from the lowest frequencies: 64 for light, 64 for blue and 64 for red difference. 0 takes the step of the standard, and "
                "red without its own takes that of blue")[jpeg_limit_steps];
} Jpeg_parameters;

typedef struct imaging_jpeg_save {
    Jpeg_parameters coding;
    uint32_t left MEANING("Pixels cut from the left of the picture before it was saved, which moves the grid of its blocks. The picture keeps its size");
    uint32_t top MEANING("Pixels cut from its top");
} imaging_jpeg_save;

// --- [ENCODING]

typedef enum __attribute__((enum_extensibility(closed))) imaging_codec_unknown_motion : uint32_t {
    imaging_codec_unknown_motion_still MEANING("The block stands still"),
    imaging_codec_unknown_motion_kept MEANING("It keeps the vector its place had in the picture before, which carries a movement through a cut"),
    imaging_codec_unknown_motion_neighboring MEANING("It takes the motion of the blocks around it")
} imaging_codec_unknown_motion;

typedef struct SUBJECT(quality) imaging_codec_motion {
    motion_field field SUPPLIED("What its stored vectors mean, and how its picture lies on this one");
    float pace PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Seconds of its clip that pass for each second shown, 0 where it stands and below 0 where it runs back") USUAL(-2.0F, 2.0F);
    float known PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Least confidence of a motion a block follows");
    imaging_codec_unknown_motion unknown MEANING("What a block does where no motion is known");
} imaging_codec_motion;

typedef struct SUBJECT(quality) imaging_codec_partition {
    uint32_t largest PARAMETER(parameter_unit_pixel, 8U, 64U, "Side of the widest block: 8, 16, 32 or 64");
    uint32_t smallest PARAMETER(parameter_unit_pixel, 8U, 64U, "Side of the narrowest, at most the widest");
    float spread PARAMETER(parameter_unit_pixel, 0.0F, INFINITY, "Distance the motion inside a block may stray from its mean before the block divides in four") USUAL(0.25F, 4.0F);
    float precision PARAMETER(
        parameter_unit_one, 0.0F, 64.0F, "Steps a pixel divides into for a vector, 0 to keep it exact. The next picture adds what a step leaves over, so a slow motion comes in jumps")
        USUAL(1.0F, 16.0F);
    float form PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of color against place in choosing the block a pixel goes with. 0 cuts straight along the blocks, 1 along the edges of what they carry")
        USUAL(0.0F, 0.9F);
} imaging_codec_partition;

// --- [DAMAGE]

typedef struct SUBJECT(quality) imaging_codec_damage {
    packed_float2 pictures PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light and of the color lost where a whole picture is sent. 1 carries the old picture through a cut")
        LANES("light", "color");
    packed_float2 blocks PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Share lost where the encoder sends one block whole, as motion explains nothing there. 0 lets the new picture in where it changes most")
        LANES("light", "color");
    packed_float2 corrections PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Share lost where a block corrects what was there. 1 drags the old picture along the motion, and 1 for color alone leaves old color under new light")
        LANES("light", "color");
    float vectors PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of blocks whose motion is lost");
    float repeats PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of blocks that move by the vector of the picture before once more. 1 for a few pictures makes a bloom");
    float holds PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of blocks that stay as they stood");
    float stale PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of blocks that follow one of the older pictures");
    float heals PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of blocks sent whole that arrive whatever else is lost");
    float recovery PARAMETER(parameter_unit_per_second, 0.0F, INFINITY, "Rate at which each pixel returns to the clean picture, so a break fades with no block to see") USUAL(0.0F, 10.0F);
    float overshoot PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Share of its motion a block moves beyond it") USUAL(-2.0F, 2.0F);
    float stray PARAMETER(parameter_unit_pixel, 0.0F, 4096.0F, "Distance a lost vector may point away, 0 for a block that stands still") USUAL(0.0F, 128.0F);
    float drift PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the full range by which a lost correction shifts light and color, which adds up until the block heals") USUAL(0.0F, 0.2F);
    uint32_t slice PARAMETER(
        parameter_unit_one, 0U, 65536U, "Macroblocks from one mark a decoder recovers at to the next. A broken block takes the rest of its slice with it, 0 or 1 breaking blocks alone")
        USUAL(0.0F, 120.0F);
    float likeness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How alike the draws of neighboring blocks are. 0 scatters what befalls them, 1 breaks and heals whole patches");
    float patch PARAMETER(parameter_unit_pixel, 0.0F, INFINITY, "Size of those patches") USUAL(32.0F, 512.0F);
    metal_seed_parameters seed;
} imaging_codec_damage;

typedef struct SUBJECT(quality) imaging_codec_stream {
    imaging_codec_motion motion MEANING("Motion of the picture itself, which the encoder codes it by");
    imaging_codec_motion drag
        MEANING("Motion of another clip, a simulation or a stroke. Where one is given the decoder moves what it showed by this, while the encoder still goes by the picture's own");
    imaging_codec_partition partition;
    imaging_codec_damage damage MEANING("What breaks and heals. Each of its controls can follow a field, read once a block, or once for every 8 pixels where its reach is a texel");
    Jpeg_parameters correction MEANING("Quality and planes of what is sent");
    float tolerance PARAMETER(parameter_unit_one, 0.0F, 255.0F, "Code values by which the change of a block may pass its own detail before the encoder sends it whole. 255 never sends one for that")
        USUAL(0.0F, 32.0F);
    float smoothing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Largest step between neighboring blocks that is smoothed away before the next picture follows this one, 0 for hard edges")
        USUAL(0.0F, 0.15F);
    float interval SUPPLIED("Seconds since the picture shown before this one");
    float time SUPPLIED("Time of this picture in seconds, which its fields read");
    uint32_t group PARAMETER(parameter_unit_one,
        0U,
        65536U,
        "Pictures from one whole picture to the next, 0 for none after the first. One that arrives everywhere, with no control that follows a field, starts the stream again, and nothing before it "
        "counts") USUAL(0.0F, 300.0F);
    uint32_t frame SUPPLIED("Pictures since the shot began. 0 at a cut, which sends the whole picture");
} imaging_codec_stream;

// --- [FIELDS]

typedef enum __attribute__((enum_extensibility(closed))) imaging_codec_quantity : uint32_t {
    imaging_codec_quantity_motion MEANING("Pixels a block moves from picture to picture, the same right and down, and the confidence in it"),
    imaging_codec_quantity_change MEANING("Code values by which a block differs from what the encoder expects there, those of its own detail, its light from 0 to 1 and the pixels of its side")
} imaging_codec_quantity;

typedef struct imaging_codec_measurement {
    imaging_codec_quantity quantity MEANING("What a field takes from the block under it, so damage follows the motion of the other clip or gathers where the picture changes");
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(const Field_site, const Read read) const -> Field_sample {
        return read.measured(quantity, float4(0.0F));
    }
#endif
} imaging_codec_measurement;

// --- [BLOCKS]

typedef struct imaging_codec_block {
    packed_float2 vector MEANING("Pixels the decoder moved the block by, right and down");
    packed_float2 left MEANING("Part of its motion no vector has carried yet");
    packed_float2 expected MEANING("Vector the encoder believes was used");
    packed_float3 tone MEANING("Mean color it carries, which a pixel between blocks is matched to");
    packed_float3 shift MEANING("Error left in its light and its two color differences");
    float fading MEANING("Share of the clean picture each of its pixels returns by");
    uint16_t side MEANING("Pixels along a side");
    uint16_t older MEANING("Older picture it follows, counted from 1. 0 for the one shown before");
    bool whole MEANING("Sent whole");
    bool light MEANING("Its light arrived");
    bool color MEANING("Its color arrived");
} imaging_codec_block;

static_assert(sizeof(Jpeg_parameters) == 200U && alignof(Jpeg_parameters) == 4U);
static_assert(sizeof(imaging_jpeg_save) == 208U && __builtin_offsetof(imaging_jpeg_save, left) == 200U);
static_assert(sizeof(imaging_codec_motion) == 44U && sizeof(imaging_codec_partition) == 20U && sizeof(imaging_codec_measurement) == 4U);
static_assert(sizeof(imaging_codec_damage) == 84U && alignof(imaging_codec_damage) == 4U && __builtin_offsetof(imaging_codec_damage, seed) == 72U);
static_assert(sizeof(imaging_codec_stream) == 416U && alignof(imaging_codec_stream) == 4U && __builtin_offsetof(imaging_codec_stream, correction) == 192U);
static_assert(sizeof(imaging_codec_block) == 60U && alignof(imaging_codec_block) == 4U && __builtin_offsetof(imaging_codec_block, side) == 52U);

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

// --- [ROLES]

typedef enum __attribute__((enum_extensibility(closed))) imaging_jpeg_role : uint32_t {
    imaging_jpeg_role_picture MEANING("Picture before it is saved, in display code values, premultiplied"),
    imaging_jpeg_role_saved MEANING("Picture as the last file gives it back")
} imaging_jpeg_role;

typedef struct imaging_jpeg_copy {
    imaging_jpeg_save save;
    uint32_t width MEANING("Pixels it was saved at, 0 for those of the copy before");
    uint32_t height;
} imaging_jpeg_copy;

typedef struct imaging_jpeg_history {
    const imaging_jpeg_copy* _Nullable copies MEANING("Saves in the order they were made, each of the one before");
    size_t copy_count;
} imaging_jpeg_history;

typedef enum imaging_codec_role : uint32_t {
    imaging_codec_role_picture MEANING("Picture the encoder is given, in display code values from 0 to 1"),
    imaging_codec_role_motion MEANING("Motion of that picture"),
    imaging_codec_role_drag MEANING("Motion that moves what was shown, in place of the picture's own"),
    imaging_codec_role_older MEANING("Pictures stale blocks follow, a plane for each: some shown earlier, or any others"),
    imaging_codec_role_shown MEANING("Picture the decoder shows"),
    imaging_codec_role_clean MEANING("Picture the encoder believes it shows"),
    imaging_codec_role_followed MEANING("First picture the fields read. The others take the roles after it, by their number in the chain")
} imaging_codec_role;

typedef enum __attribute__((enum_extensibility(closed))) imaging_codec_pair : uint32_t { imaging_codec_pair_shown, imaging_codec_pair_clean, imaging_codec_pair_blocks } imaging_codec_pair;

typedef struct imaging_codec {
    imaging_codec_stream stream;
    const void* _Nullable fields MEANING("Chain of the fields its controls follow, as field_graph_lower writes it for the stream with imaging_codec_measurement_type as its first added type");
} imaging_codec;

// --- [VALUES] --------------------------------------------------------------------------

PRESET imaging_codec_motion imaging_codec_motion_picture = {
    .field = {.across = {1.0F, 0.0F}, .down = {0.0F, 1.0F}, .span = -1.0F, .confident = 1U}, .pace = 1.0F, .known = 0.25F, .unknown = imaging_codec_unknown_motion_neighboring
};

PRESET imaging_codec_motion imaging_codec_motion_clip = {
    .field = {.across = {1.0F, 0.0F}, .down = {0.0F, 1.0F}, .span = -1.0F, .confident = 1U, .fit = picture_fit_covering}, .pace = 1.0F, .known = 0.25F, .unknown = imaging_codec_unknown_motion_kept
};

PRESET imaging_codec_partition imaging_codec_partition_quadtree = {.largest = imaging_codec_limit_block, .smallest = imaging_codec_limit_cell, .spread = 1.0F, .precision = 4.0F};

PRESET imaging_codec_partition imaging_codec_partition_macroblock = {.largest = imaging_codec_limit_macroblock, .smallest = imaging_codec_limit_macroblock, .precision = 2.0F};

PRESET imaging_codec_stream imaging_codec_stream_clean = {
    .motion = imaging_codec_motion_picture,
    .drag = imaging_codec_motion_clip,
    .partition = imaging_codec_partition_quadtree,
    .correction = {.quality = 40, .color = jpeg_color_code_ratio420},
    .tolerance = 4.0F,
    .smoothing = 0.04F,
    .group = 48U
};

PRESET imaging_codec_stream imaging_codec_stream_packet_loss = {
    .motion = imaging_codec_motion_picture,
    .drag = imaging_codec_motion_clip,
    .partition = imaging_codec_partition_macroblock,
    .damage = {.pictures = {0.004F, 0.008F}, .blocks = {0.004F, 0.008F}, .corrections = {0.002F, 0.004F}, .vectors = 0.002F, .heals = 0.02F, .stray = 24.0F, .drift = 0.05F, .slice = 40U},
    .correction = {.quality = 30, .color = jpeg_color_code_ratio420},
    .tolerance = 4.0F,
    .smoothing = 0.04F,
    .group = 48U
};

PRESET imaging_codec_stream imaging_codec_stream_stale_color = {
    .motion = imaging_codec_motion_picture,
    .drag = imaging_codec_motion_clip,
    .partition = imaging_codec_partition_quadtree,
    .damage = {.pictures = {0.0F, 1.0F}, .blocks = {0.0F, 1.0F}, .corrections = {0.0F, 1.0F}},
    .correction = {.quality = 40, .color = jpeg_color_code_ratio420},
    .tolerance = 4.0F
};

PRESET imaging_codec_stream imaging_codec_stream_datamosh = {
    .motion = imaging_codec_motion_picture,
    .drag = imaging_codec_motion_clip,
    .partition = imaging_codec_partition_macroblock,
    .damage = {.pictures = {1.0F, 1.0F}, .corrections = {1.0F, 1.0F}},
    .correction = {.quality = 60, .color = jpeg_color_code_ratio420},
    .tolerance = 8.0F
};

#pragma clang assume_nonnull end

#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline uint32_t imaging_jpeg_lead(const uint32_t cut, const uint32_t tile) { return (tile - cut % tile) % tile; }

static inline uint32_t imaging_codec_cells(const uint32_t pixels) { return (pixels - 1U) / imaging_codec_limit_cell + 1U; }

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

[[gnu::nothrow]] MEANING("Passes that save a picture as JPEG any number of times, each with its own tables, crop and size") size_t imaging_jpeg_plan(
    const imaging_jpeg_history* history, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Type of imaging_codec_measurement, for the graph of the fields a stream follows") const struct field_type* imaging_codec_measurement_type(void);

[[gnu::nothrow]] MEANING("Passes that code a picture as a stream does, break the stream and show what a decoder makes of it") size_t imaging_codec_plan(
    const imaging_codec* clip, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#else

// --- [VALUES] --------------------------------------------------------------------------

namespace jpeg {

constexpr constant uint side = 8U;
constexpr constant uint block_samples = side * side;
constexpr constant uint tile_texels = uint(jpeg_limit_tile_width) * uint(jpeg_limit_tile_height);
constexpr constant uint tile_blocks = tile_texels / block_samples;
constexpr constant uint tile_samples = 4U * tile_texels;
constexpr constant float level = 128.0F;
constexpr constant float white = 255.0F;

constexpr constant uchar quantization[2][side][side] = {
    {{16, 11, 10, 16, 24, 40, 51, 61},
        {12, 12, 14, 19, 26, 58, 60, 55},
        {14, 13, 16, 24, 40, 57, 69, 56},
        {14, 17, 22, 29, 51, 87, 80, 62},
        {18, 22, 37, 56, 68, 109, 103, 77},
        {24, 35, 55, 64, 81, 104, 113, 92},
        {49, 64, 78, 87, 103, 121, 120, 101},
        {72, 92, 95, 98, 112, 100, 103, 99}},
    {{17, 18, 24, 47, 99, 99, 99, 99},
        {18, 21, 26, 66, 99, 99, 99, 99},
        {24, 26, 56, 99, 99, 99, 99, 99},
        {47, 66, 99, 99, 99, 99, 99, 99},
        {99, 99, 99, 99, 99, 99, 99, 99},
        {99, 99, 99, 99, 99, 99, 99, 99},
        {99, 99, 99, 99, 99, 99, 99, 99},
        {99, 99, 99, 99, 99, 99, 99, 99}}
};

constexpr auto cosine(const uint sixteenths) -> float {
    constexpr float first = 0.98078528F;
    return sixteenths > 16U  ? cosine(sixteenths % 32U > 16U ? 32U - sixteenths % 32U : sixteenths % 32U)
           : sixteenths > 8U ? -cosine(16U - sixteenths)
           : sixteenths > 1U ? 2.0F * first * cosine(sixteenths - 1U) - cosine(sixteenths - 2U)
           : sixteenths > 0U ? first
                             : 1.0F;
}

template <uint... Index>
constexpr auto waves_of(const metal::integer_sequence<uint, Index...>) -> metal::array<float, side * side> {
    return {{(Index < side ? 0.5F * M_SQRT1_2_F : 0.5F * cosine((2U * (Index % side) + 1U) * (Index / side)))...}};
}

constexpr constant metal::array<float, side * side> waves = waves_of(metal::make_integer_sequence<uint, side * side>{});

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COLOR]

static inline auto split(const float3 rgb, const float2 shares = rec601_luma_weights.xz) -> float3 {
    const float luma = rgb.g + metal::dot(rgb.rb - rgb.g, shares);
    return float3(luma, 0.5F * (rgb.br - luma) / (1.0F - shares.yx));
}

static inline auto joined(const float3 signal, const float2 shares = rec601_luma_weights.xz) -> float3 {
    const float2 span = 2.0F * signal.zy * (1.0F - shares);
    return signal.x + float3(span.x, -metal::dot(shares, span) / (1.0F - shares.x - shares.y), span.y);
}

struct Coding {
    Jpeg_parameters record;
    uint planes;
    bool differences;
    uint2 shift;

    [[gnu::always_inline]] explicit Coding(const Jpeg_parameters parameters)
        : record(parameters), planes(uint(parameters.color) & 7U), differences((uint(parameters.color) >> 4U & 1U) != 0U), shift(uint2(uint(parameters.color)) >> uint2(8U, 12U) & 3U) {}

    auto encoded(const float3 straight) const -> float4 {
        const float3 rgb = metal::round(metal::saturate(straight) * white);
        const float black = metal::max3(rgb.r, rgb.g, rgb.b);
        const float3 ink = planes == 4U ? safe_div(rgb * white, float3(black), float3(white)) : rgb;
        const float3 signal = split(planes == 4U ? white - ink : rgb) + float3(0.0F, level, level);
        return metal::clamp(metal::round(float4(differences || planes == 1U ? signal : ink, black)), 0.0F, white);
    }

    auto decoded(const float4 samples) const -> float3 {
        const float3 light = differences ? metal::rint(joined(samples.xyz - float3(0.0F, level, level))) : planes == 1U ? samples.xxx : samples.rgb;
        const float3 shown = planes == 4U ? (differences ? white - light : light) * (samples.a / white) : light;
        return metal::clamp(metal::round(shown), 0.0F, white) / white;
    }

    // --- [PLANES]

    auto halvings(const uint plane) const -> uint2 { return plane == 1U || plane == 2U ? shift : uint2(0U); }

    auto color_blocks() const -> uint { return tile_blocks >> (shift.x + shift.y); }

    auto blocks() const -> uint { return tile_blocks * (planes == 4U ? 2U : 1U) + (planes > 1U ? 2U * color_blocks() : 0U); }

    auto plane_of(const uint block) const -> uint { return block < tile_blocks ? 0U : metal::min(1U + (block - tile_blocks) / color_blocks(), 3U); }

    auto first_block(const uint plane) const -> uint { return plane == 0U ? 0U : tile_blocks + (plane - 1U) * color_blocks(); }

    auto columns(const uint plane) const -> uint { return (uint(jpeg_limit_tile_width) / side) >> halvings(plane).x; }

    auto slot(const uint plane, const uint2 sample) const -> uint {
        const uint2 block = sample / side;
        const uint2 inside = sample % side;
        return (first_block(plane) + block.y * columns(plane) + block.x) * block_samples + inside.y * side + inside.x;
    }

    template <typename Read>
    auto pooled(const uint at, const Read read) const -> float {
        const uint block = at / block_samples;
        const uint plane = plane_of(block);
        const uint inside = at % block_samples;
        const uint within = block - first_block(plane);
        const uint2 halved = halvings(plane);
        const uint2 corner = (uint2(within % columns(plane), within / columns(plane)) * side + uint2(inside % side, inside / side)) << halved;
        const float2 sum = fold(Steps<side>(1U << (halved.x + halved.y)), float2(0.0F), [&](const uint tap, const float2 held) {
            const float code = read(corner + uint2(tap & ((1U << halved.x) - 1U), tap >> halved.x))[plane];
            return metal::isnan(code) ? held : held + float2(code, 1.0F);
        });
        return sum.y > 0.0F ? sum.x / sum.y : NAN;
    }

    // --- [BLOCKS]

    auto step(const uint plane, const uint at) const -> float {
        const uint table = differences && plane < 3U ? plane : 0U;
        const auto stated = [&](const uint from) { return int(record.steps[from * block_samples + at]); };
        const int own = stated(table) > 0 ? stated(table) : stated(metal::min(table, 1U));
        const int base = own > 0 ? own : int(quantization[metal::min(table, 1U)][at / side][at % side]);
        const int scale = record.quality < 50 ? 5000 / metal::max(record.quality, 1) : 2 * (100 - metal::min(record.quality, 100));
        return float(metal::clamp((base * scale + 50) / 100, 1, 255));
    }

    [[gnu::always_inline]] auto recode(const threadgroup float* const basis, threadgroup float* const block, const uint plane, const Worker lane) const -> void {
        const auto loaded = [](const threadgroup float* const from, const bool turned) __attribute__((always_inline)) {
            metal::simdgroup_float8x8 matrix(0.0F);
            metal::simdgroup_load(matrix, from, side, ulong2(0UL), turned);
            return matrix;
        };
        const auto transformed = [&](const auto first, const auto last) __attribute__((always_inline)) {
            metal::simdgroup_barrier(metal::mem_flags::mem_threadgroup);
            metal::simdgroup_store(first * loaded(block, false) * last, block, side);
            metal::simdgroup_barrier(metal::mem_flags::mem_threadgroup);
        };
        const float2 seen = metal::simd_sum(
            fold_share<block_samples>(block_samples, lane, float2(0.0F), [&](const uint at, const float2 held) { return metal::isnan(block[at]) ? held : held + float2(block[at], 1.0F); }));
        const float mean = seen.x / metal::max(seen.y, 1.0F);
        const auto forward = loaded(basis, false);
        const auto inverse = loaded(basis, true);
        each_share<block_samples>(block_samples, lane, [&](const uint at) { block[at] = (metal::isnan(block[at]) ? mean : block[at]) - level; });
        transformed(forward, inverse);
        each_share<block_samples>(block_samples, lane, [&](const uint at) { block[at] = metal::rint(block[at] / step(plane, at)) * step(plane, at); });
        transformed(inverse, forward);
    }
};

[[gnu::always_inline]] static inline auto recoded(
    const Coding coding, const float4 codes, threadgroup float4* const texels, threadgroup float* const samples, const uint2 local, const uint own, const Worker lane, const Worker wave) -> float4 {
    texels[own] = codes;
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each_share<tile_samples>(coding.blocks() * block_samples, {own, tile_texels}, [&](const uint at) {
        samples[at] = coding.pooled(at, [&](const uint2 texel) { return texels[texel.y * uint(jpeg_limit_tile_width) + texel.x]; });
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    threadgroup float* const basis = reinterpret_cast<threadgroup float*>(texels);
    static_cast<void>(own < block_samples ? (basis[own] = waves[own]) : 0.0F);
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each_share<tile_samples / block_samples>(coding.blocks(), wave, [&](const uint block) { coding.recode(basis, samples + block * block_samples, coding.plane_of(block), lane); });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const auto plane = [&](const uint index) { return index < coding.planes ? samples[coding.slot(index, local >> coding.halvings(index))] : 0.0F; };
    return level + float4(plane(0U), plane(1U), plane(2U), plane(3U));
}

}

#endif
