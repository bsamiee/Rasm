#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/status.hpp"
#include "rhino/viewport/display.h"
#include "rhino/viewport/state.hpp"

namespace rasm::rhino::viewport {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Image_reader {
    rasm_rhino_image_kind kind;
    std::expected<Image, Refusal> (*read)(const rasm_rhino_image_content&);
};

// --- [OPERATIONS] ----------------------------------------------------------------------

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
        enumerator_of(static_cast<CRhinoDisplayEngine::PixelFormat>(bitmap.format)),
        flag_set_of(bitmap.flags));
}

auto svg_of(const ON_wString& text) -> std::expected<Image, Refusal> {
    return require(!text.IsEmpty(), Refusal::invalid).transform([&text] { return Image{Svg{.text = text}}; });
}

auto rasterize(Svg& svg, unsigned int viewport, unsigned int frame, const rasm_rhino_viewport_rectangle& destination) -> std::expected<std::reference_wrapper<const CRhinoDib>, Refusal> {
    const unsigned int previous = std::ranges::fold_left(
        svg.rasters | std::views::filter([viewport, frame](const Raster& raster) { return raster.viewport == viewport && raster.frame < frame; }) | std::views::transform(&Raster::frame),
        0U,
        std::ranges::max);
    std::erase_if(svg.rasters,
        [viewport, previous](const Raster& raster) { return raster.viewport == viewport ? raster.frame < previous : CRhinoViewport::FromRuntimeSerialNumber(raster.viewport) == nullptr; });
    auto dib = std::make_unique<CRhinoDib>();
    return require(dib->ReadFromSvgData(svg.text, destination.width, destination.height), Refusal::declined).transform([&] {
        return std::cref(*svg.rasters.emplace_back(Raster{.viewport = viewport, .frame = frame, .dib = std::move(dib)}).dib);
    });
}

auto raster_of(Svg& svg, unsigned int viewport, const rasm_rhino_viewport_rectangle& destination) -> std::expected<std::reference_wrapper<const CRhinoDib>, Refusal> {
    const unsigned int frame = CRhinoDisplayPipeline::DrawFrameBufferSerialNumber();
    const auto held = std::ranges::find_if(svg.rasters, [viewport, &destination](const Raster& raster) {
        return raster.viewport == viewport && std::cmp_equal(raster.dib->Width(), destination.width) && std::cmp_equal(raster.dib->Height(), destination.height);
    });
    return present(held == svg.rasters.end() ? nullptr : &*held, Refusal::missing)
        .transform([frame](Raster& cached) {
            cached.frame = frame;
            return std::cref(*cached.dib);
        })
        .or_else([&](Refusal) { return rasterize(svg, viewport, frame, destination); });
}

// --- [TABLES] --------------------------------------------------------------------------

constexpr std::array image_readers{
    Image_reader{.kind = rasm_rhino_image_kind_svg,
        .read = [](const rasm_rhino_image_content& content) static { return present(static_cast<const ON_wString*>(content.svg), Refusal::invalid).and_then(svg_of); }},
    Image_reader{.kind = rasm_rhino_image_kind_bitmap, .read = [](const rasm_rhino_image_content& content) static { return bitmap_of(content.bitmap); }},
};

static_assert(image_readers.size() == magic_enum::enum_count<rasm_rhino_image_kind>());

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

auto define_image(State& state, const rasm_rhino_image_definition& spec) -> std::expected<rasm_rhino_handle, Refusal> {
    return state.images.add([&spec](rasm_rhino_handle) {
        const auto found = std::ranges::find(image_readers, spec.kind, &Image_reader::kind);
        return found == image_readers.end() ? std::unexpected{Refusal::invalid} : found->read(spec.content);
    });
}

auto draw(State& state, CRhinoDisplayPipeline& pipeline, rasm_rhino_handle image, const rasm_rhino_viewport_rectangle& destination) -> std::expected<void, Refusal> {
    return state.images.find(image).and_then([&pipeline, &destination](Image& found) { return draw(found, pipeline, destination); });
}

}
