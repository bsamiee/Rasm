#pragma once

#include <catch2/catch_tostring.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_templated.hpp>

#include <algorithm>
#include <cmath>
#include <concepts>
#include <cstdint>
#include <expected>
#include <format>
#include <ranges>
#include <string>
#include <utility>
#include <vector>

#include "catch2/string_makers.hpp"

namespace rasm::test {

// --- [MODELS] --------------------------------------------------------------------------

template <typename Target>
class Expected_matcher final : public Catch::Matchers::MatcherGenericBase {
public:
    explicit Expected_matcher(Target target)
        : target_{std::move(target)} {}

    template <typename Value, typename Error>
        requires(!std::same_as<Target, std::in_place_t>)
    auto match(const std::expected<Value, Error>& outcome) const -> bool {
        return outcome == target_;
    }

    template <typename Error>
        requires std::same_as<Target, std::in_place_t>
    auto match(const std::expected<void, Error>& outcome) const noexcept -> bool {
        return outcome.has_value();
    }

    auto describe() const -> std::string override {
        if constexpr (std::same_as<Target, std::in_place_t>) {
            return "expected success";
        } else {
            return std::format("expected {}", Catch::Detail::stringify(target_));
        }
    }

private:
    Target target_;
};

template <typename Range, typename Compare>
class Approx_vector_matcher final : public Catch::Matchers::MatcherGenericBase {
public:
    Approx_vector_matcher(Range expected, Compare compare, std::string tolerance)
        : expected_{std::move(expected)}, compare_{std::move(compare)}, tolerance_{std::move(tolerance)} {}

    auto match(const std::ranges::input_range auto& actual) const -> bool { return std::ranges::equal(actual, expected_, compare_); }

    auto describe() const -> std::string override { return std::format("elements match {} ({})", Catch::Detail::stringify(expected_), tolerance_); }

private:
    Range expected_;
    Compare compare_;
    std::string tolerance_;
};

template <typename Range, typename Compare>
Approx_vector_matcher(Range, Compare, std::string) -> Approx_vector_matcher<Range, Compare>;

// --- [OPERATIONS] ----------------------------------------------------------------------

inline constexpr auto ExpectedValue = []<typename Value = std::in_place_t>(Value value = Value{}) static { return Expected_matcher<Value>{std::move(value)}; };

inline constexpr auto ExpectedRefusal = [](auto error) static { return Expected_matcher<std::unexpected<decltype(error)>>{std::unexpected{std::move(error)}}; };

template <std::ranges::input_range Range>
    requires(std::same_as<std::ranges::range_value_t<Range>, float> || std::same_as<std::ranges::range_value_t<Range>, double>)
auto ApproxVec(Range&& expected, double absolute, double relative) {
    using Scalar = std::ranges::range_value_t<Range>;
    return Approx_vector_matcher{
        std::ranges::to<std::vector<Scalar>>(std::forward<Range>(expected)),
        [absolute, relative]<typename Actual>(Actual actual, Scalar wanted)
            requires(std::same_as<Actual, float> || std::same_as<Actual, double>)
        {
            return std::isfinite(actual) && std::isfinite(wanted)
                   && (Catch::Matchers::WithinAbs(static_cast<double>(wanted), absolute) || Catch::Matchers::WithinRel(static_cast<double>(wanted), relative)).match(static_cast<double>(actual));
        },
        std::format("absolute <= {} or relative <= {}", absolute, relative)};
}

template <std::ranges::input_range Range>
    requires(std::same_as<std::ranges::range_value_t<Range>, float> || std::same_as<std::ranges::range_value_t<Range>, double>)
auto ApproxVec(Range&& expected, std::uint64_t ulps) {
    using Scalar = std::ranges::range_value_t<Range>;
    return Approx_vector_matcher{std::ranges::to<std::vector<Scalar>>(std::forward<Range>(expected)),
                                 [ulps](std::same_as<Scalar> auto actual, Scalar wanted) {
                                     return std::isfinite(actual) && std::isfinite(wanted) && Catch::Matchers::WithinULP(wanted, ulps).match(static_cast<double>(actual));
                                 },
                                 std::format("ULP distance <= {}", ulps)};
}

}
