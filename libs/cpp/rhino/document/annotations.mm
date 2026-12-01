#include <bit>
#include <expected>

#include "rhino/document/document.h"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::document {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto usable_layer(const CRhinoDoc& document, const ON_UUID& layer) -> std::expected<ON_UUID, Refusal> {
    const int index = document.m_layer_table.FindLayerFromId(layer, true, false, ON_UNSET_INT_INDEX);
    return index == ON_UNSET_INT_INDEX ? std::unexpected{Refusal::Missing} : document.m_layer_table[index].IsReference() ? std::unexpected{Refusal::Invalid} : std::expected<ON_UUID, Refusal>{layer};
}

auto dimension_layer_of(const CRhinoDoc& document) -> RasmRhinoUuid {
    const CRhinoDocProperties& properties = document.Properties();
    return std::bit_cast<RasmRhinoUuid>(properties.UseDimensionLayer() ? usable_layer(document, properties.DimensionLayerId()).value_or(ON_nil_uuid) : ON_nil_uuid);
}

auto set_dimension_layer(CRhinoDoc& document, const ON_UUID& layer) -> std::expected<void, Refusal> {
    CRhinoDocProperties& properties = document.Properties();
    const bool used = !ON_UuidIsNil(layer);
    return (used ? usable_layer(document, layer) : std::expected<ON_UUID, Refusal>{properties.DimensionLayerId()}).transform([&properties, used](const ON_UUID& kept) {
        properties.SetUseDimensionLayer(used, kept);
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_document_dimension_layer_read(uint32_t document, RasmRhinoUuid* _Nonnull layer) noexcept {
    return status_of(document_of(document).transform(dimension_layer_of), *layer);
}

extern "C" RasmRhinoStatus rasm_rhino_document_dimension_layer_set(uint32_t document, RasmRhinoUuid layer) noexcept {
    return status_of(document_of(document).and_then([&layer](CRhinoDoc& found) { return set_dimension_layer(found, std::bit_cast<ON_UUID>(layer)); }));
}

}
