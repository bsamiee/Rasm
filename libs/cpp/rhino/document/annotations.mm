#include <bit>
#include <expected>
#include <optional>

#include "rhino/document/document.h"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/interop.hpp"

namespace rasm::rhino::document {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto layer_of(const CRhinoDoc& document, const ON_UUID& layer) -> std::expected<ON_UUID, Refusal> {
    const int index = document.m_layer_table.FindLayerFromId(layer, false, false, ON_UNSET_INT_INDEX);
    if (index == ON_UNSET_INT_INDEX) {
        return std::unexpected{Refusal::Missing};
    }
    const CRhinoLayer& found = document.m_layer_table[index];
    return found.IsDeleted() ? std::unexpected{Refusal::Missing} : found.IsReference() ? std::unexpected{Refusal::Invalid} : std::expected<ON_UUID, Refusal>{layer};
}

auto dimension_layer_of(const CRhinoDoc& document) -> std::expected<RasmRhinoUuid, Refusal> {
    const CRhinoDocProperties& properties = document.Properties();
    return (properties.UseDimensionLayer() ? layer_of(document, properties.DimensionLayerId()) : std::unexpected{Refusal::Declined})
        .transform([](const ON_UUID& layer) { return std::bit_cast<RasmRhinoUuid>(layer); })
        .transform_error([](Refusal) { return Refusal::Declined; });
}

auto set_dimension_layer(CRhinoDoc& document, const std::optional<ON_UUID>& layer) -> std::expected<void, Refusal> {
    CRhinoDocProperties& properties = document.Properties();
    const auto chosen = layer ? layer_of(document, *layer) : std::expected<ON_UUID, Refusal>{properties.DimensionLayerId()};
    return chosen.transform([&properties, enabled = layer.has_value()](const ON_UUID& id) { properties.SetUseDimensionLayer(enabled, id); });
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
