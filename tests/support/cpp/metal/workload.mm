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

auto sized(benchmark::Benchmark& registered, std::optional<Parameter> parameter, std::span<const std::array<std::int64_t, 2>> sizes) -> void {
    const auto values = parameter.transform([](Parameter axis) { return axis.values | std::ranges::to<std::vector>(); });
    std::ranges::for_each(sizes, [&](const auto& size) {
        const auto& [width, height] = size;
        values ? registered.ArgsProduct({{width}, {height}, *values}) : registered.ArgPair(width, height);
    });
    auto names = std::vector<std::string>{"width", "height"};
    std::ranges::for_each(parameter, [&](Parameter axis) { names.emplace_back(axis.name); });
    registered.ArgNames(names)->UseManualTime()->Unit(benchmark::kMicrosecond)->Complexity(benchmark::oN);
}

}
