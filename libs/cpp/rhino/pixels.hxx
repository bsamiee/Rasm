#pragma once

#include <Metal/MTLPixelFormat.h>
#include <simd/vector_types.h>

#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <optional>
#include <ranges>
#include <span>

#include "arguments.hxx"
#include "data/outcomes/requirements.hxx"
#include "errors.hxx"
#include "pixels.h"

namespace rhino::values {

// --- [TYPES] ---------------------------------------------------------------------------

struct Pixel_layout {
    MTLPixelFormat metal;
    CRhinoDisplayEngine::PixelFormat engine;
    std::uint32_t bytes;
};

struct Strided_bounds {
    std::size_t rows;
    std::size_t row_bytes;
    std::size_t stride;
};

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

inline auto fits(const rhino_region& region, ON_2iSize extent) -> bool {
    const auto [left, top, width, height] = region;
    return left >= 0 && top >= 0 && width > 0 && height > 0 && std::int64_t{left} + width <= extent.cx && std::int64_t{top} + height <= extent.cy;
}

constexpr auto layout_of(rhino_pixel_format format) noexcept -> std::expected<Pixel_layout, Rhino_error> {
    using enum CRhinoDisplayEngine::PixelFormat;
    switch (format) {
    case rhino_pixel_format_rgba32f:
        return Pixel_layout{.metal = MTLPixelFormatRGBA32Float, .engine = RGBA32F, .bytes = sizeof(simd_float4)};
    case rhino_pixel_format_rgba16f:
        return Pixel_layout{.metal = MTLPixelFormatRGBA16Float, .engine = RGBA16F, .bytes = sizeof(simd_half4)};
    case rhino_pixel_format_rgba8:
        return Pixel_layout{.metal = MTLPixelFormatRGBA8Unorm, .engine = RGBA8, .bytes = sizeof(simd_uchar4)};
    case rhino_pixel_format_bgra8:
        return Pixel_layout{.metal = MTLPixelFormatBGRA8Unorm, .engine = BGRA8, .bytes = sizeof(simd_uchar4)};
    }
    return std::unexpected{Rhino_error::invalid};
}

auto write_dib_pixels(CRhinoDib& dib, const std::function<std::expected<void, Rhino_error>(const rhino_pixels&)>& write) -> std::expected<void, Rhino_error>;

auto copy_pixels(const rhino_pixels& from, const rhino_pixels& into) -> std::expected<void, Rhino_error>;

auto read_dib_pixels(const CRhinoDib& dib, std::optional<rhino_pixel_format> layout, const std::function<std::expected<void, Rhino_error>(const rhino_pixels&)>& read)
    -> std::expected<void, Rhino_error>;

inline auto pixel_buffer(const rhino_pixels& pixels) noexcept -> std::expected<Pixel_buffer, Rhino_error> {
    return data::outcomes::require(pixels.region.width >= 0 && pixels.region.height >= 0 && pixels.pixel_size != 0U, Rhino_error::invalid).and_then([&pixels] {
        const auto rows = static_cast<std::size_t>(pixels.region.height);
        const auto row_bytes = static_cast<std::size_t>(pixels.region.width) * pixels.pixel_size;
        const auto stride = pixels.stride == 0UZ ? row_bytes : pixels.stride;
        const bool empty = rows == 0UZ || row_bytes == 0UZ;
        return data::outcomes::all(data::outcomes::require(row_bytes <= stride, Rhino_error::invalid),
            data::outcomes::require(empty || (row_bytes <= pixels.length && rows - 1UZ <= (pixels.length - row_bytes) / stride), Rhino_error::out_of_range))
            .and_then([&] { return elements_of(static_cast<std::byte*>(pixels.data), empty ? 0UZ : (rows - 1UZ) * stride + row_bytes); })
            .transform([&](std::span<std::byte> bytes) { return Pixel_buffer{.bytes = bytes, .bounds = {.rows = rows, .row_bytes = row_bytes, .stride = stride}, .bottom_up = pixels.bottom_up}; });
    });
}

inline auto rows_of(const rhino_pixels& pixels) { return pixel_buffer(pixels).transform(&Pixel_buffer::rows); }

}
