#include <algorithm>
#include <expected>

#include "rhino/document/document.h"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::document {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto remove_display_material(const CRhinoObject& object) -> std::expected<void, Refusal> {
    const ON_SimpleArray<ON_DisplayMaterialRef>& refs = object.Attributes().m_dmref;
    const auto ref = std::ranges::find(refs, ON_nil_uuid, &ON_DisplayMaterialRef::m_viewport_id);
    if (ref == refs.end()) {
        return {};
    }
    CRhinoObjectAttributes changed{object.Attributes()};
    changed.m_dmref.RemoveValue(*ref);
    return object.Document()->ModifyObjectAttributes(CRhinoObjRef{&object}, changed, static_cast<BOOL32>(true)) ? std::expected<void, Refusal>{} : std::unexpected{Refusal::Declined};
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_document_display_materials_read(RasmRhinoObject object, void* _Nonnull viewports, void* _Nonnull materials) noexcept {
    return status_of(object_of(object).transform([viewports, materials](const CRhinoObject& found) {
        const ON_SimpleArray<ON_DisplayMaterialRef>& refs = found.Attributes().m_dmref;
        assign_range(*static_cast<ON_SimpleArray<ON_UUID>*>(viewports), refs, &ON_DisplayMaterialRef::m_viewport_id);
        assign_range(*static_cast<ON_SimpleArray<ON_UUID>*>(materials), refs, &ON_DisplayMaterialRef::m_display_material_id);
    }));
}

extern "C" RasmRhinoStatus rasm_rhino_document_display_material_remove(RasmRhinoObject object) noexcept { return status_of(object_of(object).and_then(remove_display_material)); }

}
