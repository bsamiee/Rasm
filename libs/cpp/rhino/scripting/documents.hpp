#pragma once

#include <bit>
#include <cstdint>
#include <expected>
#include <functional>

#include "scripting/handles.hpp"
#include "scripting/interop.hpp"
#include "scripting/scripting.h"

namespace rasm::rhino {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto document_of(std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoDoc>, Refusal> {
    CRhinoDoc* const document = CRhinoDoc::FromRuntimeSerialNumber(serial);
    return document == nullptr ? std::unexpected{Refusal::Missing} : std::expected<std::reference_wrapper<CRhinoDoc>, Refusal>{*document};
}

inline auto object_of(const RasmRhinoObject& object) -> std::expected<std::reference_wrapper<const CRhinoObject>, Refusal> {
    const CRhinoObject* const found = CRhinoObject::FromId(object.document, std::bit_cast<ON_UUID>(object.id));
    return found == nullptr ? std::unexpected{Refusal::Missing} : std::expected<std::reference_wrapper<const CRhinoObject>, Refusal>{*found};
}

}
