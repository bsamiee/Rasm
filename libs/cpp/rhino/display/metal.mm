#include <expected>

#include "rhino/display/display.h"
#include "rhino/runtime/handles.hpp"

namespace rasm::rhino::display {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto metal_of(CRhinoDisplayPipeline& pipeline) -> std::expected<RasmRhinoMetal, Refusal> {
    const id<MTLDevice> device = pipeline.GetMetalDevice();
    const id<MTLCommandQueue> queue = pipeline.GetMetalCommandQueue();
    return device == nil || queue == nil ? std::unexpected{Refusal::Unsupported}
                                         : std::expected<RasmRhinoMetal, Refusal>{RasmRhinoMetal{.device = (__bridge void*)device, .queue = (__bridge void*)queue}};
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_display_metal_read(void* _Nonnull pipeline, RasmRhinoMetal* _Nonnull metal) noexcept {
    return status_of(metal_of(*static_cast<CRhinoDisplayPipeline*>(pipeline)), *metal);
}

}
