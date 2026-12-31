#pragma once

#ifndef __METAL_VERSION__
#include <stdint.h>
#endif

#include "data/parameters/parameter.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/primitives.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) material_match : uint32_t {
    material_match_random MEANING("Every piece from a place of its own"),
    material_match_slip MEANING("Pieces in the order they left the block, all facing one way"),
    material_match_book MEANING("Every second one turned over like the page of a book, so the two faces of one cut lie side by side"),
    material_match_box MEANING("Four in a row laid around one corner, every second one turned over"),
    material_match_continuous MEANING("One uncut face under every joint")
} material_match;

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Matched_piece {
    float2 block MEANING("Block it came from");
    float order MEANING("Place in the order the pieces left that block");
    float2 facing MEANING("-1 where it is laid the other way round along that side. One such side turns it over, two spin it in its plane");
    float2 seat MEANING("Cell its own place counts from");

    static auto period(const material_match match) -> float2 {
        const bool boxed = match == material_match_box;
        return float2(boxed ? 2.0F : 1.0F, boxed || match == material_match_book ? 2.0F : 1.0F);
    }

    static auto of(const material_match match, const float2 cell, const uint rows) -> Matched_piece {
        const bool drawn = match == material_match_random;
        const bool boxed = match == material_match_box;
        const float2 taken(boxed ? 2.0F : 0.0F, float(rows));
        const float2 source = metal::floor(safe_div(cell, taken));
        const float2 place = cell - source * taken;
        const float2 odd = place - 2.0F * metal::floor(0.5F * place);
        const float2 side = 2.0F * odd - 1.0F;
        return {
            drawn ? cell : source,
            drawn   ? 0.0F
            : boxed ? 2.0F * place.y + metal::abs(odd.x - odd.y)
                    : place.y,
            boxed                          ? float2(side.x, -side.y)
            : match == material_match_book ? float2(1.0F, side.y)
                                           : float2(1.0F),
            float2(drawn || boxed ? cell.x : 0.0F, cell.y)
        };
    }

    auto turned() const -> float { return facing.x * facing.y; }

    auto depth(const float feed, const float kerf, const float side) const -> float { return feed * order + (side < 0.0F ? metal::max(feed - kerf, 0.0F) : 0.0F); }
};

#endif
