#include "rhino/values/pixels.h"

#include <Accelerate/Accelerate.h>

#include <array>
#include <climits>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <expected>
#include <functional>
#include <limits>
#include <memory_resource>
#include <optional>
#include <ranges>
#include <utility>

#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/host.hpp"

namespace rhino::values {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr int rgba_depth = sizeof(Pixel_8888) * CHAR_BIT;
constexpr int rgb_depth = rgba_depth - std::numeric_limits<Pixel_8>::digits;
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

auto pixel_size(rhino_pixel_format format) noexcept -> std::size_t {
    switch (format) {
    case rhino_pixel_format_rgba32f:
        return sizeof(Pixel_FFFF);
    case rhino_pixel_format_rgba16f:
        return sizeof(Pixel_ARGB_16F);
    case rhino_pixel_format_rgba8:
    case rhino_pixel_format_bgra8:
        return sizeof(Pixel_8888);
    }
    return 0UZ;
}

auto storage_of(const BITMAPINFO& info, std::size_t stride, std::optional<BYTE&> bits) -> std::expected<Dib_storage, Rhino_error> {
    const auto& header = info.bmiHeader;
    const auto height = static_cast<std::size_t>(std::abs(std::int64_t{header.biHeight}));
    const auto depth = header.biBitCount;
    return require(header.biPlanes == 1 && header.biCompression == 0U, Rhino_error::unsupported)
        .and_then([&] { return require(header.biWidth > 0 && height != 0UZ && std::in_range<int>(height) && depth != 0U, Rhino_error::out_of_range); })
        .and_then([&] {
            const auto width = static_cast<std::size_t>(header.biWidth);
            const auto row_bytes = (width * depth + CHAR_BIT - 1U) / CHAR_BIT;
            const auto limit = header.biSizeImage == 0U ? std::numeric_limits<DWORD>::max() : header.biSizeImage;
            return require(row_bytes <= stride && stride <= limit / height, Rhino_error::out_of_range)
                .and_then([&] { return present(bits, Rhino_error::missing); })
                .transform([&](BYTE& first) { return Dib_storage{.bytes = {.data = &first, .height = height, .width = width, .rowBytes = stride}, .bottom_up = header.biHeight > 0}; });
        });
}

auto read_storage(const CRhinoDib& dib) -> std::expected<Dib_storage, Rhino_error> {
    return present(dib.BitmapInfo(), Rhino_error::missing).and_then([&](const BITMAPINFO& info) { return storage_of(info, dib.ScanWidth(), borrowed(dib.FindDIBBits())); });
}

auto dib_layout(CRhinoDib::ComponentOrders order) noexcept -> std::optional<rhino_pixel_format> {
    using enum CRhinoDib::ComponentOrders;
    return order == BGRA ? std::optional{rhino_pixel_format_bgra8} : order == RGBA ? std::optional{rhino_pixel_format_rgba8} : std::nullopt;
}

auto convert(const vImage_Buffer& from, const vImage_Buffer& to, int depth, CRhinoDib::ComponentOrders order, rhino_pixel_format layout) -> std::expected<void, Rhino_error> {
    using enum CRhinoDib::ComponentOrders;
    const bool blue_first = layout == rhino_pixel_format_bgra8;
    const auto expand = (order == BGR) == blue_first ? &vImageConvert_RGB888toRGBA8888 : &vImageConvert_RGB888toBGRA8888;
    const bool alpha_last = order == BGRA || order == RGBA;
    const auto permute = [&] {
        return require(depth == rgba_depth && (alpha_last || order == ABGR || order == ARGB), Rhino_error::unsupported).and_then([&] {
            const bool swap = (order == BGRA || order == ABGR) != blue_first;
            const Pixel_8 first = alpha_last ? 0U : 1U;
            const std::array<Pixel_8, 4> channels{
                static_cast<Pixel_8>(first + (swap ? 2U : 0U)), static_cast<Pixel_8>(first + 1U), static_cast<Pixel_8>(first + (swap ? 0U : 2U)), static_cast<Pixel_8>(alpha_last ? 3U : 0U)
            };
            return require(vImagePermuteChannels_ARGB8888(&from, &to, channels.data(), kvImageNoFlags) == kvImageNoError, Rhino_error::failed);
        });
    };
    return depth == rgb_depth && (order == BGR || order == RGB)
               ? require(expand(&from, nullptr, std::numeric_limits<Pixel_8>::max(), &to, false, kvImageNoFlags) == kvImageNoError, Rhino_error::failed)
               : permute();
}

auto plane_of(const Pixel_buffer& image, std::size_t width) -> vImage_Buffer { return {.data = image.bytes.data(), .height = image.bounds.rows, .width = width, .rowBytes = image.bounds.stride}; }

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto copy_pixels(const rhino_pixels& from, const rhino_pixels& into) -> std::expected<void, Rhino_error> {
    const bool coverage = into.pixel_size == sizeof(Pixel_8) && from.pixel_size == sizeof(Pixel_8888);
    const bool same_format = !coverage && from.format == into.format;
    const bool swizzle = from.pixel_size == sizeof(Pixel_8888) && into.pixel_size == sizeof(Pixel_8888);
    const auto transfer = [&](const Pixel_buffer& source, const Pixel_buffer& target) -> std::expected<void, Rhino_error> {
        const auto width = static_cast<std::size_t>(into.region.width);
        const bool flipped = source.bottom_up != target.bottom_up;
        const auto copy = [&](const vImage_Buffer& input, const vImage_Buffer& output) {
            const auto result = coverage      ? vImageExtractChannel_ARGB8888(&input, &output, sizeof(Pixel_8888) - 1U, kvImageDoNotTile)
                                : same_format ? vImageCopyBuffer(&input, &output, from.pixel_size, kvImageDoNotTile)
                                              : vImagePermuteChannels_ARGB8888(&input, &output, swap_red_blue.data(), kvImageDoNotTile);
            return require(result == kvImageNoError, Rhino_error::failed);
        };
        const auto reflect = [&] {
            const auto input = plane_of(source, source.bounds.row_bytes);
            const auto output = plane_of(target, target.bounds.row_bytes);
            return require(vImageVerticalReflect_Planar8(&input, &output, kvImageDoNotTile) == kvImageNoError, Rhino_error::failed).and_then([&] {
                const auto packed = plane_of(target, width);
                return same_format ? std::expected<void, Rhino_error>{} : copy(packed, packed);
            });
        };
        const auto by_row = [&] {
            const auto line = [width](std::span<std::byte> row) { return vImage_Buffer{.data = row.data(), .height = 1UZ, .width = width, .rowBytes = row.size()}; };
            return each(std::views::zip(source.rows(), target.rows()), [&](const auto& pair) {
                const auto& [input, output] = pair;
                return copy(line(input), line(output));
            });
        };
        return !flipped ? copy(plane_of(source, width), plane_of(target, width)) : coverage ? by_row() : reflect();
    };
    const auto copy = [&](const Pixel_buffer& source, const Pixel_buffer& target) -> std::expected<void, Rhino_error> {
        const bool same_origin = source.bytes.data() == target.bytes.data() && source.bottom_up == target.bottom_up;
        const bool same_stride = source.bounds.stride == target.bounds.stride;
        const bool unchanged = same_origin && same_format && same_stride;
        const bool in_place = same_origin && (coverage ? same_stride : swizzle && !same_format && source.bounds.stride >= target.bounds.stride);
        const auto stage = [&] {
            const auto stride = source.bounds.row_bytes;
            const auto length = stride * source.bounds.rows;
            std::pmr::monotonic_buffer_resource storage;
            const Pixel_buffer snapshot{
                .bytes = std::views::counted(std::pmr::polymorphic_allocator<std::byte>{&storage}.allocate(length), static_cast<std::ptrdiff_t>(length)),
                .bounds = {.rows = source.bounds.rows, .row_bytes = stride, .stride = stride, .total_bytes = length},
                .bottom_up = source.bottom_up
            };
            const auto input = plane_of(source, stride);
            const auto output = plane_of(snapshot, stride);
            return require(vImageCopyBuffer(&input, &output, sizeof(std::byte), kvImageDoNotTile) == kvImageNoError, Rhino_error::failed).and_then([&] { return transfer(snapshot, target); });
        };
        return source.bytes.empty() || unchanged                 ? std::expected<void, Rhino_error>{}
               : in_place || disjoint(source.bytes, target.bytes) ? transfer(source, target)
                                                                  : stage();
    };
    return all(require(from.region.width == into.region.width && from.region.height == into.region.height, Rhino_error::mismatched),
        require(
            from.pixel_size != 0U && from.pixel_size == pixel_size(from.format) && (coverage || (into.pixel_size == pixel_size(into.format) && (same_format || swizzle))), Rhino_error::unsupported))
        .and_then([&] { return build_from(copy, pixel_buffer(from), pixel_buffer(into)); });
}

auto write_dib_pixels(CRhinoDib& dib, const std::function<std::expected<void, Rhino_error>(const rhino_pixels&)>& write) -> std::expected<void, Rhino_error> {
    return require(static_cast<bool>(write), Rhino_error::invalid)
        .and_then([&] { return present(dib.IsAllocated() ? dib.BitmapInfo() : nullptr, Rhino_error::missing); })
        .and_then([&](const BITMAPINFO& info) {
            return present(info.bmiHeader.biBitCount == rgba_depth && info.bmiHeader.biHeight > 0 ? dib_layout(dib.ComponentOrder()) : std::nullopt, Rhino_error::unsupported);
        })
        .and_then([&](rhino_pixel_format native) {
            std::optional<std::expected<void, Rhino_error>> result;
            const auto stride = dib.ScanWidth();
            auto deliver = [&](CRhinoDib::Pixel& pixel) {
                if (!result) {
                    result.emplace(unpooled_catch(outcome_of, [&] {
                        return storage_of(pixel.bmi, stride, borrowed(pixel.dib_bits)).and_then([&](const Dib_storage& storage) { return write(storage.pixels(native)); });
                    }));
                }
                return false;
            };
            static_cast<void>(dib.ProcessPixels([](CRhinoDib::Pixel& pixel, void* _Nonnull context) static {
                return std::invoke(*static_cast<const decltype(deliver)* _Nonnull>(context), pixel);
            }, &deliver));
            return result.value_or(std::unexpected{Rhino_error::missing});
        });
}

auto read_dib_pixels(const CRhinoDib& dib, std::optional<rhino_pixel_format> layout, const std::function<std::expected<void, Rhino_error>(const rhino_pixels&)>& read)
    -> std::expected<void, Rhino_error> {
    const auto read_packed = [&](const CRhinoDib& image, const Dib_storage& source) -> std::expected<void, Rhino_error> {
        const auto depth = image.ColorDepth();
        const auto order = image.ComponentOrder();
        const auto native = depth == rgba_depth ? dib_layout(order) : std::nullopt;
        const auto format = layout.value_or(native.value_or(order == CRhinoDib::ComponentOrders::RGB ? rhino_pixel_format_rgba8 : rhino_pixel_format_bgra8));
        const auto converted = [&] {
            const auto stride = source.bytes.width * sizeof(Pixel_8888);
            return product_of(std::array{stride, source.bytes.height}).and_then([&](std::size_t length) {
                std::pmr::monotonic_buffer_resource buffer;
                const Dib_storage target{.bytes = {.data = buffer.allocate(length), .height = source.bytes.height, .width = source.bytes.width, .rowBytes = stride}, .bottom_up = source.bottom_up};
                return convert(source.bytes, target.bytes, depth, order, format).and_then([&] { return read(target.pixels(format)); });
            });
        };
        return native == format ? read(source.pixels(format)) : converted();
    };
    return all(require(static_cast<bool>(read), Rhino_error::invalid), require(!layout || pixel_size(*layout) == sizeof(Pixel_8888), Rhino_error::unsupported))
        .and_then([&] { return read_storage(dib); })
        .and_then([&](const Dib_storage& source) {
            const auto promote = [&] {
                return require(source.bottom_up, Rhino_error::unsupported).and_then([&] {
                    CRhinoDib promoted{dib};
                    return require(promoted.IncreaseColorDepth(rgba_depth), Rhino_error::declined).and_then([&] { return read_storage(promoted); }).and_then([&](const Dib_storage& packed) {
                        return read_packed(promoted, packed);
                    });
                });
            };
            return dib.ColorDepth() >= rgb_depth ? read_packed(dib, source) : promote();
        });
}

}
