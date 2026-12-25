#include "functions.hpp"

#include <metal_stdlib>

#include "graphics/shading/noise.h"

namespace functions {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto rounds(const Range range) -> Rounds {
    return fold(range.first, range.limit, range.stride, Rounds{}, [](const uint index, const Rounds held) { return Rounds{held.count + 1U, index}; });
}

auto octaves(const Octaves spectrum) -> std::uint32_t {
    return octave_fold(0U, 1.0F, metal_octaves_parameters{spectrum.detail, spectrum.roughness, spectrum.lacunarity}, [](const uint held, const float, const float, const float) { return held + 1U; });
}

auto octave_limit() -> std::uint32_t { return metal_octaves_limit_count; }

}
