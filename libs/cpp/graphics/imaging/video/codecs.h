#pragma once

#include "graphics/shading/motion.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "jpeg.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/sample.h"
#include "graphics/shading/fields/site.h"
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

// --- [ENCODING]

typedef enum __attribute__((enum_extensibility(closed))) imaging_codec_unknown_motion : uint32_t {
    imaging_codec_unknown_motion_still MEANING("The block stands still"),
    imaging_codec_unknown_motion_kept MEANING("It keeps the vector its place had in the picture before, which carries a movement through a cut"),
    imaging_codec_unknown_motion_neighboring MEANING("It takes the motion of the blocks around it")
} imaging_codec_unknown_motion;

typedef struct imaging_codec_motion {
    motion_field field MEANING("What its stored vectors mean, and how its picture lies on this one");
    float pace PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Seconds of its clip that pass for each second shown, 0 where it stands and below 0 where it runs back") USUAL(-2.0F, 2.0F);
    float known PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Least confidence of a motion a block follows");
    imaging_codec_unknown_motion unknown MEANING("What a block does where no motion is known");
} imaging_codec_motion;

typedef struct imaging_codec_partition {
    uint32_t largest MEANING("Side of the widest block in pixels: 8, 16, 32 or 64");
    uint32_t smallest MEANING("Side of the narrowest, at most the widest");
    float spread PARAMETER(parameter_unit_pixel, 0.0F, INFINITY, "Distance the motion inside a block may stray from its mean before the block divides in four") USUAL(0.25F, 4.0F);
    float precision PARAMETER(
        parameter_unit_one, 0.0F, 64.0F, "Steps a pixel divides into for a vector, 0 to keep it exact. The next picture adds what a step leaves over, so a slow motion comes in jumps")
        USUAL(1.0F, 16.0F);
    float form PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of color against place in choosing the block a pixel goes with. 0 cuts straight along the blocks, 1 along the edges of what they carry")
        USUAL(0.0F, 0.9F);
} imaging_codec_partition;

// --- [DAMAGE]

typedef struct imaging_codec_damage {
    packed_float2 pictures MEANING("Share of the light and of the color lost where a whole picture is sent. 1 carries the old picture through a cut");
    packed_float2 blocks MEANING("Share lost where the encoder sends one block whole, as motion explains nothing there. 0 lets the new picture in where it changes most");
    packed_float2 corrections MEANING("Share lost where a block corrects what was there. 1 drags the old picture along the motion, and 1 for color alone leaves old color under new light");
    float vectors PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of blocks whose motion is lost");
    float repeats PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of blocks that move by the vector of the picture before once more. 1 for a few pictures makes a bloom");
    float holds PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of blocks that stay as they stood");
    float stale PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of blocks that follow one of the older pictures");
    float heals PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of blocks sent whole that arrive whatever else is lost");
    float recovery PARAMETER(parameter_unit_per_second, 0.0F, INFINITY, "Rate at which each pixel returns to the clean picture, so a break fades with no block to see") USUAL(0.0F, 10.0F);
    float overshoot PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Share of its motion a block moves beyond it") USUAL(-2.0F, 2.0F);
    float stray PARAMETER(parameter_unit_pixel, 0.0F, 4096.0F, "Distance a lost vector may point away, 0 for a block that stands still") USUAL(0.0F, 128.0F);
    float drift PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the full range by which a lost correction shifts light and color, which adds up until the block heals") USUAL(0.0F, 0.2F);
    uint32_t slice MEANING("Macroblocks from one mark a decoder recovers at to the next. A broken block takes the rest of its slice with it, 0 or 1 breaking blocks alone");
    float likeness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How alike the draws of neighboring blocks are. 0 scatters what befalls them, 1 breaks and heals whole patches");
    float patch PARAMETER(parameter_unit_pixel, 0.0F, INFINITY, "Size of those patches") USUAL(32.0F, 512.0F);
    metal_seed_parameters seed;
} imaging_codec_damage;

typedef struct imaging_codec_stream {
    imaging_codec_motion motion MEANING("Motion of the picture itself, which the encoder codes it by");
    imaging_codec_motion drag MEANING(
        "Motion of another clip, a simulation or a stroke. Where one is given the decoder moves what it showed by this, while the encoder still goes by the picture's own");
    imaging_codec_partition partition;
    imaging_codec_damage damage MEANING("What breaks and heals. Each of its controls can follow a field, read once a block, or once for every 8 pixels where its reach is a texel");
    Jpeg_parameters correction MEANING("Quality and planes of what is sent");
    float tolerance PARAMETER(parameter_unit_one, 0.0F, 255.0F, "Code values by which the change of a block may pass its own detail before the encoder sends it whole. 255 never sends one for that")
        USUAL(0.0F, 32.0F);
    float smoothing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Largest step between neighboring blocks that is smoothed away before the next picture follows this one, 0 for hard edges")
        USUAL(0.0F, 0.15F);
    float interval PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time since the picture shown before this one");
    float time PARAMETER(parameter_unit_second, -INFINITY, INFINITY, "Time of this picture, which its fields read");
    uint32_t group MEANING("Pictures from one whole picture to the next, 0 for none after the first");
    uint32_t frame MEANING("Pictures since the shot began. 0 at a cut, which sends the whole picture");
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

static_assert(sizeof(imaging_codec_motion) == 44U && sizeof(imaging_codec_partition) == 20U && sizeof(imaging_codec_measurement) == 4U);
static_assert(sizeof(imaging_codec_damage) == 84U && alignof(imaging_codec_damage) == 4U && __builtin_offsetof(imaging_codec_damage, seed) == 72U);
static_assert(sizeof(imaging_codec_stream) == 416U && alignof(imaging_codec_stream) == 4U && __builtin_offsetof(imaging_codec_stream, correction) == 192U);

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

// --- [ROLES]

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

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Type of imaging_codec_measurement, for the graph of the fields a stream follows") const struct field_type* imaging_codec_measurement_type(void);

[[gnu::nothrow]] MEANING("Passes that code a picture as a stream does, break the stream and show what a decoder makes of it") size_t
    imaging_codec_plan(const imaging_codec* clip, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#endif
