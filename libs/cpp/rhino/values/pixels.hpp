#pragma once

#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <optional>
#include <ranges>
#include <span>
#include <utility>

#include "arguments.hpp"
#include "errors.hpp"
#include "pixels.h"

namespace rhino::values {

// --- [TYPES] ---------------------------------------------------------------------------

static_assert(std::to_underlying(CRhinoDisplayEngine::PixelFormat::RGBA32F) == rhino_pixel_format_rgba32f);
static_assert(std::to_underlying(CRhinoDisplayEngine::PixelFormat::RGBA16F) == rhino_pixel_format_rgba16f);
static_assert(std::to_underlying(CRhinoDisplayEngine::PixelFormat::RGBA8) == rhino_pixel_format_rgba8);
static_assert(std::to_underlying(CRhinoDisplayEngine::PixelFormat::BGRA8) == rhino_pixel_format_bgra8);

struct Pixel_buffer {
    std::span<std::byte> bytes;
    Strided_bounds bounds;
    bool bottom_up;

    auto rows() const {
        return std::views::indices(bounds.rows) | std::views::transform([image = *this](std::size_t index) {
            const auto& [storage, layout, reversed] = image;
            return layout.row_bytes == 0UZ ? storage.first(0UZ) : storage.subspan((reversed ? layout.rows - 1UZ - index : index) * layout.stride, layout.row_bytes);
        });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COLORS]

inline auto color_of(rhino_color color) -> ON_Color { return ON_Color{std::rotr(std::byteswap(color.argb ^ 0xFF000000U), 8)}; }

inline auto argb_of(const ON_Color& color) -> std::uint32_t { return std::byteswap(std::rotl(static_cast<unsigned int>(color), 8)) ^ 0xFF000000U; }

// --- [PIXELS]

auto write_dib_pixels(CRhinoDib& dib, const std::function<std::expected<void, Rhino_error>(const rhino_pixels&)>& write) -> std::expected<void, Rhino_error>;

auto copy_pixels(const rhino_pixels& from, const rhino_pixels& into) -> std::expected<void, Rhino_error>;

auto read_dib_pixels(const CRhinoDib& dib, std::optional<rhino_pixel_format> layout, const std::function<std::expected<void, Rhino_error>(const rhino_pixels&)>& read)
    -> std::expected<void, Rhino_error>;

inline auto pixel_buffer(const rhino_pixels& pixels) noexcept -> std::expected<Pixel_buffer, Rhino_error> {
    return require(pixels.region.width >= 0 && pixels.region.height >= 0, Rhino_error::invalid)
        .and_then([&pixels] { return strided_bounds(static_cast<std::size_t>(pixels.region.height), static_cast<std::size_t>(pixels.region.width), pixels.pixel_size, pixels.stride, pixels.length); })
        .and_then([&pixels](const Strided_bounds& bounds) {
            return writable_bytes_of(pixels.data, bounds.total_bytes).transform([&](std::span<std::byte> bytes) {
                return Pixel_buffer{.bytes = bytes, .bounds = bounds, .bottom_up = pixels.bottom_up};
            });
        });
}

inline auto rows_of(const rhino_pixels& pixels) { return pixel_buffer(pixels).transform(&Pixel_buffer::rows); }

}
