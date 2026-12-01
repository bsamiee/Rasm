#include <rhinoSdkPlugInDeclare.h>

#include <bit>
#include <cstdint>
#include <expected>
#include <memory>

#include "scripting/handles.hpp"
#include "scripting/interop.hpp"
#include "scripting/scripting.h"
#include "scripting/session.hpp"

namespace rasm::rhino {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto open_session(std::uint32_t abi, const ON_UUID& product) -> std::expected<std::unique_ptr<RasmRhinoSession>, Refusal> {
    return abi != RASM_RHINO_ABI || RhinoSdkVersion() != RHINO_SDK_VERSION || RhinoSdkServiceRelease() < RHINO_SDK_SERVICE_RELEASE ? std::unexpected{Refusal::Unsupported}
           : ON_UuidIsNil(product) ? std::unexpected{Refusal::Invalid}
                                   : std::expected<std::unique_ptr<RasmRhinoSession>, Refusal>{std::make_unique<RasmRhinoSession>(product)};
}

}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

RasmRhinoStatus rasm_rhino_open(uint32_t abi, RasmRhinoUuid product, RasmRhinoSession* _Nullable* _Nonnull session) noexcept {
    return rasm::rhino::status_of(rasm::rhino::open_session(abi, std::bit_cast<ON_UUID>(product)), *session);
}

void rasm_rhino_close(RasmRhinoSession* _Nonnull session) noexcept { std::default_delete<RasmRhinoSession>{}(session); }
