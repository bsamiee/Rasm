#pragma once

#import <Metal/MTLPixelFormat.h>
#import <Metal/MTLTexture.h>
#import <Metal/MTLTypes.h>
#include <catch2/internal/catch_assertion_handler.hpp>
#include <catch2/internal/catch_result_type.hpp>
#include <stdckdint.h>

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
    }
    return std::move(result).value();
}

inline auto rgba32f_pass(const Compute_harness& harness, Dispatch pass, std::vector<Step> leading = {}, std::source_location source = std::source_location::current())
    -> std::vector<std::array<float, 4>> {
    const auto extent = pass.grid;
    const auto output = checked(harness.texture(extent, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderWrite), source);
    constexpr std::array<std::uint32_t, 4> unwritten{0x7FC0'0001U, 0x7FC0'0002U, 0x7FC0'0003U, 0x7FC0'0004U};
    constexpr auto sentinel = std::bit_cast<std::array<float, 4>>(unwritten);
    std::size_t count{};
    if (ckd_mul(&count, extent.width, extent.height) || count > std::vector<std::array<float, 4>>{}.max_size()) {
        checked(std::expected<void, Compute_error>{failure(Compute_failure::texture, "RGBA32Float output extent exceeds host storage")}, source);
    }

    std::vector pixels(count, sentinel);
    const auto region = MTLRegionMake2D(0U, 0U, extent.width, extent.height);
    const auto row_bytes = extent.width * sizeof(sentinel);
    [output replaceRegion:region mipmapLevel:0U withBytes:pixels.data() bytesPerRow:row_bytes];
    pass.textures.push_back(Texture_binding{.index = 0U, .texture = output});

    const auto submit = [&](std::span<const Step> steps) {
        checked(harness.run(steps), source);
        [output getBytes:pixels.data() bytesPerRow:row_bytes fromRegion:region mipmapLevel:0U];
        const auto missing = std::ranges::find(pixels, unwritten, [](const std::array<float, 4>& pixel) static { return std::bit_cast<std::array<std::uint32_t, 4>>(pixel); });
        if (missing != pixels.end()) {
            const auto index = static_cast<std::size_t>(missing - pixels.begin());
            const auto& entry = std::get<Dispatch>(steps.back()).entry;
            auto detail = std::format("{} left RGBA32Float output unwritten at ({}, {})", entry, index % extent.width, index / extent.width);
            checked(std::expected<void, Compute_error>{failure(Compute_failure::readback, std::move(detail))}, source);
        }
    };
    if (leading.empty()) {
        submit(std::array{Step{std::move(pass)}});
    } else {
        leading.emplace_back(std::move(pass));
        submit(leading);
    }
    return pixels;
}

}
