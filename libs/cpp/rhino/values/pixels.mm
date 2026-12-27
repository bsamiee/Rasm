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
#include <span>
#include <utility>

#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/host.hpp"

namespace rhino::values {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr int rgba_depth = sizeof(Pixel_8888) * CHAR_BIT;
constexpr int rgb_depth = rgba_depth - std::numeric_limits<Pixel_8>::digits;
constexpr auto swap_red_blue = std::to_array<Pixel_8>({2, 1, 0, 3});

// --- [TYPES] ---------------------------------------------------------------------------

struct Dib_storage {
    vImage_Buffer bytes;
    int depth;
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
            return require(row_bytes <= stride && stride <= limit / height, Rhino_error::out_of_range).and_then([&] { return present(bits, Rhino_error::missing); }).transform([&](BYTE& first) {
                return Dib_storage{.bytes = {.data = &first, .height = height, .width = width, .rowBytes = stride}, .depth = depth, .bottom_up = header.biHeight > 0};
            });
        });
}

auto read_storage(const CRhinoDib& dib) -> std::expected<Dib_storage, Rhino_error> {
    return present(dib.BitmapInfo(), Rhino_error::missing).and_then([&](const BITMAPINFO& info) { return storage_of(info, dib.ScanWidth(), borrowed(dib.FindDIBBits())); });
}

auto dib_layout(CRhinoDib::ComponentOrders order) noexcept -> std::optional<rhino_pixel_format> {
    using enum CRhinoDib::ComponentOrders;
    return order == BGRA ? std::optional{rhino_pixel_format_bgra8} : order == RGBA ? std::optional{rhino_pixel_format_rgba8} : std::nullopt;
}

auto plane_of(const Pixel_buffer& image, std::size_t width) -> vImage_Buffer { return {.data = image.bytes.data(), .height = image.bounds.rows, .width = width, .rowBytes = image.bounds.stride}; }

auto transfer(const auto& operation, const vImage_Buffer& input, const vImage_Buffer& output) -> std::expected<void, Rhino_error> {
    return require(operation(&input, &output) == kvImageNoError, Rhino_error::failed);
}

}

auto copy_pixels(const rhino_pixels& from, const rhino_pixels& into) -> std::expected<void, Rhino_error> {
    const auto size = pixel_size(from.format);
    const bool coverage = into.pixel_size == sizeof(Pixel_8);
    const auto copy = [&](const Pixel_buffer& source, const Pixel_buffer& target) {
        const auto width = static_cast<std::size_t>(into.region.width);
        const bool reversed = source.bottom_up != target.bottom_up;
        const bool same_start = source.bytes.data() == target.bytes.data();
        const auto copy_buffer = std::bind_back(vImageCopyBuffer, into.pixel_size, kvImageDoNotTile);
        const auto apply = [&](auto operation, bool in_place = false) {
            const auto stage = [&] {
                const auto stride = target.bounds.row_bytes;
                const auto length = stride * target.bounds.rows;
                std::pmr::monotonic_buffer_resource storage;
                const Pixel_buffer snapshot{
                    .bytes = std::views::counted(std::pmr::polymorphic_allocator<std::byte>{&storage}.allocate(length), static_cast<std::ptrdiff_t>(length)),
                    .bounds = {.rows = target.bounds.rows, .row_bytes = stride, .stride = stride, .total_bytes = length},
                    .bottom_up = target.bottom_up
                };
                return operation(snapshot).and_then([&] { return transfer(copy_buffer, plane_of(snapshot, width), plane_of(target, width)); });
            };
            return in_place || disjoint(source.bytes, target.bytes) ? operation(target) : stage();
        };
        const auto whole = [&](const auto& operation, std::size_t columns, bool in_place = false) {
            return apply([&](const Pixel_buffer& destination) { return transfer(operation, plane_of(source, columns), plane_of(destination, columns)); }, in_place);
        };
        const auto channels = [&](auto operation, auto compatible) {
            const auto by_row = [&](const Pixel_buffer& destination) {
                const auto line = [width](std::span<std::byte> row) { return vImage_Buffer{.data = row.data(), .height = 1UZ, .width = width, .rowBytes = row.size()}; };
                return each(std::views::zip(source.rows(), destination.rows()), [&](const auto& pair) {
                    const auto& [input, output] = pair;
                    return transfer(operation, line(input), line(output));
                });
            };
            return reversed ? apply(by_row) : whole(operation, width, same_start && compatible(source.bounds.stride, target.bounds.stride));
        };
        return source.bytes.empty()                                         ? all()
               : coverage                                                   ? channels(std::bind_back(vImageExtractChannel_ARGB8888, sizeof(Pixel_8888) - 1U, kvImageDoNotTile), std::equal_to{})
               : from.format != into.format                                 ? channels(std::bind_back(vImagePermuteChannels_ARGB8888, swap_red_blue.data(), kvImageDoNotTile), std::greater_equal{})
               : reversed                                                   ? whole(std::bind_back(vImageVerticalReflect_Planar8, kvImageDoNotTile), source.bounds.row_bytes)
               : same_start && source.bounds.stride == target.bounds.stride ? all()
                                                                            : whole(copy_buffer, width);
    };
    return all(require(from.region.width == into.region.width && from.region.height == into.region.height, Rhino_error::mismatched),
        require(size != 0UZ && from.pixel_size == size && (coverage ? size == sizeof(Pixel_8888) : into.pixel_size == size && pixel_size(into.format) == size), Rhino_error::unsupported))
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
                result = result.or_else([&] {
                    return std::optional{unpooled_catch(
                        outcome_of, [&] { return storage_of(pixel.bmi, stride, borrowed(pixel.dib_bits)).and_then([&](const Dib_storage& storage) { return write(storage.pixels(native)); }); })};
                });
                return false;
            };
            static_cast<void>(
                dib.ProcessPixels([](CRhinoDib::Pixel& pixel, void* _Nonnull context) static { return std::invoke(*static_cast<const decltype(deliver)* _Nonnull>(context), pixel); }, &deliver));
            return result.value_or(std::unexpected{Rhino_error::missing});
        });
}

auto read_dib_pixels(const CRhinoDib& dib, std::optional<rhino_pixel_format> layout, const std::function<std::expected<void, Rhino_error>(const rhino_pixels&)>& read)
    -> std::expected<void, Rhino_error> {
    const auto read_packed = [&](const CRhinoDib& image, const Dib_storage& source) {
        using enum CRhinoDib::ComponentOrders;
        const auto order = image.ComponentOrder();
        const auto native = source.depth == rgba_depth ? dib_layout(order) : std::nullopt;
        const auto format = layout.value_or(native.value_or(order == RGB ? rhino_pixel_format_rgba8 : rhino_pixel_format_bgra8));
        const bool blue_first = format == rhino_pixel_format_bgra8;
        const auto converted = [&](const auto& operation) {
            const auto stride = source.bytes.width * sizeof(Pixel_8888);
            return product_of(std::array{stride, source.bytes.height}).and_then([&](std::size_t length) {
                std::pmr::monotonic_buffer_resource buffer;
                const Dib_storage target{
                    .bytes = {.data = buffer.allocate(length), .height = source.bytes.height, .width = source.bytes.width, .rowBytes = stride}, .depth = rgba_depth, .bottom_up = source.bottom_up
                };
                return transfer(operation, source.bytes, target.bytes).and_then([&] { return read(target.pixels(format)); });
            });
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
        return native == format ? read(source.pixels(format)) : source.depth == rgb_depth && (order == BGR || order == RGB) ? expand() : permute();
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
            return source.depth >= rgb_depth ? read_packed(dib, source) : promote();
        });
}

}
