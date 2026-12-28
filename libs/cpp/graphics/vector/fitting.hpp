#pragma once

#include <cstddef>
#include <span>
#include <vector>

#include "graphics/shading/vectors.h"
#include "paths.h"
#include "paths.hpp"

#pragma clang assume_nonnull begin

namespace graphics::vector {

// --- [TYPES] ---------------------------------------------------------------------------

struct Passed_places {
    std::span<const simd_double2> places;
    std::span<const std::size_t> corners;
    double tolerance;
    double corner;
    bool closed;
};

struct Fitted_contour {
    std::vector<vector_verb> verbs;
    std::vector<packed_float2> points;
    std::vector<double> distances;
    double length;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto fitted_through(const Passed_places& passed) -> Fitted_contour;

}

#pragma clang assume_nonnull end
