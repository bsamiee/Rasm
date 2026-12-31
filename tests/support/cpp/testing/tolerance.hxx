#pragma once

#include <cmath>
#include <concepts>

#include <catch2/matchers/catch_matchers_floating_point.hpp>

namespace test {

// --- [TYPES] ---------------------------------------------------------------------------

struct Tolerance {
    double absolute{};
    double relative{};

    template <std::floating_point Actual, std::floating_point Expected>
    auto operator()(Actual actual, Expected expected) const -> bool {
        const auto reference = static_cast<double>(expected);
        const auto margin = Catch::Matchers::WithinAbs(reference, absolute);
        const auto ratio = Catch::Matchers::WithinRel(reference, relative);
        const auto value = static_cast<double>(actual);
        return std::isfinite(actual) && std::isfinite(expected) && (margin.match(value) || ratio.match(value));
    }
};

}
