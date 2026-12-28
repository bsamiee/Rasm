#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/primitives.h"
#include "iteration.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto every_second(const uint width) -> uint { return UINT_MAX / ((1U << width) + 1U); }

static inline auto morton_code(const uint2 cell) -> uint {
    const uint2 spread = fold(Steps<4U>(), cell & uint(USHRT_MAX), [](const uint halving, const uint2 held) {
        const uint width = 8U >> halving;
        return (held | (held << width)) & every_second(width);
    });
    return spread.x | (spread.y << 1U);
}

static inline auto morton_cell(const uint code) -> uint2 {
    return fold(Steps<4U>(), uint2(code, code >> 1U) & every_second(1U), [](const uint doubling, const uint2 held) {
        const uint width = 1U << doubling;
        return (held | (held >> width)) & every_second(2U * width);
    });
}
#endif
