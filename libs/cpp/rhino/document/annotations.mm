#include <bit>
#include <expected>
#include <optional>

#include "rhino/document/document.h"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::document {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto usable_layer(const CRhinoDoc& document, const ON_UUID& layer) -> std::expected<ON_UUID, Refusal> {
    const int index = document.m_layer_table.FindLayerFromId(layer, false, false, ON_UNSET_INT_INDEX);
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

auto exchange_dimension_layer(CRhinoDoc& document, const std::optional<ON_UUID>& to) -> std::expected<RasmRhinoUuid, Refusal> {
    return (to ? set_dimension_layer(document, *to) : std::expected<void, Refusal>{}).transform([&document] { return dimension_layer_of(document); });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_document_dimension_layer_exchange(uint32_t document, const RasmRhinoUuid* _Nullable to, RasmRhinoUuid* _Nullable from) noexcept {
    const std::optional<ON_UUID> written = to == nullptr ? std::nullopt : std::optional{std::bit_cast<ON_UUID>(*to)};
    return status_of(document_of(document).and_then([&written](CRhinoDoc& found) { return exchange_dimension_layer(found, written); }).transform([from](const RasmRhinoUuid& layer) {
        if (from != nullptr) {
            *from = layer;
        }
    }));
}

}
