#pragma once

#include <catch2/catch_test_macros.hpp>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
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

#include "buffer.hxx"
#include "compute_harness.hxx"
#include "data/outcomes/overloaded.hxx"
#include "data/parameters/parameter.h"
#include "graphics/shading/primitives.h"

namespace imaging {

using test::metal::checked;
using test::metal::Step;

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr std::array<std::array<float, 4>, 6> hue_wheel{{{1, 0, 1, 1}, {1, 0, 0, 1}, {1, 1, 0, 1}, {0, 1, 0, 1}, {0, 1, 1, 1}, {0, 0, 1, 1}}};

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Parameters>
struct alignas(sizeof(parameter_step)) Instruction {
    parameter_step header{.stride = sizeof(Instruction), .reserved = {}};
    Parameters parameters;
};

struct Moments {
    double mean;
    double deviation;
};

struct Light_moments {
    double light;
    double across;
    double down;
    double wide;
    double high;
    double lean;

    static auto of(std::span<const std::array<float, 4>> pixels, std::size_t width) -> Light_moments {
        const auto total = [&](auto term) {
            return std::ranges::fold_left(std::views::indices(pixels.size()), simd_double3{}, [&](simd_double3 sum, std::size_t at) {
                const auto row = at / width;
                return sum + double{pixels[at][0]} * term(simd_double2{static_cast<double>(at % width), static_cast<double>(row)});
            });
        };
        const auto first = total([](simd_double2 point) static { return simd_double3{1.0, point.x, point.y}; });
        const simd_double2 center = first.yz / first.x;
        const auto second = total([center](simd_double2 point) {
            const auto offset = point - center;
            return offset.xyx * offset.xyy;
        }) / first.x;
        return {.light = first.x, .across = center.x, .down = center.y, .wide = second.x, .high = second.y, .lean = second.z};
    }
};

struct Image {
    test::metal::Compute_harness gpu;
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
        return plane(test::metal::sampled(width, height, std::move(sample)), width, source);
    }

    auto solid(std::array<float, 4> color, NSUInteger width = 1U, NSUInteger height = 1U, std::source_location source = std::source_location::current()) const -> id<MTLTexture> _Nonnull {
        return width == 1U && height == 1U ? plane(std::views::single(color), width, source) : plane(std::vector(width * height, color), width, source);
    }

    auto leveled(const std::string& halving, id<MTLBuffer> _Nonnull settings, id<MTLTexture> _Nonnull picture, std::source_location source = std::source_location::current()) const
        -> id<MTLTexture> _Nonnull {
        MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:picture.width height:picture.height mipmapped:YES];
        descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        const id<MTLTexture> levels = [gpu.device() newTextureWithDescriptor:descriptor];
        REQUIRE(levels != nil);
        const auto level_view = [&](NSUInteger level) {
            return [levels newTextureViewWithPixelFormat:MTLPixelFormatRGBA32Float textureType:MTLTextureType2D levels:NSMakeRange(level, 1U) slices:NSMakeRange(0U, 1U)];
        };
        const auto steps = std::views::indices(levels.mipmapLevelCount) | std::views::transform([&](NSUInteger level) {
            return Step{test::metal::Dispatch{
                .entry = halving,
                .grid = MTLSizeMake(std::max<NSUInteger>(picture.width >> level, 1U), std::max<NSUInteger>(picture.height >> level, 1U), 1U),
                .buffers = {{.index = 0, .buffer = settings}},
                .textures = {{.index = 0, .texture = level_view(level)}, {.index = 1, .texture = level == 0U ? picture : level_view(level - 1U)}}
            }};
        }) | std::ranges::to<std::vector>();
        checked(gpu.run(steps), source);
        return levels;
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
        return checked(gpu.run(steps).and_then([&] { return gpu.read_texture<Pixel>(output); }), source);
    }

    auto pass(test::metal::Dispatch dispatch, std::vector<Step> leading = {}, std::source_location source = std::source_location::current()) const -> std::vector<std::array<float, 4>> {
        dispatch.grid = extent;
        return checked(test::metal::run_rgba32f(gpu, std::move(dispatch), std::move(leading)), source);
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
        std::source_location source = std::source_location::current()) const -> std::vector<std::array<float, 4>> {
        const auto uploaded = [&](std::span<const std::array<float, 4>> samples) { return plane(samples, extent.width, source); };
        const auto texture = input.visit(data::outcomes::Overloaded{uploaded, [](id<MTLTexture> resident) static { return resident; }});
        return pass({.entry = "imaging_color_program",
                        .buffers = {{.buffer = steps}, {.index = 1U, .buffer = uniform(std::array<std::uint32_t, 4>{})}},
                        .textures = {{.index = 1U, .texture = texture}},
                        .indirect_resources = std::move(reads),
                        .stitched = test::metal::Stitched_graph{.function_name = "imaging_color_steps", .steps = std::move(functions)}},
            {},
            source);
    }

    template <typename Parameters>
    auto color_program(std::string function,
        const Parameters& parameters,
        std::variant<std::span<const std::array<float, 4>>, id<MTLTexture>> input,
        std::vector<id<MTLAllocation>> reads = {},
        std::source_location source = std::source_location::current()) const -> std::vector<std::array<float, 4>> {
        static_assert(offsetof(Instruction<Parameters>, parameters) == sizeof(parameter_step));
        return color_program(std::vector{std::move(function)}, uniform(Instruction<Parameters>{.parameters = parameters}, source), std::move(input), std::move(reads), source);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto moments(std::ranges::forward_range auto&& samples) -> Moments {
    const auto count = static_cast<double>(std::ranges::distance(samples));
    const auto mean = std::ranges::fold_left(samples, 0.0, std::plus<double>{}) / count;
    const auto square = [mean](double sum, double value) { return sum + (value - mean) * (value - mean); };
    return {.mean = mean, .deviation = std::sqrt(std::ranges::fold_left(samples, 0.0, square) / count)};
}

inline auto texture_table(id<MTLTexture> _Nullable texture) -> shading_texture_table { return texture == nil ? shading_texture_table{} : std::bit_cast<shading_texture_table>(texture.gpuResourceID); }

inline auto texture_volume(id<MTLTexture> _Nullable texture) -> shading_texture_volume {
    return texture == nil ? shading_texture_volume{} : std::bit_cast<shading_texture_volume>(texture.gpuResourceID);
}

auto with_image(NSUInteger width, NSUInteger height, std::invocable<const Image&> auto run, std::source_location source = std::source_location::current()) {
    @autoreleasepool {
        const Image image{.gpu = checked(test::metal::Compute_harness::open(), source), .extent = MTLSizeMake(width, height, 1U)};
        return std::invoke(std::move(run), image);
    }
}

auto transform_row(std::string function, const auto& parameters, std::span<const std::array<float, 4>> input, std::source_location source = std::source_location::current())
    -> std::vector<std::array<float, 4>> {
    return with_image(input.size(), 1U, [&](const Image& image) { return image.color_program(std::move(function), parameters, input, {}, source); }, source);
}

}
