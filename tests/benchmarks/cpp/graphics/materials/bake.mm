#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/counter.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <compare>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <memory>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "bench/results.hxx"
#include "bench/runner.hxx"
#include "data/outcomes/borrowed.hxx"
#include "materials/library.hxx"
#include "metal/compute.hxx"
#include "metal/runner.hxx"

namespace bench {

namespace {

using test::material::Baked;
using test::material::Library;
using test::material::Node;
using test::material::Region;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array recipes{
    std::string_view{"material_alloy/nickel+satin_finish+material_pattern_weld/random"},
    std::string_view{"material_alloy/silver+satin_finish+material_pattern_weld/random"},
    std::string_view{"handmade_brick"},
    std::string_view{"material_units/wall_tile+material_mix/clay_red+material_shade_variation/slight+material_pointing/lime"},
    std::string_view{"material_rammed_earth/ochre+material_weathering/wall_rain"},
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto square(std::uint32_t side, std::uint64_t rows = Region{}.row_mask) -> Region { return {.texel = 1.0F / static_cast<float>(side), .width = side, .height = side, .row_mask = rows}; }

auto tarnished(std::size_t layers) -> std::string {
    return std::ranges::fold_left(
        std::views::indices(layers), std::string{"material_alloy/copper"}, [](const std::string& held, std::size_t) static { return std::format("{}+material_tarnish/fresh", held); });
}

auto detail_of(test::metal::Compute_error error) -> std::string { return std::move(error.detail); }

auto program_of(const Library& library, const std::string& name) -> std::expected<std::shared_ptr<material_program>, test::metal::Compute_error> {
    return library.chain(name).and_then([&](const std::vector<Node>& chain) { return library.program(chain); });
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto bake(benchmark::State& state, const std::string& name, const Region& region) -> void {
    @autoreleasepool {
        const auto measured = Library::open().transform_error(detail_of).and_then([&](const Library& library) {
            return program_of(library, name).transform_error(detail_of).and_then([&](const std::shared_ptr<material_program>& program) {
                return test::material::target_for(region)
                    .transform_error(detail_of)
                    .and_then([&](id<MTLTexture> output) {
                        return measure_gpu(state, [&] {
                            const auto before = library.usage().seconds;
                            return test::material::bake(*program, region, output).transform_error(detail_of).transform([&] { return library.usage().seconds - before; });
                        });
                    })
                    .and_then([&] {
                        state.counters["gpu_peak_bytes"] = benchmark::Counter{static_cast<double>(library.usage().peak)};
                        return test::material::bake(*program, region).transform_error(detail_of);
                    });
            });
        });
        const auto formed = measured.transform([](const Baked& baked) static {
            return std::ranges::all_of(baked.values, [](float value) static { return std::isfinite(value); })
                   && std::ranges::any_of(baked.values, [&](float value) { return std::is_neq(value <=> baked.values.front()); });
        });
        verify(state, formed.value_or(false), measured.error_or("The bake left its texels blank"));
    }
}

auto build(benchmark::State& state, const std::string& name) -> void {
    @autoreleasepool {
        const auto made = measure(state, [&] {
            @autoreleasepool {
                return Library::open().and_then([&](const Library& library) { return program_of(library, name).transform([](const auto&) static {}); }).transform_error(detail_of);
            }
        });
        verify(state, made.has_value(), made.error_or(""));
    }
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_benchmarks() -> void {
    @autoreleasepool {
        record_gpu_context();
        const auto baked = [](const std::string& kind, const std::string& name, const Region& region) static {
            benchmark::RegisterBenchmark(std::format("materials/{}/{}", kind, name), bake, name, region)->UseManualTime()->Unit(benchmark::kMicrosecond);
        };
        const auto opened = Library::open();
        const auto stages = opened ? opened->stages() : std::span<const material_stage>{};
        std::ranges::for_each(stages | std::views::filter([](const material_stage& stage) static { return stage.surfaces == 1U && stage.preset_count > 0U; }), [&](const material_stage& stage) {
            const auto presets = data::outcomes::borrowed(stage.presets, stage.preset_count);
            benchmark::RegisterBenchmark(std::format("materials/build/{}", stage.name), build, std::format("{}/{}", stage.name, presets.front().name))->Unit(benchmark::kMillisecond);
            std::ranges::for_each(presets, [&](const material_preset& preset) { baked("bake", std::format("{}/{}", stage.name, preset.name), square(512U)); });
        });
        auto chains = std::array{0UZ, 1UZ, 2UZ, 4UZ, 8UZ} | std::views::transform(tarnished) | std::ranges::to<std::vector>();
        chains.append_range(recipes | std::views::transform([](std::string_view recipe) static { return std::string{recipe}; }));
        std::ranges::for_each(
            std::array{1024U, 4096U}, [&](std::uint32_t side) { std::ranges::for_each(chains, [&](const std::string& chain) { baked(std::format("chain/{}", side), chain, square(side, 1U)); }); });
    }
}

}
