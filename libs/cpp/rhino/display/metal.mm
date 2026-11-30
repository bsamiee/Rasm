#include <rasm/rhino/display.h>

#include <expected>

#include "../scripting/handles.hpp"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace rasm::rhino {

namespace {

auto metal_of(CRhinoDisplayPipeline& pipeline) -> std::expected<RasmRhinoMetal, Refusal> {
    const id<MTLDevice> device = pipeline.GetMetalDevice();
    const id<MTLCommandQueue> queue = pipeline.GetMetalCommandQueue();
    return device == nil || queue == nil ? std::unexpected{Refusal::Unsupported}
                                         : std::expected<RasmRhinoMetal, Refusal>{RasmRhinoMetal{.device = (__bridge void*)device, .queue = (__bridge void*)queue}};
}

}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

RasmRhinoStatus rasm_rhino_display_metal(void* _Nonnull pipeline, RasmRhinoMetal* _Nonnull metal) noexcept {
    return rasm::rhino::status_of(rasm::rhino::metal_of(*static_cast<CRhinoDisplayPipeline*>(pipeline)), *metal);
}
