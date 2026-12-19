#include "rhino/document/blocks.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "rhino/document/holds.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.h"

namespace rhino::document {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LINKS]

auto table_linetype(const CRhinoDoc& doc, int index) -> std::optional<const CRhinoLinetype&> {
    const auto& table = doc.m_linetype_table;
    return index >= 0 && index < table.LinetypeCount()
               ? std::optional<const CRhinoLinetype&>{table[index]}.and_then([index](const CRhinoLinetype& row) {
                     return row.Index() == index && !row.IsDeleted() ? std::optional<const CRhinoLinetype&>{row} : std::nullopt;
                 })
               : std::nullopt;
}

auto builtin_linetype(int index) -> std::optional<const ON_Linetype&> {
    const std::array<const ON_Linetype*, 9> builtins{
        &ON_Linetype::Continuous,
        &ON_Linetype::ByLayer,
        &ON_Linetype::ByParent,
        &ON_Linetype::Hidden,
        &ON_Linetype::Dashed,
        &ON_Linetype::DashDot,
        &ON_Linetype::Center,
        &ON_Linetype::Border,
        &ON_Linetype::Dots
    };
    const auto found = std::ranges::find_if(builtins, [index](const ON_Linetype* item) { return item->Index() == index; });
    return found == builtins.end() ? std::nullopt : std::optional<const ON_Linetype&>{**found};
}

auto linetype_name(const CRhinoDoc& doc, int index, values::Text_rows& texts) -> rhino_text {
    return table_linetype(doc, index)
        .transform([&texts](const CRhinoLinetype& row) { return texts.view(row.Name()); })
        .or_else([index, &texts] { return builtin_linetype(index).transform([&texts](const ON_Linetype& row) { return texts.view(row.Name()); }); })
        .value_or(rhino_text{});
}

auto section_style_name(const CRhinoDoc& doc, int index, values::Text_rows& texts) -> rhino_text {
    return values::borrowed(index >= 0 ? doc.SectionStyleTable().SectionStyleFromIndex(index, false) : nullptr)
        .transform([&texts](const CRhinoSectionStyle& row) { return texts.view(row.Name()); })
        .value_or(rhino_text{});
}

auto material_id(const CRhinoDoc& doc, int index) -> rhino_uuid {
    const auto& table = doc.m_material_table;
    const auto found = index >= 0 && index < table.MaterialCount()
                           ? std::optional<const CRhinoMaterial&>{table[index]}.and_then([index](const CRhinoMaterial& row) {
                                 return row.Index() == index && !row.IsDeleted() ? std::optional<const CRhinoMaterial&>{row} : std::nullopt;
                             })
                           : std::nullopt;
    return std::bit_cast<rhino_uuid>(found ? found->RdkMaterialInstanceId() : ON_nil_uuid);
}

auto look_of(const CRhinoDoc& doc, const ON_Layer& layer, values::Text_rows& texts) -> rhino_layer_look {
    const auto plot = layer.PlotColor();
    const bool has_plot = plot != ON_Color::UnsetColor;
    return {
        .color = {.argb = values::argb_of(layer.Color())},
        .plot_color = has_plot ? rhino_color{.argb = values::argb_of(plot)} : rhino_color{},
        .plot_weight_mm = layer.PlotWeight(),
        .render_material_id = material_id(doc, layer.RenderMaterialIndex()),
        .linetype_name = linetype_name(doc, layer.LinetypeIndex(), texts),
        .section_style_name = section_style_name(doc, layer.SectionStyleIndex(), texts),
        .linetype_index = layer.LinetypeIndex(),
        .visible = layer.IsVisible(),
        .locked = layer.IsLocked(),
        .model_visible = layer.ModelIsVisible(),
        .persistent_visibility = layer.PersistentVisibility(),
        .new_detail_on = layer.PerViewportIsVisibleInNewDetails(),
        .has_plot_color = has_plot,
        .reserved = {}
    };
}

auto definition_index(const CRhinoInstanceDefinitionTable& table, rhino_uuid id) -> std::expected<int, values::Rhino_error> {
    const int found = table.FindInstanceDefinition(std::bit_cast<ON_UUID>(id), true);
    return found >= 0 ? std::expected<int, values::Rhino_error>{found} : std::unexpected{values::Rhino_error::missing};
}

auto reference_settings(const CRhinoInstanceDefinition& definition, std::span<const rhino_uuid> path) -> std::optional<const ON_ReferencedComponentSettings&> {
    return std::ranges::fold_left(path, values::borrowed(definition.LinkedIdefReferenceComponentSettings()), [](auto parent, rhino_uuid id) static {
        return parent.and_then([id](const ON_ReferencedComponentSettings& held) { return values::borrowed(held.NestedLinkedIdefSettings(std::bit_cast<ON_UUID>(id))); });
    });
}

auto linked_layers(const CRhinoDoc& doc, std::span<const rhino_uuid> path, rhino_uuid id, values::Text_rows& texts) -> std::expected<std::vector<rhino_linked_layer>, values::Rhino_error> {
    const auto& table = doc.m_instance_definition_table;
    return definition_index(table, id).and_then([&table](int index) { return values::present(table[index], values::Rhino_error::missing); }).and_then([&](const CRhinoInstanceDefinition& definition) {
        const auto settings = reference_settings(definition, path);
        return values::require(settings.has_value() || path.empty(), values::Rhino_error::missing).transform([&] {
            return settings
                   | std::views::transform([&doc, &texts](const ON_ReferencedComponentSettings& held) {
                         return values::live_rows<&CRhinoLayerTable::LayerCount>(doc.m_layer_table) | std::views::transform([&doc, &held, &texts](const ON_Layer& current) {
                             return values::borrowed(held.FindReferenceFileLayer(current.Id())).transform([&doc, &current, &texts](const ON_Layer& original) {
                                 return rhino_linked_layer{
                                     .id = std::bit_cast<rhino_uuid>(current.Id()), .authored = look_of(doc, original, texts), .current = look_of(doc, current, texts)
                                 };
                             });
                         }) | std::views::join;
                     })
                   | std::views::join
                   | std::ranges::to<std::vector>();
        });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rhino_status rhino_linked_layers_read(uint32_t document, rhino_uuid definition, const rhino_uuid* _Nullable nested, size_t count, rhino_rows layers) noexcept {
    return values::boundary(
        [=](const rhino_rows& receiver) {
            values::Text_rows texts;
            return values::build_from(std::bind_back(linked_layers, definition, std::ref(texts)), document_at(document), values::elements_of(nested, count))
                .transform([&receiver](const auto& rows) { values::deliver(receiver, rows); });
        },
        values::receiver_of(layers));
}

extern "C" rhino_status rhino_block_keep(uint32_t document, rhino_uuid definition, const rhino_text* _Nullable name) noexcept {
    return values::boundary([=] {
        return values::build_from(
            [definition](CRhinoDoc& found, const std::optional<ON_wString>& kept) {
                auto& table = found.m_instance_definition_table;
                return definition_index(table, definition).and_then([&](int index) {
                    return values::require(table.PromoteTenuousInstanceDefinition(index, kept ? kept->Array() : nullptr), values::Rhino_error::declined);
                });
            },
            document_at(document),
            values::decode_optional(values::borrowed(name), values::terminated_text));
    });
}

extern "C" rhino_status rhino_block_copy_linked_reference(uint32_t document, rhino_uuid definition, const rhino_text* _Nullable name, bool update, rhino_uuid* copied_id) noexcept {
    return values::boundary(
        values::borrowed(copied_id),
        [=] {
            return values::build_from(
                [definition, update](CRhinoDoc& found, const std::optional<ON_wString>& copied_name) {
                    auto& table = found.m_instance_definition_table;
                    return definition_index(table, definition)
                        .and_then([&](int index) {
                            const int created = table.CopyLinkedReferenceStyleBlockDefinition(index, copied_name ? copied_name->Array() : nullptr, update);
                            return values::present(created >= 0 ? table[created] : nullptr, values::Rhino_error::declined);
                        })
                        .transform([](const CRhinoInstanceDefinition& created) static { return std::bit_cast<rhino_uuid>(created.Id()); });
                },
                document_at(document),
                values::decode_optional(values::borrowed(name), values::terminated_text));
        });
}

extern "C" rhino_status rhino_block_purge_cyclic(uint32_t document, int32_t* purged) noexcept {
    return values::boundary(values::borrowed(purged), [document] {
        return document_at(document).and_then([](CRhinoDoc& found) static { return values::bounded_count<std::int32_t>(found.PurgeCyclicInstanceReferences()); });
    });
}

}
