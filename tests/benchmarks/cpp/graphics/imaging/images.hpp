#pragma once

#if !__has_feature(objc_arc)
#error "Imaging benchmarks compile with -fobjc-arc"
#endif

#include <benchmark/state.h>
#include <benchmark/statistics.h>

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <variant>
#include <vector>

#include "bench/oracle.hpp"
#include "metal/compute.hpp"
#include "metal/gpu_case.hpp"

extern "C" {
#include "graphics/imaging/optics/convolution.h"
}

namespace rasm::bench::imaging {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Content : std::uint8_t {
    natural,
    flat,
};

// --- [CONSTANTS] -----------------------------------------------------------------------

inline constexpr std::uint32_t imaging_seed = 0x1A6E'2026U;
inline constexpr MTLTextureUsage sampled_usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
inline constexpr MTLSize tile_group{.width = 32U, .height = 8U, .depth = 1U};
inline constexpr std::size_t texel_bytes = 4U * sizeof(float);

// --- [MODELS] --------------------------------------------------------------------------

struct Extent {
    std::uint32_t width;
    std::uint32_t height;

    constexpr auto pixels() const noexcept -> std::size_t { return std::size_t{width} * height; }

    constexpr auto halved() const noexcept -> Extent { return {.width = (width + 1U) / 2U, .height = (height + 1U) / 2U}; }

    auto size() const noexcept -> MTLSize { return MTLSizeMake(width, height, 1); }
};

struct Workload {
    std::vector<std::vector<std::variant<test::metal::Dispatch, test::metal::Fill, test::metal::Copy>>> frames;
    std::variant<id<MTLBuffer>, id<MTLTexture>> output;
    std::size_t bytes;
    std::size_t complexity;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto extent_of(const benchmark::State& state) -> Extent;

auto image_of(const test::metal::Compute_harness& harness, Extent extent, std::uint32_t frame, Content content = Content::natural) -> std::expected<id<MTLTexture>, test::metal::Compute_error>;

auto plane_of(const test::metal::Compute_harness& harness, Extent extent, MTLPixelFormat format) -> std::expected<id<MTLTexture>, test::metal::Compute_error>;

constexpr auto centered(std::uint32_t side) noexcept -> Convolution {
    return Convolution{
        .width = side,
        .height = side,
        .origin_x = -static_cast<std::int32_t>(side / 2U),
        .origin_y = -static_cast<std::int32_t>(side / 2U),
        .across = rasm_metal_wrap_mode_code_clamp,
        .down = rasm_metal_wrap_mode_code_clamp,
    };
}

template <typename Values>
    requires std::ranges::contiguous_range<const Values> && std::ranges::sized_range<const Values>
auto uploaded(const test::metal::Compute_harness& harness, const Values& values) -> std::expected<id<MTLBuffer>, test::metal::Compute_error> {
    return harness.buffer(std::as_bytes(std::span{values}));
}

template <typename... Values>
auto joined(std::expected<Values, test::metal::Compute_error>... parts) -> std::expected<std::tuple<Values...>, test::metal::Compute_error> {
    const std::array refused{(parts ? std::optional<test::metal::Compute_error>{} : std::optional{parts.error()})...};
    const auto first = std::ranges::find_if(refused, [](const std::optional<test::metal::Compute_error>& held) { return held.has_value(); });
    return first == refused.end() ? std::expected<std::tuple<Values...>, test::metal::Compute_error>{std::tuple{*std::move(parts)...}} : std::unexpected{**first};
}

auto run_case(benchmark::State& state, std::invocable<const test::metal::Compute_harness&> auto build) -> void {
    const auto measured = test::metal::Compute_harness::open(RASM_IMAGING_METALLIB).transform_error(described).and_then([&](const test::metal::Compute_harness& harness) {
        return build(harness).transform_error(described).and_then([&](Workload workload) {
            return Gpu_case::open(harness, workload.frames, workload.output).transform([&](Gpu_case gpu) {
                gpu.measure(state);
                state.SetBytesProcessed(state.iterations() * static_cast<std::int64_t>(workload.bytes));
                state.SetComplexityN(static_cast<benchmark::ComplexityN>(workload.complexity));
            });
        });
    });
    verify_oracle(state, measured.has_value(), measured.error_or(""));
}

}
