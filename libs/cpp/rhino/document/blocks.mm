#include "blocks.h"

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

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/requirements.hpp"
#include "data/outcomes/traversal.hpp"
#include "documents.hpp"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/errors.hpp"
#include "rhino/identities.h"
#include "rhino/pixels.h"
#include "rhino/pixels.hpp"
#include "rhino/text.hpp"

using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::fold;
using data::outcomes::present;
using data::outcomes::require;
using data::outcomes::traverse;

namespace rhino::document {

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <auto Count, typename Table, typename Row = std::remove_cvref_t<decltype(std::declval<const Table&>()[0])>>
auto live_row(const Table& table [[clang::lifetimebound]], int index) -> std::optional<const Row&> {
    const auto found = borrowed(index >= 0 && index < std::invoke(Count, table) ? &table[index] : nullptr);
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

auto settings_of(const CRhinoDoc& doc, const ON_Layer& layer, values::Text_rows& texts) -> std::expected<rhino_layer_settings, values::Rhino_error> {
    const bool has_plot = layer.m_plot_color != ON_Color::UnsetColor;
    const auto material = live_row<&CRhinoMaterialTable::MaterialCount>(doc.m_material_table, layer.RenderMaterialIndex());
    const int index = layer.LinetypeIndex();
    const std::optional<const ON_Linetype&> linetype = index < 0 ? builtin_linetype(index) : live_row<&CRhinoLinetypeTable::LinetypeCount>(doc.m_linetype_table, index);
    const auto section = borrowed(layer.CustomSectionStyle()).or_else([&] -> std::optional<const ON_SectionStyle&> {
        return borrowed(layer.SectionStyleIndex() < 0 ? nullptr : doc.SectionStyleTable().SectionStyleFromIndex(layer.SectionStyleIndex(), false));
    });
    return build_from(
        [&](rhino_text line_name, rhino_text section_name) {
            return rhino_layer_settings{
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

auto linked_layers(const CRhinoDoc& doc, std::span<const rhino_uuid> path, rhino_uuid id, values::Text_rows& texts, std::int32_t& refused)
    -> std::expected<std::vector<rhino_linked_layer>, values::Rhino_error> {
    const auto& table = doc.m_instance_definition_table;
    return definition_index(table, id).and_then([&table](int index) { return present(table[index], values::Rhino_error::missing); }).and_then([&](const CRhinoInstanceDefinition& definition) {
        const auto read = [&](const ON_ReferencedComponentSettings& settings) {
            const auto& layers = doc.m_layer_table;
            const auto current_layer = [&layers](int index) {
                const auto& layer = layers[index];
                return borrowed(layer.Index() == index && !layer.IsDeleted() ? &layer : nullptr);
            };
            auto paired = std::views::indices(layers.LayerCount()) | std::views::transform(current_layer) | std::views::join | std::views::transform([&settings](const ON_Layer& current) {
                return borrowed(settings.FindReferenceFileLayer(current.Id())).transform([&current](const ON_Layer& original) {
                    return std::pair<const ON_Layer&, const ON_Layer&>{original, current};
                });
            }) | std::views::join;
            return traverse(paired, [&](const auto& pair) {
                const auto& [original, current] = pair;
                return build_from(
                    [&current](const rhino_layer_settings& stored, const rhino_layer_settings& installed) {
                        return rhino_linked_layer{.id = std::bit_cast<rhino_uuid>(current.Id()), .reference_file = stored, .current = installed};
                    },
                    settings_of(doc, original, texts),
                    settings_of(doc, current, texts));
            });
        };
        const auto nested = [](const ON_ReferencedComponentSettings& parent, const rhino_uuid& child) static {
            return present(parent.NestedLinkedIdefSettings(std::bit_cast<ON_UUID>(child)), values::Rhino_error::missing);
        };
        const auto root = borrowed(definition.LinkedIdefReferenceComponentSettings());
        return !root && path.empty() ? std::expected<std::vector<rhino_linked_layer>, values::Rhino_error>{std::in_place}
                                     : present(root, values::Rhino_error::missing)
                                           .and_then([&](const ON_ReferencedComponentSettings& held) { return fold(path, std::cref(held), nested, values::naming(refused)); })
                                           .and_then(read);
    });
}

auto edit_definition(std::uint32_t document, rhino_uuid definition, const rhino_text& name, auto edit) {
    return document_at(document).and_then([&](CRhinoDoc& doc) {
        auto& table = doc.m_instance_definition_table;
        return build_from(std::bind_front(edit, std::ref(table)), definition_index(table, definition), values::optional_text(name));
    });
}

}

extern "C" rhino_status rhino_block_linked_layers_read(uint32_t document, rhino_uuid definition, const rhino_uuid* _Nullable nested, size_t count, rhino_rows layers, int32_t* refused) noexcept {
    return values::boundary(
        [=](const rhino_rows& receiver, std::int32_t& named) {
            values::Text_rows texts;
            return build_from(std::bind_back(linked_layers, definition, std::ref(texts), std::ref(named)), document_at(document), values::elements_of(nested, count))
                .transform([&receiver](const auto& rows) { values::deliver(receiver, rows); });
        },
        values::receiver_of(layers),
        values::cleared(refused, -1));
}

extern "C" rhino_status rhino_block_promote(uint32_t document, rhino_uuid definition, rhino_text name) noexcept {
    return values::boundary([=] {
        return edit_definition(document, definition, name, [](CRhinoInstanceDefinitionTable& table, int index, const std::optional<ON_wString>& kept) static {
            return require(table.PromoteTenuousInstanceDefinition(index, kept ? kept->Array() : nullptr), values::Rhino_error::declined);
        });
    });
}

extern "C" rhino_status rhino_block_linked_copy(uint32_t document, rhino_uuid definition, rhino_text name, bool update, rhino_uuid* copy) noexcept {
    return values::boundary(borrowed(copy), [=] {
        return edit_definition(document, definition, name, [document, update](CRhinoInstanceDefinitionTable& table, int index, const std::optional<ON_wString>& stated) {
            const int created = table.CopyLinkedReferenceStyleBlockDefinition(index, stated ? stated->Array() : nullptr, update);
            return require(created >= 0, values::Rhino_error::declined).and_then([&] { return document_at(document); }).and_then([created](const CRhinoDoc& live) {
                const auto* const made = live.IsClosing() ? nullptr : live.m_instance_definition_table[created];
                return present(made != nullptr && made->Index() == created && !made->IsDeleted() ? made : nullptr, values::Rhino_error::missing)
                    .transform([](const CRhinoInstanceDefinition& block) static { return std::bit_cast<rhino_uuid>(block.Id()); });
            });
        });
    });
}

extern "C" rhino_status rhino_block_cyclic_purge(uint32_t document, int32_t* purged) noexcept {
    return values::boundary(
        borrowed(purged), [document] { return document_at(document).and_then([](CRhinoDoc& found) static { return values::bounded_count<std::int32_t>(found.PurgeCyclicInstanceReferences()); }); });
}

}
