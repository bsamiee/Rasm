#include <rasm/rhino/display.h>

#include <expected>
#include <functional>

#include "../scripting/handles.hpp"
#include "../scripting/session.hpp"
#include "state.hpp"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace rasm::rhino {

namespace {

auto live_attributes_of(CRhinoDisplayPipeline& pipeline) noexcept -> std::expected<std::reference_wrapper<CDisplayPipelineAttributes>, Refusal> {
    return pipeline.m_pDisplayAttrs == nullptr ? std::unexpected{Refusal::Declined} : std::expected<std::reference_wrapper<CDisplayPipelineAttributes>, Refusal>{*pipeline.m_pDisplayAttrs};
}

auto save_attributes(Pool<CDisplayPipelineAttributes>& saved, CRhinoDisplayPipeline& pipeline) -> std::expected<RasmRhinoDisplayAttributes, Refusal> {
    return live_attributes_of(pipeline)
        .and_then([&saved](const CDisplayPipelineAttributes& live) { return saved.add([&live](RasmRhinoHandle) { return CDisplayPipelineAttributes{live}; }); })
        .transform([](RasmRhinoHandle handle) { return RasmRhinoDisplayAttributes{.handle = handle}; });
}

auto restore_attributes(Pool<CDisplayPipelineAttributes>& saved, CRhinoDisplayPipeline& pipeline, RasmRhinoHandle handle) -> std::expected<void, Refusal> {
    return saved.find(handle).and_then([&saved, &pipeline, handle](const CDisplayPipelineAttributes& held) {
        const auto restored = live_attributes_of(pipeline).transform([&held](CDisplayPipelineAttributes& live) { live = held; });
        return saved.remove(handle).and_then([&restored] { return restored; });
    });
}

}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

RasmRhinoStatus rasm_rhino_display_attributes_save(RasmRhinoSession* _Nonnull session, void* _Nonnull pipeline, RasmRhinoDisplayAttributes* _Nonnull saved) noexcept {
    return rasm::rhino::status_of(rasm::rhino::save_attributes(session->display.attributes, *static_cast<CRhinoDisplayPipeline*>(pipeline)), *saved);
}

RasmRhinoStatus rasm_rhino_display_attributes_restore(RasmRhinoSession* _Nonnull session, void* _Nonnull pipeline, RasmRhinoDisplayAttributes saved) noexcept {
    return rasm::rhino::status_of(rasm::rhino::restore_attributes(session->display.attributes, *static_cast<CRhinoDisplayPipeline*>(pipeline), saved.handle));
}
