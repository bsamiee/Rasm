#include <rhinoSdkPlugInDeclare.h>

#include <bit>
#include <cstdint>
#include <expected>
#include <memory>

#include "rhino/display/state.hpp"
#include "rhino/events/state.hpp"
#include "rhino/input/state.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/session.hpp"
#include "rhino/ui/state.hpp"
#include "rhino/widgets/state.hpp"

namespace rasm::rhino::runtime {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto open_session(std::uint64_t face_digest, const ON_UUID& product) -> std::expected<std::unique_ptr<RasmRhinoSession>, Refusal> {
    return face_digest != RASM_RHINO_FACE_DIGEST || RhinoSdkVersion() != RHINO_SDK_VERSION || RhinoSdkServiceRelease() < RHINO_SDK_SERVICE_RELEASE ? std::unexpected{Refusal::Unsupported}
           : ON_UuidIsNil(product) ? std::unexpected{Refusal::Invalid}
                                   : std::expected<std::unique_ptr<RasmRhinoSession>, Refusal>{std::make_unique<RasmRhinoSession>(RasmRhinoSession{
                                         .widgets = std::make_shared<widgets::State>(product),
                                         .input = std::make_shared<input::State>(),
                                         .ui = std::make_shared<ui::State>(),
                                         .events = std::make_unique<events::State>(product),
                                         .display = std::make_unique<display::State>(),
                                     })};
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_open(uint64_t face_digest, RasmRhinoUuid product, RasmRhinoSession* _Nullable* _Nonnull session) noexcept {
    return status_of(open_session(face_digest, std::bit_cast<ON_UUID>(product)), *session);
}

extern "C" void rasm_rhino_close(RasmRhinoSession* _Nonnull session) noexcept { const std::unique_ptr<RasmRhinoSession> adopted{session}; }

}
