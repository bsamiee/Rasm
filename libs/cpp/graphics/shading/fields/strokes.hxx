#pragma once

#include <algorithm>
#include <array>
#include <cmath>
#include <iterator>
#include <numeric>
#include <ranges>
#include <span>

#include "strokes.h"

namespace graphics::shading {

// --- [TYPES] ---------------------------------------------------------------------------

struct Hatch_pattern {
    std::array<double, shading_hatch_most_dashes + 1U> starts{};
    double period{};

    explicit Hatch_pattern(const shading_hatch_family& family) {
        const auto lengths = std::span{family.lengths} | std::views::take(family.dashes) | std::views::transform([](float length) static { return std::abs(double{length}); });
        std::partial_sum(lengths.begin(), lengths.end(), std::next(starts.begin()));
        period = lengths.empty() ? double{shading_hatch_pitch(family.marks)} * double{family.spacing} : starts[lengths.size()];
    }
};

}
