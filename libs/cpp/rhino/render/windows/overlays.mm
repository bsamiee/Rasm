#include "rhino/render/windows/overlays.h"

#include <Accelerate/Accelerate.h>
#include <RhinoSdkRenderOverlays.h>

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <ranges>
#include <span>
#include <utility>

#include "rhino/render/windows/channels.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/objects.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/pixels.h"
#include "rhino/values/pixels.hpp"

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

auto copy_overlay(CRhinoDib& dib, std::span<std::uint8_t> pixels, std::size_t stride, std::invocable<const vImage_Buffer&, const vImage_Buffer&> auto convert)
    -> std::expected<void, values::Rhino_error> {
    return values::pixels_of(dib).and_then(values::rows_of).and_then([&](auto rows) {
        return values::require(std::ranges::all_of(std::views::zip(std::views::iota(0UZ), rows),
                                   [&](const auto& entry) {
                                       const auto [row, source] = entry;
                                       const vImage_Buffer image{.data = source.data(), .height = 1U, .width = source.size() / rgba_from_bgra.size(), .rowBytes = source.size()};
                                       const vImage_Buffer block{.data = pixels.subspan(row * stride).data(), .height = 1U, .width = image.width, .rowBytes = stride};
                                       return std::invoke(convert, image, block) == kvImageNoError;
                                   }),
            values::Rhino_error::failed);
    });
}

auto overlay(
    const CRhinoDoc& doc, const ON_3dmView& view, const CDisplayPipelineAttributes& attributes, const rasm_rhino_render_overlay& spec, const rasm_rhino_pixels& buffer, std::span<std::uint8_t> pixels)
    -> std::expected<void, values::Rhino_error> {
    const auto [_, _, width, height] = buffer.region;
    return values::build_from(
        [&](rasm_rhino_overlay_format selected, rasm_rhino_overlay_features mask) {
            const bool coverage = selected == rasm_rhino_overlay_format_coverage;
            return values::require(!spec.combines || !coverage, values::Rhino_error::invalid).and_then([&] { return layout(buffer, {width, height}, coverage ? 1U : 4U); }).and_then([&](int stride) {
                CRhinoRenderOverlays overlays{doc};
                CRhinoDib dib;
                const auto flags = std::to_underlying(mask);
                const auto read = coverage ? &CRhinoRenderOverlays::GetOverlayAsAlpha : &CRhinoRenderOverlays::GetOverlay;
                const auto step = static_cast<std::size_t>(stride);
                const auto colored =
                    +[](const vImage_Buffer& image, const vImage_Buffer& block) static { return vImagePermuteChannels_ARGB8888(&image, &block, rgba_from_bgra.data(), kvImageDoNotTile); };
                const auto covered =
                    +[](const vImage_Buffer& image, const vImage_Buffer& block) static { return vImageExtractChannel_ARGB8888(&image, &block, rgba_from_bgra.front(), kvImageDoNotTile); };
                const auto combine = [&] {
                    CRhinoDib image{width, height, 32};
                    return copy_overlay(image, pixels, step, [](const vImage_Buffer& under, const vImage_Buffer& block) static {
                        return vImagePermuteChannels_ARGB8888(&block, &under, rgba_from_bgra.data(), kvImageDoNotTile);
                    }).and_then([&] {
                          return values::require(overlays.CombineOverlays(dib, image), values::Rhino_error::declined);
                      }).and_then([&] { return copy_overlay(image, pixels, step, colored); });
                };
                return values::require(overlays.CreateOverlays(view, attributes, width, height, flags, true) && (overlays.*read)(dib, flags), values::Rhino_error::declined)
                    .and_then([&] { return values::require(dib.Width() == width && dib.Height() == height, values::Rhino_error::mismatched); })
                    .and_then([&] { return spec.combines ? combine() : copy_overlay(dib, pixels, step, coverage ? covered : colored); });
            });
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
                [&](const ON_3dmView& view, const CRhinoDoc& doc, const DisplayAttrsMgrListDesc& mode, std::span<std::uint8_t> bytes) {
                    return values::present(mode.m_pAttrs, values::Rhino_error::missing).and_then([&](const CDisplayPipelineAttributes& attributes) {
                        return render::overlay(doc, view, attributes, spec, output, bytes);
                    });
                },
                values::present(static_cast<const ON_3dmView*>(spec.view), values::Rhino_error::invalid),
                values::document_of(spec.document),
                values::present(CRhinoDisplayAttrsMgr::FindDisplayAttrsDesc(std::bit_cast<ON_UUID>(spec.mode)), values::Rhino_error::missing),
                values::elements_of(static_cast<std::uint8_t*>(output.data), output.length));
        },
        values::borrowed(overlay),
        values::borrowed(pixels));
}

}
