#include <expected>

#include "rhino/document/document.h"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::document {

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_document_display_material_refs_read(rasm_rhino_object object, void* viewports, void* materials) noexcept {
    return status_of(object_of(object).transform([viewports, materials](const CRhinoObject& found) {
        const ON_SimpleArray<ON_DisplayMaterialRef>& refs = found.Attributes().m_dmref;
        assign_range(*static_cast<ON_SimpleArray<ON_UUID>*>(viewports), refs, &ON_DisplayMaterialRef::m_viewport_id);
        assign_range(*static_cast<ON_SimpleArray<ON_UUID>*>(materials), refs, &ON_DisplayMaterialRef::m_display_material_id);
    }));
}

extern "C" rasm_rhino_status rasm_rhino_document_display_material_ref_remove(rasm_rhino_object object) noexcept {
    return status_of(object_of(object).and_then([](const CRhinoObject& found) {
        CRhinoObjectAttributes changed{found.Attributes()};
        changed.m_dmref.RemoveIf([](const ON_DisplayMaterialRef& ref) { return ON_UuidIsNil(ref.m_viewport_id); });
        return changed.m_dmref.Count() == found.Attributes().m_dmref.Count() ? std::expected<void, Refusal>{}
                                                                             : require(found.Document()->ModifyObjectAttributes(CRhinoObjRef{&found}, changed, TRUE), Refusal::declined);
    }));
}

}
