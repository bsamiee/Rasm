#include <expected>
#include <functional>
#include <memory>

#include "rhino/display/display.h"
#include "rhino/display/state.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/session.hpp"

namespace rasm::rhino::display {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto live_attributes_of(const CRhinoDisplayPipeline& pipeline) noexcept -> std::expected<std::reference_wrapper<CDisplayPipelineAttributes>, Refusal> {
    return pipeline.m_pDisplayAttrs == nullptr ? std::unexpected{Refusal::Declined} : std::expected<std::reference_wrapper<CDisplayPipelineAttributes>, Refusal>{*pipeline.m_pDisplayAttrs};
}

auto save_attributes(Pool<std::unique_ptr<CDisplayPipelineAttributes>>& saved, const CRhinoDisplayPipeline& pipeline) -> std::expected<RasmRhinoDisplayAttributes, Refusal> {
    return live_attributes_of(pipeline)
        .and_then([&saved](const CDisplayPipelineAttributes& live) { return saved.add([&live](RasmRhinoHandle) { return std::make_unique<CDisplayPipelineAttributes>(live); }); })
        .transform([](RasmRhinoHandle handle) { return RasmRhinoDisplayAttributes{.handle = handle}; });
}

auto restore_attributes(Pool<std::unique_ptr<CDisplayPipelineAttributes>>& saved, const CRhinoDisplayPipeline& pipeline, RasmRhinoHandle handle) -> std::expected<void, Refusal> {
    return saved.find(handle).and_then([&saved, &pipeline, handle](const std::unique_ptr<CDisplayPipelineAttributes>& held) {
        const auto restored = live_attributes_of(pipeline).transform([&held](CDisplayPipelineAttributes& live) { live = *held; });
        return saved.remove(handle).and_then([&restored] { return restored; });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_display_attributes_save(RasmRhinoSession* _Nonnull session, void* _Nonnull pipeline, RasmRhinoDisplayAttributes* _Nonnull saved) noexcept {
    return status_of(save_attributes(session->display->attributes, *static_cast<const CRhinoDisplayPipeline*>(pipeline)), *saved);
}

extern "C" RasmRhinoStatus rasm_rhino_display_attributes_restore(RasmRhinoSession* _Nonnull session, void* _Nonnull pipeline, RasmRhinoDisplayAttributes saved) noexcept {
    return status_of(restore_attributes(session->display->attributes, *static_cast<const CRhinoDisplayPipeline*>(pipeline), saved.handle));
}

}
