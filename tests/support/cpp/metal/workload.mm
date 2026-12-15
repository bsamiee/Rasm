#include "metal/workload.hpp"

#include <algorithm>
#include <string>
#include <utility>
#include <vector>

namespace rasm::bench {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto open_context(const std::filesystem::path& metallib, std::function<std::chrono::steady_clock::time_point()> now_fn) -> std::expected<std::shared_ptr<Bench_context>, std::string> {
    return test::metal::Compute_harness::open(metallib).transform_error(described).transform([&now_fn](test::metal::Compute_harness harness) {
        auto inspector = test::metal::Pipeline_inspector::open(harness);
        return std::make_shared<Bench_context>(Bench_context{.harness = std::move(harness), .inspector = std::move(inspector), .clock = std::move(now_fn)});
    });
}

auto extent_of(const benchmark::State& state) -> Extent { return {.width = static_cast<std::uint32_t>(state.range(0)), .height = static_cast<std::uint32_t>(state.range(1))}; }

auto sized(benchmark::Benchmark& registered, std::span<const std::array<std::int64_t, 2>> sizes) -> void {
    std::ranges::for_each(sizes, [&registered](const auto& size) {
        const auto& [width, height] = size;
        registered.ArgPair(width, height);
    });
    registered.ArgNames({"width", "height"})->UseManualTime()->Unit(benchmark::kMicrosecond)->Complexity(benchmark::oN);
}

auto sized_with_param(benchmark::Benchmark& registered, std::string_view param_name, std::span<const std::int64_t> values, std::span<const std::array<std::int64_t, 2>> sizes) -> void {
    const std::vector<std::int64_t> param_values{values.begin(), values.end()};
    std::ranges::for_each(sizes, [&registered, &param_values](const auto& size) {
        const auto& [width, height] = size;
        registered.ArgsProduct({{width}, {height}, param_values});
    });
    registered.ArgNames({"width", "height", std::string{param_name}})->UseManualTime()->Unit(benchmark::kMicrosecond)->Complexity(benchmark::oN);
}

}
