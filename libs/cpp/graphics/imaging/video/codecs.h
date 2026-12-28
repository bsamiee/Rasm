#pragma once

#include "graphics/imaging/video/jpeg.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/hash.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Codec_limit : uint32_t { codec_limit_block = 16U } Codec_limit;

typedef struct Codec_damage {
    float keys PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the blocks of a whole picture that arrive broken, 1 leaving the picture before in place through a cut");
    float vectors PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of blocks whose motion arrives broken, which then stand still");
    float luma PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of blocks whose correction of light arrives broken, 1 dragging the old picture along the new motion");
    float chroma PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of blocks whose correction of color arrives broken, 1 leaving old color under new light");
} Codec_damage;

typedef struct Codec_prediction {
    Jpeg_parameters correction MEANING("Quality and planes of what a frame adds to the one before");
    Codec_damage damage;
    float overshoot PARAMETER(parameter_unit_one, -1.0F, 8.0F, "Share of its motion each block moves beyond it");
    uint32_t slice MEANING("Blocks from one mark a decoder recovers at to the next. A broken block takes the rest of its slice with it, 0 or 1 breaking blocks alone");
    uint32_t interval MEANING("Frames from one whole picture to the next, 0 for none after the first");
    uint32_t frame MEANING("Frames since the start");
    uint32_t seed MEANING("Draw of the damage");

#ifdef __METAL_VERSION__
    auto whole() const -> bool { return interval > 0U && frame % interval == 0U; }

    auto broken(const uint block) const {
        const uint length = metal::max(slice, 1U);
        const float4 draws = unit_draws(pcg(uint4(block / length, frame, seed, length)));
        const float reached = float(block % length + 1U);
        return [=](const float share, const uint part) { return draws[part] < 1.0F - metal::powr(1.0F - share, reached); };
    }
#endif
} Codec_prediction;

static_assert(sizeof(Codec_damage) == 16U && alignof(Codec_damage) == 4U);
static_assert(sizeof(Codec_prediction) == 44U && alignof(Codec_prediction) == 4U);

// --- [VALUES] --------------------------------------------------------------------------

PRESET Codec_prediction codec_prediction_stream = {.correction = {.quality = 40, .color = jpeg_color_code_ratio420}, .slice = 40U, .interval = 48U};

PRESET Codec_prediction codec_prediction_packet_loss = {
    .correction = {.quality = 30, .color = jpeg_color_code_ratio420}, .damage = {.keys = 0.004F, .vectors = 0.002F, .luma = 0.002F, .chroma = 0.004F}, .slice = 40U, .interval = 48U
};

PRESET Codec_prediction codec_prediction_stale_color = {.correction = {.quality = 40, .color = jpeg_color_code_ratio420}, .damage = {.keys = 1.0F, .chroma = 1.0F}};

PRESET Codec_prediction codec_prediction_datamosh = {.correction = {.quality = 40, .color = jpeg_color_code_ratio420}, .damage = {.keys = 1.0F, .luma = 1.0F, .chroma = 1.0F}};

PRESET Codec_prediction codec_prediction_datamosh_bloom = {.correction = {.quality = 40, .color = jpeg_color_code_ratio420}, .damage = {.keys = 1.0F, .luma = 1.0F, .chroma = 1.0F}, .overshoot = 1.0F};
