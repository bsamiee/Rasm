#include "rhino/values/pixels.h"

#include <Accelerate/Accelerate.h>

#include <array>
#include <climits>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <expected>
#include <limits>
#include <optional>
#include <ranges>
#include <utility>
#include <vector>

#include "rhino/values/arguments.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/host.hpp"

namespace rhino::values {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr int rgba_depth = sizeof(Pixel_8888) * CHAR_BIT;
constexpr int rgb_depth = rgba_depth - sizeof(Pixel_8) * CHAR_BIT;
constexpr auto swap_red_blue = std::to_array<Pixel_8>({2, 1, 0, 3});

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
            .pixel_size = sizeof(Pixel_8888),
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
            .and_then([&](std::size_t length) { return require(length <= std::numeric_limits<DWORD>::max() && (header.biSizeImage == 0U || header.biSizeImage >= length), Rhino_error::out_of_range); })
            .and_then([&] { return present(dib.FindDIBBits(), Rhino_error::missing); })
            .transform([&](BYTE& first) {
                return Dib_storage{.bytes = {.data = &first, .height = height, .width = static_cast<std::size_t>(header.biWidth), .rowBytes = stride}, .bottom_up = header.biHeight > 0};
            });
    });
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
        const bool blue_first = layout == rhino_pixel_format_bgra8;
        const auto channels = order == BGRA || order == RGBA ? swap_red_blue : (order == ABGR) == blue_first ? std::to_array<Pixel_8>({1, 2, 3, 0}) : std::to_array<Pixel_8>({3, 2, 1, 0});
        return require(order == BGRA || order == RGBA || order == ABGR || order == ARGB, Rhino_error::unsupported).and_then([&] {
            return require(vImagePermuteChannels_ARGB8888(&from, &to, channels.data(), kvImageNoFlags) == kvImageNoError, Rhino_error::failed);
        });
    };
    return depth == rgb_depth ? expand() : swizzle();
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto copy_pixels(const rhino_pixels& from, const rhino_pixels& into) -> std::expected<void, Rhino_error> {
    const bool coverage = into.pixel_size == sizeof(Pixel_8);
    const auto color = [](const rhino_pixels& pixels) static {
        return pixels.pixel_size == sizeof(Pixel_8888) && (pixels.format == rhino_pixel_format_bgra8 || pixels.format == rhino_pixel_format_rgba8);
    };
    const auto copy = [&](const vImage_Buffer& source, const vImage_Buffer& target) {
        const auto result = coverage                     ? vImageExtractChannel_ARGB8888(&source, &target, sizeof(Pixel_8888) - 1, kvImageDoNotTile)
                            : from.format == into.format ? vImageCopyBuffer(&source, &target, sizeof(Pixel_8888), kvImageDoNotTile)
                                                         : vImagePermuteChannels_ARGB8888(&source, &target, swap_red_blue.data(), kvImageDoNotTile);
        return require(result == kvImageNoError, Rhino_error::failed);
    };
    return all(require(from.region.width == into.region.width && from.region.height == into.region.height, Rhino_error::mismatched),
        require(color(from) && (coverage || color(into)), Rhino_error::unsupported))
        .and_then([&] {
            return build_from(
                [&](auto sources, auto targets) {
                    const auto width = static_cast<vImagePixelCount>(from.region.width);
                    const auto height = static_cast<vImagePixelCount>(from.region.height);
                    const auto plane = [width, height](const rhino_pixels& pixels) { return vImage_Buffer{.data = pixels.data, .height = height, .width = width, .rowBytes = pixels.stride}; };
                    const auto line = [width](auto row) { return vImage_Buffer{.data = row.data(), .height = 1U, .width = width, .rowBytes = row.size()}; };
                    return from.bottom_up == into.bottom_up ? copy(plane(from), plane(into)) : each(std::views::zip(sources, targets), [&](const auto& pair) {
                        const auto& [source, target] = pair;
                        return copy(line(source), line(target));
                    });
                },
                rows_of(from),
                rows_of(into));
        });
}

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
                .and_then([&] { return product_of(std::array{source.bytes.width, sizeof(Pixel_8888)}); })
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
