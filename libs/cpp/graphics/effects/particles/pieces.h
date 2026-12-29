#pragma once

#ifndef __METAL_VERSION__
#include <stdint.h>
#endif

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) effect_piece_pairing : uint32_t {
    effect_piece_pairing_place MEANING("Each piece goes from its place in one picture to the same place in the other"),
    effect_piece_pairing_position MEANING("Pieces of what each picture covers, paired by where they lie"),
    effect_piece_pairing_light MEANING("The same, paired from the lightest to the darkest"),
    effect_piece_pairing_points MEANING("Pairs of places the caller states")
} effect_piece_pairing;

typedef struct SUBJECT(form) effect_pieces {
    packed_float4 first MEANING("Corner of the first picture on the page, then its size, in pixels");
    packed_float4 second;
    packed_float2 extent MEANING("Pixels of the page");
    uint32_t across MEANING("Pieces of the first picture side by side");
    uint32_t down;
    uint32_t second_across;
    uint32_t second_down;
    uint32_t slots MEANING("Pieces the larger of the two pictures is cut into, or the pairs stated");
    effect_piece_pairing pairing;
    float progress PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Way from the first picture to the second");
    float radius PARAMETER(parameter_unit_pixel, 0.0F, INFINITY, "Radius of a piece halfway");
    float shrink PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that radius a piece lacks at both ends");
    float softness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the way in from its rim over which a piece fades");
    float excursion PARAMETER(parameter_unit_pixel, -INFINITY, INFINITY, "Farthest swirls carry a piece off its way, halfway");
    float swirls PARAMETER(parameter_unit_one, 0.001F, INFINITY, "Width of those swirls as a share of the picture");
    float least_alpha PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Cover at which a place counts as part of a picture");
    uint32_t covers MEANING("1 where a piece hides what lies behind it, 0 where it adds its light");
    uint32_t seed SEED("Other swirls");
} effect_pieces;

typedef struct effect_piece_counts {
    uint32_t total MEANING("Pieces drawn, as many as the picture that covers more");
    uint32_t first MEANING("Pieces that cover the first picture");
    uint32_t second;
    uint32_t group MEANING("Pieces one group of the pass over them takes");
    uint32_t dispatch MEANING("Threads, then threads of a group, for that pass")[6];
} effect_piece_counts;

static_assert(sizeof(effect_pieces) == 100U && alignof(effect_pieces) == 4U && __builtin_offsetof(effect_pieces, extent) == 32U && __builtin_offsetof(effect_pieces, progress) == 64U);
static_assert(sizeof(effect_piece_counts) == 40U && alignof(effect_piece_counts) == 4U && __builtin_offsetof(effect_piece_counts, dispatch) == 16U);
