#pragma once

#include <cstdint>

namespace functions {

// --- [TYPES] ---------------------------------------------------------------------------

struct Rounds {
    std::uint32_t count;
    std::uint32_t last;
    auto operator==(const Rounds&) const -> bool = default;
};

struct Range {
    std::uint32_t first;
    std::uint32_t limit;
    std::uint32_t stride;
};

struct Octaves {
    float detail;
    float roughness;
    float lacunarity;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto rounds(Range range) -> Rounds;

auto octaves(Octaves spectrum) -> std::uint32_t;

auto octave_limit() -> std::uint32_t;

}
