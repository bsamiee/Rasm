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
#include <type_traits>
#include <utility>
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

template <auto Count, typename Table, typename Row = std::remove_cvref_t<decltype(std::declval<const Table&>()[0])>>
auto live_row(const Table& table [[clang::lifetimebound]], int index) -> std::optional<const Row&> {
    const auto found = values::borrowed(index >= 0 && index < std::invoke(Count, table) ? &table[index] : nullptr);
    return found && found->Index() == index && !found->IsDeleted() ? found : std::nullopt;
}

auto builtin_linetype(int index) -> std::optional<const ON_Linetype&> {
    static constexpr std::array builtins{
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

auto look_of(const CRhinoDoc& doc, const ON_Layer& layer, values::Text_rows& texts) -> std::expected<rhino_layer_look, values::Rhino_error> {
    const bool has_plot = layer.m_plot_color != ON_Color::UnsetColor;
    const auto material = live_row<&CRhinoMaterialTable::MaterialCount>(doc.m_material_table, layer.RenderMaterialIndex());
    const int index = layer.LinetypeIndex();
    const std::optional<const ON_Linetype&> linetype = index < 0 ? builtin_linetype(index) : live_row<&CRhinoLinetypeTable::LinetypeCount>(doc.m_linetype_table, index);
    const auto section = values::borrowed(layer.CustomSectionStyle()).or_else([&] -> std::optional<const ON_SectionStyle&> {
        return values::borrowed(layer.SectionStyleIndex() < 0 ? nullptr : doc.SectionStyleTable().SectionStyleFromIndex(layer.SectionStyleIndex(), false));
    });
    return values::build_from(
        [&](rhino_text line_name, rhino_text section_name) {
            return rhino_layer_look{
                .color = {.argb = values::argb_of(layer.Color())},
                .plot_color = has_plot ? rhino_color{.argb = values::argb_of(layer.m_plot_color)} : rhino_color{},
                .plot_weight_mm = layer.PlotWeight(),
                .render_material_id = std::bit_cast<rhino_uuid>(material ? material->RdkMaterialInstanceId() : ON_nil_uuid),
                .linetype_name = line_name,
                .section_style_name = section_name,
                .linetype_index = index,
                .visible = layer.IsVisible(),
                .locked = layer.IsLocked(),
                .model_visible = layer.ModelIsVisible(),
                .persistent_visibility = layer.PersistentVisibility(),
                .new_detail_on = layer.PerViewportIsVisibleInNewDetails(),
                .has_plot_color = has_plot,
                .reserved = {}
            };
        },
        texts.try_view(linetype, [](const ON_Linetype& held) static { return held.Name(); }),
        texts.try_view(section, [](const ON_SectionStyle& held) static { return held.Name(); }));
}

auto definition_index(const CRhinoInstanceDefinitionTable& table, rhino_uuid id) -> std::expected<int, values::Rhino_error> {
    const int found = table.FindInstanceDefinition(std::bit_cast<ON_UUID>(id));
    return found >= 0 ? std::expected<int, values::Rhino_error>{found} : std::unexpected{values::Rhino_error::missing};
}

auto edit_definition(std::uint32_t document, rhino_uuid definition, std::optional<const rhino_text&> name, auto edit) {
    return document_at(document).and_then([&](CRhinoDoc& doc) {
        auto& table = doc.m_instance_definition_table;
        return values::build_from(std::bind_front(edit, std::ref(table)), definition_index(table, definition), values::decode_optional(name, values::terminated_text));
    });
}

auto reference_settings(const CRhinoInstanceDefinition& definition, std::span<const rhino_uuid> path) -> std::optional<const ON_ReferencedComponentSettings&> {
    return std::ranges::fold_left(path, values::borrowed(definition.LinkedIdefReferenceComponentSettings()), [](auto parent, rhino_uuid id) static {
        return parent.and_then([id](const ON_ReferencedComponentSettings& held) { return values::borrowed(held.NestedLinkedIdefSettings(std::bit_cast<ON_UUID>(id))); });
    });
}

auto linked_layers(const CRhinoDoc& doc, std::span<const rhino_uuid> path, rhino_uuid id, values::Text_rows& texts) -> std::expected<std::vector<rhino_linked_layer>, values::Rhino_error> {
    const auto& table = doc.m_instance_definition_table;
    return definition_index(table, id).and_then([&table](int index) { return values::present(table[index], values::Rhino_error::missing); }).and_then([&](const CRhinoInstanceDefinition& definition) {
        const auto read = [&](const ON_ReferencedComponentSettings& settings) {
            const auto& layers = doc.m_layer_table;
            const auto current_layer = [&layers](int index) {
                const auto& layer = layers[index];
                return values::borrowed(layer.Index() == index && !layer.IsDeleted() ? &layer : nullptr);
            };
            auto paired = std::views::indices(layers.LayerCount()) | std::views::transform(current_layer) | std::views::join
                                | std::views::transform([&settings](const ON_Layer& current) {
                                      return values::borrowed(settings.FindReferenceFileLayer(current.Id())).transform([&current](const ON_Layer& original) {
                                          return std::pair<const ON_Layer&, const ON_Layer&>{original, current};
                                      });
                                  })
                                | std::views::join;
            return values::traverse(paired, [&](const auto& pair) {
                const auto& [original, current] = pair;
                return values::build_from(
                    [&current](const rhino_layer_look& authored, const rhino_layer_look& installed) {
                        return rhino_linked_layer{.id = std::bit_cast<rhino_uuid>(current.Id()), .authored = authored, .current = installed};
                    },
                    look_of(doc, original, texts),
                    look_of(doc, current, texts));
            });
        };
        const auto settings = reference_settings(definition, path);
        return !settings && path.empty() ? std::expected<std::vector<rhino_linked_layer>, values::Rhino_error>{std::in_place} : values::present(settings, values::Rhino_error::missing).and_then(read);
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rhino_status rhino_linked_layers_read(uint32_t document, rhino_uuid definition, const rhino_uuid* _Nullable nested, size_t count, rhino_rows layers) noexcept {
    return values::boundary(
        [=](const rhino_rows& receiver) {
            values::Text_rows texts;
            return values::build_from(std::bind_back(linked_layers, definition, std::ref(texts)), document_at(document), values::elements_of(nested, count)).transform([&receiver](const auto& rows) {
                values::deliver(receiver, rows);
            });
        },
        values::receiver_of(layers));
}

extern "C" rhino_status rhino_block_keep(uint32_t document, rhino_uuid definition, const rhino_text* _Nullable name) noexcept {
    return values::boundary([=] {
        return edit_definition(document, definition, values::borrowed(name), [](CRhinoInstanceDefinitionTable& table, int index, const std::optional<ON_wString>& kept) static {
            return values::require(table.PromoteTenuousInstanceDefinition(index, kept ? kept->Array() : nullptr), values::Rhino_error::declined);
        });
    });
}

extern "C" rhino_status rhino_block_copy_linked_reference(uint32_t document, rhino_uuid definition, const rhino_text* _Nullable name, bool update, rhino_uuid* copied_id) noexcept {
    return values::boundary(values::borrowed(copied_id), [name, definition, document, update] {
        return edit_definition(document, definition, values::borrowed(name), [document, update](CRhinoInstanceDefinitionTable& table, int index, const std::optional<ON_wString>& copied_name) {
            const int created = table.CopyLinkedReferenceStyleBlockDefinition(index, copied_name ? copied_name->Array() : nullptr, update);
            return values::require(created >= 0, values::Rhino_error::declined).and_then([&] { return document_at(document); }).and_then([created](const CRhinoDoc& live) {
                const auto* const copy = live.IsClosing() ? nullptr : live.m_instance_definition_table[created];
                return values::present(copy != nullptr && copy->Index() == created && !copy->IsDeleted() ? copy : nullptr, values::Rhino_error::missing)
                    .transform([](const CRhinoInstanceDefinition& block) static { return std::bit_cast<rhino_uuid>(block.Id()); });
            });
        });
    });
}

extern "C" rhino_status rhino_block_purge_cyclic(uint32_t document, int32_t* purged) noexcept {
    return values::boundary(values::borrowed(purged),
        [document] { return document_at(document).and_then([](CRhinoDoc& found) static { return values::bounded_count<std::int32_t>(found.PurgeCyclicInstanceReferences()); }); });
}

}
