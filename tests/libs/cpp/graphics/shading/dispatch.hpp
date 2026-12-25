#pragma once

#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <type_traits>
#include <utility>
#include <vector>

#include "metal/compute_harness.hpp"

extern "C" {
#include "math.metal"
}

namespace shading {

// --- [TYPES] ---------------------------------------------------------------------------

template <test::metal::Readback Output, auto Cases>
class Probe_samples {
public:
    template <auto Case>
        requires(std::ranges::contains(Cases, Case))
    auto values() const& [[clang::lifetimebound]] -> std::span<const Output> {
        return column(static_cast<std::size_t>(std::ranges::find(Cases, Case) - Cases.begin()));
    }

    template <auto Case>
    auto values() const&& = delete;

    auto zip(std::ranges::borrowed_range auto&&... inputs [[clang::lifetimebound]]) const& [[clang::lifetimebound]] {
        return [&]<std::size_t... At>(std::index_sequence<At...>) { return std::views::zip(std::forward<decltype(inputs)>(inputs)..., column(At)...); }(std::make_index_sequence<Cases.size()>{});
    }

    auto zip(std::ranges::borrowed_range auto&&...) const&& = delete;

private:
    friend class Probes;

    explicit Probe_samples(std::vector<Output> values) noexcept
        : values_{std::move(values)} {}

    auto column(std::size_t at) const& [[clang::lifetimebound]] -> std::span<const Output> {
        const auto width = values_.size() / Cases.size();
        return std::span{values_}.subspan(at * width, width);
    }

    std::vector<Output> values_;
};

class Probes {
protected:
    template <test::metal::Readback Output, auto Cases = std::array<std::uint32_t, 0>{}>
    auto probe(std::string_view entry, std::size_t count, const auto&... inputs) const {
        return dispatch<Output, Cases>(entry, count, {}, inputs...);
    }

    template <test::metal::Readback Output, auto Cases = std::array<std::uint32_t, 0>{}>
    auto texture_probe(std::string_view entry, std::size_t count, MTLSize extent, std::span<const std::array<float, 4>> texels, const auto&... inputs) const {
        REQUIRE(texels.size() == extent.width * extent.height);
        const auto texture = test::metal::checked(harness_.texture(extent, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead, std::as_bytes(texels)));
        return dispatch<Output, Cases>(entry, count, std::array{test::metal::Texture_binding{.index = 0, .texture = texture}}, inputs...);
    }

private:
    template <test::metal::Readback Output, auto Cases>
    auto dispatch(std::string_view entry, std::size_t count, std::span<const test::metal::Texture_binding> textures, const auto&... inputs) const {
        @autoreleasepool {
            constexpr auto passes = std::max(Cases.size(), 1UZ);
            const auto bytes = count * sizeof(Output);
            const auto output = test::metal::checked(harness_.buffer(bytes * passes));
            std::ranges::fill(test::metal::buffer_span<std::byte>(output), std::byte{0xFF});
            const std::array buffers{output, test::metal::checked(harness_.upload(inputs))...};
            const auto steps = std::views::indices(passes) | std::views::transform([&](std::size_t pass) {
                const auto bind = [offset = pass * bytes](
                                      NSUInteger index, id<MTLBuffer> buffer) { return test::metal::Buffer_binding{.index = index, .buffer = buffer, .offset = index == 0U ? offset : 0U}; };
                return test::metal::Step{test::metal::Dispatch{
                    .entry = std::string{entry},
                    .grid = MTLSizeMake(count, 1, 1),
                    .buffers = std::views::zip_transform(bind, std::views::indices(buffers.size()), buffers) | std::ranges::to<std::vector>(),
                    .textures = textures | std::ranges::to<std::vector>(),
                    .constants =
                        Cases.empty() ? std::vector<test::metal::Function_constant>{} : std::vector<test::metal::Function_constant>{{.index = 0, .value = static_cast<std::uint32_t>(Cases[pass])}}
                }};
            }) | std::ranges::to<std::vector>();
            return std::conditional_t<(Cases.size() > 1U), Probe_samples<Output, Cases>, std::vector<Output>>{test::metal::checked(
                harness_.run(steps).and_then([&](const auto&) { return harness_.read<Output>(output); }))};
        }
    }

    test::metal::Compute_harness harness_ = test::metal::checked(test::metal::Compute_harness::open());
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto crossed(auto make, const auto&... axes) {
    const std::array sizes{static_cast<std::size_t>(std::ranges::size(axes))...};
    const auto made = [&]<std::size_t... Axis>(std::size_t row, std::index_sequence<Axis...>) {
        const auto place = [&](std::size_t axis) { return row / std::ranges::fold_left(sizes | std::views::drop(axis + 1U), 1UZ, std::multiplies{}) % sizes[axis]; };
        return std::invoke(make, std::ranges::begin(axes)[static_cast<std::ptrdiff_t>(place(Axis))]...);
    };
    return std::views::indices(std::ranges::fold_left(sizes, 1UZ, std::multiplies{}))
           | std::views::transform([&](std::size_t row) { return made(row, std::index_sequence_for<decltype(axes)...>{}); })
           | std::ranges::to<std::vector>();
}

}
