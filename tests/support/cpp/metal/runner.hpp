#pragma once

#if !__has_feature(objc_arc)
#error "Metal benchmark runner requires Objective-C ARC"
#endif

#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <filesystem>
#include <functional>
#include <memory>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "metal/compute.hpp"
#include "metal/pipeline_metrics.hpp"

namespace bench {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Value>
struct Is_compute_expected : std::false_type {};

template <typename Value>
struct Is_compute_expected<std::expected<Value, test::metal::Compute_error>> : std::true_type {};

template <typename Value>
concept Compute_expected = Is_compute_expected<std::remove_cvref_t<Value>>::value;

// --- [MODELS] --------------------------------------------------------------------------

struct Extent {
    std::uint32_t width;
    std::uint32_t height;

    constexpr auto pixels() const noexcept -> std::size_t { return std::size_t{width} * height; }

    auto size() const noexcept -> MTLSize { return MTLSizeMake(width, height, 1); }
};

struct Parameter {
    std::string_view name;
    std::span<const std::int64_t> values;
};

struct Gpu_workload {
    std::vector<std::vector<test::metal::Step>> frames;
    std::variant<id<MTLBuffer>, id<MTLTexture>> output;
    std::size_t pixels{};
    std::size_t bytes{};
    std::size_t complexity{};
    test::metal::Commit_mode mode{test::metal::Commit_mode::unmeasured};
};

// --- [SERVICES] ------------------------------------------------------------------------

struct Bench_context {
    test::metal::Compute_harness harness;
    test::metal::Pipeline_inspector inspector;
    std::function<std::chrono::steady_clock::time_point()> clock;
};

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
            return previous && current > 0.0 && std::isfinite(current) && std::abs(current - *previous) <= warm_agreement * *previous ? std::expected<double, std::string>{current}
                                                                                                                                      : self(self, current, left - 1U);
        });
    };
    return from(from, std::nullopt, warm_windows);
}

auto record_gpu_context() -> void;

auto open_context(const std::filesystem::path& metallib, std::function<std::chrono::steady_clock::time_point()> now_fn) -> std::expected<std::shared_ptr<Bench_context>, std::string>;

auto extent_of(const benchmark::State& state) -> Extent;

template <std::same_as<Parameter>... Axes>
auto sized(benchmark::Benchmark& registered, std::span<const Extent> sizes, const Axes&... axes) -> void {
    std::ranges::for_each(sizes,
        [&](Extent extent) { registered.ArgsProduct({{static_cast<std::int64_t>(extent.width)}, {static_cast<std::int64_t>(extent.height)}, axes.values | std::ranges::to<std::vector>()...}); });
    registered.ArgNames({"width", "height", std::string{axes.name}...})->UseManualTime()->Unit(benchmark::kMicrosecond)->Complexity(benchmark::oN);
}

auto record_throughput(benchmark::State& state, std::size_t pixels, std::size_t bytes, std::size_t complexity) -> void;

template <typename Transform, typename... Values>
    requires(sizeof...(Values) > 0U) && std::invocable<Transform, Values...> && Compute_expected<std::invoke_result_t<Transform, Values...>>
auto lift(Transform&& transform, std::expected<Values, test::metal::Compute_error>... parts) -> std::invoke_result_t<Transform, Values...> {
    const auto failure = [](const auto& part) { return part ? nullptr : &part.error(); };
    const std::array errors{failure(parts)...};
    const auto refused = std::ranges::find_if(errors, std::identity{});
    return refused == errors.end() ? std::invoke(std::forward<Transform>(transform), *std::move(parts)...) : std::unexpected{**refused};
}

template <typename Transform, typename... Values>
    requires(sizeof...(Values) > 0U) && std::invocable<Transform, Values...> && (!Compute_expected<std::invoke_result_t<Transform, Values...>>)
auto lift(Transform&& transform, std::expected<Values, test::metal::Compute_error>... parts) -> std::expected<std::invoke_result_t<Transform, Values...>, test::metal::Compute_error> {
    const auto failure = [](const auto& part) { return part ? nullptr : &part.error(); };
    const std::array errors{failure(parts)...};
    const auto refused = std::ranges::find_if(errors, std::identity{});
    return refused == errors.end() ? std::expected<std::invoke_result_t<Transform, Values...>, test::metal::Compute_error>{std::invoke(std::forward<Transform>(transform), *std::move(parts)...)}
                                   : std::unexpected{**refused};
}

auto measure_frames(benchmark::State& state, Bench_context& context, const Gpu_workload& workload) -> std::expected<void, std::string>;

auto run_workload(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, std::invocable<const test::metal::Compute_harness&> auto build) -> void {
    const auto measured = context.and_then([&](const std::shared_ptr<Bench_context>& held) {
        return build(held->harness).transform_error(described).and_then([&](const Gpu_workload& workload) { return measure_frames(state, *held, workload); });
    });
    verify_oracle(state, measured.has_value(), measured.error_or(""));
}

}
