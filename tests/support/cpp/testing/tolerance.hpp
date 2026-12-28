#pragma once

#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <cmath>
#include <concepts>

namespace test {

// --- [OPERATIONS] ----------------------------------------------------------------------

struct Tolerance {
    double absolute{};
    double relative{};

    template <std::floating_point Actual, std::floating_point Expected>
    auto operator()(Actual actual, Expected expected) const -> bool {
        const auto measured = static_cast<double>(actual);
        const auto reference = static_cast<double>(expected);
        return std::isfinite(measured) && std::isfinite(reference) && std::isfinite(absolute) && absolute >= 0.0 && relative >= 0.0 && relative < 1.0
               && (Catch::Matchers::WithinAbs(reference, absolute).match(measured) || Catch::Matchers::WithinRel(reference, relative).match(measured));
    }
};

}
