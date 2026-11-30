#include <rasm/rhino/display.h>
#include <stdckdint.h>

#include <cstddef>
#include <expected>
#include <optional>

#include "../scripting/handles.hpp"
#include "../scripting/session.hpp"
#include "state.hpp"

// --- [MODELS] --------------------------------------------------------------------------

namespace rasm::rhino {

namespace {

struct Format {
    CRhinoDisplayEngine::PixelFormat pixel_format;
    std::size_t pixel_size;
};

struct Layout {
    Format format;
    bool bottom_up;
};

}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace rasm::rhino {

namespace {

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

auto bottom_up_of(RasmRhinoRowOrder order) noexcept -> std::expected<bool, Refusal> {
    switch (order) {
    case RasmRhinoRowOrderTopDown:
        return false;
    case RasmRhinoRowOrderBottomUp:
        return true;
    }
    return std::unexpected{Refusal::Invalid};
}

auto extent_of(const RasmRhinoBitmap& bitmap, std::size_t pixel_size) noexcept -> std::optional<std::size_t> {
    std::size_t row{};
    std::size_t leading{};
    std::size_t extent{};
    return bitmap.width > 0 && bitmap.height > 0 && bitmap.row_stride >= 0 && !ckd_mul(&row, static_cast<std::size_t>(bitmap.width), pixel_size)
                   && !ckd_mul(&leading, static_cast<std::size_t>(bitmap.height - 1), bitmap.row_stride == 0 ? row : static_cast<std::size_t>(bitmap.row_stride)) && !ckd_add(&extent, leading, row)
               ? std::optional{extent}
               : std::nullopt;
}

auto check_extent(const RasmRhinoBitmap& bitmap, std::size_t pixel_size) noexcept -> std::expected<void, Refusal> {
    return bitmap.pixels == nullptr ? (bitmap.length == 0 ? std::expected<void, Refusal>{} : std::unexpected{Refusal::Invalid})
           : extent_of(bitmap, pixel_size).transform([&bitmap](std::size_t extent) { return extent <= bitmap.length; }).value_or(false) ? std::expected<void, Refusal>{}
                                                                                                                                        : std::unexpected{Refusal::Outside};
}

auto layout_of(const RasmRhinoBitmap& bitmap) noexcept -> std::expected<Layout, Refusal> {
    return format_of(bitmap.format)
        .and_then([&bitmap](Format format) { return bottom_up_of(bitmap.row_order).transform([format](bool bottom_up) { return Layout{.format = format, .bottom_up = bottom_up}; }); })
        .and_then([&bitmap](Layout layout) { return check_extent(bitmap, layout.format.pixel_size).transform([layout] { return layout; }); });
}

auto draw_bitmap(display::State& state, CRhinoDisplayPipeline& pipeline, RasmRhinoHandle cache, const RasmRhinoBitmap& bitmap, const RasmRhinoViewportRectangle& destination)
    -> std::expected<void, Refusal> {
    return layout_of(bitmap).and_then([&state, &pipeline, cache, &bitmap, &destination](const Layout& layout) {
        return state.caches.find(cache).and_then([&pipeline, &bitmap, &destination, &layout](CRhinoCacheHandle& handle) {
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

}

// --- [COMPOSITION] ---------------------------------------------------------------------

RasmRhinoStatus rasm_rhino_display_cache_handle_add(RasmRhinoSession* _Nonnull session, RasmRhinoCacheHandle* _Nonnull cache) noexcept {
    return rasm::rhino::status_of(
        session->display.caches.add([](RasmRhinoHandle) { return CRhinoCacheHandle{}; }).transform([](RasmRhinoHandle handle) { return RasmRhinoCacheHandle{.handle = handle}; }), *cache);
}

RasmRhinoStatus rasm_rhino_display_cache_handle_reset(RasmRhinoSession* _Nonnull session, RasmRhinoCacheHandle cache) noexcept {
    return rasm::rhino::status_of(session->display.caches.find(cache.handle).transform([](CRhinoCacheHandle& handle) { handle.Reset(); }));
}

RasmRhinoStatus rasm_rhino_display_cache_handle_remove(RasmRhinoSession* _Nonnull session, RasmRhinoCacheHandle cache) noexcept {
    return rasm::rhino::status_of(session->display.caches.remove(cache.handle));
}

RasmRhinoStatus
rasm_rhino_display_bitmap_draw(RasmRhinoSession* _Nonnull session, void* _Nonnull pipeline, RasmRhinoCacheHandle cache, RasmRhinoBitmap bitmap, RasmRhinoViewportRectangle destination) noexcept {
    return rasm::rhino::status_of(rasm::rhino::draw_bitmap(session->display, *static_cast<CRhinoDisplayPipeline*>(pipeline), cache.handle, bitmap, destination));
}
