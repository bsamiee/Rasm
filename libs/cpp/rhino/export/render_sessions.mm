#include <rasm/rhino/export.h>

#include <bit>
#include <cstdint>
#include <expected>

#include "../scripting/handles.hpp"
#include "../scripting/interop.hpp"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace rasm::rhino {

namespace {

auto render_session_document(const ON_UUID& render_session) -> std::expected<std::uint32_t, Refusal> {
    const IRhRdkRenderSession* const found = ::RhRdkFindRenderSession(render_session);
    const unsigned int document = found == nullptr ? 0U : found->RhinoDocSerialNumber();
    return document != 0U ? std::expected<std::uint32_t, Refusal>{document} : std::unexpected{Refusal::Missing};
}

}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

RasmRhinoStatus rasm_rhino_export_render_session_document(RasmRhinoUuid render_session, uint32_t* _Nonnull document) noexcept {
    return rasm::rhino::status_of(rasm::rhino::render_session_document(std::bit_cast<ON_UUID>(render_session)), *document);
}
