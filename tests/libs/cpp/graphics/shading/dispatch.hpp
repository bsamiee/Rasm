#pragma once

#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "metal/compute_harness.hpp"

extern "C" {
#include "math.metal"
}

namespace shading {

using test::metal::Buffer_binding;
using test::metal::checked;
using test::metal::Compute_harness;
using test::metal::Dispatch;
using test::metal::Function_constant;
using test::metal::Step;
using test::metal::Texture_binding;

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Output, auto Cases>
auto run_probe(const Compute_harness& harness, std::string_view entry, std::size_t count, std::span<const Texture_binding> textures, const auto&... inputs) -> std::vector<Output> {
    constexpr std::size_t passes = std::max(Cases.size(), 1UZ);
    const auto output = checked(harness.upload(std::vector<std::byte>(count * passes * sizeof(Output), std::byte{0xFF})));
    const std::array buffers{output, checked(harness.upload(inputs))...};
    const auto pass_of = [&](std::size_t pass) {
        return Step{Dispatch{
            .entry = std::string{entry},
            .grid = MTLSizeMake(count, 1, 1),
            .buffers = std::views::zip_transform(
                           [&](NSUInteger index, id<MTLBuffer> buffer) { return Buffer_binding{.index = index, .buffer = buffer, .offset = index == 0U ? pass * count * sizeof(Output) : 0U}; },
                           std::views::indices(buffers.size()),
                           buffers)
                       | std::ranges::to<std::vector>(),
            .textures = textures | std::ranges::to<std::vector>(),
            .constants = Cases | std::views::drop(pass) | std::views::take(1) | std::views::transform([](auto held) static {
                return Function_constant{.index = 0, .value = static_cast<std::uint32_t>(held)};
            }) | std::ranges::to<std::vector>()
        }};
    };
    const auto steps = std::views::indices(passes) | std::views::transform(pass_of) | std::ranges::to<std::vector>();
    auto laid = checked(harness.run(steps).and_then([&](const auto&) { return harness.read<Output>(output); }));
    const auto transpose = [&] {
        return std::views::indices(laid.size()) | std::views::transform([&](std::size_t at) { return laid[((at % passes) * count) + (at / passes)]; }) | std::ranges::to<std::vector>();
    };
    return passes == 1UZ ? std::move(laid) : transpose();
}

template <typename Output, auto Cases = std::array<std::uint32_t, 0>{}>
auto probe(std::string_view entry, std::size_t count, const auto&... inputs) -> std::vector<Output> {
    @autoreleasepool {
        return run_probe<Output, Cases>(checked(Compute_harness::open(TEST_METALLIB)), entry, count, {}, inputs...);
    }
}

template <typename Output, auto Cases = std::array<std::uint32_t, 0>{}>
auto texture_probe(std::string_view entry, std::size_t count, MTLSize extent, std::span<const std::array<float, 4>> texels, const auto&... inputs) -> std::vector<Output> {
    REQUIRE(texels.size() == extent.width * extent.height);
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open(TEST_METALLIB));
        const std::array textures{Texture_binding{.index = 0, .texture = checked(harness.texture(extent, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead, std::as_bytes(texels)))}};
        return run_probe<Output, Cases>(harness, entry, count, textures, inputs...);
    }
}

}
