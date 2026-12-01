#include <cstddef>
#include <expected>
#include <utility>

#include "rhino/display/display.h"
#include "rhino/display/state.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/session.hpp"

namespace rasm::rhino::display {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Format {
    CRhinoDisplayEngine::PixelFormat pixel_format;
    std::size_t pixel_size;
};

struct Layout {
    Format format;
    bool bottom_up;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto format_of(RasmRhinoPixelFormat format) noexcept -> std::expected<Format, Refusal> {
    switch (format) {
    case RasmRhinoPixelFormatRGBA32F:
        return Format{.pixel_format = CRhinoDisplayEngine::PixelFormat::RGBA32F, .pixel_size = 16};
    case RasmRhinoPixelFormatRGBA16F:
        return Format{.pixel_format = CRhinoDisplayEngine::PixelFormat::RGBA16F, .pixel_size = 8};
    case RasmRhinoPixelFormatRGBA8:
        return Format{.pixel_format = CRhinoDisplayEngine::PixelFormat::RGBA8, .pixel_size = 4};
    case RasmRhinoPixelFormatBGRA8:
        return Format{.pixel_format = CRhinoDisplayEngine::PixelFormat::BGRA8, .pixel_size = 4};
    }
    return std::unexpected{Refusal::Invalid};
}

auto row_of(const RasmRhinoBitmap& bitmap, std::size_t pixel_size) noexcept -> std::expected<std::size_t, Refusal> {
    return bitmap.width > 0 && bitmap.height > 0 && bitmap.row_stride >= 0 ? std::expected<std::size_t, Refusal>{static_cast<std::size_t>(bitmap.width) * pixel_size}
                                                                           : std::unexpected{Refusal::Invalid};
}

auto extent_of(const RasmRhinoBitmap& bitmap, std::size_t pixel_size) noexcept -> std::expected<std::size_t, Refusal> {
    return row_of(bitmap, pixel_size).and_then([&bitmap, pixel_size](std::size_t row) {
        const std::size_t stride = bitmap.row_stride == 0 ? row : static_cast<std::size_t>(bitmap.row_stride);
        return std::in_range<int>(row) && stride >= row && stride % pixel_size == 0 ? std::expected<std::size_t, Refusal>{((static_cast<std::size_t>(bitmap.height) - 1UZ) * stride) + row}
                                                                                    : std::unexpected{Refusal::Invalid};
    });
}

auto check_pixels(const RasmRhinoBitmap& bitmap, std::size_t extent) noexcept -> std::expected<void, Refusal> {
    return bitmap.pixels == nullptr && bitmap.length != 0       ? std::unexpected{Refusal::Invalid}
           : bitmap.pixels != nullptr && extent > bitmap.length ? std::unexpected{Refusal::Outside}
                                                                : std::expected<void, Refusal>{};
}

auto check_destination(const RasmRhinoViewportRectangle& destination) noexcept -> std::expected<void, Refusal> {
    return destination.width < 0 || destination.height < 0 ? std::unexpected{Refusal::Invalid} : std::expected<void, Refusal>{};
}

auto layout_of(const RasmRhinoBitmap& bitmap) noexcept -> std::expected<Layout, Refusal> {
    return format_of(bitmap.format)
        .and_then([&bitmap](Format format) {
            return boolean_of<RasmRhinoRowOrderTopDown, RasmRhinoRowOrderBottomUp>(bitmap.row_order).transform([format](bool bottom_up) { return Layout{.format = format, .bottom_up = bottom_up}; });
        })
        .and_then([&bitmap](Layout layout) {
            return extent_of(bitmap, layout.format.pixel_size).and_then([&bitmap](std::size_t extent) { return check_pixels(bitmap, extent); }).transform([layout] { return layout; });
        });
}

auto draw_bitmap(Pool<CRhinoCacheHandle>& caches, const CRhinoDisplayPipeline& pipeline, RasmRhinoHandle cache, const RasmRhinoBitmap& bitmap, const RasmRhinoViewportRectangle& destination)
    -> std::expected<void, Refusal> {
    return check_destination(destination).and_then([&bitmap] { return layout_of(bitmap); }).and_then([&caches, &pipeline, cache, &bitmap, &destination](const Layout& layout) {
        return caches.find(cache).and_then([&pipeline, &bitmap, &destination, &layout](CRhinoCacheHandle& handle) {
            CRhinoDisplayEngine* const engine = pipeline.Engine();
            return engine != nullptr
                           && engine->DrawBitmap(bitmap.pixels,
                                                 bitmap.width,
                                                 bitmap.height,
                                                 layout.format.pixel_format,
                                                 destination.left,
                                                 destination.top,
                                                 destination.width,
                                                 destination.height,
                                                 bitmap.row_stride,
                                                 layout.bottom_up,
                                                 &handle)
                       ? std::expected<void, Refusal>{}
                       : std::unexpected{Refusal::Declined};
        });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_display_cache_handle_add(RasmRhinoSession* _Nonnull session, RasmRhinoCacheHandle* _Nonnull cache) noexcept {
    return status_of(session->display->caches.add([](RasmRhinoHandle) { return CRhinoCacheHandle{}; }).transform([](RasmRhinoHandle handle) { return RasmRhinoCacheHandle{.handle = handle}; }),
                     *cache);
}

extern "C" RasmRhinoStatus rasm_rhino_display_cache_handle_reset(RasmRhinoSession* _Nonnull session, RasmRhinoCacheHandle cache) noexcept {
    return status_of(session->display->caches.find(cache.handle).transform([](CRhinoCacheHandle& handle) { handle.Reset(); }));
}

extern "C" RasmRhinoStatus rasm_rhino_display_cache_handle_remove(RasmRhinoSession* _Nonnull session, RasmRhinoCacheHandle cache) noexcept {
    return status_of(session->display->caches.remove(cache.handle));
}

extern "C" RasmRhinoStatus
rasm_rhino_display_bitmap_draw(RasmRhinoSession* _Nonnull session, void* _Nonnull pipeline, RasmRhinoCacheHandle cache, RasmRhinoBitmap bitmap, RasmRhinoViewportRectangle destination) noexcept {
    return status_of(draw_bitmap(session->display->caches, *static_cast<const CRhinoDisplayPipeline*>(pipeline), cache.handle, bitmap, destination));
}

}
