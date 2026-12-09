#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/display/display.h"
#include "rhino/display/state.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/session.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::display {

namespace {

// --- [TABLES] --------------------------------------------------------------------------

constexpr Correspondence bitmap_formats{
    Row{.encoded = rasm_rhino_bitmap_format_rgba32f, .decoded = CRhinoDisplayEngine::PixelFormat::RGBA32F},
    Row{.encoded = rasm_rhino_bitmap_format_rgba16f, .decoded = CRhinoDisplayEngine::PixelFormat::RGBA16F},
    Row{.encoded = rasm_rhino_bitmap_format_rgba8, .decoded = CRhinoDisplayEngine::PixelFormat::RGBA8},
    Row{.encoded = rasm_rhino_bitmap_format_bgra8, .decoded = CRhinoDisplayEngine::PixelFormat::BGRA8},
};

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
    unreachable_enumerator();
}

auto bitmap_of(const rasm_rhino_bitmap& bitmap) -> std::expected<Image, Refusal> {
    return build_from(
        [&bitmap](std::span<const std::uint8_t> pixels, CRhinoDisplayEngine::PixelFormat format, rasm_rhino_bitmap_flags flags) -> std::expected<Image, Refusal> {
            const std::size_t bpp = bytes_per_pixel(format);
            const std::size_t rows = bitmap.height > 0 ? static_cast<std::size_t>(bitmap.height) : 0U;
            const std::size_t stride = rows == 0U ? 0U : pixels.size() / rows;
            const bool laid =
                bitmap.width > 0 && rows != 0U && pixels.size() == stride * rows && stride % bpp == 0U && stride >= static_cast<std::size_t>(bitmap.width) * bpp && std::in_range<int>(stride);
            return laid ? std::expected<Image, Refusal>{Bitmap{
                              .pixels = std::as_bytes(pixels) | std::ranges::to<std::vector>(),
                              .format = format,
                              .width = bitmap.width,
                              .height = bitmap.height,
                              .row_stride = static_cast<int>(stride),
                              .bottom_up = magic_enum::enum_flags_test(flags, rasm_rhino_bitmap_flags_bottom_up),
                          }}
                        : std::unexpected{Refusal::invalid};
        },
        elements_of(bitmap.pixels, bitmap.length),
        bitmap_formats.decode(bitmap.format),
        flag_set_of(bitmap.flags));
}

auto svg_of(const ON_wString& text) -> std::expected<Image, Refusal> {
    return require(!text.IsEmpty(), Refusal::invalid).transform([&text] { return Image{Svg{.text = text}}; });
}

auto raster_of(Svg& svg, unsigned int viewport, const rasm_rhino_viewport_rectangle& destination) -> std::expected<std::reference_wrapper<const CRhinoDib>, Refusal> {
    const unsigned int frame = CRhinoDisplayPipeline::DrawFrameBufferSerialNumber();
    const unsigned int previous = std::ranges::fold_left(
        svg.rasters | std::views::filter([viewport, frame](const Raster& raster) { return raster.viewport == viewport && raster.frame < frame; }) | std::views::transform(&Raster::frame),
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
        return std::unexpected{Refusal::declined};
    }
    return std::cref(*svg.rasters.emplace_back(Raster{.viewport = viewport, .frame = frame, .dib = std::move(dib)}).dib);
}

}

auto draw(Svg& svg, CRhinoDisplayPipeline& pipeline, const rasm_rhino_viewport_rectangle& destination) -> std::expected<void, Refusal> {
    return require(destination.width > 0 && destination.height > 0, Refusal::invalid)
        .and_then([&] { return present(pipeline.GetRhinoVP(), Refusal::declined); })
        .and_then([&](const CRhinoViewport& viewport) { return raster_of(svg, viewport.RuntimeSerialNumber(), destination); })
        .transform([&](const CRhinoDib& dib) { pipeline.DrawBitmap(dib, destination.left, destination.top, destination.width, destination.height); });
}

auto draw(Image& image, CRhinoDisplayPipeline& pipeline, const rasm_rhino_viewport_rectangle& destination) -> std::expected<void, Refusal> {
    return image.visit(Overloaded{
        [&](Bitmap& bitmap) {
            return require(destination.width > 0 && destination.height > 0, Refusal::invalid)
                .and_then([&] { return present(pipeline.Engine(), Refusal::declined); })
                .and_then([&](CRhinoDisplayEngine& engine) {
                    return require(engine.DrawBitmap(bitmap.pixels.data(),
                                                     bitmap.width,
                                                     bitmap.height,
                                                     bitmap.format,
                                                     destination.left,
                                                     destination.top,
                                                     destination.width,
                                                     destination.height,
                                                     bitmap.row_stride,
                                                     bitmap.bottom_up,
                                                     &bitmap.cache),
                                   Refusal::declined);
                });
        },
        [&](Svg& svg) { return draw(svg, pipeline, destination); },
    });
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_display_bitmap_image_define(rasm_rhino_session* session, rasm_rhino_bitmap bitmap, rasm_rhino_handle* image) noexcept {
    return status_of(session->display->images.add([&bitmap](rasm_rhino_handle) { return bitmap_of(bitmap); }), *image);
}

extern "C" rasm_rhino_status rasm_rhino_display_svg_image_define(rasm_rhino_session* session, const void* svg, rasm_rhino_handle* image) noexcept {
    return status_of(session->display->images.add([svg](rasm_rhino_handle) { return svg_of(*static_cast<const ON_wString*>(svg)); }), *image);
}

extern "C" rasm_rhino_status rasm_rhino_display_image_draw(rasm_rhino_session* session, void* pipeline, rasm_rhino_handle image, rasm_rhino_viewport_rectangle destination) noexcept {
    return status_of(session->display->images.find(image).and_then([pipeline, &destination](Image& found) { return draw(found, *static_cast<CRhinoDisplayPipeline*>(pipeline), destination); }));
}

}
