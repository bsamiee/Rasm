#include <expected>
#include <functional>
#include <memory>

#include "rhino/display/display.h"
#include "rhino/runtime/status.hpp"

// --- [SERVICES] ------------------------------------------------------------------------

struct RasmRhinoDisplayAttributes {
    CDisplayPipelineAttributes attributes;
};

namespace rasm::rhino::display {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto attributes_of(const CRhinoDisplayPipeline& pipeline) noexcept -> std::expected<std::reference_wrapper<CDisplayPipelineAttributes>, Refusal> {
    return pipeline.m_pDisplayAttrs == nullptr ? std::unexpected{Refusal::Declined} : std::expected<std::reference_wrapper<CDisplayPipelineAttributes>, Refusal>{*pipeline.m_pDisplayAttrs};
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_display_attributes_save(const void* _Nonnull pipeline, RasmRhinoDisplayAttributes* _Nullable* _Nonnull saved) noexcept {
    return status_of(
        attributes_of(*static_cast<const CRhinoDisplayPipeline*>(pipeline)).transform([](const CDisplayPipelineAttributes& live) { return std::make_unique<RasmRhinoDisplayAttributes>(live); }),
        *saved);
}

extern "C" RasmRhinoStatus rasm_rhino_display_attributes_restore(void* _Nonnull pipeline, RasmRhinoDisplayAttributes* _Nonnull saved) noexcept {
    const std::unique_ptr<const RasmRhinoDisplayAttributes> adopted{saved};
    return status_of(attributes_of(*static_cast<const CRhinoDisplayPipeline*>(pipeline)).transform([&adopted](CDisplayPipelineAttributes& live) { live = adopted->attributes; }));
}

}
