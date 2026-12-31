#pragma once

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
#include <random>
#include <span>
#include <string>
#include <utility>
#include <variant>
#include <vector>

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>
#include <benchmark/types.h>

#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/queue.h"

#include "bindings.hxx"
#include "buffer.hxx"

#pragma clang assume_nonnull begin

namespace bench {

using test::metal::Extent;

// --- [TYPES] ---------------------------------------------------------------------------

struct Parameter {
    std::string name;
    std::vector<std::int64_t> values;
};

struct Texel {
    std::array<_Float16, 4> lanes;

    static constexpr auto of(float red, float green, float blue) -> Texel { return {{static_cast<_Float16>(red), static_cast<_Float16>(green), static_cast<_Float16>(blue), _Float16{1}}}; }
};

struct Plan {
    scheduling_planner planner;
    std::shared_ptr<const void> record;

    template <typename Operation, typename Storage, std::invocable<Storage&> Describe = std::identity>
    Plan(Operation operation, Storage input, Describe describe = {})
        : planner{test::metal::Request<Operation, Storage, Describe>::planner},
          record{std::make_shared<const test::metal::Request<Operation, Storage, Describe>>(operation, std::move(input), std::move(describe))} {}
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

template <auto Operation>
auto call(auto&&... arguments) -> std::expected<void, std::string> {
    const auto [status, reason] = test::metal::answered(Operation, std::forward<decltype(arguments)>(arguments)...);
    return status == scheduling_status_done ? std::expected<void, std::string>{}
                                            : std::unexpected{std::format("status {}: {}", std::to_underlying(status), graphics::scheduling::text(reason.localizedDescription))};
}

// --- [DEVICES]

auto record_gpu_context() -> void;

// --- [PICTURES]

auto extent_of(const benchmark::State& state) -> Extent;

constexpr auto gray(float light) -> Texel { return Texel::of(light, light, light); }

inline auto noisy(std::uint32_t seed, float level, float spread) {
    struct Noise {
        std::mt19937 engine;
        std::uniform_real_distribution<float> light;

        auto operator()(std::uint32_t, std::uint32_t) -> Texel { return gray(light(engine)); }
    };

    return Noise{.engine = std::mt19937{seed}, .light = std::uniform_real_distribution<float>{level - spread, level + spread}};
}

auto picture_of(id<MTLDevice> device, Extent extent, auto&& texel) -> id<MTLTexture> _Nullable {
    const auto picture = extent.texture(device);
    std::ranges::for_each(graphics::scheduling::filled(picture), [&](id<MTLTexture> target) { test::metal::write_texels(target, test::metal::sampled(extent.width, extent.height, std::ref(texel))); });
    return picture;
}

// --- [MEASUREMENT]

auto measure_gpu(benchmark::State& state,
    id<MTLDevice> device,
    const std::function<std::expected<double, std::string>()>& submit,
    benchmark::IterationCount batch = 1,
    std::chrono::steady_clock::time_point (&now)() noexcept = std::chrono::steady_clock::now) -> std::expected<void, std::string>;

auto run_plan(benchmark::State& state, Extent extent, const Work& work, std::filesystem::path (&temporary)() = std::filesystem::temp_directory_path) -> void;

// --- [COMPOSITION] ---------------------------------------------------------------------

auto sized(benchmark::Benchmark& registered, std::span<const Extent> sizes, const std::same_as<Parameter> auto&... axes) -> void {
    std::ranges::for_each(sizes, [&](Extent extent) { registered.ArgsProduct({{extent.width}, {extent.height}, axes.values...}); });
    registered.ArgNames({"width", "height", axes.name...})->UseManualTime()->Unit(benchmark::kMicrosecond);
}

auto register_plan(const std::string& name, std::copy_constructible auto stated, std::span<const Extent> sizes, const std::same_as<Parameter> auto&... axes) -> void {
    const auto run = [make = std::move(stated)]<std::size_t... Axis>(benchmark::State& state, std::index_sequence<Axis...>) {
        const auto extent = extent_of(state);
        run_plan(state, extent, std::invoke(make, extent, state.range(Axis + 2UZ)...));
    };
    sized(*benchmark::RegisterBenchmark(name, run, std::make_index_sequence<sizeof...(axes)>{}), sizes, axes...);
}

}

#pragma clang assume_nonnull end
