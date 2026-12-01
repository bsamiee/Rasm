#include <bit>
#include <cstdint>
#include <expected>
#include <functional>

#include "rhino/render/render.h"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/interop.hpp"

namespace rasm::rhino::render {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto find_session(const ON_UUID& render_session) -> std::expected<std::reference_wrapper<const IRhRdkRenderSession>, Refusal> {
    const IRhRdkRenderSession* const found = ::RhRdkFindRenderSession(render_session);
    return found == nullptr ? std::unexpected{Refusal::Missing} : std::expected<std::reference_wrapper<const IRhRdkRenderSession>, Refusal>{*found};
}

auto read_document(const IRhRdkRenderSession& session) -> std::expected<std::uint32_t, Refusal> {
    const unsigned int document = session.RhinoDocSerialNumber();
    return document == CRhinoDoc::NullRuntimeSerialNumber ? std::unexpected{Refusal::Declined} : std::expected<std::uint32_t, Refusal>{document};
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_render_session_document_read(RasmRhinoUuid render_session, uint32_t* _Nonnull document) noexcept {
    return status_of(find_session(std::bit_cast<ON_UUID>(render_session)).and_then(read_document), *document);
}

}
