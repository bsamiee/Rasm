#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <expected>

#include "rhino/document/document.h"
#include "rhino/runtime/boundary.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::document {

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_document_display_material_refs_read(rasm_rhino_object object, void* viewports, void* materials) noexcept {
    return boundary([object, viewports, materials] {
        return build_from(
            [](ON_SimpleArray<ON_UUID>& viewport_out, ON_SimpleArray<ON_UUID>& material_out, const CRhinoObject& found) {
                const ON_SimpleArray<ON_DisplayMaterialRef>& refs = found.Attributes().m_dmref;
                return build_from(
                    [&viewport_out, &material_out](ON_SimpleArray<ON_UUID> next_viewports, ON_SimpleArray<ON_UUID> next_materials) {
                        viewport_out = std::move(next_viewports);
                        material_out = std::move(next_materials);
                    },
                    simple_array_of(refs, &ON_DisplayMaterialRef::m_viewport_id),
                    simple_array_of(refs, &ON_DisplayMaterialRef::m_display_material_id));
            },
            present(static_cast<ON_SimpleArray<ON_UUID>*>(viewports), Refusal::invalid),
            present(static_cast<ON_SimpleArray<ON_UUID>*>(materials), Refusal::invalid),
            object_of(object));
    });
}

extern "C" rasm_rhino_status rasm_rhino_document_display_material_ref_remove(rasm_rhino_object object) noexcept {
    return boundary([object] {
        return object_of(object).and_then([](const CRhinoObject& found) {
            CRhinoObjectAttributes changed{found.Attributes()};
            changed.m_dmref.RemoveIf([](const ON_DisplayMaterialRef& ref) { return ON_UuidIsNil(ref.m_viewport_id); });
            return changed.m_dmref.Count() == found.Attributes().m_dmref.Count() ? std::expected<void, Refusal>{}
                                                                                 : present(found.Document(), Refusal::missing).and_then([&found, &changed](CRhinoDoc& document) {
                                                                                       return require(document.ModifyObjectAttributes(CRhinoObjRef{&found}, changed, TRUE), Refusal::declined);
                                                                                   });
        });
    });
}

}
