#include <algorithm>
#include <bit>
#include <expected>
#include <ranges>
#include <vector>

#include "rhino/document/document.h"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::document {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto display_material_refs_of(const CRhinoObject& object) -> std::vector<ON_DisplayMaterialRef> {
    return object.Attributes().m_dmref | std::views::filter([](const ON_DisplayMaterialRef& ref) { return ref.m_display_material_id != ON_DisplayMaterialRef::m_invisible_in_detail_id; })
           | std::ranges::to<std::vector>();
}

auto remove_display_material(const CRhinoObject& object, const ON_UUID& viewport) -> std::expected<void, Refusal> {
    const std::vector<ON_DisplayMaterialRef> refs = display_material_refs_of(object);
    const auto ref = std::ranges::find(refs, viewport, &ON_DisplayMaterialRef::m_viewport_id);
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
    return status_of(object_of(object).transform(display_material_refs_of).transform([viewports, materials](const std::vector<ON_DisplayMaterialRef>& refs) {
        assign_range(*static_cast<ON_SimpleArray<ON_UUID>*>(viewports), refs, &ON_DisplayMaterialRef::m_viewport_id);
        assign_range(*static_cast<ON_SimpleArray<ON_UUID>*>(materials), refs, &ON_DisplayMaterialRef::m_display_material_id);
    }));
}

extern "C" RasmRhinoStatus rasm_rhino_document_display_material_remove(RasmRhinoObject object, RasmRhinoUuid viewport) noexcept {
    return status_of(object_of(object).and_then([viewport](const CRhinoObject& found) { return remove_display_material(found, std::bit_cast<ON_UUID>(viewport)); }));
}

}
