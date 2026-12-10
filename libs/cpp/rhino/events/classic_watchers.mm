#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <algorithm>
#include <array>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <ranges>
#include <vector>

#include "rhino/events/events.h"
#include "rhino/events/watcher.hpp"
#include "rhino/runtime/boundary.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::events {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto alias_events = Correspondence{
    Row{.encoded = rasm_rhino_alias_event_added, .decoded = CRhinoEventWatcher::alias_added},
    Row{.encoded = rasm_rhino_alias_event_deleted, .decoded = CRhinoEventWatcher::alias_deleted},
    Row{.encoded = rasm_rhino_alias_event_undeleted, .decoded = CRhinoEventWatcher::alias_undeleted},
    Row{.encoded = rasm_rhino_alias_event_modified, .decoded = CRhinoEventWatcher::alias_modified},
    Row{.encoded = rasm_rhino_alias_event_sorted, .decoded = CRhinoEventWatcher::alias_sorted},
    Row{.encoded = rasm_rhino_alias_event_current, .decoded = CRhinoEventWatcher::alias_current},
};

// --- [SERVICES] ------------------------------------------------------------------------

class Classic_watcher final : public Sdk_watcher<CRhinoEventWatcher> {
public:
    using Sdk_watcher::Sdk_watcher;

    // --- [EVENTS]

    auto OnUpdateObjectMesh(CRhinoDoc& doc, CRhinoObject& object, ON::mesh_type mesh_type) -> void override {
        contain([&] {
            deliver(rasm_rhino_event_kind_update_object_mesh, {.document = doc.RuntimeSerialNumber(), .serial = object.RuntimeSerialNumber(), .value = static_cast<std::uint32_t>(mesh_type)});
        });
    }

    auto DeleteLayerCheck(CRhinoDoc& doc, ON_SimpleArray<int>& layer_index_list, bool quiet) -> int override {
        return contain([&] { return CRhinoEventWatcher::DeleteLayerCheck(doc, layer_index_list, quiet); },
                       [&] {
                           std::vector<std::int32_t> staged = layer_index_list | std::ranges::to<std::vector>();
                           if (!ask(rasm_rhino_event_kind_delete_layer_check, staged, {.document = doc.RuntimeSerialNumber(), .flag = quiet})) {
                               return CRhinoEventWatcher::DeleteLayerCheck(doc, layer_index_list, quiet);
                           }
                           if (std::ranges::all_of(staged, [](std::int32_t layer) { return layer < 0; })) {
                               return 0;
                           }
                           if (std::ranges::equal(staged, layer_index_list)) {
                               return 1;
                           }
                           std::ranges::copy(staged, layer_index_list.begin());
                           return 2;
                       });
    }

    auto AliasTableEvent(alias_event event, const CRhinoAppAliasList&, int alias_index, const CRhinoCommandAlias* old_settings) -> void override {
        contain([&] {
            if (const std::optional<rasm_rhino_alias_event> encoded = alias_events.encode(event)) {
                const std::optional<const CRhinoCommandAlias&> previous = borrowed(old_settings);
                deliver(rasm_rhino_event_kind_alias_table,
                        {
                            .text = previous
                                        .transform([](const CRhinoCommandAlias& settings) {
                                            return std::array{utf16_of(settings.m_alias), utf16_of(settings.m_macro)} | std::views::join_with(std::uint16_t{0}) | std::ranges::to<std::vector>();
                                        })
                                        .value_or(std::vector<std::uint16_t>{}),
                            .value = static_cast<std::uint32_t>(*encoded),
                            .index = alias_index,
                            .flag = previous.transform(&CRhinoCommandAlias::IsInstant).value_or(false),
                        });
            }
        });
    }

    auto OnObjectReplaced(unsigned int rhino_doc_serial_number, unsigned int deleted_object_sn, unsigned int added_object_sn) -> void override {
        contain([&] { deliver(rasm_rhino_event_kind_object_replaced, {.document = rhino_doc_serial_number, .serial = added_object_sn, .previous = deleted_object_sn}); });
    }

protected:
    auto enable(const ON_UUID& subject) -> std::expected<void, Refusal> override {
        return require(ON_UuidIsNil(subject), Refusal::invalid).and_then([this] {
            this->Register();
            this->Enable(TRUE);
            return require(this->IsEnabled() != 0, Refusal::declined);
        });
    }

    auto disable() -> void override {
        this->Enable(FALSE);
        this->UnRegister();
    }
};

auto start_classic_watcher(const Watch& watch) -> std::expected<std::shared_ptr<Watcher>, Refusal> {
    return std::make_shared<Classic_watcher>(watch, watch.headless_documents, watch.headless_application);
}

constexpr auto classic_sources = Correspondence{
    Row{.encoded = rasm_rhino_event_kind_update_object_mesh, .decoded = &start_classic_watcher},
    Row{.encoded = rasm_rhino_event_kind_delete_layer_check, .decoded = &start_classic_watcher},
    Row{.encoded = rasm_rhino_event_kind_alias_table, .decoded = &start_classic_watcher},
    Row{.encoded = rasm_rhino_event_kind_object_replaced, .decoded = &start_classic_watcher},
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto classic_factory(rasm_rhino_event_kind kind) -> std::optional<Watcher_factory> {
    const std::expected<Watcher_factory, Refusal> found = classic_sources.decode(kind);
    return found ? std::optional{*found} : std::nullopt;
}

}
