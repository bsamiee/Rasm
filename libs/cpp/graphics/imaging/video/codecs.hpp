#pragma once

#include "codecs.h"
#include "graphics/shading/primitives.h"

namespace graphics::imaging {

// --- [TYPES] ---------------------------------------------------------------------------

struct Codec_block {
    packed_float2 vector;
    packed_float2 left;
    packed_float2 expected;
    packed_float3 tone;
    packed_float3 shift;
    float fading;
    uint16_t side;
    uint16_t older;
    bool whole;
    bool light;
    bool color;
};

static_assert(sizeof(Codec_block) == 60U && alignof(Codec_block) == 4U && __builtin_offsetof(Codec_block, side) == 52U);

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto codec_cells(const uint32_t pixels) -> uint32_t { return (pixels - 1U) / uint32_t{imaging_codec_limit_cell} + 1U; }

}
