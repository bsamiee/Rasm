#include "rhino/viewport/frames/images.h"

#include <magic_enum/magic_enum.hpp>

#include <array>
#include <concepts>
#include <expected>
#include <functional>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::viewport {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto read_image(CRhinoDisplayPipeline& pipeline, const rasm_rhino_frame_image& image, const rasm_rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    CRhinoDib drawn;
    const auto filled = [&drawn](bool answered) { return values::require(answered, values::Rhino_error::declined).transform([&drawn] { return std::ref(drawn); }); };
    const auto masked = [&](std::predicate<const CDisplayPipelineAttributes&> auto fill) {
        return values::present(static_cast<const CDisplayPipelineAttributes*>(image.attributes), values::Rhino_error::invalid).and_then([&](const CDisplayPipelineAttributes& attributes) {
            return values::require(image.width > 0 && image.height > 0 && image.scale >= 1, values::Rhino_error::out_of_range).and_then([&] { return filled(std::invoke(fill, attributes)); });
        });
    };
    return values::visit_enumerator(image.kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rasm_rhino_frame_image_kind_depth>) { return filled(pipeline.CopyDepthBufferTo(drawn, true, image.inverts_depth)); },
            [&](magic_enum::enum_constant<rasm_rhino_frame_image_kind_selection>) {
                return values::require(pipeline.CreateSelectionMap(), values::Rhino_error::declined).and_then([&pipeline] {
                    return values::present(pipeline.GetSelectionMap(), values::Rhino_error::declined);
                });
            },
            [&](magic_enum::enum_constant<rasm_rhino_frame_image_kind_wires_alpha>) {
                return masked([&](const CDisplayPipelineAttributes& attributes) {
                    return pipeline.GetWiresAlphaMask(drawn, image.width, image.height, attributes, image.scale, values::color_of(image.mask), values::color_of(image.background));
                });
            },
            [&](magic_enum::enum_constant<rasm_rhino_frame_image_kind_objects_alpha>) {
                return masked([&](const CDisplayPipelineAttributes& attributes) {
                    return pipeline.GetObjectsAlphaMask(drawn, image.width, image.height, attributes, values::color_of(image.mask), values::color_of(image.background));
                });
            },
            [&](magic_enum::enum_constant<rasm_rhino_frame_image_kind_wires>) {
                return masked(
                    [&](const CDisplayPipelineAttributes& attributes) { return pipeline.GetWiresMask(drawn, image.width, image.height, attributes, image.scale, values::color_of(image.background)); });
            },
            [&](magic_enum::enum_constant<rasm_rhino_frame_image_kind_specular>) {
                return masked([&](const CDisplayPipelineAttributes& attributes) { return pipeline.GetSpecularMask(drawn, image.width, image.height, attributes, image.ignores_transparency); });
            }
        })
        .and_then(values::pixels_of)
        .transform([&receiver](const rasm_rhino_pixels& block) { values::deliver(receiver, std::array{block}); });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_frame_image_read(void* pipeline, const rasm_rhino_frame_image* image, rasm_rhino_rows pixels) noexcept {
    return values::boundary([&pixels](CRhinoDisplayPipeline& target, const rasm_rhino_frame_image& stated) { return read_image(target, stated, pixels); },
        values::borrowed(static_cast<CRhinoDisplayPipeline*>(pipeline)),
        values::borrowed(image));
}

}
