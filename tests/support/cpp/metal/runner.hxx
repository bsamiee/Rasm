#pragma once

#if !__has_feature(objc_arc)
#error "Metal benchmark runner requires Objective-C ARC"
#endif

#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>
#include <benchmark/types.h>

#include <algorithm>
#include <array>
#include <chrono>
#include <concepts>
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
#include <variant>
#include <vector>

#include "graphics/scheduling/outcome.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/queue.h"

#pragma clang assume_nonnull begin

namespace bench {

// --- [TYPES] ---------------------------------------------------------------------------

struct Extent {
    std::uint32_t width;
    std::uint32_t height;

    constexpr auto pixels() const noexcept -> std::size_t { return std::size_t{width} * height; }
};

struct Parameter {
    std::string_view name;
    std::span<const std::int64_t> values;
};

struct Texel {
    std::array<_Float16, 4> lanes;

    static constexpr auto of(float red, float green, float blue) -> Texel { return {{static_cast<_Float16>(red), static_cast<_Float16>(green), static_cast<_Float16>(blue), _Float16{1}}}; }
};

struct Plan {
    std::function<std::size_t(const scheduling_request*, void* _Nullable, std::size_t, scheduling_refusal* _Nullable)> states;

    template <typename Record>
    Plan(std::size_t (*_Nonnull planner)(const Record* _Nonnull, const scheduling_request* _Nonnull, void* _Nullable, std::size_t, scheduling_refusal* _Nullable), std::shared_ptr<const Record> record)
        : states{[planner, held = std::move(record)](auto... asked) { return planner(held.get(), asked...); }} {}

    template <typename Record>
    Plan(std::size_t (*_Nonnull planner)(const Record* _Nonnull, const scheduling_request* _Nonnull, void* _Nullable, std::size_t, scheduling_refusal* _Nullable), const Record& record)
        : Plan{planner, std::make_shared<const Record>(record)} {}
};

struct Given {
    std::uint32_t role;
    std::optional<Extent> size{};
    std::variant<std::function<Texel(std::uint32_t, std::uint32_t)>, std::vector<std::uint32_t>> content;
};

struct Work {
    Plan plan;
    std::vector<Given> given;
    std::uint32_t wanted;
    std::variant<std::function<bool(std::span<const Texel>)>, std::vector<std::uint32_t>> expected;
    std::optional<Extent> size{};
    bool renewed{};
    bool followed{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto record_gpu_context() -> void;

template <auto Operation>
auto call(auto&&... arguments) -> std::expected<void, std::string> {
    void* error = nullptr;
    const auto status = Operation(std::forward<decltype(arguments)>(arguments)..., &error);
    NSError* const reason = (__bridge_transfer NSError*)error;
    return status == scheduling_status_done ? std::expected<void, std::string>{}
                                            : std::unexpected{std::format("status {}: {}", std::to_underlying(status), graphics::scheduling::text(reason.localizedDescription))};
}

// --- [PICTURES]

auto extent_of(const benchmark::State& state) -> Extent;

auto picture_of(id<MTLDevice> device, Extent extent) -> id<MTLTexture> _Nullable;

auto picture_of(id<MTLDevice> device, Extent extent, const std::function<Texel(std::uint32_t, std::uint32_t)>& texel) -> id<MTLTexture> _Nullable;

auto write_texels(id<MTLTexture> _Nullable target, const std::function<Texel(std::uint32_t, std::uint32_t)>& texel) -> void;

auto texels_of(id<MTLTexture> picture) -> std::vector<Texel>;

// --- [MEASUREMENT]

auto measure_gpu(benchmark::State& state,
    const std::function<std::expected<double, std::string>()>& submit,
    benchmark::IterationCount batch = 1,
    std::chrono::steady_clock::time_point (&now)() noexcept = std::chrono::steady_clock::now) -> std::expected<void, std::string>;

auto run_plan(benchmark::State& state, Extent extent, const Work& work, std::filesystem::path (&temporary)() = std::filesystem::temp_directory_path) -> void;

// --- [COMPOSITION] ---------------------------------------------------------------------

template <std::same_as<Parameter>... Axes>
auto sized(benchmark::Benchmark& registered, std::span<const Extent> sizes, const Axes&... axes) -> void {
    std::ranges::for_each(sizes,
        [&](Extent extent) { registered.ArgsProduct({{static_cast<std::int64_t>(extent.width)}, {static_cast<std::int64_t>(extent.height)}, axes.values | std::ranges::to<std::vector>()...}); });
    registered.ArgNames({"width", "height", std::string{axes.name}...})->UseManualTime()->Unit(benchmark::kMicrosecond);
}

auto register_plan(const std::string& name, std::function<Work(const benchmark::State&)> stated, std::span<const Extent> sizes, const std::same_as<Parameter> auto&... axes) -> void {
    sized(*benchmark::RegisterBenchmark(name, [make = std::move(stated)](benchmark::State& state) { run_plan(state, extent_of(state), make(state)); }), sizes, axes...);
}

}

#pragma clang assume_nonnull end
