#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/counter.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <vector>

#include "bench/metric.hpp"
#include "bench/results.hpp"
#include "bench/runner.hpp"
#include "materials/appearance.hpp"
#include "materials/library.hpp"
#include "materials/references.hpp"
#include "metal/runner.hpp"

namespace bench {

namespace {

using test::appearance::Appearance;
using test::material::Library;
using test::material::Node;
using test::material::Region;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array recipes{
    std::string_view{"random_pattern_steel"},
    std::string_view{"satin_silver+material_pattern_weld/random"},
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

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto bake(benchmark::State& state, const std::string& name, const Region& region, const std::expected<std::optional<Appearance>, std::string>& reference) -> void {
    @autoreleasepool {
        const auto timed = [&](const Library& library, const std::shared_ptr<material_program>& program) {
            return test::material::target_for(region).transform_error(described).and_then([&](id<MTLTexture> output) {
                auto submit = [&] {
                    const double before = library.usage().seconds;
                    return test::material::bake(*program, region, output).transform_error(described).transform([&, before] { return library.usage().seconds - before; });
                };
                return settle(submit).and_then([&](double) { return measure_gpu(state, 1, submit); });
            });
        };
        const auto look = [&](const Library& library, const std::vector<Node>& chain, const Appearance& wanted) {
            return library.appearance(chain).transform_error(described).transform([&](const Appearance& made) {
                state.counters["look_distance"] = benchmark::Counter{double(test::appearance::differences(wanted, made).distance())};
                state.counters["borrowed_channels"] = benchmark::Counter{std::fmax(0.0, std::fmax(double(made.roughness_from_color), double(made.height_from_color)))};
            });
        };
        const auto formed = [&](const Library& library, const std::vector<Node>& chain) {
            return library.program(chain).transform_error(described).and_then([&](const std::shared_ptr<material_program>& program) { return timed(library, program); }).and_then([&] {
                state.counters["gpu_peak_bytes"] = benchmark::Counter{static_cast<double>(library.usage().peak)};
                return reference.and_then([&](const std::optional<Appearance>& held) { return held ? look(library, chain, *held) : std::expected<void, std::string>{}; });
            });
        };
        const auto measured = Library::open().transform_error(described).and_then(
            [&](const Library& library) { return library.chain(name).transform_error(described).and_then([&](const std::vector<Node>& chain) { return formed(library, chain); }); });
        record_digest(state, digest(name));
        verify(state, measured.has_value(), measured.error_or(""));
    }
}

auto build(benchmark::State& state, const std::string& name) -> void {
    @autoreleasepool {
        const auto made = measure(state, [&] {
            @autoreleasepool {
                return Library::open()
                    .and_then([&](const Library& library) {
                        return library.chain(name).and_then([&](const std::vector<Node>& chain) { return library.program(chain); }).transform([](const auto&) static {});
                    })
                    .transform_error(described);
            }
        });
        record_digest(state, digest(name));
        verify(state, made.has_value(), made.error_or(""));
    }
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_benchmarks() -> void {
    @autoreleasepool {
        record_gpu_context();
        describe("materials",
            {{"look_distance", {.budget = Budget::ceiling}}, {"borrowed_channels", {.sampling = Sampling::context}}, {"gpu_peak_bytes", {.budget = Budget::ceiling, .unit = Unit::bytes}}});
        const auto references = test::appearance::read_references(MATERIAL_REFERENCES);
        const auto opened = Library::open();
        const auto stages = opened ? opened->stages() : std::span<const material_stage>{};
        std::ranges::for_each(stages | std::views::filter([](const material_stage& stage) static { return stage.surfaces == 1U && stage.preset_count > 0U; }), [&](const material_stage& stage) {
            const auto presets = test::material::span_of(stage.presets, stage.preset_count);
            benchmark::RegisterBenchmark(std::format("materials/build/{}", stage.name), build, std::format("{}/{}", stage.name, presets.front().name))->Unit(benchmark::kMillisecond);
            std::ranges::for_each(presets, [&](const material_preset& preset) {
                const auto name = std::format("{}/{}", stage.name, preset.name);
                const auto reference = references.transform([&](const test::appearance::Reference_library& held) { return held.reference(name); });
                benchmark::RegisterBenchmark(std::format("materials/bake/{}", name), bake, name, square(512U), reference)->UseManualTime()->Unit(benchmark::kMicrosecond);
            });
        });
        auto chains = std::array{0UZ, 1UZ, 2UZ, 4UZ, 8UZ} | std::views::transform(tarnished) | std::ranges::to<std::vector>();
        chains.append_range(recipes | std::views::transform([](std::string_view recipe) static { return std::string{recipe}; }));
        std::ranges::for_each(std::array{1024U, 4096U}, [&](std::uint32_t side) {
            std::ranges::for_each(chains, [&](const std::string& chain) {
                benchmark::RegisterBenchmark(std::format("materials/chain/{}/{}", side, chain), bake, chain, square(side, 1U), std::expected<std::optional<Appearance>, std::string>{})
                    ->UseManualTime()
                    ->Unit(benchmark::kMicrosecond);
            });
        });
    }
}

}
