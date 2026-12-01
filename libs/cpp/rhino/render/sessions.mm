#include <bit>
#include <cstdint>
#include <expected>
#include <optional>

#include "render/render.h"
#include "runtime/handles.hpp"
#include "runtime/interop.hpp"

namespace rasm::rhino::render {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto render_session_document(const ON_UUID& render_session) -> std::expected<std::uint32_t, Refusal> {
    const IRhRdkRenderSession* const found = ::RhRdkFindRenderSession(render_session);
    const std::optional<unsigned int> document = found == nullptr ? std::nullopt : std::optional{found->RhinoDocSerialNumber()};
    return document && *document != CRhinoDoc::NullRuntimeSerialNumber ? std::expected<std::uint32_t, Refusal>{*document} : std::unexpected{Refusal::Missing};
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_render_session_document_read(RasmRhinoUuid render_session, uint32_t* _Nonnull document) noexcept {
    return status_of(render_session_document(std::bit_cast<ON_UUID>(render_session)), *document);
}

}
