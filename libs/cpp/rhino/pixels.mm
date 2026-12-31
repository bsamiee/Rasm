#include "pixels.hxx"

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
#include <span>
#include <utility>

#include <Accelerate/Accelerate.h>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"

#include "arguments.hxx"
#include "boundary.hxx"
#include "errors.hxx"
#include "pixels.h"

using data::outcomes::all;
using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::present;
using data::outcomes::require;

namespace rhino::values {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr int rgba_depth = sizeof(Pixel_8888) * CHAR_BIT;
constexpr int rgb_depth = rgba_depth - CHAR_BIT;
constexpr auto swap_red_blue = std::to_array<Pixel_8>({2, 1, 0, 3});

// --- [TYPES] ---------------------------------------------------------------------------

struct Dib_storage {
    vImage_Buffer bytes;
    int depth;
    bool bottom_up;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto dib_pixels(const vImage_Buffer& bytes, bool bottom_up, rhino_pixel_format format) noexcept -> rhino_pixels {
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

auto storage_of(const BITMAPINFO& info, std::size_t stride, std::optional<BYTE&> bits) -> std::expected<Dib_storage, Rhino_error> {
    const auto& header = info.bmiHeader;
    const auto height = static_cast<std::size_t>(std::abs(std::int64_t{header.biHeight}));
    const auto depth = header.biBitCount;
    const auto width = header.biWidth > 0 ? static_cast<std::size_t>(header.biWidth) : 0UZ;
    const auto row_bytes = (width * depth + CHAR_BIT - 1U) / CHAR_BIT;
    const auto limit = header.biSizeImage == 0U ? std::numeric_limits<DWORD>::max() : header.biSizeImage;
    return all(require(header.biPlanes == 1 && header.biCompression == 0U, Rhino_error::unsupported),
        require(header.biWidth > 0 && height != 0UZ && std::in_range<int>(height) && depth != 0U && row_bytes <= stride && stride <= limit / height, Rhino_error::out_of_range))
        .and_then([&] { return present(bits, Rhino_error::missing); })
        .transform([&](BYTE& first) { return Dib_storage{.bytes = {.data = &first, .height = height, .width = width, .rowBytes = stride}, .depth = depth, .bottom_up = header.biHeight > 0}; });
}

auto dib_layout(CRhinoDib::ComponentOrders order) noexcept -> std::optional<rhino_pixel_format> {
    using enum CRhinoDib::ComponentOrders;
    return order == BGRA ? std::optional{rhino_pixel_format_bgra8} : order == RGBA ? std::optional{rhino_pixel_format_rgba8} : std::nullopt;
}

auto matches(rhino_pixel_format format, std::size_t bytes) noexcept -> bool {
    const auto layout = layout_of(format);
    return layout && layout->bytes == bytes;
}

auto transfer(const auto& operation, const vImage_Buffer& input, const vImage_Buffer& output) -> std::expected<void, Rhino_error> {
    return require(operation(&input, &output) == kvImageNoError, Rhino_error::failed);
}

}

auto copy_pixels(const rhino_pixels& from, const rhino_pixels& into) -> std::expected<void, Rhino_error> {
    const bool coverage = into.pixel_size == sizeof(Pixel_8);
    const bool swizzle = !coverage && from.format != into.format;
    const auto copy = [&](const Pixel_buffer& source, const Pixel_buffer& target) {
        const auto width = static_cast<std::size_t>(into.region.width);
        const bool reversed = source.bottom_up != target.bottom_up && source.height > 1UZ;
        const bool in_place = !reversed && source.bytes.data() == target.bytes.data() && (source.stride == target.stride || (swizzle && source.stride > target.stride));
        const vImage_Flags flags = in_place || reversed ? kvImageDoNotTile : kvImageNoFlags;
        const auto copy_buffer = std::bind_back(vImageCopyBuffer, into.pixel_size, kvImageNoFlags);
        const auto convert = [&](const vImage_Buffer& input, const vImage_Buffer& output) {
            return coverage  ? transfer(std::bind_back(vImageExtractChannel_ARGB8888, sizeof(Pixel_8888) - 1UZ, flags), input, output)
                   : swizzle ? transfer(std::bind_back(vImagePermuteChannels_ARGB8888, swap_red_blue.data(), flags), input, output)
                             : transfer(copy_buffer, input, output);
        };
        const auto plane = [](const Pixel_buffer& image, std::size_t columns) static -> vImage_Buffer {
            return {.data = image.bytes.data(), .height = image.height, .width = columns, .rowBytes = image.stride};
        };
        const auto place = [&](const Pixel_buffer& destination) {
            const auto flipped = [&] {
                const auto line = [width](std::span<std::byte> row) { return vImage_Buffer{.data = row.data(), .height = 1UZ, .width = width, .rowBytes = row.size()}; };
                return data::outcomes::each(std::views::zip(source.rows(), destination.rows()), [&](const auto& pair) {
                    const auto& [input, output] = pair;
                    return convert(line(input), line(output));
                });
            };
            return !reversed             ? convert(plane(source, width), plane(destination, width))
                   : coverage || swizzle ? flipped()
                                         : transfer(std::bind_back(vImageVerticalReflect_Planar8, kvImageNoFlags), plane(source, source.row_bytes), plane(destination, destination.row_bytes));
        };
        const auto stage = [&] {
            const auto size = target.row_bytes * target.height;
            std::pmr::monotonic_buffer_resource storage;
            auto snapshot = target;
            snapshot.bytes = borrowed(static_cast<std::byte*>(storage.allocate(size)), size);
            snapshot.stride = target.row_bytes;
            return place(snapshot).and_then([&] { return transfer(copy_buffer, plane(snapshot, width), plane(target, width)); });
        };
        return source.bytes.empty() || (in_place && !coverage && !swizzle) ? all<Rhino_error>() : in_place || disjoint(source.bytes, target.bytes) ? place(target) : stage();
    };
    return all(require(from.region.width == into.region.width && from.region.height == into.region.height, Rhino_error::mismatched),
        require(matches(from.format, from.pixel_size) && (coverage ? from.pixel_size == sizeof(Pixel_8888) : into.pixel_size == from.pixel_size && matches(into.format, into.pixel_size)),
            Rhino_error::unsupported))
        .and_then([&] { return build_from(copy, pixel_buffer(from), pixel_buffer(into)); });
}

auto read_dib_pixels(const CRhinoDib& dib, const std::function<std::expected<void, Rhino_error>(const rhino_pixels&)>& read, std::optional<ON_2iSize> size, std::optional<rhino_pixel_format> layout)
    -> std::expected<void, Rhino_error> {
    const auto deliver = [&](const rhino_pixels& block) {
        return require(!size || (block.region.width == size->cx && block.region.height == size->cy), Rhino_error::mismatched).and_then([&] { return read(block); });
    };
    const auto read_storage = [](const CRhinoDib& image) static {
        return present(image.BitmapInfo(), Rhino_error::missing).and_then([&image](const BITMAPINFO& info) { return storage_of(info, image.ScanWidth(), borrowed(image.FindDIBBits())); });
    };
    const auto read_packed = [&](const CRhinoDib& image, const Dib_storage& source) {
        using enum CRhinoDib::ComponentOrders;
        const auto order = image.ComponentOrder();
        const auto native = source.depth == rgba_depth ? dib_layout(order) : std::nullopt;
        const auto format = layout.value_or(native.value_or(order == RGB ? rhino_pixel_format_rgba8 : rhino_pixel_format_bgra8));
        const bool blue_first = format == rhino_pixel_format_bgra8;
        const auto converted = [&](const auto& operation) {
            const auto stride = source.bytes.width * sizeof(Pixel_8888);
            std::pmr::monotonic_buffer_resource buffer;
            const vImage_Buffer target{.data = buffer.allocate(stride * source.bytes.height), .height = source.bytes.height, .width = source.bytes.width, .rowBytes = stride};
            return transfer(operation, source.bytes, target).and_then([&] { return deliver(dib_pixels(target, source.bottom_up, format)); });
        };
        const auto expand = [&] {
            const auto operation = (order == BGR) == blue_first ? &vImageConvert_RGB888toRGBA8888 : &vImageConvert_RGB888toBGRA8888;
            return converted(
                [operation](const vImage_Buffer* input, const vImage_Buffer* output) { return operation(input, nullptr, std::numeric_limits<Pixel_8>::max(), output, false, kvImageNoFlags); });
        };
        const auto permute = [&] {
            return require(source.depth == rgba_depth && (native || order == ABGR || order == ARGB), Rhino_error::unsupported).and_then([&] {
                const auto channels = native ? swap_red_blue : (order == ABGR) == blue_first ? std::to_array<Pixel_8>({1, 2, 3, 0}) : std::to_array<Pixel_8>({3, 2, 1, 0});
                return converted(std::bind_back(vImagePermuteChannels_ARGB8888, channels.data(), kvImageNoFlags));
            });
        };
        return native == format ? deliver(dib_pixels(source.bytes, source.bottom_up, format)) : source.depth == rgb_depth && (order == BGR || order == RGB) ? expand() : permute();
    };
    return require(!layout || matches(*layout, sizeof(Pixel_8888)), Rhino_error::unsupported).and_then([&] { return read_storage(dib); }).and_then([&](const Dib_storage& source) {
        const auto promote = [&] {
            return require(source.bottom_up, Rhino_error::unsupported).and_then([&] {
                CRhinoDib promoted{dib};
                return require(promoted.IncreaseColorDepth(rgba_depth), Rhino_error::declined).and_then([&] { return read_storage(promoted); }).and_then([&](const Dib_storage& packed) {
                    return read_packed(promoted, packed);
                });
            });
        };
        return source.depth >= rgb_depth ? read_packed(dib, source) : promote();
    });
}

auto write_dib_pixels(CRhinoDib& dib, const std::function<std::expected<void, Rhino_error>(const rhino_pixels&)>& write) -> std::expected<void, Rhino_error> {
    return present(dib.IsAllocated() ? dib.BitmapInfo() : nullptr, Rhino_error::missing)
        .and_then([&](const BITMAPINFO& info) {
            return present(info.bmiHeader.biBitCount == rgba_depth && info.bmiHeader.biHeight > 0 ? dib_layout(dib.ComponentOrder()) : std::nullopt, Rhino_error::unsupported);
        })
        .and_then([&](rhino_pixel_format native) {
            std::expected<void, Rhino_error> result{std::unexpect, Rhino_error::missing};
            const auto stride = dib.ScanWidth();
            auto deliver = [&](CRhinoDib::Pixel& pixel) {
                result = unpooled_catch(outcome_of, [&] {
                    return storage_of(pixel.bmi, stride, borrowed(pixel.dib_bits)).and_then([&](const Dib_storage& storage) { return write(dib_pixels(storage.bytes, storage.bottom_up, native)); });
                });
                return false;
            };
            static_cast<void>(
                dib.ProcessPixels([](CRhinoDib::Pixel& pixel, void* _Nonnull context) static { return std::invoke(*static_cast<const decltype(deliver)* _Nonnull>(context), pixel); }, &deliver));
            return result;
        });
}

}
