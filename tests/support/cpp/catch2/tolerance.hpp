#pragma once

#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <cmath>
#include <concepts>

namespace test {

// --- [MODELS] --------------------------------------------------------------------------

struct Tolerance {
    double absolute{};
    double relative{};

    auto operator()(std::floating_point auto actual, std::floating_point auto expected) const -> bool {
        return std::isfinite(actual) && std::isfinite(expected)
               && (Catch::Matchers::WithinAbs(static_cast<double>(expected), absolute) || Catch::Matchers::WithinRel(static_cast<double>(expected), relative)).match(static_cast<double>(actual));
    }
};

}
