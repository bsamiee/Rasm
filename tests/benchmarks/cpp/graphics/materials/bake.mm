#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/counter.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <expected>
#include <format>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>

#include "bench/metric.hpp"
#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "materials/appearance.hpp"
#include "materials/bakery.hpp"
#include "materials/photograph.hpp"
#include "metal/runner.hpp"

namespace bench {

namespace {

using test::appearance::Appearance;
using test::material::Bakery;
using test::material::Formed;

// --- [VALUES] --------------------------------------------------------------------------

constexpr test::material::Region square{.texel = 0x1p-9F, .width = 512U, .height = 512U};

constexpr std::array metrics{
    Metric{.name = "look_distance", .budget = Budget::ceiling},
    Metric{.name = "borrowed_channels", .sampling = Sampling::context},
    Metric{.name = "gpu_peak_bytes", .budget = Budget::ceiling, .unit = Unit::bytes},
};

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto bake(benchmark::State& state, const Formed& formed, const std::expected<std::optional<Appearance>, std::string>& reference) -> void {
    @autoreleasepool {
        const std::array chain{formed};
        const auto timed = [&](const Bakery& bakery, const std::shared_ptr<material_program>& program) {
            return test::material::output(square).transform_error(described).and_then([&](id<MTLTexture> output) {
                auto submit = [&] {
                    const double before = bakery.usage().seconds;
                    return test::material::bake(*program, square, output).transform_error(described).transform([&, before] { return bakery.usage().seconds - before; });
                };
                return settle(submit).and_then([&](double) { return measure_gpu(state, 1, submit); });
            });
        };
        const auto look = [&](const Bakery& bakery, const Appearance& wanted) {
            return bakery.appearance(chain).transform_error(described).transform([&](const Appearance& made) {
                state.counters["look_distance"] = benchmark::Counter{double(test::appearance::distance(test::appearance::differences(wanted, made)))};
                state.counters["borrowed_channels"] = benchmark::Counter{std::fmax(0.0, std::fmax(double(made.roughness_from_color), double(made.height_from_color)))};
            });
        };
        const auto measured = Bakery::open().transform_error(described).and_then([&](const Bakery& bakery) {
            return bakery.program(chain).transform_error(described).and_then([&](const std::shared_ptr<material_program>& program) { return timed(bakery, program); }).and_then([&] {
                state.counters["gpu_peak_bytes"] = benchmark::Counter{static_cast<double>(bakery.usage().peak)};
                return reference.and_then([&](const std::optional<Appearance>& held) { return held ? look(bakery, *held) : std::expected<void, std::string>{}; });
            });
        });
        verify_oracle(state, measured.has_value(), digest(std::string_view{formed.stage}), measured.error_or(""));
    }
}

auto build(benchmark::State& state, const Formed& formed) -> void {
    @autoreleasepool {
        const auto made = measure(state, [&] {
            @autoreleasepool {
                return Bakery::open().and_then([&](const Bakery& bakery) { return bakery.program(std::array{formed}).transform([](const auto&) static {}); }).transform_error(described);
            }
        });
        verify_oracle(state, made.has_value(), digest(std::string_view{formed.stage}), made.error_or(""));
    }
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_benchmarks() -> void {
    @autoreleasepool {
        record_gpu_context();
        describe("materials", metrics);
        const auto references = test::appearance::read_references(MATERIAL_REFERENCES);
        const auto opened = Bakery::open();
        const auto stages = opened ? opened->stages() : std::span<const material_stage>{};
        std::ranges::for_each(stages | std::views::filter([](const material_stage& stage) static { return stage.surfaces == 1U && stage.preset_count > 0U; }), [&](const material_stage& stage) {
            const auto presets = test::material::viewed(stage.presets, stage.preset_count);
            benchmark::RegisterBenchmark(std::format("materials/build/{}", stage.name), build, test::material::formed(stage, presets.front()))->Unit(benchmark::kMillisecond);
            std::ranges::for_each(presets, [&](const material_preset& preset) {
                const auto name = std::format("{}/{}", stage.name, preset.name);
                const auto reference = references.transform([&](const test::appearance::Reference_library& held) { return held.reference(name); });
                benchmark::RegisterBenchmark(std::format("materials/bake/{}", name), bake, test::material::formed(stage, preset), reference)->UseManualTime()->Unit(benchmark::kMicrosecond);
            });
        });
    }
}

}
