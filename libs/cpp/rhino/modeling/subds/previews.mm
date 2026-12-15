#include "rhino/modeling/subds/previews.h"

#include <functional>
#include <optional>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.hpp"
#include "rhino/values/objects.h"
#include "rhino/values/objects.hpp"
#include "rhino/values/outcomes.hpp"

namespace rhino::modeling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto show_subd(const CRhinoSubDObject& target, CRhinoDoc& doc, std::optional<std::reference_wrapper<const ON_SubD>> geometry) -> void {
    const auto dynamic_preview = [&] {
        ON_SubDRef held;
        const auto& _ = held.CopySubD(geometry->get());
        target.SetDynamicDisplayForExperts(held);
    };
    geometry ? dynamic_preview() : target.ClearDynamicDisplayForExperts();
    doc.Regen();
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_subd_preview_set(rasm_rhino_object object, const void* _Nullable staged) noexcept {
    return values::boundary([=] {
        return values::require(values::on_main_thread(), values::Rhino_error::declined).and_then([=] {
            return values::build_from(show_subd,
                values::object_of(object).and_then([](const CRhinoObject& found) static { return values::as<CRhinoSubDObject>(found); }),
                values::document_of(object.document),
                values::decode_optional(values::borrowed(static_cast<const ON_Object*>(staged)), [](const ON_Object& lent) static { return values::as<ON_SubD>(lent); }));
        });
    });
}

}
