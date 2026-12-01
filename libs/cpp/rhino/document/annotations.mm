#include <bit>
#include <expected>
#include <optional>

#include "document/document.h"
#include "runtime/handles.hpp"
#include "runtime/interop.hpp"

namespace rasm::rhino::document {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto dimension_layer(const CRhinoDoc& document) -> std::expected<RasmRhinoUuid, Refusal> {
    const auto& properties = document.Properties();
    const auto layer = properties.DimensionLayerId();
    return properties.UseDimensionLayer() && !ON_UuidIsNil(layer) ? std::expected<RasmRhinoUuid, Refusal>{std::bit_cast<RasmRhinoUuid>(layer)} : std::unexpected{Refusal::Declined};
}

auto annotation_layer(const CRhinoDoc& document, const ON_UUID& layer) -> std::expected<ON_UUID, Refusal> {
    const auto index = document.m_layer_table.FindLayerFromId(layer, false, false, ON_UNSET_INT_INDEX);
    return index == ON_UNSET_INT_INDEX ? std::unexpected{Refusal::Missing} : document.m_layer_table[index].IsReference() ? std::unexpected{Refusal::Invalid} : std::expected<ON_UUID, Refusal>{layer};
}

auto set_dimension_layer(CRhinoDoc& document, const std::optional<ON_UUID>& layer) -> std::expected<void, Refusal> {
    auto& properties = document.Properties();
    const auto chosen = layer ? annotation_layer(document, *layer) : std::expected<ON_UUID, Refusal>{properties.DimensionLayerId()};
    return chosen.transform([&properties, enabled = layer.has_value()](const ON_UUID& id) { properties.SetUseDimensionLayer(enabled, id); });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_document_dimension_layer_read(uint32_t document, RasmRhinoUuid* _Nonnull layer) noexcept {
    return status_of(document_of(document).and_then(dimension_layer), *layer);
}

extern "C" RasmRhinoStatus rasm_rhino_document_dimension_layer_set(uint32_t document, const RasmRhinoUuid* _Nullable layer) noexcept {
    const auto chosen = layer == nullptr ? std::optional<ON_UUID>{} : std::optional{std::bit_cast<ON_UUID>(*layer)};
    return status_of(document_of(document).and_then([&chosen](CRhinoDoc& found) { return set_dimension_layer(found, chosen); }));
}

}
