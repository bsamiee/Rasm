#include "rhino/viewport/drawings/bitmaps.h"

#include <cstddef>
#include <expected>
#include <functional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/records.h"
#include "rhino/viewport/state.hpp"

namespace rhino::viewport {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto bytes_per_pixel(CRhinoDisplayEngine::PixelFormat format) noexcept -> std::size_t {
    switch (format) {
    case CRhinoDisplayEngine::PixelFormat::RGBA32F:
        return 16U;
    case CRhinoDisplayEngine::PixelFormat::RGBA16F:
        return 8U;
    case CRhinoDisplayEngine::PixelFormat::RGBA8:
    case CRhinoDisplayEngine::PixelFormat::BGRA8:
        return 4U;
    }
    std::unreachable();
}

}

auto bitmap_of(const rasm_rhino_pixels& pixels) -> std::expected<Drawing, values::Rhino_error> {
    return values::build_from(
        [&pixels](std::span<const std::byte> bytes, CRhinoDisplayEngine::PixelFormat format) -> std::expected<Drawing, values::Rhino_error> {
            const std::size_t bpp = bytes_per_pixel(format);
            const std::size_t rows = pixels.region.height > 0 ? static_cast<std::size_t>(pixels.region.height) : 0U;
            const std::size_t stride = pixels.stride;
            const bool laid = pixels.region.width > 0 && rows != 0U && bytes.size() == stride * rows && stride % bpp == 0U && stride >= static_cast<std::size_t>(pixels.region.width) * bpp
                              && std::in_range<int>(stride);
            return values::require(pixels.pixel_size == bpp, values::Rhino_error::mismatched).and_then([laid] { return values::require(laid, values::Rhino_error::invalid); }).transform([&] {
                return Drawing{Bitmap{
                    .pixels = bytes | std::ranges::to<std::vector>(),
                    .format = format,
                    .width = pixels.region.width,
                    .height = pixels.region.height,
                    .row_stride = static_cast<int>(stride),
                    .bottom_up = pixels.bottom_up
                }};
            });
        },
        values::elements_of(static_cast<const std::byte*>(pixels.data), pixels.length),
        values::enumerator_of(static_cast<CRhinoDisplayEngine::PixelFormat>(pixels.format)));
}

auto draw(Bitmap& bitmap, CRhinoDisplayPipeline& pipeline, const rasm_rhino_region& destination) -> std::expected<void, values::Rhino_error> {
    return values::require(destination.width > 0 && destination.height > 0, values::Rhino_error::invalid)
        .and_then([&] { return values::present(pipeline.Engine(), values::Rhino_error::declined); })
        .and_then([&](CRhinoDisplayEngine& engine) {
            return values::require(engine.DrawBitmap(bitmap.pixels.data(),
                                       bitmap.width,
                                       bitmap.height,
                                       bitmap.format,
                                       destination.x,
                                       destination.y,
                                       destination.width,
                                       destination.height,
                                       bitmap.row_stride,
                                       bitmap.bottom_up,
                                       &bitmap.cache),
                values::Rhino_error::declined);
        });
}

}
