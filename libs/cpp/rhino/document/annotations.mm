#include <bit>
#include <expected>
#include <optional>

#include "rhino/document/document.h"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::document {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto check_layer(const CRhinoDoc& document, const ON_UUID& layer) -> std::expected<void, Refusal> {
    const int index = document.m_layer_table.FindLayerFromId(layer, false, false, ON_UNSET_INT_INDEX);
    return index == ON_UNSET_INT_INDEX ? std::unexpected{Refusal::Missing} : document.m_layer_table[index].IsReference() ? std::unexpected{Refusal::Invalid} : std::expected<void, Refusal>{};
}

auto dimension_layer_of(const CRhinoDoc& document) -> std::expected<RasmRhinoUuid, Refusal> {
    const CRhinoDocProperties& properties = document.Properties();
    const ON_UUID layer = properties.DimensionLayerId();
    return properties.UseDimensionLayer() && check_layer(document, layer) ? std::expected<RasmRhinoUuid, Refusal>{std::bit_cast<RasmRhinoUuid>(layer)} : std::unexpected{Refusal::Declined};
}

auto set_dimension_layer(CRhinoDoc& document, const std::optional<ON_UUID>& layer) -> std::expected<void, Refusal> {
    CRhinoDocProperties& properties = document.Properties();
    return (layer ? check_layer(document, *layer) : std::expected<void, Refusal>{}).transform([&properties, &layer] {
        properties.SetUseDimensionLayer(layer.has_value(), layer.value_or(properties.DimensionLayerId()));
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_document_dimension_layer_read(uint32_t document, RasmRhinoUuid* _Nonnull layer) noexcept {
    return status_of(document_of(document).and_then(dimension_layer_of), *layer);
}

extern "C" RasmRhinoStatus rasm_rhino_document_dimension_layer_set(uint32_t document, const RasmRhinoUuid* _Nullable layer) noexcept {
    const auto chosen = layer == nullptr ? std::optional<ON_UUID>{} : std::optional{std::bit_cast<ON_UUID>(*layer)};
    return status_of(document_of(document).and_then([&chosen](CRhinoDoc& found) { return set_dimension_layer(found, chosen); }));
}

}
