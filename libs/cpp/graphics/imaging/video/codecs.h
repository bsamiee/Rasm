#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/random/hash.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/field.h"
#else
#include <stddef.h>
#include <stdint.h>

#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_codec_constant_previous };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_codec_limit : uint32_t {
    imaging_codec_limit_cell = 8U,
    imaging_codec_limit_macroblock = 16U,
    imaging_codec_limit_block = 64U
} imaging_codec_limit;

// --- [JPEG]

typedef enum __attribute__((enum_extensibility(closed))) imaging_jpeg_limit : uint32_t {
    imaging_jpeg_limit_tile_width = 32U,
    imaging_jpeg_limit_tile_height = 16U,
    imaging_jpeg_limit_steps = 192U
} imaging_jpeg_limit;

typedef enum __attribute__((enum_extensibility(closed))) imaging_jpeg_color : uint32_t {
    imaging_jpeg_color_luminance = 0x01U,
    imaging_jpeg_color_rgb = 0x03U,
    imaging_jpeg_color_cmyk = 0x04U,
    imaging_jpeg_color_ycbcr_444 = 0x13U,
    imaging_jpeg_color_ycck = 0x14U,
    imaging_jpeg_color_ycbcr_422 = 0x113U,
    imaging_jpeg_color_ycbcr_411 = 0x213U,
    imaging_jpeg_color_ycbcr_420 = 0x1113U,
    imaging_jpeg_color_ycbcr_410 = 0x1213U
} imaging_jpeg_color;

typedef struct SUBJECT(quality) imaging_jpeg {
    int32_t quality PARAMETER(parameter_unit_one, 1, 100, "Quality on the scale of the Independent JPEG Group, which scales the steps. 50 takes them as they stand") USUAL(5, 95);
    imaging_jpeg_color color MEANING("Planes from the lowest digit, then 1 for color differences, then halvings of their width and of their height");
    uint8_t steps
        MEANING("Quantization steps of a camera or a file, row by row from the lowest frequencies: 64 for light, 64 for blue and 64 for red difference. 0 takes the step of the standard, and "
                "red without its own takes that of blue")[imaging_jpeg_limit_steps];
} imaging_jpeg;

typedef struct imaging_jpeg_copy {
    imaging_jpeg coding;
    uint32_t left MEANING("Pixels cut from the left of the picture before it was saved, which moves the grid of its blocks. The picture keeps its size");
    uint32_t top MEANING("Pixels cut from its top");
    uint32_t width MEANING("Pixels it was saved at, 0 for those of the copy before");
    uint32_t height;
} imaging_jpeg_copy;

// --- [ENCODING]

typedef enum __attribute__((enum_extensibility(closed))) imaging_codec_unknown_motion : uint32_t {
    imaging_codec_unknown_motion_still MEANING("The block stands still"),
    imaging_codec_unknown_motion_kept MEANING("It keeps the vector its place had in the picture before, which carries a movement through a cut"),
    imaging_codec_unknown_motion_neighboring MEANING("It takes the motion of the blocks around it")
} imaging_codec_unknown_motion;

typedef struct SUBJECT(quality) imaging_codec_motion {
    shading_motion_field field SUPPLIED("What its stored vectors mean, and how its picture lies on this one");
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
    shading_random_seed seed;
} imaging_codec_damage;

typedef struct SUBJECT(quality) imaging_codec_stream {
    imaging_codec_motion motion MEANING("Motion of the picture itself, which the encoder codes it by");
    imaging_codec_motion drag
        MEANING("Motion of another clip, a simulation or a stroke. Where one is given the decoder moves what it showed by this, while the encoder still goes by the picture's own");
    imaging_codec_partition partition;
    imaging_codec_damage damage MEANING("What breaks and heals. Each of its controls can follow a field, read once a block, or once for every 8 pixels where its reach is a texel");
    imaging_jpeg correction MEANING("Quality and planes of what is sent");
    float tolerance PARAMETER(parameter_unit_one, 0.0F, 255.0F, "Code values by which the change of a block may pass its own detail before the encoder sends it whole. 255 never sends one for that")
        USUAL(0.0F, 32.0F);
    float smoothing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Largest step between neighboring blocks that is smoothed away before the next picture follows this one, 0 for hard edges")
        USUAL(0.0F, 0.15F);
    float interval SUPPLIED("Seconds since the picture shown before this one");
    float time SUPPLIED("Time of this picture in seconds, which its fields read");
    uint32_t group PARAMETER(parameter_unit_one,
        0U,
        65536U,
        "Pictures from one whole picture to the next, 0 for none after the first. A block that arrives in one starts anew, so a picture comes back after a jump from as many whole ones as may be lost "
        "in a row") USUAL(0.0F, 300.0F);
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
    [[gnu::always_inline]] auto operator()(const Field_site, const Read read) const -> Field_sample {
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

static_assert(sizeof(imaging_jpeg) == 200U && alignof(imaging_jpeg) == 4U);
static_assert(sizeof(imaging_jpeg_copy) == 216U && __builtin_offsetof(imaging_jpeg_copy, left) == 200U);
static_assert(sizeof(imaging_codec_motion) == 44U && sizeof(imaging_codec_partition) == 20U && sizeof(imaging_codec_measurement) == 4U);
static_assert(sizeof(imaging_codec_damage) == 84U && alignof(imaging_codec_damage) == 4U && __builtin_offsetof(imaging_codec_damage, seed) == 72U);
static_assert(sizeof(imaging_codec_stream) == 416U && alignof(imaging_codec_stream) == 4U && __builtin_offsetof(imaging_codec_stream, correction) == 192U);
static_assert(sizeof(imaging_codec_block) == 60U && alignof(imaging_codec_block) == 4U && __builtin_offsetof(imaging_codec_block, side) == 52U);

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

// --- [ROLES]

typedef enum __attribute__((enum_extensibility(closed))) imaging_jpeg_role : uint32_t {
    imaging_jpeg_role_picture MEANING("Picture before it is saved"),
    imaging_jpeg_role_saved MEANING("Picture as the last file gives it back")
} imaging_jpeg_role;

typedef struct imaging_jpeg_history {
    const imaging_jpeg_copy* _Nullable copies MEANING("Saves in the order they were made, each of the one before");
    size_t copy_count;
    shading_color_pixel pixels MEANING("How the picture given and the one saved hold color. A file holds display values from 0 to 1, whatever it is handed");
} imaging_jpeg_history;

typedef enum __attribute__((enum_extensibility(open))) imaging_codec_role : uint32_t {
    imaging_codec_role_picture MEANING("Picture the encoder is given"),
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
    const void* _Nullable fields MEANING("Chain of the fields its controls follow, as field_graph_lower writes it for the stream with imaging_codec_measurement_type as its first added type. They "
                                         "read the picture as its numbers stand");
    shading_color_pixel pixels
        MEANING("How the picture, the older ones and those shown hold color. A stream codes and keeps display values from 0 to 1, whatever it is handed, and gives back what it was given");
} imaging_codec;

#pragma clang assume_nonnull end

#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline uint32_t imaging_jpeg_lead(const uint32_t cut, const uint32_t tile) { return (tile - cut % tile) % tile; }

static inline uint32_t imaging_codec_cells(const uint32_t pixels) { return (pixels - 1U) / imaging_codec_limit_cell + 1U; }

MEANING("Pictures since the last one the encoder sent whole, 0 for that one") static inline uint32_t imaging_codec_since(const uint32_t frame, const uint32_t group) {
    return group > 0U ? frame % group : frame;
}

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

#endif
