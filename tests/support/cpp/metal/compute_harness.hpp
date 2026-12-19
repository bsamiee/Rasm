#pragma once

#import <Metal/MTLPixelFormat.h>
#import <Metal/MTLTexture.h>
#import <Metal/MTLTypes.h>
#include <catch2/internal/catch_assertion_handler.hpp>
#include <catch2/internal/catch_result_type.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <source_location>
#include <span>
#include <utility>
#include <variant>
#include <vector>

#include "metal/compute.hpp"

namespace test::metal {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Value>
auto checked(std::expected<Value, Compute_error> result, std::source_location source = std::source_location::current()) -> Value {
    return *std::move(result).or_else([source](Compute_error&& error) -> std::expected<Value, Compute_error> {
        auto [kind, detail] = std::move(error);
        const bool unsupported = kind == Compute_failure::feature;
        Catch::AssertionHandler assertion(unsupported ? "SKIP" : "FAIL", {source.file_name(), source.line()}, {}, Catch::ResultDisposition::Normal);
        assertion.handleMessage(unsupported ? Catch::ResultWas::ExplicitSkip : Catch::ResultWas::ExplicitFailure, std::move(detail));
        assertion.complete();
        __builtin_verbose_trap("Metal test failure", "Catch2 returned from a fatal failure or skip");
    });
}

inline auto run_rgba32f(const Compute_harness& harness, Dispatch pass, std::vector<Step> leading = {}) -> std::expected<std::vector<std::array<float, 4>>, Compute_error> {
    const auto extent = pass.grid;
    constexpr NSUInteger output_slot = 0U;
    const auto make_output = [&] -> std::expected<id<MTLTexture>, Compute_error> {
        const bool image = extent.width != 0U && extent.height != 0U && extent.depth == 1U;
        return !image ? failure(Compute_failure::texture, std::format("{} requires a nonempty 2D RGBA32Float output, received {} × {} × {}", pass.entry, extent.width, extent.height, extent.depth))
               : std::ranges::contains(pass.textures, output_slot, &Texture_binding::index)
                   ? failure(Compute_failure::binding, std::format("{} reserves texture slot {} for its RGBA32Float output", pass.entry, output_slot))
               : extent.width > std::vector<std::array<float, 4>>{}.max_size() / extent.height
                   ? failure(Compute_failure::texture, std::format("{} RGBA32Float output extent {} × {} exceeds host storage", pass.entry, extent.width, extent.height))
                   : harness.texture(extent, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderWrite);
    };

    return make_output().and_then([&](id<MTLTexture> output) {
        constexpr std::array<std::uint32_t, 4> unwritten{0x7FC0'0001U, 0x7FC0'0002U, 0x7FC0'0003U, 0x7FC0'0004U};
        constexpr auto sentinel = std::bit_cast<std::array<float, 4>>(unwritten);
        [output replaceRegion:MTLRegionMake2D(0U, 0U, extent.width, extent.height)
                  mipmapLevel:0U
                    withBytes:std::vector(extent.width * extent.height, sentinel).data()
                  bytesPerRow:extent.width * sizeof(sentinel)];
        pass.textures.push_back(Texture_binding{.index = output_slot, .texture = output});
        const auto submit = [&, entry = pass.entry](std::span<const Step> steps) {
            return harness.run(steps)
                .and_then([&](const Commit_timing&) { return harness.read_texture<std::array<float, 4>>(output); })
                .and_then([&](std::vector<std::array<float, 4>> pixels) -> std::expected<std::vector<std::array<float, 4>>, Compute_error> {
                    const auto missing = std::ranges::find(pixels, unwritten, [](const std::array<float, 4>& pixel) static { return std::bit_cast<std::array<std::uint32_t, 4>>(pixel); });
                    const auto index = static_cast<std::size_t>(missing - pixels.begin());
                    return missing == pixels.end()
                               ? std::expected<std::vector<std::array<float, 4>>, Compute_error>{std::move(pixels)}
                               : failure(Compute_failure::readback, std::format("{} left RGBA32Float output unwritten at ({}, {})", entry, index % extent.width, index / extent.width));
                });
        };
        const auto batch = [&] {
            leading.emplace_back(std::move(pass));
            return submit(leading);
        };
        return leading.empty() ? submit(std::array{Step{std::move(pass)}}) : batch();
    });
}

inline auto rgba32f_pass(const Compute_harness& harness, Dispatch pass, std::vector<Step> leading = {}, std::source_location source = std::source_location::current())
    -> std::vector<std::array<float, 4>> {
    return checked(run_rgba32f(harness, std::move(pass), std::move(leading)), source);
}

}
