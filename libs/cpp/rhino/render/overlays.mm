#include <RhinoSdkRenderOverlays.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <expected>
#include <functional>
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

static_assert(mirrors(std::array{
    values::Row{.encoded = rhino_overlay_features_flags_points, .decoded = ROF_POINTS},
    values::Row{.encoded = rhino_overlay_features_flags_lights, .decoded = ROF_LIGHTS},
    values::Row{.encoded = rhino_overlay_features_flags_mesh_wires, .decoded = ROF_MESHWIRES},
    values::Row{.encoded = rhino_overlay_features_flags_isocurves, .decoded = ROF_ISOS},
    values::Row{.encoded = rhino_overlay_features_flags_edges, .decoded = ROF_EDGES},
    values::Row{.encoded = rhino_overlay_features_flags_text, .decoded = ROF_TEXT},
    values::Row{.encoded = rhino_overlay_features_flags_curves, .decoded = ROF_CURVES},
    values::Row{.encoded = rhino_overlay_features_flags_annotations, .decoded = ROF_ANNOTATIONS},
    values::Row{.encoded = rhino_overlay_features_flags_subd_wires, .decoded = ROF_SUBDWIRES},
    values::Row{.encoded = rhino_overlay_features_flags_section_fill, .decoded = ROF_SECTION_FILL},
    values::Row{.encoded = rhino_overlay_features_flags_section_boundary, .decoded = ROF_SECTION_BOUNDARY}
}));

// --- [OPERATIONS] ----------------------------------------------------------------------

auto overlay(const ON_3dmView& view, const CRhinoDoc& doc, const CDisplayPipelineAttributes& attributes, rhino_overlay_features_flags features, rhino_overlay_format format, rhino_pixels output)
    -> std::expected<void, values::Rhino_error> {
    const auto [left, top, width, height] = output.region;
    const auto flags = std::to_underlying(features);
    const bool combined = format == rhino_overlay_format_combined;
    output.format = rhino_pixel_format_rgba8;
    const auto write = [&](CRhinoDib& image) { return values::read_dib_pixels(image, [&](const rhino_pixels& pixels) { return values::copy_pixels(pixels, output); }); };
    const auto render = [&] {
        CRhinoRenderOverlays overlays{doc};
        CRhinoDib dib;
        constexpr unsigned int sections = ROF_SECTION_FILL | ROF_SECTION_BOUNDARY;
        const bool combine = (flags & ROF_EDGES) == 0U || (flags & sections) != 0U;
        const auto compose = [&] {
            CRhinoDib image{width, height, 32};
            return values::writable_dib_pixels(image)
                .and_then([&](const rhino_pixels& under) { return values::copy_pixels(output, under); })
                .and_then([&] { return values::require(overlays.CombineOverlays(dib, image), values::Rhino_error::declined); })
                .and_then([&] { return write(image); });
        };
        return values::require(overlays.CreateOverlays(view, attributes, width, height, flags, combine), values::Rhino_error::failed)
            .and_then([&] { return values::require(overlays.GetOverlay(dib, flags) && dib.IsAllocated(), values::Rhino_error::missing); })
            .and_then([&] { return values::require(dib.Width() == width && (dib.Height() == height || dib.Height() == -height), values::Rhino_error::mismatched); })
            .and_then([&] { return values::require(dib.ColorDepth() == 32, values::Rhino_error::unsupported); })
            .and_then([&] { return combined ? compose() : write(dib); });
    };
    return values::all(values::require(output.pixel_size == (format == rhino_overlay_format_coverage ? 1U : 4U), values::Rhino_error::mismatched),
        values::require(left == 0 && top == 0 && width > 0 && height > 0, values::Rhino_error::out_of_range))
        .and_then([&] { return values::rows_of(output); })
        .and_then([&](auto rows) {
            const auto clear = [&rows] -> std::expected<void, values::Rhino_error> {
                std::ranges::for_each(rows, [](std::span<std::byte> row) static { std::ranges::fill(row, std::byte{}); });
                return {};
            };
            return flags != 0U ? render() : combined ? std::expected<void, values::Rhino_error>{} : clear();
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rhino_status rhino_render_overlay_read(const rhino_render_overlay* overlay, const rhino_pixels* pixels) noexcept {
    return values::boundary(
        [](const rhino_render_overlay& spec, const rhino_pixels& output) static {
            return values::require_main_thread().and_then([&] {
                return values::build_from(std::bind_back(render::overlay, output),
                    view_of(spec.view),
                    values::document_of(spec.document),
                    values::display_attributes_of(spec.mode),
                    values::flag_set_of(spec.features),
                    values::enumerator_of(spec.format));
            });
        },
        values::borrowed(overlay),
        values::borrowed(pixels));
}

}
