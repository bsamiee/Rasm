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
    if (!result) {
        auto& error = result.error();
        const bool unsupported = error.kind == Compute_failure::feature;
        Catch::AssertionHandler assertion(unsupported ? "SKIP" : "FAIL", {source.file_name(), source.line()}, {}, Catch::ResultDisposition::Normal);
        assertion.handleMessage(unsupported ? Catch::ResultWas::ExplicitSkip : Catch::ResultWas::ExplicitFailure, std::move(error.detail));
        assertion.complete();
        std::unreachable();
    }
    return std::move(result).value();
}

inline auto run_rgba32f(const Compute_harness& harness, Dispatch pass, std::vector<Step> leading = {}) -> std::expected<std::vector<std::array<float, 4>>, Compute_error> {
    const auto extent = pass.grid;
    constexpr NSUInteger output_slot = 0U;
    if (extent.width == 0U || extent.height == 0U || extent.depth != 1U) {
        return failure(Compute_failure::texture, std::format("{} requires a nonempty 2D RGBA32Float output, received {} × {} × {}", pass.entry, extent.width, extent.height, extent.depth));
    }
    if (std::ranges::contains(pass.textures, output_slot, &Texture_binding::index)) {
        return failure(Compute_failure::binding, std::format("{} reserves texture slot {} for its RGBA32Float output", pass.entry, output_slot));
    }
    if (extent.width > std::vector<std::array<float, 4>>{}.max_size() / extent.height) {
        return failure(Compute_failure::texture, std::format("{} RGBA32Float output extent {} × {} exceeds host storage", pass.entry, extent.width, extent.height));
    }
    auto output = harness.texture(extent, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderWrite);
    if (!output) {
        return std::unexpected{std::move(output).error()};
    }

    constexpr std::array<std::uint32_t, 4> unwritten{0x7FC0'0001U, 0x7FC0'0002U, 0x7FC0'0003U, 0x7FC0'0004U};
    constexpr auto sentinel = std::bit_cast<std::array<float, 4>>(unwritten);
    std::vector pixels(extent.width * extent.height, sentinel);
    const auto region = MTLRegionMake2D(0U, 0U, extent.width, extent.height);
    const auto row_bytes = extent.width * sizeof(sentinel);
    [*output replaceRegion:region mipmapLevel:0U withBytes:pixels.data() bytesPerRow:row_bytes];
    pass.textures.push_back(Texture_binding{.index = output_slot, .texture = *output});

    std::array final_pass{Step{std::move(pass)}};
    if (!leading.empty()) {
        leading.emplace_back(std::move(final_pass.front()));
    }
    const auto steps = leading.empty() ? std::span<const Step>{final_pass} : std::span<const Step>{leading};
    return harness.run(steps).and_then([&](const Commit_timing&) -> std::expected<decltype(pixels), Compute_error> {
        [*output getBytes:pixels.data() bytesPerRow:row_bytes fromRegion:region mipmapLevel:0U];
        const auto missing = std::ranges::find(pixels, unwritten, [](const std::array<float, 4>& pixel) static { return std::bit_cast<std::array<std::uint32_t, 4>>(pixel); });
        if (missing != pixels.end()) {
            const auto index = static_cast<std::size_t>(missing - pixels.begin());
            const auto& entry = std::get<Dispatch>(steps.back()).entry;
            return failure(Compute_failure::readback, std::format("{} left RGBA32Float output unwritten at ({}, {})", entry, index % extent.width, index / extent.width));
        }
        return std::move(pixels);
    });
}

inline auto rgba32f_pass(const Compute_harness& harness, Dispatch pass, std::vector<Step> leading = {}, std::source_location source = std::source_location::current())
    -> std::vector<std::array<float, 4>> {
    return checked(run_rgba32f(harness, std::move(pass), std::move(leading)), source);
}

}
