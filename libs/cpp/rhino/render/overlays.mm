#include "overlays.h"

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

#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/identities.hpp"
#include "rhino/values/pixels.h"
#include "rhino/values/pixels.hpp"
#include "rhino/values/threads.hpp"
#include "windows.hpp"

namespace rhino::render {

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

static_assert(matching_flags<rhino_overlay_features_flags, ERenderOverlayFeatures>);

constexpr int layer_depth = sizeof(std::uint32_t) * CHAR_BIT;

auto with_lines(const CRhinoDoc& document, const ON_3dmView& view, const CDisplayPipelineAttributes& attributes, rhino_overlay_features_flags features, ON_2iSize extent, auto use)
    -> std::expected<void, values::Rhino_error> {
    constexpr auto sections = std::to_underlying(rhino_overlay_features_flags_section_fill) | std::to_underlying(rhino_overlay_features_flags_section_boundary);
    const auto flags = std::to_underlying(features);
    const bool combine = (flags & std::to_underlying(rhino_overlay_features_flags_edges)) == 0U || (flags & sections) != 0U;
    CRhinoRenderOverlays overlays{document};
    CRhinoDib layer;
    return values::require(extent.cx > 0 && extent.cy > 0, values::Rhino_error::out_of_range)
        .and_then([&] { return values::require(overlays.CreateOverlays(view, attributes, extent.cx, extent.cy, flags, combine), values::Rhino_error::failed); })
        .and_then([&] { return values::require(overlays.GetOverlay(layer, flags) && layer.IsAllocated(), values::Rhino_error::missing); })
        .and_then([&] { return values::require(layer.Width() == extent.cx && (layer.Height() == extent.cy || layer.Height() == -extent.cy), values::Rhino_error::mismatched); })
        .and_then([&] { return values::require(layer.ColorDepth() == layer_depth, values::Rhino_error::unsupported); })
        .and_then([&] { return use(overlays, std::as_const(layer)); });
}

auto combine_overlay(const rhino_render_overlay& spec, const rhino_pixels& output) -> std::expected<void, values::Rhino_error> {
    const auto [left, top, width, height] = output.region;
    const ON_2iSize extent{spec.width, spec.height};
    const auto lay = [&](CRhinoRenderOverlays& overlays, const CRhinoDib& source) {
        CRhinoDib image{width, height, layer_depth};
        return values::write_dib_pixels(image, std::bind_front(values::copy_pixels, std::cref(output)))
            .and_then([&] { return values::require(overlays.CombineOverlays(source, image), values::Rhino_error::declined); })
            .and_then([&] { return values::read_dib_pixels(image, std::nullopt, std::bind_back(values::copy_pixels, std::cref(output))); });
    };
    const auto lay_part = [&](CRhinoRenderOverlays& overlays, const CRhinoDib& layer) {
        CRhinoDib part{width, height, layer_depth};
        return values::require(part.BitBlt({0, 0, width, height}, layer, {left, top}), values::Rhino_error::declined).and_then([&] { return lay(overlays, part); });
    };
    return values::require_main_thread().and_then([&] {
        return values::build_from(
            [&](const ON_3dmView& view, const CRhinoDoc& document, const CDisplayPipelineAttributes& attributes, rhino_overlay_features_flags features) {
                return values::require(fits(output.region, extent), values::Rhino_error::out_of_range).and_then([&] {
                    return features == rhino_overlay_features_flags_none ? values::all()
                           : width == extent.cx && height == extent.cy   ? with_lines(document, view, attributes, features, extent, lay)
                                                                         : with_lines(document, view, attributes, features, extent, lay_part);
                });
            },
            view_of(spec.view),
            values::document_of(spec.document),
            values::display_attributes_of(spec.mode),
            values::flag_set_of(spec.features));
    });
}

}

auto draw_lines(const CRhinoDoc& document,
    const ON_3dmView& view,
    const CDisplayPipelineAttributes& attributes,
    rhino_overlay_features_flags features,
    const std::function<std::expected<void, values::Rhino_error>(const rhino_pixels&)>& receive) -> std::expected<void, values::Rhino_error> {
    const auto extent = view.m_vp.ScreenPortSize();
    const auto blank = [&] {
        const auto clear = [](const rhino_pixels& pixels) static {
            return values::rows_of(pixels).transform([](auto rows) static { std::ranges::for_each(rows, [](std::span<std::byte> row) static { std::ranges::fill(row, std::byte{}); }); });
        };
        CRhinoDib layer{extent.cx, extent.cy, layer_depth};
        return values::write_dib_pixels(layer, clear).and_then([&] { return values::read_dib_pixels(layer, std::nullopt, receive); });
    };
    const auto drawn = [&](const CRhinoRenderOverlays&, const CRhinoDib& layer) { return values::read_dib_pixels(layer, std::nullopt, receive); };
    return values::require(extent.cx > 0 && extent.cy > 0, values::Rhino_error::out_of_range).and_then([&] {
        return features == rhino_overlay_features_flags_none ? blank() : with_lines(document, view, attributes, features, extent, drawn);
    });
}

extern "C" rhino_status rhino_render_overlay_combine(const rhino_render_overlay* overlay, const rhino_pixels* pixels) noexcept {
    return values::boundary(combine_overlay, values::borrowed(overlay), values::borrowed(pixels));
}

}
