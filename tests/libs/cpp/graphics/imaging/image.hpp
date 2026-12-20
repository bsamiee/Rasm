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
#include <variant>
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

// --- [CONSTANTS] -----------------------------------------------------------------------

inline constexpr std::array<std::array<float, 4>, 6> hue_wheel{{{1, 0, 1, 1}, {1, 0, 0, 1}, {1, 1, 0, 1}, {0, 1, 0, 1}, {0, 1, 1, 1}, {0, 0, 1, 1}}};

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

    auto plane(std::span<const std::array<float, 4>> samples, NSUInteger width, std::source_location source = std::source_location::current()) const -> id<MTLTexture> _Nonnull {
        return checked(width != 0U && !samples.empty() && samples.size() % width == 0U
                           ? gpu.texture(MTLSizeMake(width, samples.size() / width, 1U), MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead, std::as_bytes(samples))
                           : test::metal::failure(test::metal::Compute_failure::texture, std::format("Expected complete rows, with {} pixels and width {}", samples.size(), width)),
            source);
    }

    template <typename Sample>
        requires std::regular_invocable<Sample&, NSUInteger, NSUInteger>
    auto plane(NSUInteger width, NSUInteger height, Sample sample, std::source_location source = std::source_location::current()) const -> id<MTLTexture> _Nonnull {
        const auto texel = [&](NSUInteger at) { return std::invoke(sample, at % width, at / width); };
        return plane(std::views::indices(width * height) | std::views::transform(texel) | std::ranges::to<std::vector>(), width, source);
    }

    auto solid(std::array<float, 4> color, NSUInteger width = 1U, NSUInteger height = 1U, std::source_location source = std::source_location::current()) const -> id<MTLTexture> _Nonnull {
        return width == 1U && height == 1U ? plane(std::views::single(color), width, source) : plane(std::vector(width * height, color), width, source);
    }

    auto uniform(const auto& value, std::source_location source = std::source_location::current()) const -> id<MTLBuffer> _Nonnull { return checked(gpu.upload(std::views::single(value)), source); }

    template <typename Visit>
        requires std::invocable<Visit&, NSUInteger, NSUInteger, const std::array<float, 4>&>
    auto each_pixel(std::span<const std::array<float, 4>> pixels, Visit visit) const -> void {
        REQUIRE(pixels.size() == extent.width * extent.height);
        std::ranges::for_each(std::views::indices(pixels.size()), [&](NSUInteger at) { std::invoke(visit, at % extent.width, at / extent.width, pixels[at]); });
    }

    template <test::metal::Readback Pixel = std::array<float, 4>>
    auto read(id<MTLTexture> _Nonnull output, std::span<const Step> steps, std::source_location source = std::source_location::current()) const -> std::vector<Pixel> {
        return checked(gpu.run(steps).and_then([&](const test::metal::Commit_timing&) { return gpu.read_texture<Pixel>(output); }), source);
    }

    auto pass(test::metal::Dispatch dispatch, std::vector<Step> leading = {}, std::source_location source = std::source_location::current()) const -> std::vector<std::array<float, 4>> {
        dispatch.grid = extent;
        return test::metal::rgba32f_pass(gpu, std::move(dispatch), std::move(leading), source);
    }

    auto pass(std::string entry,
        std::initializer_list<id<MTLTexture>> inputs,
        std::initializer_list<id<MTLBuffer>> buffers = {},
        std::vector<id<MTLAllocation>> reads = {},
        std::optional<MTLSize> threadgroup = {},
        std::vector<test::metal::Function_constant> constants = {},
        std::source_location source = std::source_location::current()) const -> std::vector<std::array<float, 4>> {
        const auto bindings = [](const auto& values, auto bind) static { return std::views::zip_transform(bind, std::views::indices(values.size()), values) | std::ranges::to<std::vector>(); };
        return pass({.entry = std::move(entry),
                        .buffers = bindings(buffers, [](NSUInteger index, id<MTLBuffer> value) static { return test::metal::Buffer_binding{.index = index, .buffer = value}; }),
                        .textures = bindings(inputs, [](NSUInteger index, id<MTLTexture> value) static { return test::metal::Texture_binding{.index = index + 1U, .texture = value}; }),
                        .threadgroup = threadgroup,
                        .indirect_resources = std::move(reads),
                        .constants = std::move(constants)},
            {},
            source);
    }

    auto color_program(std::vector<std::string> functions,
        id<MTLBuffer> _Nonnull steps,
        std::variant<std::span<const std::array<float, 4>>, id<MTLTexture>> input,
        std::vector<id<MTLAllocation>> reads = {},
        Program_linkage linkage = Program_linkage::stitched,
        std::source_location source = std::source_location::current()) const -> std::vector<std::array<float, 4>> {
        const test::metal::Buffer_binding records{.buffer = steps};
        const test::metal::Buffer_binding origin{.index = 1U, .buffer = uniform(metal_grid_origin{}, source)};
        const auto uploaded = [&](std::span<const std::array<float, 4>> samples) { return plane(samples, extent.width, source); };
        const auto texture = input.visit(test::metal::Overloaded{uploaded, [](id<MTLTexture> resident) static { return resident; }});
        const auto dispatch =
            [&](std::string entry, std::vector<test::metal::Buffer_binding> buffers, std::optional<test::metal::Stitched_graph> stitched, std::vector<test::metal::Function_table> tables) {
                return pass({.entry = std::move(entry),
                                .buffers = std::move(buffers),
                                .textures = {{.index = 1U, .texture = texture}},
                                .indirect_resources = std::move(reads),
                                .stitched = std::move(stitched),
                                .function_tables = std::move(tables)},
                    {},
                    source);
            };
        switch (linkage) {
        case Program_linkage::stitched:
            return dispatch("color_program", {records, origin}, test::metal::Stitched_graph{.function_name = "color_run", .steps = std::move(functions)}, {});
        case Program_linkage::table: {
            const auto count = static_cast<std::uint32_t>(functions.size());
            const auto indices = std::views::indices(count) | std::ranges::to<std::vector>();
            return dispatch("color_program_table",
                {records, origin, {.index = 3U, .buffer = uniform(count, source)}, {.index = 4U, .buffer = checked(gpu.upload(indices), source)}},
                {},
                {{.index = 2U, .functions = std::move(functions)}});
        }
        }
        std::unreachable();
    }

    template <typename Parameters>
    auto color_program(std::string function,
        const Parameters& parameters,
        std::variant<std::span<const std::array<float, 4>>, id<MTLTexture>> input,
        std::vector<id<MTLAllocation>> reads = {},
        Program_linkage linkage = Program_linkage::stitched,
        std::source_location source = std::source_location::current()) const -> std::vector<std::array<float, 4>> {
        static_assert(offsetof(Instruction<Parameters>, parameters) == sizeof(metal_step_header));
        return color_program(std::vector{std::move(function)}, uniform(Instruction<Parameters>{.parameters = parameters}, source), std::move(input), std::move(reads), linkage, source);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto with_image(NSUInteger width, NSUInteger height, std::invocable<const Image&> auto run, std::source_location source = std::source_location::current()) {
    @autoreleasepool {
        const Image image{.gpu = checked(test::metal::Compute_harness::open(TEST_METALLIB), source), .extent = MTLSizeMake(width, height, 1U)};
        return std::invoke(std::move(run), image);
    }
}

auto transform_row(std::string function,
    const auto& parameters,
    std::span<const std::array<float, 4>> input,
    Program_linkage linkage = Program_linkage::stitched,
    std::source_location source = std::source_location::current()) -> std::vector<std::array<float, 4>> {
    return with_image(input.size(), 1U, [&](const Image& image) { return image.color_program(std::move(function), parameters, input, {}, linkage, source); }, source);
}

}
