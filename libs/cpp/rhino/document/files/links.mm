#include "rhino/document/files/links.h"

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

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/objects.h"
#include "rhino/values/objects.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/pixels.hpp"
#include "rhino/values/rows.h"
#include "rhino/values/text.h"
#include "rhino/values/text.hpp"

namespace rhino::document {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto look_of(const ON_Layer& layer) -> rasm_rhino_layer_look {
    return {.color = {.argb = values::argb_of(layer.Color()) | 0xFF000000U}, .linetype_index = layer.LinetypeIndex(), .visible = layer.IsVisible(), .reserved = {}};
}

auto layers_of(const CRhinoLayerTable& table, const ON_ReferencedComponentSettings& settings) -> std::vector<rasm_rhino_linked_layer> {
    std::vector<rasm_rhino_linked_layer> rows;
    rows.reserve(static_cast<std::size_t>(table.LayerCount()));
    rows.append_range(std::views::indices(table.LayerCount()) | std::views::transform([&table](int index) -> const CRhinoLayer& {
        return table[index];
    }) | std::views::filter([](const CRhinoLayer& layer) static {
        return !layer.IsDeleted();
    }) | std::views::transform([&settings](const ON_Layer& current) {
        return values::borrowed(settings.FindReferenceFileLayer(current.Id())).transform([&current](const ON_Layer& original) {
            return rasm_rhino_linked_layer{.id = std::bit_cast<rasm_rhino_uuid>(current.Id()), .authored = look_of(original), .current = look_of(current)};
        });
    }) | std::views::join);
    return rows;
}

auto definition_index(const CRhinoInstanceDefinitionTable& table, rasm_rhino_uuid id) -> std::expected<int, values::Rhino_error> {
    const int found = table.FindInstanceDefinition(std::bit_cast<ON_UUID>(id), true);
    return found >= 0 ? std::expected<int, values::Rhino_error>{found} : std::unexpected{values::Rhino_error::missing};
}

auto reference_settings(const CRhinoInstanceDefinition& definition, std::span<const rasm_rhino_uuid> path) -> std::optional<const ON_ReferencedComponentSettings&> {
    return std::ranges::fold_left(path, values::borrowed(definition.LinkedIdefReferenceComponentSettings()), [](auto parent, rasm_rhino_uuid id) static {
        return parent.and_then([id](const ON_ReferencedComponentSettings& held) { return values::borrowed(held.NestedLinkedIdefSettings(std::bit_cast<ON_UUID>(id))); });
    });
}

auto linked_layers(const CRhinoDoc& doc, std::span<const rasm_rhino_uuid> path, rasm_rhino_uuid id) -> std::expected<std::vector<rasm_rhino_linked_layer>, values::Rhino_error> {
    const auto& table = doc.m_instance_definition_table;
    return definition_index(table, id).and_then([&table](int index) { return values::present(table[index], values::Rhino_error::missing); }).and_then([&](const CRhinoInstanceDefinition& definition) {
        const auto settings = reference_settings(definition, path);
        return values::require(settings.has_value() || path.empty(), values::Rhino_error::missing).transform([&] {
            return settings ? layers_of(doc.m_layer_table, *settings) : std::vector<rasm_rhino_linked_layer>{};
        });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_linked_layers_read(uint32_t document, rasm_rhino_uuid definition, const rasm_rhino_uuid* _Nullable nested, size_t count, rasm_rhino_rows layers) noexcept {
    return values::boundary([=] {
        return values::build_from(std::bind_back(linked_layers, definition), values::document_of(document), values::elements_of(nested, count)).transform([&layers](const auto& rows) {
            values::deliver(layers, rows);
        });
    });
}

extern "C" rasm_rhino_status rasm_rhino_block_keep(uint32_t document, rasm_rhino_uuid definition, const rasm_rhino_text* _Nullable name) noexcept {
    return values::boundary([=] {
        return values::build_from(
            [definition](CRhinoDoc& found, const std::optional<ON_wString>& kept) {
                auto& table = found.m_instance_definition_table;
                return definition_index(table, definition).and_then([&](int index) {
                    return values::require(
                        table.PromoteTenuousInstanceDefinition(index, kept.transform([](const ON_wString& held) static { return held.Array(); }).value_or(nullptr)), values::Rhino_error::declined);
                });
            },
            values::document_of(document),
            values::decode_optional(values::borrowed(name), values::wide_text));
    });
}

}
