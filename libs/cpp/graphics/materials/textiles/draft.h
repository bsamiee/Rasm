#pragma once

#include "graphics/shading/fields/field.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_draft_tallied = 256 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) material_draft_letter {
    uint32_t raised PARAMETER(parameter_unit_one, 0, 1, "1 where the warp passes over the weft");
} material_draft_letter;

ROWS(material_draft_letter);

typedef struct material_draft_square {
    uint32_t letter ENTRY("letters", "Letter in this square");
} material_draft_square;

ROWS(material_draft_square);

typedef struct SUBJECT(pattern) material_threaded_end {
    uint32_t shaft PARAMETER(parameter_unit_one, 1, 65535, "Shaft the end is drawn through, a column of the squares counted from 1");
} material_threaded_end;

ROWS(material_threaded_end);

typedef struct SUBJECT(pattern) material_trodden_pick {
    uint32_t treadle PARAMETER(parameter_unit_one, 1, 65535, "Treadle pressed for the pick, a row of the squares counted from 1");
} material_trodden_pick;

ROWS(material_trodden_pick);

typedef struct SUBJECT(pattern) material_draft {
    material_draft_letter_rows letters MEANING("What the letters of the squares stand for");
    material_draft_square_rows squares MEANING("Drawing on squared paper, its first row the first pick. With a threading and a treadling it is the tie-up, with a threading alone the lift plan, with "
                                               "neither every crossing of the repeat");
    uint32_t columns PARAMETER(parameter_unit_one, 1, 65535, "Squares in one row: shafts under a threading, ends of the repeat without one");
    uint32_t reserved;
    material_threaded_end_rows threading MEANING("Shaft of each end of the repeat in turn");
    material_trodden_pick_rows treadling MEANING("Treadle of each pick of the repeat in turn");
#ifdef __METAL_VERSION__
    auto extent() const -> uint2 {
        const uint across = metal::max(columns, 1U);
        return uint2(across, metal::max(squares.count / across, 1U));
    }

    auto repeat() const -> uint2 { return metal::select(extent(), uint2(threading.count, treadling.count), uint2(threading.count, treadling.count) > 0U); }

    auto lifted(const uint2 place) const -> bool {
        const uint2 whole = extent();
        const uint shaft = threading.count > 0U ? threading.first[place.x].shaft - 1U : place.x;
        const uint row = treadling.count > 0U ? treadling.first[place.y].treadle - 1U : place.y;
        const uint square = row * whole.x + shaft;
        const auto marked = [&] {
            const uint letter = squares.first[square].letter - 1U;
            return letter < letters.count && letters.first[letter].raised != 0U;
        };
        return shaft < whole.x && square < squares.count && marked();
    }

    auto operator()(const float2 cell) const -> bool {
        const float2 size = float2(repeat());
        return lifted(uint2(cell - size * metal::floor(cell / size)));
    }

    auto interlacing() const -> float3 {
        const uint2 size = repeat();
        const ulong whole = ulong(size.x) * size.y;
        const bool every = whole <= material_draft_tallied;
        const uint count = every ? uint(whole) : uint(material_draft_tallied);
        const uint3 found = fold(Steps<material_draft_tallied>(count), uint3(0U), [&](const uint index, const uint3 sum) {
            const float2 spread(metal::fract(0.61803399F * (float(index) + 0.5F)), (float(index) + 0.5F) / float(count));
            const uint2 place = every ? uint2(index % size.x, index / size.x) : metal::min(uint2(spread * float2(size)), size - 1U);
            const bool here = lifted(place);
            const bool next_pick = lifted(uint2(place.x, place.y + 1U < size.y ? place.y + 1U : 0U));
            const bool next_end = lifted(uint2(place.x + 1U < size.x ? place.x + 1U : 0U, place.y));
            return sum + uint3(uint(here), uint(here != next_pick), uint(here != next_end));
        });
        return float3(found) / float(count);
    }
#endif
} material_draft;
