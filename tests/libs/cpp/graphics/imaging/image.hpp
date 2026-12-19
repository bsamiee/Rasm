#pragma once

#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <format>
#include <functional>
#include <initializer_list>
#include <optional>
#include <ranges>
#include <source_location>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "metal/compute_harness.hpp"

extern "C" {
#include "graphics/shading/primitives.h"
}

namespace imaging {

using test::metal::checked;
using test::metal::Step;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Program_linkage : std::uint8_t { stitched, table };

// --- [MODELS] --------------------------------------------------------------------------

template <typename Parameters>
struct alignas(sizeof(metal_step_header)) Instruction {
    metal_step_header header{.stride = sizeof(Instruction), .reserved = {}};
    Parameters parameters;
};

// --- [SERVICES] ------------------------------------------------------------------------

struct Image {
    static constexpr NSUInteger table_width = 16'384U;

    test::metal::Compute_harness gpu = checked(test::metal::Compute_harness::open(TEST_METALLIB));
    MTLSize extent{};

    auto plane(std::span<const std::array<float, 4>> samples, NSUInteger width, std::source_location source = std::source_location::current()) const -> id<MTLTexture> {
        return checked(width != 0U && !samples.empty() && samples.size() % width == 0U
                           ? gpu.texture(MTLSizeMake(width, samples.size() / width, 1U), MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead, std::as_bytes(samples))
                           : test::metal::failure(test::metal::Compute_failure::texture, std::format("Expected complete rows, with {} pixels and width {}", samples.size(), width)),
            source);
    }

    template <typename Sample>
        requires std::regular_invocable<Sample&, NSUInteger, NSUInteger>
    auto plane(NSUInteger width, NSUInteger height, Sample sample, std::source_location source = std::source_location::current()) const -> id<MTLTexture> {
        const auto texel = [&](NSUInteger at) { return std::invoke(sample, at % width, at / width); };
        return plane(std::views::indices(width * height) | std::views::transform(texel) | std::ranges::to<std::vector>(), width, source);
    }

    auto solid(std::array<float, 4> color, NSUInteger width = 1U, NSUInteger height = 1U, std::source_location source = std::source_location::current()) const -> id<MTLTexture> {
        return width == 1U && height == 1U ? plane(std::views::single(color), 1U, source) : plane(std::vector(width * height, color), width, source);
    }

    auto uniform(const auto& value, std::source_location source = std::source_location::current()) const -> id<MTLBuffer> { return checked(gpu.upload(std::views::single(value)), source); }

    template <typename Visit>
        requires std::invocable<Visit&, NSUInteger, NSUInteger, const std::array<float, 4>&>
    auto each_pixel(std::span<const std::array<float, 4>> pixels, Visit visit) const -> void {
        REQUIRE(pixels.size() == extent.width * extent.height);
        std::ranges::for_each(std::views::indices(pixels.size()), [&](NSUInteger at) { std::invoke(visit, at % extent.width, at / extent.width, pixels[at]); });
    }

    auto pass(std::string entry,
        std::initializer_list<id<MTLTexture>> inputs,
        std::initializer_list<id<MTLBuffer>> buffers = {},
        std::vector<id<MTLAllocation>> reads = {},
        std::optional<MTLSize> threadgroup = {},
        std::vector<test::metal::Function_constant> constants = {},
        std::source_location source = std::source_location::current()) const -> std::vector<std::array<float, 4>> {
        const auto bindings = [](const auto& values, auto bind) static { return std::views::zip_transform(bind, std::views::indices(values.size()), values) | std::ranges::to<std::vector>(); };
        return test::metal::rgba32f_pass(gpu,
            {.entry = std::move(entry),
                .grid = extent,
                .buffers = bindings(buffers, [](NSUInteger index, id<MTLBuffer> value) static { return test::metal::Buffer_binding{.index = index, .buffer = value}; }),
                .textures = bindings(inputs, [](NSUInteger index, id<MTLTexture> value) static { return test::metal::Texture_binding{.index = index + 1U, .texture = value}; }),
                .threadgroup = threadgroup,
                .indirect_resources = std::move(reads),
                .constants = std::move(constants)},
            {},
            source);
    }

    auto color_program(std::vector<std::string> functions,
        id<MTLBuffer> steps,
        std::span<const std::array<float, 4>> input,
        std::vector<id<MTLAllocation>> reads = {},
        Program_linkage linkage = Program_linkage::stitched,
        std::source_location source = std::source_location::current()) const -> std::vector<std::array<float, 4>> {
        const bool table = linkage == Program_linkage::table;
        const test::metal::Buffer_binding instructions{.index = 0U, .buffer = steps};
        const test::metal::Buffer_binding origin{.index = 1U, .buffer = uniform(metal_grid_origin{}, source)};
        const auto table_buffers = [&] {
            const auto count = static_cast<std::uint32_t>(functions.size());
            const auto indices = std::views::indices(count) | std::ranges::to<std::vector>();
            return std::vector<test::metal::Buffer_binding>{instructions, origin, {.index = 3U, .buffer = uniform(count, source)}, {.index = 4U, .buffer = checked(gpu.upload(indices), source)}};
        };
        return test::metal::rgba32f_pass(gpu,
            {.entry = table ? "color_program_table" : "color_program",
                .grid = extent,
                .buffers = table ? table_buffers() : std::vector{instructions, origin},
                .textures = {{.index = 1U, .texture = plane(input, extent.width, source)}},
                .indirect_resources = std::move(reads),
                .stitched = table ? std::nullopt : std::optional{test::metal::Stitched_graph{.function_name = "color_run", .steps = std::move(functions)}},
                .function_tables = table ? std::vector{test::metal::Function_table{.index = 2U, .functions = std::move(functions)}} : std::vector<test::metal::Function_table>{}},
            {},
            source);
    }

    template <typename Parameters>
    auto color_program(std::string function,
        const Parameters& parameters,
        std::span<const std::array<float, 4>> input,
        std::vector<id<MTLAllocation>> reads = {},
        Program_linkage linkage = Program_linkage::stitched,
        std::source_location source = std::source_location::current()) const -> std::vector<std::array<float, 4>> {
        static_assert(offsetof(Instruction<Parameters>, parameters) == sizeof(metal_step_header));
        return color_program(std::vector{std::move(function)}, uniform(Instruction<Parameters>{.parameters = parameters}, source), input, std::move(reads), linkage, source);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto with_image(NSUInteger width, NSUInteger height, std::invocable<const Image&> auto run, std::source_location source = std::source_location::current()) {
    @autoreleasepool {
        const Image image{.gpu = checked(test::metal::Compute_harness::open(TEST_METALLIB), source), .extent = MTLSizeMake(width, height, 1U)};
        return std::invoke(std::move(run), image);
    }
}

}
