#pragma once

#include <cstddef>
#include <cstdint>
#include <initializer_list>
#include <span>
#include <string_view>

#include "data/parameters/vectors.h"
#include "graphics/imaging/print/proof.h"
#include "graphics/imaging/warping/strokes.h"

namespace printing {

// --- [TYPES] ---------------------------------------------------------------------------

struct Picture {
    imaging_print_role role;
    std::string_view file;
    std::uint32_t columns;
    std::uint32_t rows;
};

struct Sheet {
    imaging_print_proof proof{};
    std::initializer_list<Picture> pictures;
    std::size_t primary{};
    std::initializer_list<imaging_warp_stroke> strokes;
    packed_float2 size{};
    packed_float2 place{};
    std::uint32_t impression{};
    std::size_t beneath{};
    std::size_t back{};
};

// --- [VALUES] --------------------------------------------------------------------------

extern const std::span<const Sheet> sheets;

}
