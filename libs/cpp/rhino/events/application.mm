#include <algorithm>
#include <bit>
#include <cstdint>
#include <memory>
#include <utility>

#include "rhino/events/events.h"
#include "rhino/events/watchers.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/enumerations.hpp"

namespace rhino::events {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto alias_events = values::Correspondence{
    values::Row{.encoded = rhino_alias_event_added, .decoded = CRhinoEventWatcher::alias_added},
    values::Row{.encoded = rhino_alias_event_deleted, .decoded = CRhinoEventWatcher::alias_deleted},
    values::Row{.encoded = rhino_alias_event_undeleted, .decoded = CRhinoEventWatcher::alias_undeleted},
    values::Row{.encoded = rhino_alias_event_modified, .decoded = CRhinoEventWatcher::alias_modified},
    values::Row{.encoded = rhino_alias_event_sorted, .decoded = CRhinoEventWatcher::alias_sorted},
    values::Row{.encoded = rhino_alias_event_current, .decoded = CRhinoEventWatcher::alias_current}
};

// --- [SERVICES] ------------------------------------------------------------------------

class Application_watcher final : public Sdk_watcher<CRhinoEventWatcher> {
public:
    Application_watcher()
        : Sdk_watcher{application_kinds, true, true} {}

    // --- [EVENTS]

    auto OnUpdateObjectMesh(CRhinoDoc& doc, CRhinoObject& object, ON::mesh_type mesh_type) -> void override {
        deliver(rhino_event_kind_update_object_mesh,
            [&] { return events::Event{.document = doc.RuntimeSerialNumber(), .serial = object.RuntimeSerialNumber(), .value = static_cast<std::uint32_t>(mesh_type)}; });
    }

    auto DeleteLayerCheck(CRhinoDoc& doc, ON_SimpleArray<int>& layer_index_list, bool quiet) -> int override {
        const auto unchanged = [&] { return CRhinoEventWatcher::DeleteLayerCheck(doc, layer_index_list, quiet); };
        return values::contain(unchanged, [&] {
            const auto answer = vote(layer_index_list, {.document = doc.RuntimeSerialNumber(), .flag = quiet});
            const auto replaced = [&] {
                std::ranges::copy(*answer, layer_index_list.begin());
                return 2;
            };
            return !answer ? unchanged() : std::ranges::all_of(*answer, [](std::int32_t layer) static { return layer < 0; }) ? 0 : std::ranges::equal(*answer, layer_index_list) ? 1 : replaced();
        });
    }

    auto AliasTableEvent(alias_event event, const CRhinoAppAliasList&, int alias_index, const CRhinoCommandAlias* old_settings) -> void override {
        deliver(rhino_event_kind_alias_table, [&] {
            return alias_events.encode(event).transform([&](rhino_alias_event encoded) {
                const auto previous = values::borrowed(old_settings);
                const auto text = [&previous](ON_wString CRhinoCommandAlias::* field) -> const ON_wString& { return previous ? (*previous).*field : ON_wString::EmptyString; };
                return events::Event{
                    .value = static_cast<std::uint32_t>(encoded), .previous = previous ? 1U : 0U, .index = alias_index, .flag = previous.transform(&CRhinoCommandAlias::IsInstant).value_or(false)
                }
                    .with_texts(text(&CRhinoCommandAlias::m_alias), text(&CRhinoCommandAlias::m_macro));
            });
        });
    }

    auto OnObjectReplaced(unsigned int rhino_doc_serial_number, unsigned int deleted_object_sn, unsigned int added_object_sn) -> void override {
        deliver(rhino_event_kind_object_replaced, [&] {
            const auto identity = [rhino_doc_serial_number](unsigned int serial) {
                return values::borrowed(CRhinoObject::FromRuntimeSerialNumber(rhino_doc_serial_number, serial))
                    .transform([](const CRhinoObject& object) static { return std::bit_cast<rhino_uuid>(object.ModelObjectId()); })
                    .value_or(rhino_uuid{});
            };
            return events::Event{.ids = {identity(deleted_object_sn)}, .id = identity(added_object_sn), .document = rhino_doc_serial_number, .serial = added_object_sn, .previous = deleted_object_sn};
        });
    }

    auto OnDeselectAllObjects(CRhinoDoc& doc, int count) -> void override {
        deliver(rhino_event_kind_clear_object_selection, [&] { return events::Event{.document = doc.RuntimeSerialNumber(), .index = count}; });
    }
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto Watchers::application() -> std::shared_ptr<Sdk_watcher<CRhinoEventWatcher>> {
    [[clang::no_destroy]] static constinit std::weak_ptr<Application_watcher> current{};
    auto held = current.lock();
    const auto install = [] {
        auto watcher = std::make_shared<Application_watcher>();
        current = watcher;
        return watcher;
    };
    return held ? std::move(held) : install();
}

}
