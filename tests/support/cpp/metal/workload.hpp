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

    constexpr auto reduced(std::size_t level) const noexcept -> Extent { return {.width = 1U + ((width - 1U) >> level), .height = 1U + ((height - 1U) >> level)}; }

    auto size() const noexcept -> MTLSize { return MTLSizeMake(width, height, 1); }
};

struct Bench_context {
    test::metal::Compute_harness harness;
    test::metal::Pipeline_inspector inspector;
    std::function<std::chrono::steady_clock::time_point()> clock;
};

using Step = std::variant<test::metal::Dispatch, test::metal::Fill, test::metal::Copy, test::metal::Render_pass>;

struct Gpu_workload {
    std::vector<std::vector<Step>> frames;
    std::variant<id<MTLBuffer>, id<MTLTexture>> output;
    std::size_t pixels{};
    std::size_t bytes{};
    std::size_t complexity{};
    test::metal::Commit_mode mode{test::metal::Commit_mode::unmeasured};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto open_context(const std::filesystem::path& metallib, std::function<std::chrono::steady_clock::time_point()> now_fn) -> std::expected<std::shared_ptr<Bench_context>, std::string>;

auto extent_of(const benchmark::State& state) -> Extent;

auto sized(benchmark::Benchmark& registered, std::span<const std::array<std::int64_t, 2>> sizes = resolutions) -> void;

auto sized_with_param(benchmark::Benchmark& registered, std::string_view param_name, std::span<const std::int64_t> values, std::span<const std::array<std::int64_t, 2>> sizes = resolutions) -> void;

template <typename Values>
    requires std::ranges::contiguous_range<const Values> && std::ranges::sized_range<const Values>
auto uploaded(const test::metal::Compute_harness& harness, const Values& values) -> std::expected<id<MTLBuffer>, test::metal::Compute_error> {
    return harness.buffer(std::as_bytes(std::span{values}));
}

template <typename Value>
    requires std::is_trivially_copyable_v<Value>
auto uploaded_value(const test::metal::Compute_harness& harness, const Value& value) -> std::expected<id<MTLBuffer>, test::metal::Compute_error> {
    return harness.buffer(std::as_bytes(std::span{&value, 1U}));
}

template <typename... Values>
auto joined(std::expected<Values, test::metal::Compute_error>... parts) -> std::expected<std::tuple<Values...>, test::metal::Compute_error> {
    const std::array refused{(parts ? std::optional<test::metal::Compute_error>{} : std::optional{parts.error()})...};
    const auto first = std::ranges::find_if(refused, [](const std::optional<test::metal::Compute_error>& held) { return held.has_value(); });
    return first == refused.end() ? std::expected<std::tuple<Values...>, test::metal::Compute_error>{std::tuple{*std::move(parts)...}} : std::unexpected{**first};
}

auto run_workload(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, std::invocable<const test::metal::Compute_harness&> auto build) -> void {
    const auto measured = context.and_then([&](const std::shared_ptr<Bench_context>& held) {
        return build(held->harness).transform_error(described).and_then([&](Gpu_workload workload) {
            const Gpu_case_options options{
                .inspector = std::ref(held->inspector),
                .pixels = workload.pixels,
                .bytes = workload.bytes,
                .complexity = workload.complexity,
                .mode = workload.mode,
            };
            return Gpu_case::open(held->harness, workload.frames, workload.output, held->clock, options).transform([&](Gpu_case gpu) { gpu.measure(state); });
        });
    });
    verify_oracle(state, measured.has_value(), measured.error_or(""));
}

}
