#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <ranges>
#include <span>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/display/display.h"
#include "rhino/display/state.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/session.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::display {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto bitmap_of(const RasmRhinoBitmap& face) -> std::expected<Bitmap, Refusal> {
    return elements_of(face.pixels, face.length).and_then([&face](std::span<const std::uint8_t> pixels) -> std::expected<Bitmap, Refusal> {
        const std::size_t rows = face.height > 0 ? static_cast<std::size_t>(face.height) : 0U;
        const std::size_t stride = rows == 0U ? 0U : pixels.size() / rows;
        const bool laid = face.width > 0 && rows != 0U && pixels.size() == stride * rows && stride % 4U == 0U && stride >= static_cast<std::size_t>(face.width) * 4U && std::in_range<int>(stride);
        return laid ? std::expected<Bitmap, Refusal>{Bitmap{
                          .pixels = std::as_bytes(pixels) | std::ranges::to<std::vector>(),
                          .width = face.width,
                          .height = face.height,
                          .row_stride = static_cast<int>(stride),
                          .cache = {},
                          .slices = {},
                      }}
                    : std::unexpected{Refusal::Invalid};
    });
}

auto svg_of(const ON_wString& text) -> std::expected<Image, Refusal> {
    return require(!text.IsEmpty(), Refusal::Invalid).transform([&text] { return Image{Svg{.text = text, .rasters = {}}}; });
}

auto raster_of(Svg& svg, unsigned int viewport, const RasmRhinoViewportRectangle& destination) -> std::expected<std::reference_wrapper<const CRhinoDib>, Refusal> {
    const unsigned int frame = CRhinoDisplayPipeline::DrawFrameBufferSerialNumber();
    const unsigned int previous = std::ranges::fold_left(svg.rasters | std::views::filter([viewport, frame](const Raster& raster) { return raster.viewport == viewport && raster.frame < frame; })
                                                             | std::views::transform(&Raster::frame),
                                                         0U,
                                                         std::ranges::max);
    std::erase_if(svg.rasters, [viewport, previous](const Raster& raster) {
        return CRhinoViewport::FromRuntimeSerialNumber(raster.viewport) == nullptr || (raster.viewport == viewport && raster.frame < previous);
    });
    const auto held = std::ranges::find_if(svg.rasters, [viewport, &destination](const Raster& raster) {
        return raster.viewport == viewport && std::cmp_equal(raster.dib->Width(), destination.width) && std::cmp_equal(raster.dib->Height(), destination.height);
    });
    if (held != svg.rasters.end()) {
        held->frame = frame;
        return std::cref(*held->dib);
    }
    auto dib = std::make_unique<CRhinoDib>();
    if (!dib->ReadFromSvgData(svg.text, destination.width, destination.height)) {
        return std::unexpected{Refusal::Declined};
    }
    return std::cref(*svg.rasters.emplace_back(Raster{.viewport = viewport, .frame = frame, .dib = std::move(dib)}).dib);
}

auto draw(Svg& svg, CRhinoDisplayPipeline& pipeline, const RasmRhinoViewportRectangle& destination) -> std::expected<void, Refusal> {
    return require(destination.width > 0 && destination.height > 0, Refusal::Invalid).and_then([&] {
        return present(pipeline.GetRhinoVP(), Refusal::Declined)
            .and_then([&](const CRhinoViewport& viewport) { return raster_of(svg, viewport.RuntimeSerialNumber(), destination); })
            .transform([&](const CRhinoDib& dib) { pipeline.DrawBitmap(dib, destination.left, destination.top, destination.width, destination.height); });
    });
}

auto draw(Image& image, CRhinoDisplayPipeline& pipeline, const RasmRhinoViewportRectangle& destination) -> std::expected<void, Refusal> {
    return require(destination.width > 0 && destination.height > 0, Refusal::Invalid).and_then([&] {
        return image.visit(Overloaded{
            [&](Bitmap& bitmap) {
                return present(pipeline.Engine(), Refusal::Declined).and_then([&](CRhinoDisplayEngine& engine) {
                    return require(engine.DrawBitmap(bitmap.pixels.data(),
                                                     bitmap.width,
                                                     bitmap.height,
                                                     CRhinoDisplayEngine::PixelFormat::BGRA8,
                                                     destination.left,
                                                     destination.top,
                                                     destination.width,
                                                     destination.height,
                                                     bitmap.row_stride,
                                                     false,
                                                     &bitmap.cache),
                                   Refusal::Declined);
                });
            },
            [&](Svg& svg) { return draw(svg, pipeline, destination); },
        });
    });
}

}

auto paint(Svg& svg, CRhinoDisplayPipeline& pipeline, const RasmRhinoViewportRectangle& destination) -> void {
    const CRhinoViewport* const viewport = pipeline.GetRhinoVP();
    if (viewport == nullptr || destination.width <= 0 || destination.height <= 0) {
        return;
    }
    if (const std::expected<std::reference_wrapper<const CRhinoDib>, Refusal> dib = raster_of(svg, viewport->RuntimeSerialNumber(), destination)) {
        pipeline.DrawBitmap(dib->get(), destination.left, destination.top, destination.width, destination.height);
    }
}

auto paint(Image& image, CRhinoDisplayPipeline& pipeline, const RasmRhinoViewportRectangle& destination) -> void {
    image.visit(Overloaded{
        [&](Bitmap& bitmap) {
            if (CRhinoDisplayEngine* const engine = pipeline.Engine(); engine != nullptr && destination.width > 0 && destination.height > 0) {
                engine->DrawBitmap(bitmap.pixels.data(),
                                   bitmap.width,
                                   bitmap.height,
                                   CRhinoDisplayEngine::PixelFormat::BGRA8,
                                   destination.left,
                                   destination.top,
                                   destination.width,
                                   destination.height,
                                   bitmap.row_stride,
                                   false,
                                   &bitmap.cache);
            }
        },
        [&](Svg& svg) { paint(svg, pipeline, destination); },
    });
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus
rasm_rhino_display_image_define(RasmRhinoSession* _Nonnull session, const RasmRhinoBitmap* _Nullable bitmap, const void* _Nullable svg, RasmRhinoHandle* _Nonnull image) noexcept {
    return status_of(session->display->images.add([bitmap, svg](RasmRhinoHandle) -> std::expected<Image, Refusal> {
        return (bitmap == nullptr) == (svg == nullptr) ? std::unexpected{Refusal::Invalid}
               : bitmap != nullptr                     ? bitmap_of(*bitmap).transform([](Bitmap made) { return Image{std::move(made)}; })
                                                       : svg_of(*static_cast<const ON_wString*>(svg));
    }),
                     *image);
}

extern "C" RasmRhinoStatus rasm_rhino_display_image_draw(RasmRhinoSession* _Nonnull session, void* _Nonnull pipeline, RasmRhinoHandle image, RasmRhinoViewportRectangle destination) noexcept {
    return status_of(session->display->images.find(image).and_then([pipeline, &destination](Image& found) { return draw(found, *static_cast<CRhinoDisplayPipeline*>(pipeline), destination); }));
}

}
