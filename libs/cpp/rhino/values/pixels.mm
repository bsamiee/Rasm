#include <Accelerate/Accelerate.h>

#include <array>
#include <climits>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <expected>
#include <limits>
#include <optional>
#include <utility>
#include <vector>

#include "rhino/values/arguments.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/pixels.h"

namespace rhino::values {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr unsigned int rgba_bytes = 4U;
constexpr unsigned int rgb_bytes = rgba_bytes - 1U;
constexpr int rgba_depth = static_cast<int>(rgba_bytes) * CHAR_BIT;
constexpr int rgb_depth = static_cast<int>(rgb_bytes) * CHAR_BIT;

// --- [MODELS] --------------------------------------------------------------------------

struct Dib_storage {
    vImage_Buffer bytes;
    bool bottom_up;

    auto pixels(rhino_pixel_format format) const -> rhino_pixels {
        return {
            .data = bytes.data,
            .length = bytes.rowBytes * bytes.height,
            .stride = bytes.rowBytes,
            .region = {.x = 0, .y = 0, .width = static_cast<int>(bytes.width), .height = static_cast<int>(bytes.height)},
            .format = format,
            .pixel_size = rgba_bytes,
            .bottom_up = bottom_up,
            .reserved = {}
        };
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto storage_of(const CRhinoDib& dib [[clang::lifetimebound]]) -> std::expected<Dib_storage, Rhino_error> {
    return present(dib.BitmapInfo(), Rhino_error::missing).and_then([&](const BITMAPINFO& info) {
        constexpr unsigned int uncompressed_rgb = 0U;
        const auto& header = info.bmiHeader;
        const auto stride = static_cast<std::size_t>(dib.ScanWidth());
        const auto height = static_cast<std::size_t>(std::abs(std::int64_t{header.biHeight}));
        return require(header.biPlanes == 1 && header.biCompression == uncompressed_rgb, Rhino_error::unsupported)
            .and_then([&] { return require(header.biWidth > 0 && header.biBitCount > 0 && height > 0U && std::in_range<int>(height), Rhino_error::out_of_range); })
            .and_then([&] {
                const auto row = (static_cast<std::size_t>(header.biWidth) * header.biBitCount + CHAR_BIT - 1U) / CHAR_BIT;
                return require(row > 0U && stride >= row, Rhino_error::out_of_range).and_then([&] { return product_of(std::array{stride, height}); });
            })
            .and_then([&](std::size_t length) {
                return require(length <= std::numeric_limits<DWORD>::max() && (header.biSizeImage == 0U || header.biSizeImage >= length), Rhino_error::out_of_range);
            })
            .and_then([&] { return present(dib.FindDIBBits(), Rhino_error::missing); })
            .transform([&](BYTE& first) {
                return Dib_storage{.bytes = {.data = &first, .height = height, .width = static_cast<std::size_t>(header.biWidth), .rowBytes = stride}, .bottom_up = header.biHeight > 0};
            });
    });
}

auto permute(CRhinoDib::ComponentOrders order, rhino_pixel_format format) -> std::optional<std::array<std::uint8_t, rgba_bytes>> {
    using enum CRhinoDib::ComponentOrders;
    const bool bgra = format == rhino_pixel_format_bgra8;
    switch (order) {
    case BGRA:
        return bgra ? std::array<std::uint8_t, rgba_bytes>{0U, 1U, 2U, 3U} : std::array<std::uint8_t, rgba_bytes>{2U, 1U, 0U, 3U};
    case RGBA:
        return bgra ? std::array<std::uint8_t, rgba_bytes>{2U, 1U, 0U, 3U} : std::array<std::uint8_t, rgba_bytes>{0U, 1U, 2U, 3U};
    case ABGR:
        return bgra ? std::array<std::uint8_t, rgba_bytes>{1U, 2U, 3U, 0U} : std::array<std::uint8_t, rgba_bytes>{3U, 2U, 1U, 0U};
    case ARGB:
        return bgra ? std::array<std::uint8_t, rgba_bytes>{3U, 2U, 1U, 0U} : std::array<std::uint8_t, rgba_bytes>{1U, 2U, 3U, 0U};
    case None:
    case L:
    case BGR:
    case RGB:
        return std::nullopt;
    }
    return std::nullopt;
}

auto convert(const vImage_Buffer& from, const vImage_Buffer& to, int depth, CRhinoDib::ComponentOrders order, rhino_pixel_format layout) -> std::expected<void, Rhino_error> {
    using enum CRhinoDib::ComponentOrders;
    const auto expand = [&] {
        constexpr auto opaque = std::numeric_limits<Pixel_8>::max();
        const auto widen = (order == BGR) == (layout == rhino_pixel_format_bgra8) ? &vImageConvert_RGB888toRGBA8888 : &vImageConvert_RGB888toBGRA8888;
        return require(order == BGR || order == RGB, Rhino_error::unsupported).and_then([&] {
            return require(widen(&from, nullptr, opaque, &to, false, kvImageNoFlags) == kvImageNoError, Rhino_error::failed);
        });
    };
    const auto swizzle = [&] {
        return present(permute(order, layout), Rhino_error::unsupported).and_then([&](const std::array<std::uint8_t, rgba_bytes>& channels) {
            return require(vImagePermuteChannels_ARGB8888(&from, &to, channels.data(), kvImageNoFlags) == kvImageNoError, Rhino_error::failed);
        });
    };
    return depth == rgb_depth ? expand() : swizzle();
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto writable_dib_pixels(CRhinoDib& dib [[clang::lifetimebound]]) -> std::expected<rhino_pixels, Rhino_error> {
    return require(dib.ColorDepth() == rgba_depth && dib.ComponentOrder() == CRhinoDib::ComponentOrders::BGRA, Rhino_error::unsupported)
        .and_then([&] { return storage_of(dib); })
        .transform([](const Dib_storage& storage) static { return storage.pixels(rhino_pixel_format_bgra8); });
}

auto dib_pixels_of(CRhinoDib& dib [[clang::lifetimebound]], std::optional<rhino_pixel_format> layout) -> std::expected<Dib_pixels, Rhino_error> {
    const auto read_packed = [&](const Dib_storage& source) {
        using enum CRhinoDib::ComponentOrders;
        const int depth = dib.ColorDepth();
        const auto order = dib.ComponentOrder();
        const auto format = layout.value_or(order == RGBA || order == RGB ? rhino_pixel_format_rgba8 : rhino_pixel_format_bgra8);
        const auto converted = [&] {
            return require(depth == rgba_depth || depth == rgb_depth, Rhino_error::unsupported)
                .and_then([&] { return product_of(std::array{source.bytes.width, std::size_t{rgba_bytes}}); })
                .and_then([&](std::size_t stride) {
                    return product_of(std::array{stride, source.bytes.height}).and_then([&, stride](std::size_t length) {
                        std::vector<std::byte> buffer(length);
                        const Dib_storage target{.bytes = {.data = buffer.data(), .height = source.bytes.height, .width = source.bytes.width, .rowBytes = stride}, .bottom_up = source.bottom_up};
                        return convert(source.bytes, target.bytes, depth, order, format).transform([&] { return Dib_pixels{.pixels = target.pixels(format), .converted = std::move(buffer)}; });
                    });
                });
        };
        const bool native = depth == rgba_depth && (format == rhino_pixel_format_bgra8 ? order == BGRA : order == RGBA);
        return require(format == rhino_pixel_format_rgba8 || format == rhino_pixel_format_bgra8, Rhino_error::unsupported).and_then([&] {
            return native ? std::expected<Dib_pixels, Rhino_error>{Dib_pixels{.pixels = source.pixels(format), .converted = {}}} : converted();
        });
    };
    return storage_of(dib).and_then([&](const Dib_storage& source) {
        return dib.ColorDepth() >= rgb_depth ? read_packed(source)
                                             : require(source.bottom_up, Rhino_error::unsupported)
                                                   .and_then([&] { return require(dib.IncreaseColorDepth(rgba_depth), Rhino_error::declined); })
                                                   .and_then([&] { return storage_of(dib); })
                                                   .and_then(read_packed);
    });
}

}
