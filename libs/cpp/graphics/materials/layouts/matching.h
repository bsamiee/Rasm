#pragma once

#include "graphics/shading/parameter.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/primitives.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) material_match : uint32_t {
    material_match_random MEANING("Every piece from a place of its own"),
    material_match_slip MEANING("Pieces in the order they left the block, all facing one way"),
    material_match_book MEANING("Every second one turned over like the page of a book"),
    material_match_box MEANING("Four in a row mirrored across both their edges"),
    material_match_continuous MEANING("One uncut face under every joint")
} material_match;

#ifdef __METAL_VERSION__

struct Matched_piece {
    float2 block;
    float order;
    float2 facing;
    float2 seat;

    static auto of(const material_match match, const float2 cell, const uint rows) -> Matched_piece {
        const bool drawn = match == material_match_random;
        const bool boxed = match == material_match_box;
        const float2 taken(boxed ? 2.0F : 0.0F, float(rows));
        const float2 block = metal::floor(safe_div(cell, taken));
        const float2 place = cell - block * taken;
        const float2 odd = cell - 2.0F * metal::floor(0.5F * cell);
        return {
            drawn ? cell : block,
            drawn   ? 0.0F
            : boxed ? place.x + 2.0F * place.y
                    : place.y,
            1.0F - 2.0F * odd * float2(boxed, boxed || match == material_match_book),
            float2(drawn || boxed ? cell.x : 0.0F, cell.y)
        };
    }
};

#endif
