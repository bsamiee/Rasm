#pragma once

#include <benchmark/state.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <map>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <variant>
#include <vector>

#include "bench/runner.hpp"
#include "metal/compute.hpp"
#include "metal/pipeline_metrics.hpp"

namespace rasm::bench {

// --- [CONSTANTS] -----------------------------------------------------------------------

inline constexpr std::size_t warm_window = 8U;
inline constexpr std::size_t warm_windows = 64U;
inline constexpr double warm_agreement = 0.05;
inline constexpr double timed_ticks = 1000.0;

// --- [MODELS] --------------------------------------------------------------------------

struct Gpu_case_options {
    id<MTLHeap> _Nullable heap{nil};
    std::optional<std::reference_wrapper<test::metal::Pipeline_inspector>> inspector{};
    std::size_t pixels{};
    std::size_t bytes{};
    std::size_t complexity{};
    test::metal::Commit_mode mode{test::metal::Commit_mode::unmeasured};
    bool include_counter_sample{false};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto described(const test::metal::Compute_error& error) -> std::string { return error.detail; }

template <Gpu_submission Submit>
auto settle(Submit& submit) -> std::expected<double, std::string> {
    const auto window = [&submit] {
        return test::metal::collected(std::views::iota(0UZ, warm_window) | std::views::transform([&submit](std::size_t) { return std::invoke(submit); })).transform([](std::vector<double> samples) {
            const auto middle = samples.begin() + static_cast<std::ptrdiff_t>(samples.size() / 2U);
            std::ranges::nth_element(samples, middle);
            return *middle;
        });
    };
    const auto from = [&window](const auto& self, std::optional<double> previous, std::size_t left) -> std::expected<double, std::string> {
        return left == 0U ? std::expected<double, std::string>{std::unexpect, "GPU time never settled within the warmup windows"} : window().and_then([&](double current) {
            return previous && std::abs(current - *previous) <= warm_agreement * *previous ? std::expected<double, std::string>{current} : self(self, current, left - 1U);
        });
    };
    return from(from, std::nullopt, warm_windows);
}

// --- [SERVICES] ------------------------------------------------------------------------

class Gpu_case {
public:
    static auto open(const test::metal::Compute_harness& harness,
        std::span<const std::vector<std::variant<test::metal::Dispatch, test::metal::Fill, test::metal::Copy>>> frames,
        std::variant<id<MTLBuffer>, id<MTLTexture>> output,
        std::function<std::chrono::steady_clock::time_point()> clock,
        Gpu_case_options options = {}) -> std::expected<Gpu_case, std::string>;

    static auto open_graph(const test::metal::Compute_harness& harness,
        std::span<const std::vector<std::variant<test::metal::Dispatch, test::metal::Fill, test::metal::Copy, test::metal::Render_pass>>> frames,
        std::variant<id<MTLBuffer>, id<MTLTexture>> output,
        std::function<std::chrono::steady_clock::time_point()> clock,
        Gpu_case_options options = {}) -> std::expected<Gpu_case, std::string>;

    auto measure(benchmark::State& state) -> void;

private:
    struct Submission {
        test::metal::Gpu_commit commit;
        std::size_t frames;
        std::size_t last;
    };

    Gpu_case(test::metal::Compute_harness harness,
        std::vector<std::vector<std::variant<test::metal::Kernel, test::metal::Fill, test::metal::Copy, test::metal::Compiled_render>>> frames,
        std::variant<id<MTLBuffer>, id<MTLTexture>> output,
        std::vector<std::uint64_t> expected,
        std::function<std::chrono::steady_clock::time_point()> clock,
        test::metal::Residency_scope residency,
        test::metal::Pipeline_metrics pipeline,
        std::optional<test::metal::Sample_buffer_reading> sample_reading,
        NSUInteger resource_bytes,
        Gpu_case_options options)
        : harness_{std::move(harness)},
          frames_{std::move(frames)},
          output_{std::move(output)},
          expected_{std::move(expected)},
          clock_{std::move(clock)},
          residency_{std::move(residency)},
          pipeline_{pipeline},
          sample_reading_{sample_reading},
          resource_bytes_{resource_bytes},
          options_{options} {}

    auto schedule(std::size_t repeats) -> void;
    auto step() -> std::expected<double, std::string>;
    auto drain() -> std::expected<std::size_t, std::string>;
    auto record_counters(benchmark::State& state, NSUInteger gpu_allocated_bytes) const -> void;

    test::metal::Compute_harness harness_;
    std::vector<std::vector<std::variant<test::metal::Kernel, test::metal::Fill, test::metal::Copy, test::metal::Compiled_render>>> frames_;
    std::variant<id<MTLBuffer>, id<MTLTexture>> output_;
    std::vector<std::uint64_t> expected_;
    std::function<std::chrono::steady_clock::time_point()> clock_;
    test::metal::Residency_scope residency_;
    test::metal::Pipeline_metrics pipeline_;
    std::optional<test::metal::Sample_buffer_reading> sample_reading_;
    NSUInteger resource_bytes_{};
    Gpu_case_options options_{};
    std::vector<std::vector<std::variant<test::metal::Kernel, test::metal::Fill, test::metal::Copy, test::metal::Compiled_render>>> batches_{};
    std::optional<Submission> pending_{};
    std::map<std::string, double, std::less<>> pass_ns_{};
    std::map<std::string, double, std::less<>> stage_ns_{};
    std::size_t repeats_{};
    std::size_t next_{};
    double previous_end_{};
    double total_encode_ns_{};
    double total_cpu_wait_ns_{};
    double total_gpu_stall_ns_{};
    std::size_t recorded_frames_{};
    std::size_t recorded_submissions_{};
    bool recording_{false};
};

auto record_gpu_context() -> void;

}
