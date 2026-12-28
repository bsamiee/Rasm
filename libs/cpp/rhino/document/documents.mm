#include "documents.h"

#include <cstdint>
#include <expected>
#include <functional>

#include "data/outcomes/borrowed.hpp"
#include "documents.hpp"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/errors.h"
#include "rhino/errors.hpp"
#include "rhino/identities.h"
#include "rhino/identities.hpp"
#include "rhino/threads.hpp"

using data::outcomes::borrowed;

namespace rhino::document {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto document_at(std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoDoc>, values::Rhino_error> {
    return values::require_main_thread().and_then([serial] { return values::document_of(serial); });
}

auto object_at(const rhino_object& object) -> std::expected<std::reference_wrapper<const CRhinoObject>, values::Rhino_error> {
    return values::require_main_thread().and_then([&object] { return values::object_of(object); });
}

extern "C" rhino_status rhino_documents_read(rhino_documents* documents) noexcept {
    return values::boundary(borrowed(documents), [] static {
        return values::require_main_thread().transform(
            [] static { return rhino_documents{.modeless = CRhinoDoc::ModelessUserInterfaceDocSerialNumber(), .target = CRhinoDoc::TargetDocSerialNumber()}; });
    });
}

extern "C" rhino_status rhino_document_close(uint32_t document) noexcept {
    return values::boundary(
        [=] { return document_at(document).and_then([=](const CRhinoDoc& held) { return values::require(held.IsClosing() || CRhinoDoc::CloseDocument(document), values::Rhino_error::declined); }); });
}

}
