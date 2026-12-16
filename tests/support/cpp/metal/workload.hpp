#pragma once

#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <chrono>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <filesystem>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <tuple>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "bench/oracle.hpp"
#include "metal/compute.hpp"
#include "metal/gpu_case.hpp"
#include "metal/pipeline_metrics.hpp"

namespace rasm::bench {

// --- [CONSTANTS] -----------------------------------------------------------------------

inline constexpr std::array<std::array<std::int64_t, 2>, 3> resolutions{{{512, 512}, {1920, 1080}, {3840, 2160}}};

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

struct Bench_context {
    test::metal::Compute_harness harness;
    test::metal::Pipeline_inspector inspector;
    std::function<std::chrono::steady_clock::time_point()> clock;
};

struct Gpu_workload {
    std::vector<std::vector<test::metal::Step>> frames;
    std::variant<id<MTLBuffer>, id<MTLTexture>> output;
    std::size_t pixels{};
    std::size_t bytes{};
    std::size_t complexity{};
    test::metal::Commit_mode mode{test::metal::Commit_mode::unmeasured};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto open_context(const std::filesystem::path& metallib, std::function<std::chrono::steady_clock::time_point()> now_fn) -> std::expected<std::shared_ptr<Bench_context>, std::string>;

auto extent_of(const benchmark::State& state) -> Extent;

auto sized(benchmark::Benchmark& registered, std::optional<Parameter> parameter = {}, std::span<const std::array<std::int64_t, 2>> sizes = resolutions) -> void;

template <typename... Values>
auto joined(std::expected<Values, test::metal::Compute_error>... parts) -> std::expected<std::tuple<Values...>, test::metal::Compute_error> {
    const auto failure = [](const auto& part) { return part ? nullptr : &part.error(); };
    const std::array errors{failure(parts)...};
    const auto refused = std::ranges::find_if(errors, std::identity{});
    return refused == errors.end() ? std::expected<std::tuple<Values...>, test::metal::Compute_error>{std::tuple{*std::move(parts)...}} : std::unexpected{**refused};
}

auto measure_frames(benchmark::State& state, Bench_context& context, const Gpu_workload& workload) -> std::expected<void, std::string>;

auto run_workload(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, std::invocable<const test::metal::Compute_harness&> auto build) -> void {
    const auto measured = context.and_then([&](const std::shared_ptr<Bench_context>& held) {
        return build(held->harness).transform_error(described).and_then([&](const Gpu_workload& workload) { return measure_frames(state, *held, workload); });
    });
    verify_oracle(state, measured.has_value(), measured.error_or(""));
}

}
