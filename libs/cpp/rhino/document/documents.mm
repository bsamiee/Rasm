#include "documents.h"

#include <cstdint>
#include <expected>
#include <functional>

#include "documents.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/identities.h"
#include "rhino/values/identities.hpp"
#include "rhino/values/threads.hpp"

namespace rhino::document {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto document_at(std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoDoc>, values::Rhino_error> {
    return values::require_main_thread().and_then([serial] { return values::document_of(serial); });
}

auto object_at(const rhino_object& object) -> std::expected<std::reference_wrapper<const CRhinoObject>, values::Rhino_error> {
    return values::require_main_thread().and_then([&object] { return values::object_of(object); });
}

extern "C" rhino_status rhino_documents_read(rhino_documents* documents) noexcept {
    return values::boundary(values::borrowed(documents), [] static {
        return values::require_main_thread().transform(
            [] static { return rhino_documents{.modeless = CRhinoDoc::ModelessUserInterfaceDocSerialNumber(), .target = CRhinoDoc::TargetDocSerialNumber()}; });
    });
}

extern "C" rhino_status rhino_document_close(uint32_t document) noexcept {
    return values::boundary(
        [=] { return document_at(document).and_then([=](const CRhinoDoc& held) { return values::require(held.IsClosing() || CRhinoDoc::CloseDocument(document), values::Rhino_error::declined); }); });
}

}
