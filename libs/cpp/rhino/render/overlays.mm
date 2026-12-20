#include <RhinoSdkRenderOverlays.h>

#include <algorithm>
#include <climits>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <optional>
#include <span>
#include <utility>

#include "rhino/render/windows.h"
#include "rhino/render/windows.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/pixels.h"

namespace rhino::render {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

static_assert(matching_flags<rhino_overlay_features_flags, ERenderOverlayFeatures>);

// --- [OPERATIONS] ----------------------------------------------------------------------

auto overlay(const ON_3dmView& view, const CRhinoDoc& doc, const CDisplayPipelineAttributes& attributes, rhino_overlay_features_flags features, rhino_overlay_format format, ON_2iSize extent, rhino_pixels output)
    -> std::expected<void, values::Rhino_error> {
    const auto [left, top, width, height] = output.region;
    const auto flags = std::to_underlying(features);
    return values::all(values::require(output.pixel_size == (format == rhino_overlay_format_coverage ? sizeof(std::uint8_t) : sizeof(std::uint32_t)), values::Rhino_error::mismatched),
        values::require(fits(output.region, extent), values::Rhino_error::out_of_range))
        .and_then([&] {
            output.format = output.format == rhino_pixel_format_bgra8 ? rhino_pixel_format_bgra8 : rhino_pixel_format_rgba8;
            return values::rows_of(output);
        })
        .and_then([&](auto rows) -> std::expected<void, values::Rhino_error> {
            const bool composite = format == rhino_overlay_format_combined;
            const auto clear = [&]() -> std::expected<void, values::Rhino_error> {
                std::ranges::for_each(rows, [](std::span<std::byte> row) static { std::ranges::fill(row, std::byte{}); });
                return {};
            };
            const auto draw = [&] {
                CRhinoRenderOverlays overlays{doc};
                CRhinoDib layer;
                constexpr auto depth = CHAR_BIT * static_cast<int>(sizeof(std::uint32_t));
                constexpr auto sections = std::to_underlying(rhino_overlay_features_flags_section_fill) | std::to_underlying(rhino_overlay_features_flags_section_boundary);
                const bool combine = (flags & std::to_underlying(rhino_overlay_features_flags_edges)) == 0U || (flags & sections) != 0U;
                const auto write = [&](const CRhinoDib& image) { return values::read_dib_pixels(image, [&](const rhino_pixels& pixels) { return values::copy_pixels(pixels, output); }); };
                const auto over = [&](const CRhinoDib& source) {
                    CRhinoDib image{width, height, depth};
                    return values::write_dib_pixels(image, [&](const rhino_pixels& under) { return values::copy_pixels(output, under); })
                        .and_then([&] { return values::require(overlays.CombineOverlays(source, image), values::Rhino_error::declined); })
                        .and_then([&] { return write(image); });
                };
                const auto publish = [&](const CRhinoDib& source) {
                    return composite ? over(source) : write(source);
                };
                const auto crop = [&] {
                    CRhinoDib cropped{width, height, depth};
                    return values::require(cropped.BitBlt({0, 0, width, height}, layer, {left, top}), values::Rhino_error::declined)
                        .and_then([&] { return publish(cropped); });
                };
                return values::require(overlays.CreateOverlays(view, attributes, extent.cx, extent.cy, flags, combine), values::Rhino_error::failed)
                    .and_then([&] { return values::require(overlays.GetOverlay(layer, flags) && layer.IsAllocated(), values::Rhino_error::missing); })
                    .and_then([&] { return values::require(layer.Width() == extent.cx && (layer.Height() == extent.cy || layer.Height() == -extent.cy), values::Rhino_error::mismatched); })
                    .and_then([&] { return values::require(layer.ColorDepth() == depth, values::Rhino_error::unsupported); })
                    .and_then([&] { return width == extent.cx && height == extent.cy ? publish(layer) : crop(); });
            };
            return flags != 0U ? draw() : composite ? std::expected<void, values::Rhino_error>{} : clear();
        });
}

auto read_overlay(const rhino_render_overlay& spec, const rhino_pixels& output, std::optional<ON_2iSize> extent) -> std::expected<void, values::Rhino_error> {
    return values::require_main_thread().and_then([&] {
        return values::build_from(std::bind_back(overlay, extent.value_or(ON_2iSize{output.region.width, output.region.height}), output),
            view_of(spec.view),
            values::document_of(spec.document),
            values::display_attributes_of(spec.mode),
            values::flag_set_of(spec.features),
            values::enumerator_of(spec.format));
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rhino_status rhino_render_overlay_read(const rhino_render_overlay* overlay, const rhino_pixels* pixels) noexcept {
    return values::boundary(
        std::bind_back(read_overlay, std::nullopt), values::borrowed(overlay), values::borrowed(pixels));
}

extern "C" rhino_status rhino_render_overlay_crop_read(const rhino_render_overlay* overlay, int32_t width, int32_t height, const rhino_pixels* pixels) noexcept {
    return values::boundary(
        std::bind_back(read_overlay, ON_2iSize{width, height}), values::borrowed(overlay), values::borrowed(pixels));
}

}
