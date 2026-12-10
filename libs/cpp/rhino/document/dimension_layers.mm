#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <bit>
#include <expected>

#include "rhino/document/document.h"
#include "rhino/runtime/boundary.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::document {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto dimension_layer_of(const CRhinoDoc& document, const ON_UUID& layer) -> std::expected<ON_UUID, Refusal> {
    const int index = document.m_layer_table.FindLayerFromId(layer, false, false, ON_UNSET_INT_INDEX);
    return index == ON_UNSET_INT_INDEX ? std::unexpected{Refusal::missing} : document.m_layer_table[index].IsReference() ? std::unexpected{Refusal::invalid} : std::expected<ON_UUID, Refusal>{layer};
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_document_dimension_layer_read(uint32_t document, rasm_rhino_uuid* layer) noexcept {
    return boundary(borrowed(layer), [document] {
        return document_of(document).transform([](const CRhinoDoc& found) {
            const CRhinoDocProperties& properties = found.Properties();
            return std::bit_cast<rasm_rhino_uuid>(properties.UseDimensionLayer() ? dimension_layer_of(found, properties.DimensionLayerId()).value_or(ON_nil_uuid) : ON_nil_uuid);
        });
    });
}

extern "C" rasm_rhino_status rasm_rhino_document_dimension_layer_set(uint32_t document, rasm_rhino_uuid layer) noexcept {
    return boundary([document, layer] {
        return document_of(document).and_then([decoded = std::bit_cast<ON_UUID>(layer)](CRhinoDoc& found) {
            CRhinoDocProperties& properties = found.Properties();
            const bool used = !ON_UuidIsNil(decoded);
            return (used ? dimension_layer_of(found, decoded) : std::expected<ON_UUID, Refusal>{properties.DimensionLayerId()}).transform([&properties, used](const ON_UUID& kept) {
                properties.SetUseDimensionLayer(used, kept);
            });
        });
    });
}

}
