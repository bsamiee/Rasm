#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/counter.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <filesystem>
#include <format>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>

#include "bench/metric.hpp"
#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "metal/appearance.hpp"
#include "metal/bakery.hpp"
#include "metal/photograph.hpp"
#include "metal/runner.hpp"

namespace bench {

namespace {

using test::appearance::Appearance;
using test::material::Bakery;
using test::material::Formed;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::uint32_t side = 1000U;
constexpr float texel = 0x1p-10F;

constexpr std::array metrics{
    Metric{.name = "look_distance", .budget = Budget::ceiling},
    Metric{.name = "borrowed_channels", .sampling = Sampling::context},
    Metric{.name = "gpu_peak_bytes", .budget = Budget::ceiling, .unit = Unit::bytes},
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto shaders() -> std::array<std::filesystem::path, 1> { return {test::metal::companion_library().parent_path() / "rasm-material-shaders.metallib"}; }

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto bake(benchmark::State& state, const Bakery& bakery, const Formed& formed, const std::optional<Appearance>& reference) -> void {
    @autoreleasepool {
        const std::array chain{formed};
        std::size_t peak{};
        const auto measured = bakery.program(chain).transform_error(described).and_then([&](const std::shared_ptr<material_program>& program) {
            return bakery.rows({.origin = {}, .texel = texel, .width = side, .height = side}).transform_error(described).and_then([&](const test::material::Rows& rows) {
                auto submit = [&] {
                    return bakery.bake_work(program, rows).transform_error(described).transform([&](const test::material::Work& work) {
                        peak = std::max(peak, work.peak_bytes);
                        return work.total();
                    });
                };
                return settle(submit).and_then([&](double) { return measure_gpu(state, 1, submit); });
            });
        });
        const auto looked = measured.and_then([&] { return bakery.appearance(chain).transform_error(described); });
        const auto publish = [&](const Appearance& made) {
            state.counters["gpu_peak_bytes"] = benchmark::Counter{static_cast<double>(peak)};
            state.counters["borrowed_channels"] = benchmark::Counter{double(
                std::max(std::isfinite(made.roughness_from_color) ? made.roughness_from_color : 0.0F, std::isfinite(made.height_from_color) ? made.height_from_color : 0.0F))};
            reference ? void(state.counters["look_distance"] = benchmark::Counter{double(test::appearance::distance(test::appearance::differences(*reference, made)))}) : void();
        };
        looked ? publish(*looked) : void();
        verify_oracle(state, looked.has_value(), digest(std::string_view{formed.stage}), looked.error_or(""));
    }
}

auto build(benchmark::State& state, const std::string& stage) -> void {
    @autoreleasepool {
        const auto made = measure(state, [&] {
            @autoreleasepool {
                return Bakery::open(shaders()).and_then([&](const Bakery& bakery) {
                    const auto found = std::ranges::find(bakery.stages(), stage, &material_stage::name);
                    return bakery.program(std::array{test::material::preset_of(*found, test::material::presets_of(*found).front())});
                });
            }
        });
        verify_oracle(state, made.has_value(), digest(std::string_view{stage}), made.has_value() ? "" : made.error().detail);
    }
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_benchmarks() -> void {
    @autoreleasepool {
        record_gpu_context();
        describe("materials", metrics);
        const auto references = test::appearance::read_references(test::metal::companion_library().parent_path() / "material-references.json").value_or({});
        const auto opened = Bakery::open(shaders());
        const auto stages = opened ? opened->stages() : std::span<const material_stage>{};
        std::ranges::for_each(stages | std::views::filter([](const material_stage& stage) static { return stage.surfaces == 1U && stage.preset_count > 0U; }), [&](const material_stage& stage) {
            benchmark::RegisterBenchmark(std::format("materials/build/{}", stage.name), build, std::string{stage.name})->Unit(benchmark::kMillisecond);
            std::ranges::for_each(test::material::presets_of(stage), [&](const material_preset& preset) {
                const auto name = std::format("{}/{}", stage.name, preset.name);
                benchmark::RegisterBenchmark(std::format("materials/bake/{}/1-megapixel", name), bake, *opened, test::material::preset_of(stage, preset), references.reference(name))
                    ->UseManualTime()
                    ->Unit(benchmark::kMicrosecond);
            });
        });
    }
}

}
