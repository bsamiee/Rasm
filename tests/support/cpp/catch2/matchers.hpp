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

#include "catch2/string_makers.hpp" // IWYU pragma: export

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

private:
    static auto describe_target(std::in_place_t) -> std::string { return "expected success"; }

    static auto describe_target(const auto& value) -> std::string { return std::format("expected {}", Catch::Detail::stringify(value)); }

    auto describe() const -> std::string override { return describe_target(target_); }

    Target target_;
};

template <typename Range, typename Compare>
class Approx_vector_matcher final : public Catch::Matchers::MatcherGenericBase {
public:
    Approx_vector_matcher(Range expected, Compare compare, std::string tolerance)
        : expected_{std::move(expected)}, compare_{std::move(compare)}, tolerance_{std::move(tolerance)} {}

    auto match(const std::ranges::input_range auto& actual) const -> bool { return std::ranges::equal(actual, expected_, compare_); }

private:
    auto describe() const -> std::string override { return std::format("elements match {} ({})", Catch::Detail::stringify(expected_), tolerance_); }

    Range expected_;
    Compare compare_;
    std::string tolerance_;
};

template <typename Range, typename Compare>
Approx_vector_matcher(Range, Compare, std::string) -> Approx_vector_matcher<Range, Compare>;

// --- [OPERATIONS] ----------------------------------------------------------------------

inline constexpr auto expected_value = []<typename Value = std::in_place_t>(Value value = Value{}) static { return Expected_matcher<Value>{std::move(value)}; };

inline constexpr auto expected_refusal = [](auto error) static { return Expected_matcher<std::unexpected<decltype(error)>>{std::unexpected{std::move(error)}}; };

template <std::ranges::input_range Range>
    requires(std::same_as<std::ranges::range_value_t<Range>, float> || std::same_as<std::ranges::range_value_t<Range>, double>)
auto approx_vec(Range&& expected, double absolute, double relative) {
    return Approx_vector_matcher{
        std::ranges::to<std::vector>(std::forward<Range>(expected)),
        [absolute, relative]<typename Actual>(Actual actual, std::ranges::range_value_t<Range> wanted)
            requires(std::same_as<Actual, float> || std::same_as<Actual, double>)
        {
            return std::isfinite(actual) && std::isfinite(wanted)
                   && (Catch::Matchers::WithinAbs(static_cast<double>(wanted), absolute) || Catch::Matchers::WithinRel(static_cast<double>(wanted), relative)).match(static_cast<double>(actual));
        },
        std::format("absolute <= {} or relative <= {}", absolute, relative),
        };
}

template <std::ranges::input_range Range>
    requires(std::same_as<std::ranges::range_value_t<Range>, float> || std::same_as<std::ranges::range_value_t<Range>, double>)
auto approx_vec(Range&& expected, std::uint64_t ulps) {
    return Approx_vector_matcher{
        std::ranges::to<std::vector>(std::forward<Range>(expected)),
        [ulps](std::same_as<std::ranges::range_value_t<Range>> auto actual, std::ranges::range_value_t<Range> wanted) {
            return std::isfinite(actual) && std::isfinite(wanted) && Catch::Matchers::WithinULP(wanted, ulps).match(static_cast<double>(actual));
        },
        std::format("ULP distance <= {}", ulps),
    };
}

}
