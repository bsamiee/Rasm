#include "rhino/render/windows/overlays.h"

#include <Accelerate/Accelerate.h>
#include <RhinoSdkRenderOverlays.h>

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <ranges>
#include <utility>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::render {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::array<std::uint8_t, 4> rgba_from_bgra{2U, 1U, 0U, 3U};

static_assert(std::to_underlying(rasm_rhino_overlay_features_points) == std::to_underlying(ROF_POINTS));
static_assert(std::to_underlying(rasm_rhino_overlay_features_lights) == std::to_underlying(ROF_LIGHTS));
static_assert(std::to_underlying(rasm_rhino_overlay_features_mesh_wires) == std::to_underlying(ROF_MESHWIRES));
static_assert(std::to_underlying(rasm_rhino_overlay_features_isocurves) == std::to_underlying(ROF_ISOS));
static_assert(std::to_underlying(rasm_rhino_overlay_features_edges) == std::to_underlying(ROF_EDGES));
static_assert(std::to_underlying(rasm_rhino_overlay_features_text) == std::to_underlying(ROF_TEXT));
static_assert(std::to_underlying(rasm_rhino_overlay_features_curves) == std::to_underlying(ROF_CURVES));
static_assert(std::to_underlying(rasm_rhino_overlay_features_annotations) == std::to_underlying(ROF_ANNOTATIONS));
static_assert(std::to_underlying(rasm_rhino_overlay_features_subd_wires) == std::to_underlying(ROF_SUBDWIRES));
static_assert(std::to_underlying(rasm_rhino_overlay_features_section_fill) == std::to_underlying(ROF_SECTION_FILL));
static_assert(std::to_underlying(rasm_rhino_overlay_features_section_boundary) == std::to_underlying(ROF_SECTION_BOUNDARY));

// --- [OPERATIONS] ----------------------------------------------------------------------

auto copy_overlay(const rasm_rhino_pixels& from, const rasm_rhino_pixels& into, std::invocable<const vImage_Buffer&, const vImage_Buffer&> auto convert) -> std::expected<void, values::Rhino_error> {
    return values::build_from(
        [&](auto sources, auto targets) {
            return values::require(std::ranges::all_of(std::views::zip(sources, targets),
                                       [&](const auto& rows) {
                                           const auto& [source, target] = rows;
                                           const vImage_Buffer read{.data = source.data(), .height = 1U, .width = static_cast<vImagePixelCount>(from.region.width), .rowBytes = source.size()};
                                           const vImage_Buffer written{.data = target.data(), .height = 1U, .width = read.width, .rowBytes = target.size()};
                                           return std::invoke(convert, read, written) == kvImageNoError;
                                       }),
                values::Rhino_error::failed);
        },
        values::rows_of(from),
        values::rows_of(into));
}

auto overlay(const CRhinoDoc& doc, const ON_3dmView& view, const CDisplayPipelineAttributes& attributes, const rasm_rhino_render_overlay& spec, const rasm_rhino_pixels& output)
    -> std::expected<void, values::Rhino_error> {
    const auto [left, top, width, height] = output.region;
    return values::build_from(
        [&](rasm_rhino_overlay_format selected, rasm_rhino_overlay_features mask) {
            const bool coverage = selected == rasm_rhino_overlay_format_coverage;
            const auto flags = std::to_underlying(mask);
            const auto read = coverage ? &CRhinoRenderOverlays::GetOverlayAsAlpha : &CRhinoRenderOverlays::GetOverlay;
            const auto colored = +[](const vImage_Buffer& image, const vImage_Buffer& block) static { return vImagePermuteChannels_ARGB8888(&image, &block, rgba_from_bgra.data(), kvImageDoNotTile); };
            const auto covered = +[](const vImage_Buffer& image, const vImage_Buffer& block) static { return vImageExtractChannel_ARGB8888(&image, &block, rgba_from_bgra.front(), kvImageDoNotTile); };
            const auto shown = [&](CRhinoDib& image, auto convert) { return values::pixels_of(image).and_then([&](const rasm_rhino_pixels& from) { return copy_overlay(from, output, convert); }); };
            CRhinoRenderOverlays overlays{doc};
            CRhinoDib dib;
            const auto combined = [&] {
                CRhinoDib image{width, height, 32};
                return values::pixels_of(image)
                    .and_then([&](const rasm_rhino_pixels& under) { return copy_overlay(output, under, colored); })
                    .and_then([&] { return values::require(overlays.CombineOverlays(dib, image), values::Rhino_error::declined); })
                    .and_then([&] { return shown(image, colored); });
            };
            return values::all(values::require(!spec.combines || !coverage, values::Rhino_error::invalid),
                values::require(output.pixel_size == (coverage ? 1U : 4U), values::Rhino_error::mismatched),
                values::require(left == 0 && top == 0 && width > 0 && height > 0, values::Rhino_error::out_of_range))
                .and_then([&] { return values::require(overlays.CreateOverlays(view, attributes, width, height, flags, true) && (overlays.*read)(dib, flags), values::Rhino_error::declined); })
                .and_then([&] { return values::require(dib.Width() == width && dib.Height() == height, values::Rhino_error::mismatched); })
                .and_then([&] { return spec.combines ? combined() : shown(dib, coverage ? covered : colored); });
        },
        values::enumerator_of(spec.format),
        values::flag_set_of(spec.features));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_render_overlay_read(const rasm_rhino_render_overlay* overlay, const rasm_rhino_pixels* pixels) noexcept {
    return values::boundary(
        [](const rasm_rhino_render_overlay& spec, const rasm_rhino_pixels& output) {
            return values::build_from(
                [&](const ON_3dmView& view, const CRhinoDoc& doc, const DisplayAttrsMgrListDesc& mode) {
                    return values::present(mode.m_pAttrs, values::Rhino_error::missing).and_then([&](const CDisplayPipelineAttributes& attributes) {
                        return render::overlay(doc, view, attributes, spec, output);
                    });
                },
                values::present(static_cast<const ON_3dmView*>(spec.view), values::Rhino_error::invalid),
                values::document_of(spec.document),
                values::present(CRhinoDisplayAttrsMgr::FindDisplayAttrsDesc(std::bit_cast<ON_UUID>(spec.mode)), values::Rhino_error::missing));
        },
        values::borrowed(overlay),
        values::borrowed(pixels));
}

}
