#include <expected>

#include "rhino/display/display.h"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::display {

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_display_metal_command_queue_read(void* _Nonnull pipeline, void* _Nullable* _Nonnull command_queue) noexcept {
    const id<MTLCommandQueue> queue = static_cast<CRhinoDisplayPipeline*>(pipeline)->GetMetalCommandQueue();
    return status_of(queue == nil ? std::unexpected{Refusal::Unsupported} : std::expected<void*, Refusal>{(__bridge void*)queue}, *command_queue);
}

}
