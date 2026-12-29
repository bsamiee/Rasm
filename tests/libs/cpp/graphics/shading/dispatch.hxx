#pragma once

#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <numeric>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <tuple>
#include <type_traits>
#include <utility>
#include <vector>

#include "metal/buffer.hxx"
#include "metal/compute.hxx"
#include "metal/compute_harness.hxx"

namespace graphics::shading {

// --- [TYPES] ---------------------------------------------------------------------------

template <test::metal::Readback Output, auto Cases>
struct Probe_samples {
    std::vector<Output> samples;

    template <auto Case>
        requires(std::ranges::contains(Cases, Case))
    auto values() const& [[clang::lifetimebound]] -> std::span<const Output> {
        constexpr auto index = static_cast<std::size_t>(std::ranges::find(Cases, Case) - Cases.begin());
        return pass(index);
    }

    template <auto Case>
    auto values() const&& = delete;

    auto zip(auto& inputs [[clang::lifetimebound]]) const& [[clang::lifetimebound]] {
        std::array<std::span<const Output>, Cases.size()> rows{};
        std::ranges::transform(std::views::indices(rows.size()), rows.begin(), [&](std::size_t index) { return pass(index); });
        return std::apply([&](const auto&... row) { return std::views::zip(inputs, row...); }, rows);
    }

    auto zip(auto&) const&& = delete;

private:
    auto pass(std::size_t index) const [[clang::lifetimebound]] -> std::span<const Output> {
        const auto width = samples.size() / Cases.size();
        return std::span{samples}.subspan(index * width, width);
    }
};

class Probes {
protected:
    template <test::metal::Readback Output, auto Cases = std::array<std::uint32_t, 0>{}>
    auto probe(std::string_view entry, const std::ranges::contiguous_range auto& samples, const auto&... inputs) const {
        return probe<Output, Cases>(entry, MTLSizeMake(std::ranges::size(samples), 1, 1), samples, inputs...);
    }

    template <test::metal::Readback Output, auto Cases = std::array<std::uint32_t, 0>{}>
    auto probe(std::string_view entry, MTLSize grid, const auto&... inputs) const {
        return dispatch<Output, Cases>(entry, grid, {}, inputs...);
    }

    template <test::metal::Readback Output, auto Cases = std::array<std::uint32_t, 0>{}>
    auto texture_probe(std::string_view entry, MTLSize grid, MTLSize extent, std::span<const std::array<float, 4>> texels, const auto&... inputs) const {
        REQUIRE(texels.size() == extent.width * extent.height);
        const auto texture = test::metal::checked(harness_.texture(extent, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead, std::as_bytes(texels)));
        return dispatch<Output, Cases>(entry, grid, std::array{test::metal::Texture_binding{.index = 0, .texture = texture}}, inputs...);
    }

private:
    template <test::metal::Readback Output, auto Cases>
    auto dispatch(std::string_view entry, MTLSize grid, std::span<const test::metal::Texture_binding> textures, const auto&... inputs) const {
        @autoreleasepool {
            constexpr auto passes = std::max(Cases.size(), 1UZ);
            const auto bytes = grid.width * grid.height * grid.depth * sizeof(Output);
            const auto output = test::metal::checked(harness_.buffer(bytes * passes));
            std::ranges::fill(test::metal::buffer_span<std::byte>(output), std::byte{0xFF});
            const std::array buffers{output, test::metal::checked(harness_.upload(inputs))...};
            const auto bind = [](NSUInteger index, id<MTLBuffer> buffer) static { return test::metal::Buffer_binding{.index = index, .buffer = buffer}; };
            const auto steps = std::views::indices(passes) | std::views::transform([&](std::size_t pass) {
                auto bindings = std::views::zip_transform(bind, std::views::indices(buffers.size()), buffers) | std::ranges::to<std::vector>();
                bindings.front().offset = pass * bytes;
                return test::metal::Step{test::metal::Dispatch{
                    .entry = std::string{entry},
                    .grid = grid,
                    .buffers = std::move(bindings),
                    .textures = textures | std::ranges::to<std::vector>(),
                    .constants =
                        Cases.empty() ? std::vector<test::metal::Function_constant>{} : std::vector<test::metal::Function_constant>{{.index = 0, .value = static_cast<std::uint32_t>(Cases[pass])}}
                }};
            }) | std::ranges::to<std::vector>();
            return std::conditional_t<(Cases.size() > 1U), Probe_samples<Output, Cases>, std::vector<Output>>{test::metal::checked(
                harness_.run(steps).and_then([&] { return harness_.read<Output>(output); }))};
        }
    }

    test::metal::Compute_harness harness_ = test::metal::checked(test::metal::Compute_harness::open());
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto crossed(auto make, const auto&... axes) {
    const std::array sizes{static_cast<std::size_t>(std::ranges::size(axes))...};
    auto strides = sizes;
    std::exclusive_scan(sizes.rbegin(), sizes.rend(), strides.rbegin(), 1UZ, std::multiplies{});
    const auto [... stride] = strides;
    return std::views::indices(std::ranges::fold_left(sizes, 1UZ, std::multiplies{}))
           | std::views::transform([&](std::size_t row) { return std::invoke(make, axes[row / stride % std::ranges::size(axes)]...); })
           | std::ranges::to<std::vector>();
}

auto pairs(const auto& rows, const auto& columns) {
    return std::pair{crossed([](const auto& row, const auto&) static { return row; }, rows, columns), crossed([](const auto&, const auto& column) static { return column; }, rows, columns)};
}

}
