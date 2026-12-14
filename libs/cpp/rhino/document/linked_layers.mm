#include <algorithm>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/document/document.h"

namespace rasm::rhino::document {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto look_of(const ON_Layer& layer) -> rasm_rhino_layer_look {
    return {
        .color = {.argb = argb_of(layer.Color()) | 0xFF000000U},
        .linetype_index = layer.LinetypeIndex(),
        .visible = static_cast<std::uint8_t>(layer.IsVisible()),
        .reserved = {},
    };
}

auto layers_of(const CRhinoLayerTable& table, const ON_ReferencedComponentSettings& settings) -> std::vector<rasm_rhino_linked_layer> {
    std::vector<rasm_rhino_linked_layer> rows;
    rows.reserve(static_cast<std::size_t>(table.LayerCount()));
    rows.append_range(std::views::indices(table.LayerCount())
                      | std::views::transform([&table](int index) -> const CRhinoLayer& { return table[index]; })
                      | std::views::filter([](const CRhinoLayer& layer) static { return !layer.IsDeleted(); })
                      | std::views::transform([&settings](const ON_Layer& current) {
                            return borrowed(settings.FindReferenceFileLayer(current.Id())).transform([&current](const ON_Layer& original) {
                                return rasm_rhino_linked_layer{.id = std::bit_cast<rasm_rhino_uuid>(current.Id()), .authored = look_of(original), .current = look_of(current)};
                            });
                        })
                      | std::views::join);
    return rows;
}

auto definition_index(const CRhinoInstanceDefinitionTable& table, rasm_rhino_uuid id) -> std::expected<int, Refusal> {
    const int found = table.FindInstanceDefinition(std::bit_cast<ON_UUID>(id), true);
    return found >= 0 ? std::expected<int, Refusal>{found} : std::unexpected{Refusal::missing};
}

auto reference_settings(const CRhinoInstanceDefinition& definition, std::span<const rasm_rhino_uuid> path) -> std::optional<const ON_ReferencedComponentSettings&> {
    return std::ranges::fold_left(path, borrowed(definition.LinkedIdefReferenceComponentSettings()), [](auto parent, rasm_rhino_uuid id) static {
        return parent.and_then([id](const ON_ReferencedComponentSettings& held) { return borrowed(held.NestedLinkedIdefSettings(std::bit_cast<ON_UUID>(id))); });
    });
}

auto linked_layers(const CRhinoDoc& doc, std::span<const rasm_rhino_uuid> path, rasm_rhino_uuid id) -> std::expected<std::vector<rasm_rhino_linked_layer>, Refusal> {
    const auto& table = doc.m_instance_definition_table;
    return definition_index(table, id).and_then([&table](int index) { return present(table[index], Refusal::missing); }).and_then([&](const CRhinoInstanceDefinition& definition) {
        const auto settings = reference_settings(definition, path);
        return require(settings.has_value() || path.empty(), Refusal::missing).transform([&] { return settings ? layers_of(doc.m_layer_table, *settings) : std::vector<rasm_rhino_linked_layer>{}; });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_document_linked_layers_read(uint32_t document,
    rasm_rhino_uuid definition,
    const rasm_rhino_uuid* _Nullable nested,
    size_t count,
    void* context,
    void (*receive)(void*, const rasm_rhino_linked_layer* _Nullable, size_t)) noexcept {
    return boundary(
        [=](auto& deliver) {
            return build_from(std::bind_back(linked_layers, definition), document_of(document), elements_of(nested, count)).transform([&](const auto& rows) {
                deliver(context, rows.data(), rows.size());
            });
        },
        borrowed(receive));
}

extern "C" rasm_rhino_status rasm_rhino_document_block_keep(uint32_t document, rasm_rhino_uuid definition, const void* _Nullable name) noexcept {
    return boundary([=] {
        return document_of(document).and_then([=](CRhinoDoc& found) {
            auto& table = found.m_instance_definition_table;
            return definition_index(table, definition).and_then([&table, name](int index) {
                const auto* const text = static_cast<const ON_wString*>(name);
                return require(table.PromoteTenuousInstanceDefinition(index, text == nullptr ? nullptr : text->Array()), Refusal::declined);
            });
        });
    });
}

}
