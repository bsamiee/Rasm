#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <span>
#include <utility>

#include "rhino/display/display.h"
#include "rhino/display/state.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/session.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::display {

// --- [CONSTANTS] -----------------------------------------------------------------------

static_assert(std::cmp_equal(std::to_underlying(RasmRhinoPixelFormatRGBA32F), std::to_underlying(CRhinoDisplayEngine::PixelFormat::RGBA32F))
              && std::cmp_equal(std::to_underlying(RasmRhinoPixelFormatRGBA16F), std::to_underlying(CRhinoDisplayEngine::PixelFormat::RGBA16F))
              && std::cmp_equal(std::to_underlying(RasmRhinoPixelFormatRGBA8), std::to_underlying(CRhinoDisplayEngine::PixelFormat::RGBA8))
              && std::cmp_equal(std::to_underlying(RasmRhinoPixelFormatBGRA8), std::to_underlying(CRhinoDisplayEngine::PixelFormat::BGRA8)));

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto row_stride_of(std::span<const std::byte> pixels, std::int32_t height) noexcept -> std::expected<int, Refusal> {
    const auto rows = static_cast<std::size_t>(std::max(height, 1));
    const std::size_t stride = pixels.size() / rows;
    return (stride != 0 || pixels.data() == nullptr) && pixels.size() % rows == 0 && std::in_range<int>(stride) ? std::expected<int, Refusal>{static_cast<int>(stride)}
                                                                                                                : std::unexpected{Refusal::Invalid};
}

auto draw_bitmap(const CRhinoDisplayPipeline& pipeline, const RasmRhinoBitmap& bitmap, const RasmRhinoViewportRectangle& destination, CRhinoCacheHandle& cache) -> std::expected<void, Refusal> {
    return build_from(
               [&pipeline, &bitmap, &destination, &cache](int row_stride, bool bottom_up) {
                   CRhinoDisplayEngine* const engine = pipeline.Engine();
                   return engine != nullptr
                          && engine->DrawBitmap(bitmap.pixels,
                                                bitmap.width,
                                                bitmap.height,
                                                static_cast<CRhinoDisplayEngine::PixelFormat>(bitmap.format),
                                                destination.left,
                                                destination.top,
                                                destination.width,
                                                destination.height,
                                                row_stride,
                                                bottom_up,
                                                &cache);
               },
               elements_of(static_cast<const std::byte*>(bitmap.pixels), bitmap.length).and_then(std::bind_back(row_stride_of, bitmap.height)),
               boolean_of<RasmRhinoRowOrderTopDown, RasmRhinoRowOrderBottomUp>(bitmap.row_order))
        .and_then([](bool drawn) { return drawn ? std::expected<void, Refusal>{} : std::unexpected{Refusal::Declined}; });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_display_cache_handle_add(RasmRhinoSession* _Nonnull session, RasmRhinoCacheHandle* _Nonnull cache) noexcept {
    return status_of(session->display->caches.add([](RasmRhinoHandle) { return CRhinoCacheHandle{}; }), cache->handle);
}

extern "C" RasmRhinoStatus rasm_rhino_display_cache_handle_reset(RasmRhinoSession* _Nonnull session, RasmRhinoCacheHandle cache) noexcept {
    return status_of(session->display->caches.find(cache.handle).transform([](CRhinoCacheHandle& held) { held.Reset(); }));
}

extern "C" RasmRhinoStatus rasm_rhino_display_cache_handle_remove(RasmRhinoSession* _Nonnull session, RasmRhinoCacheHandle cache) noexcept {
    return status_of(session->display->caches.remove(cache.handle));
}

extern "C" RasmRhinoStatus
rasm_rhino_display_bitmap_draw(RasmRhinoSession* _Nonnull session, const void* _Nonnull pipeline, RasmRhinoCacheHandle cache, RasmRhinoBitmap bitmap, RasmRhinoViewportRectangle destination) noexcept {
    return status_of(session->display->caches.find(cache.handle).and_then([pipeline, &bitmap, &destination](CRhinoCacheHandle& held) {
        return draw_bitmap(*static_cast<const CRhinoDisplayPipeline*>(pipeline), bitmap, destination, held);
    }));
}

}
