#pragma once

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
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "buffer.hxx"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/queue.h"

#pragma clang assume_nonnull begin

namespace bench {

using test::metal::Extent;

// --- [TYPES] ---------------------------------------------------------------------------

struct Parameter {
    std::string_view name;
    std::span<const std::int64_t> values;
};

struct Texel {
    std::array<_Float16, 4> lanes;

    static constexpr auto of(float red, float green, float blue) -> Texel { return {{static_cast<_Float16>(red), static_cast<_Float16>(green), static_cast<_Float16>(blue), _Float16{1}}}; }
};

struct Plan {
private:
    template <typename Operation, typename Storage, typename Describe>
    struct Request {
        Operation plan;
        Storage storage;
        std::invoke_result_t<Describe, Storage&> settings;

        Request(Operation function, Storage&& source, Describe&& make)
            : plan{function}, storage{std::move(source)}, settings(std::invoke(std::move(make), storage)) {}

        Request(const Request&) = delete;
    };

public:
    scheduling_planner planner;
    std::shared_ptr<const void> record;

    template <typename Operation, typename Storage, std::invocable<Storage&> Describe = std::identity>
    Plan(Operation operation, Storage input, Describe describe = {})
        : planner{[](const void* held, const scheduling_request* request, void* _Nullable room, std::size_t bytes, scheduling_refusal* _Nullable refusal) static {
              const auto& asked = *static_cast<const Request<Operation, Storage, Describe>*>(held);
              return asked.plan(&asked.settings, request, room, bytes, refusal);
          }},
          record{std::make_shared<const Request<Operation, Storage, Describe>>(operation, std::move(input), std::move(describe))} {}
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

auto picture_of(id<MTLDevice> device, Extent extent, const auto& texel) -> id<MTLTexture> _Nullable {
    const auto picture = extent.texture(device);
    std::ranges::for_each(
        graphics::scheduling::filled(picture), [&](id<MTLTexture> target) { test::metal::write_texels(target, test::metal::sampled(extent.width, extent.height, std::cref(texel))); });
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
