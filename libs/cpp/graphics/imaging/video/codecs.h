#pragma once

#include "graphics/shading/motion.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "jpeg.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/random/hash.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Codec_limit : uint32_t { codec_limit_cell = 8U, codec_limit_macroblock = 16U, codec_limit_block = 64U, codec_limit_references = 4U } Codec_limit;

// --- [MOMENTS]

typedef enum __attribute__((flag_enum)) Codec_moment_flags : uint32_t {
    codec_moment_flags_none = 0U,
    codec_moment_flags_withheld MEANING("Whole pictures are lost, so the old picture runs on through a cut") = 1U << 0U,
    codec_moment_flags_sent MEANING("Every block is sent whole and arrives, which heals the picture") = 1U << 1U,
    codec_moment_flags_repeated MEANING("Blocks move by the vectors of the picture before once more, which makes a bloom") = 1U << 2U
} Codec_moment_flags;

typedef struct Codec_moment {
    uint32_t first MEANING("Frame it starts at");
    uint32_t length MEANING("Frames it lasts");
    Codec_moment_flags flags;
} Codec_moment;

// --- [MOTION]

typedef enum Codec_unknown_motion : uint32_t {
    codec_unknown_motion_still MEANING("The block stands still"),
    codec_unknown_motion_kept MEANING("It keeps the vector its place had in the picture before"),
    codec_unknown_motion_neighboring MEANING("It takes the motion of the blocks around it")
} Codec_unknown_motion;

typedef struct Codec_motion {
    motion_field field MEANING("Motion the blocks follow: of this clip, another clip, a renderer, a simulation or a drawn stroke");
    float interval PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time from the picture before to this one");
    float spread PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Pixels the motion inside a block may stray from its mean before the block divides in four") USUAL(0.25F, 4.0F);
    float known PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Least confidence of a motion a block follows");
    float precision PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Steps a pixel divides into for a vector, 0 to keep it exact") USUAL(1.0F, 16.0F);
    uint32_t largest MEANING("Side of the widest block in pixels: 8, 16, 32 or 64");
    uint32_t smallest MEANING("Side of the narrowest, at most the widest");
    Codec_unknown_motion unknown MEANING("What a block does where no motion is known");
    Codec_moment_flags moment MEANING("Flags of every moment that holds this frame");
} Codec_motion;

// --- [DAMAGE]

typedef struct Codec_damage {
    metal_varying_parameters keys MEANING("Share of the blocks sent whole that are lost. 1 leaves the picture before in place through a cut");
    metal_varying_parameters vectors MEANING("Share of blocks whose motion is lost");
    metal_varying_parameters luma MEANING("Share of blocks whose light is lost. 1 drags the old picture along the new motion");
    metal_varying_parameters chroma MEANING("Share of blocks whose color is lost. 1 leaves old color under new light");
    metal_varying_parameters holds MEANING("Share of blocks that stay as they stood");
    metal_varying_parameters heals MEANING("Share of blocks sent whole in every frame, which arrive whatever else is lost and heal what broke before");
    metal_varying_parameters stale MEANING("Share of blocks that follow a picture older than the one before");
    metal_varying_parameters arrives MEANING("Mean change of a macroblock in code values, 0 to 255, past which it is sent whole and arrives whatever else is lost. 0 for never");
    float stray PARAMETER(parameter_unit_one, 0.0F, 4096.0F, "Pixels a lost vector may point away, 0 for a block that stands still") USUAL(0.0F, 128.0F);
    float drift PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the full range by which a lost correction shifts light and color, which adds up from frame to frame until the block heals")
        USUAL(0.0F, 0.2F);
    float slowest PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Pixels a frame a block has to move before it can break");
    float fastest PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Pixels a frame past which a block no longer breaks, 0 for no limit");
} Codec_damage;

typedef struct Codec_prediction {
    Codec_damage damage;
    Jpeg_parameters correction MEANING("Quality and planes of what a frame adds to the one before");
    float overshoot PARAMETER(parameter_unit_one, -1.0F, 8.0F, "Share of its motion each block moves beyond it");
    float expected PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Confidence in its motion below which a block is sent whole, as an encoder does where motion explains nothing. 0 never sends one for that");
    float smoothing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Largest step between neighboring blocks that is smoothed away before the next picture follows this one, 0 for hard edges")
        USUAL(0.0F, 0.15F);
    uint32_t slice MEANING("Macroblocks from one mark a decoder recovers at to the next. A broken block takes the rest of its slice with it, 0 or 1 breaking blocks alone");
    uint32_t interval MEANING("Frames from one whole picture to the next, 0 for none after the first");
    uint32_t frame MEANING("Frames since the start");
    uint32_t seed MEANING("Draw of the damage");
    Codec_moment_flags moment MEANING("Flags of every moment that holds this frame");

#ifdef __METAL_VERSION__
    auto block(const uint2 position, const uint2 extent, const float4 motion) const -> struct Codec_block;
#endif
} Codec_prediction;

static_assert(sizeof(Codec_moment) == 12U && alignof(Codec_moment) == 4U);
static_assert(sizeof(Codec_motion) == 64U && alignof(Codec_motion) == 4U);
static_assert(sizeof(Codec_damage) == 144U && alignof(Codec_damage) == 8U);
static_assert(sizeof(Codec_prediction) == 312U && alignof(Codec_prediction) == 8U && __builtin_offsetof(Codec_prediction, overshoot) == 280U);

#ifndef __METAL_VERSION__

// --- [VALUES] --------------------------------------------------------------------------

PRESET Codec_prediction codec_prediction_stream = {.correction = {.quality = 40, .color = jpeg_color_code_ratio420}, .expected = 0.25F, .slice = 40U, .interval = 48U};

PRESET Codec_prediction codec_prediction_packet_loss = {
    .damage = {.keys = {.value = 0.004F}, .vectors = {.value = 0.002F}, .luma = {.value = 0.002F}, .chroma = {.value = 0.004F}, .heals = {.value = 0.02F}, .stray = 24.0F, .drift = 0.05F},
    .correction = {.quality = 30, .color = jpeg_color_code_ratio420},
    .expected = 0.25F,
    .smoothing = 0.04F,
    .slice = 40U,
    .interval = 48U
};

PRESET Codec_prediction codec_prediction_stale_color = {.damage = {.chroma = {.value = 1.0F}}, .correction = {.quality = 40, .color = jpeg_color_code_ratio420}};

PRESET Codec_prediction codec_prediction_datamosh = {.damage = {.luma = {.value = 1.0F}, .chroma = {.value = 1.0F}}, .correction = {.quality = 40, .color = jpeg_color_code_ratio420}};

PRESET Codec_prediction codec_prediction_datamosh_arriving = {
    .damage = {.luma = {.value = 1.0F}, .chroma = {.value = 1.0F}, .arrives = {.value = 24.0F}}, .correction = {.quality = 60, .color = jpeg_color_code_ratio420}
};

PRESET Codec_prediction codec_prediction_datamosh_bloom = {
    .damage = {.luma = {.value = 1.0F}, .chroma = {.value = 1.0F}}, .correction = {.quality = 40, .color = jpeg_color_code_ratio420}, .overshoot = 1.0F
};

PRESET Codec_motion codec_motion_blocks = {
    .field = {.across = {1.0F, 0.0F}, .down = {0.0F, 1.0F}, .span = -1.0F, .confident = 1U},
    .interval = 1.0F,
    .spread = 1.0F,
    .known = 0.25F,
    .precision = 4.0F,
    .largest = codec_limit_block,
    .smallest = codec_limit_cell,
    .unknown = codec_unknown_motion_neighboring
};

PRESET Codec_motion codec_motion_macroblocks = {
    .field = {.across = {1.0F, 0.0F}, .down = {0.0F, 1.0F}, .span = -1.0F, .confident = 1U},
    .interval = 1.0F,
    .precision = 2.0F,
    .largest = codec_limit_macroblock,
    .smallest = codec_limit_macroblock,
    .unknown = codec_unknown_motion_still
};

#else

struct Codec_block {
    float2 vector;
    float2 age;
    bool3 arrives;
    float3 shift;
    float change;
    bool sent;
    bool forced;
    bool held;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto Codec_prediction::block(const uint2 position, const uint2 extent, const float4 motion) const -> Codec_block {
    const uint side = uint(motion.w);
    const uint2 corner = position / side;
    const uint2 macroblock = position / uint(codec_limit_macroblock);
    const uint order = macroblock.y * ((extent.x + codec_limit_macroblock - 1U) / codec_limit_macroblock) + macroblock.x;
    const uint2 own(corner.y << 16U | corner.x, side);
    const uint2 torn = slice > 1U ? uint2(order / slice, 0U) : own;
    const float reached = slice > 1U ? float(order % slice + 1U) : 1.0F;
    const float2 center = (float2(corner) + 0.5F) * float(side) / float2(extent);
    const auto drawn = [&](const uint2 identity, const uint stream) { return unit_draws(pcg(uint4(identity, frame, seed + stream * golden_ratio))); };
    const float speed = metal::length(motion.xy);
    const float breaks = float(speed >= damage.slowest && (damage.fastest <= 0.0F || speed <= damage.fastest));
    const auto lost = [&](const metal_varying_parameters share, const float draw) { return draw < 1.0F - metal::powr(1.0F - breaks * metal::saturate(varied(share, center)), reached); };
    const float4 losses = drawn(torn, 0U);
    const float4 strays = drawn(torn, 1U);
    const float4 shifts = drawn(torn, 2U);
    const float4 fates = drawn(own, 3U);
    const bool cut = motion.z < 0.0F || (interval > 0U && frame % interval == 0U);
    const bool healed = (moment & codec_moment_flags_sent) != 0U || fates.y < metal::saturate(varied(damage.heals, center));
    const bool sent = healed || cut || motion.z < expected;
    const bool missing = sent && ((moment & codec_moment_flags_withheld) != 0U || lost(damage.keys, losses.x));
    const bool3 gone(missing || lost(damage.luma, losses.z), bool2(missing || lost(damage.chroma, losses.w)));
    return {
        lost(damage.vectors, losses.y) ? damage.stray * (2.0F * strays.xy - 1.0F) : (1.0F + overshoot) * motion.xy,
        float2(fates.z < breaks * metal::saturate(varied(damage.stale, center)), fates.w),
        !gone,
        damage.drift * float3(gone) * (2.0F * shifts.xyz - 1.0F),
        cut ? 0.0F : varied(damage.arrives, center),
        sent,
        healed,
        !healed && fates.x < breaks * metal::saturate(varied(damage.holds, center))
    };
}

#endif
