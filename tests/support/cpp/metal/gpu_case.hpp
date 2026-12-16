#pragma once

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <expected>
#include <functional>
#include <numeric>
#include <optional>
#include <ranges>
#include <string>
#include <vector>

#include "bench/runner.hpp"
#include "metal/compute.hpp"

namespace rasm::bench {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto described(const test::metal::Compute_error& error) -> std::string { return error.detail; }

template <Gpu_submission Submit>
auto settle(Submit& submit) -> std::expected<double, std::string> {
    constexpr std::size_t warm_windows = 64U;
    constexpr double warm_agreement = 0.05;
    const auto window = [&submit] {
        constexpr std::size_t warm_window = 8U;
        return test::metal::collected(std::views::indices(warm_window) | std::views::transform([&submit](std::size_t) { return std::invoke(submit); })).transform([](std::vector<double> samples) {
            const auto middle = samples.begin() + static_cast<std::ptrdiff_t>(samples.size() / 2U);
            std::ranges::nth_element(samples, middle);
            return std::midpoint(*std::ranges::max_element(samples.begin(), middle), *middle);
        });
    };
    const auto from = [&window](const auto& self, std::optional<double> previous, std::size_t left) -> std::expected<double, std::string> {
        return left == 0U ? std::expected<double, std::string>{std::unexpect, "GPU time never settled within the warmup windows"} : window().and_then([&](double current) {
            return previous && current > 0.0 && std::isfinite(current) && std::abs(current - *previous) <= warm_agreement * *previous ? std::expected<double, std::string>{current} : self(self, current, left - 1U);
        });
    };
    return from(from, std::nullopt, warm_windows);
}

auto record_gpu_context() -> void;

}
