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
        const bool valid = std::isfinite(actual) && std::isfinite(expected) && std::isfinite(absolute) && absolute >= 0.0 && relative >= 0.0 && relative < 1.0;
        return valid && [&] {
            const bool actual_negative = std::signbit(actual);
            const bool expected_negative = std::signbit(expected);
            const auto left = static_cast<std::common_type_t<double, Actual, Expected>>(actual_negative ? -actual : actual);
            const auto right = static_cast<decltype(left)>(expected_negative ? -expected : expected);
            const auto [smaller, larger] = std::minmax(left, right);
            const auto margin = static_cast<decltype(left)>(absolute);
            const auto [part, budget] = std::minmax(smaller, margin);
            return actual_negative != expected_negative ? smaller <= margin - larger : larger - budget <= part || within_relative(smaller, larger, static_cast<decltype(left)>(relative));
        }();
    }

private:
    template <std::floating_point Value>
    static constexpr auto within_relative(Value smaller, Value larger, Value fraction) noexcept -> bool {
        const bool compare_distance = fraction < 0.5;
        return fraction > 0.0 && (!compare_distance || smaller >= larger / 2) && [&] {
            const auto scale = compare_distance ? fraction : fraction - 1;
            const auto offset = compare_distance ? smaller - larger : smaller;
            const auto slack = std::fma(scale, larger, offset);
            const auto normalized_slack = [&] {
                const auto shift = -std::ilogb(larger);
                return std::fma(scale, std::scalbn(larger, shift), std::scalbn(offset, shift));
            };
            return (std::fpclassify(slack) == FP_ZERO && larger < 1 ? normalized_slack() : slack) >= 0;
        }();
    }
};

}
