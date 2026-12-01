#include <bit>
#include <expected>
#include <optional>

#include "document/document.h"
#include "runtime/handles.hpp"
#include "runtime/interop.hpp"

namespace rasm::rhino::document {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto display_material_ref_of(const ON_3dmObjectAttributes& attributes, const ON_UUID& viewport) -> std::optional<ON_DisplayMaterialRef> {
    const auto search = [&viewport] {
        ON_DisplayMaterialRef ref;
        ref.m_viewport_id = viewport;
        return ref;
    }();
    ON_DisplayMaterialRef found;
    return attributes.FindDisplayMaterialRef(search, &found) && found.m_viewport_id == viewport ? std::optional{found} : std::nullopt;
}

auto without(const CRhinoObjectAttributes& attributes, const ON_DisplayMaterialRef& ref) -> CRhinoObjectAttributes {
    CRhinoObjectAttributes changed{attributes};
    changed.m_dmref.RemoveValue(ref);
    return changed;
}

auto display_material(const CRhinoObject& object, const ON_UUID& viewport) -> std::expected<RasmRhinoUuid, Refusal> {
    const auto ref = display_material_ref_of(object.Attributes(), viewport);
    return ref ? std::expected<RasmRhinoUuid, Refusal>{std::bit_cast<RasmRhinoUuid>(ref->m_display_material_id)} : std::unexpected{Refusal::Declined};
}

auto remove_display_material(CRhinoDoc& document, const CRhinoObject& object, const ON_UUID& viewport) -> std::expected<void, Refusal> {
    const std::optional<ON_DisplayMaterialRef> ref = display_material_ref_of(object.Attributes(), viewport);
    return !ref || document.ModifyObjectAttributes(CRhinoObjRef{&object}, without(object.Attributes(), *ref), static_cast<BOOL32>(true)) ? std::expected<void, Refusal>{}
                                                                                                                                         : std::unexpected{Refusal::Declined};
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_document_display_material_read(RasmRhinoObject object, RasmRhinoUuid viewport, RasmRhinoUuid* _Nonnull material) noexcept {
    return status_of(object_of(object).and_then([viewport](const CRhinoObject& found) { return display_material(found, std::bit_cast<ON_UUID>(viewport)); }), *material);
}

extern "C" RasmRhinoStatus rasm_rhino_document_display_material_remove(RasmRhinoObject object, RasmRhinoUuid viewport) noexcept {
    return status_of(document_of(object.document).and_then([&object, viewport](CRhinoDoc& document) {
        return object_of(object).and_then([&document, viewport](const CRhinoObject& found) { return remove_display_material(document, found, std::bit_cast<ON_UUID>(viewport)); });
    }));
}

}
