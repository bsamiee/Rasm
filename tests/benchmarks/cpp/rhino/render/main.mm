#include <benchmark/benchmark_api.h>

#include <algorithm>
#include <array>
#include <utility>

#include "bench/runner.hpp"
#include "cases.hpp"

// --- [COMPOSITION] ---------------------------------------------------------------------

auto rasm::bench::register_benchmarks() -> void {
    ON::Begin();
    std::ranges::for_each(std::array{std::pair{"render/window_channel_write", render::Transfer::write}, std::pair{"render/window_channel_read", render::Transfer::read}}, [](const auto& row) {
        benchmark::RegisterBenchmark(row.first, render::window_channel, row.second)->ArgNames({"width", "height"})->Args({1920, 1080})->Args({3840, 2160});
    });
}
