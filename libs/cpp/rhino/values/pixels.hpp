#pragma once

#include <algorithm>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <span>
#include <utility>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/pixels.h"

namespace rhino::values {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COLORS]

inline auto color_of(rasm_rhino_color color) -> ON_Color { return ON_Color{std::rotr(std::byteswap(color.argb ^ 0xFF000000U), 8)}; }

inline auto argb_of(const ON_Color& color) -> std::uint32_t { return std::byteswap(std::rotl(static_cast<unsigned int>(color), 8)) ^ 0xFF000000U; }

// --- [BLOCKS]

inline auto pixels_of(CRhinoDib& dib [[clang::lifetimebound]]) -> std::expected<rasm_rhino_pixels, Rhino_error> {
    return require(dib.IncreaseColorDepth(32) && dib.IsAllocated(), Rhino_error::declined).transform([&dib] {
        const std::size_t stride{dib.ScanWidth()};
        return rasm_rhino_pixels{
            .data = dib.FindDIBBits(),
            .length = stride * static_cast<std::size_t>(dib.Height()),
            .stride = stride,
            .region = {.x = 0, .y = 0, .width = static_cast<std::int32_t>(dib.Width()), .height = static_cast<std::int32_t>(dib.Height())},
            .format = std::to_underlying(CRhinoDisplayEngine::PixelFormat::BGRA8),
            .pixel_size = sizeof(std::uint32_t),
            .bottom_up = true,
            .reserved = {}
        };
    });
}

inline auto rows_of(const rasm_rhino_pixels& pixels) {
    const auto height = static_cast<std::size_t>(std::max(pixels.region.height, 0));
    const std::size_t row{static_cast<std::size_t>(std::max(pixels.region.width, 0)) * pixels.pixel_size};
    return require(pixels.data != nullptr && pixels.pixel_size != 0U && pixels.region.width >= 0 && pixels.region.height >= 0 && pixels.stride >= row, Rhino_error::invalid)
        .and_then([&pixels, height] { return require(height == 0U || pixels.stride <= pixels.length / height, Rhino_error::out_of_range); })
        .and_then([&pixels] { return elements_of(static_cast<std::byte*>(pixels.data), pixels.length); })
        .transform([stride = pixels.stride, bottom_up = pixels.bottom_up, height, row](std::span<std::byte> bytes) {
            return std::views::indices(height)
                   | std::views::transform([bytes, stride, bottom_up, height, row](std::size_t index) { return bytes.subspan((bottom_up ? height - 1U - index : index) * stride, row); });
        });
}

}
