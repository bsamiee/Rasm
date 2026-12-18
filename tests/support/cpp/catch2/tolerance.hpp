#pragma once

#include <algorithm>
#include <cmath>
#include <concepts>
#include <type_traits>

namespace test {

struct Tolerance {
    double absolute{};
    double relative{};

    template <std::floating_point Actual, std::floating_point Expected>
    constexpr auto operator()(Actual actual, Expected expected) const noexcept -> bool {
        if (!std::isfinite(actual) || !std::isfinite(expected) || !std::isfinite(absolute) || absolute < 0.0 || !(relative >= 0.0 && relative < 1.0)) {
            return false;
        }
        const bool actual_negative = std::signbit(actual);
        const bool expected_negative = std::signbit(expected);
        const auto left = static_cast<std::common_type_t<double, Actual, Expected>>(actual_negative ? -actual : actual);
        const auto right = static_cast<decltype(left)>(expected_negative ? -expected : expected);
        const auto [smaller, larger] = std::minmax(left, right);
        const auto margin = static_cast<decltype(left)>(absolute);
        if (actual_negative != expected_negative) {
            return smaller <= margin - larger;
        }
        const auto distance = larger - smaller;
        return distance <= margin || (relative > 0.0 && distance / larger <= static_cast<decltype(left)>(relative));
    }
};

}
