#include <algorithm>
#include <cstdint>
#include <expected>
#include <memory>
#include <string_view>

#include "rhino/events/events.h"
#include "rhino/events/watchers.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/outcomes.hpp"

namespace rhino::events {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto alias_events = values::Correspondence{
    values::Row{.encoded = rasm_rhino_alias_event_added, .decoded = CRhinoEventWatcher::alias_added},
    values::Row{.encoded = rasm_rhino_alias_event_deleted, .decoded = CRhinoEventWatcher::alias_deleted},
    values::Row{.encoded = rasm_rhino_alias_event_undeleted, .decoded = CRhinoEventWatcher::alias_undeleted},
    values::Row{.encoded = rasm_rhino_alias_event_modified, .decoded = CRhinoEventWatcher::alias_modified},
    values::Row{.encoded = rasm_rhino_alias_event_sorted, .decoded = CRhinoEventWatcher::alias_sorted},
    values::Row{.encoded = rasm_rhino_alias_event_current, .decoded = CRhinoEventWatcher::alias_current}
};

// --- [SERVICES] ------------------------------------------------------------------------

class Application_watcher final : public Sdk_watcher<CRhinoEventWatcher> {
public:
    Application_watcher()
        : Sdk_watcher{application_kinds, true, true} {}

    // --- [EVENTS]

    auto OnUpdateObjectMesh(CRhinoDoc& doc, CRhinoObject& object, ON::mesh_type mesh_type) -> void override {
        deliver(rasm_rhino_event_kind_update_object_mesh,
            [&] { return events::Event{.document = doc.RuntimeSerialNumber(), .serial = object.RuntimeSerialNumber(), .value = static_cast<std::uint32_t>(mesh_type)}; });
    }

    auto DeleteLayerCheck(CRhinoDoc& doc, ON_SimpleArray<int>& layer_index_list, bool quiet) -> int override {
        const auto unchanged = [&] { return CRhinoEventWatcher::DeleteLayerCheck(doc, layer_index_list, quiet); };
        return values::contain(unchanged, [&] {
            const auto answer = ask(rasm_rhino_event_kind_delete_layer_check, layer_index_list, {.document = doc.RuntimeSerialNumber(), .flag = quiet});
            const auto replaced = [&] {
                std::ranges::copy(*answer, layer_index_list.begin());
                return 2;
            };
            return !answer ? unchanged() : std::ranges::all_of(*answer, [](std::int32_t layer) static { return layer < 0; }) ? 0 : std::ranges::equal(*answer, layer_index_list) ? 1 : replaced();
        });
    }

    auto AliasTableEvent(alias_event event, const CRhinoAppAliasList&, int alias_index, const CRhinoCommandAlias* old_settings) -> void override {
        deliver(rasm_rhino_event_kind_alias_table, [&] {
            return alias_events.encode(event).transform([&](rasm_rhino_alias_event encoded) {
                const auto previous = values::borrowed(old_settings);
                const auto text = [&previous](ON_wString CRhinoCommandAlias::* field) {
                    return previous
                        .transform([field](const CRhinoCommandAlias& settings) {
                            const ON_wString& held = settings.*field;
                            return std::wstring_view{held.Array(), held.UnsignedLength()};
                        })
                        .value_or(std::wstring_view{});
                };
                return events::Event{
                    .value = static_cast<std::uint32_t>(encoded), .previous = previous ? 1U : 0U, .index = alias_index, .flag = previous.transform(&CRhinoCommandAlias::IsInstant).value_or(false)
                }
                    .with_texts(text(&CRhinoCommandAlias::m_alias), text(&CRhinoCommandAlias::m_macro));
            });
        });
    }

    auto OnObjectReplaced(unsigned int rhino_doc_serial_number, unsigned int deleted_object_sn, unsigned int added_object_sn) -> void override {
        deliver(rasm_rhino_event_kind_object_replaced, [&] { return events::Event{.document = rhino_doc_serial_number, .serial = added_object_sn, .previous = deleted_object_sn}; });
    }

    // --- [LIFETIME]

    auto attach() -> std::expected<void, values::Rhino_error> override {
        this->Register();
        return {};
    }
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto application_watcher() -> std::unique_ptr<Watcher> { return std::make_unique<Application_watcher>(); }

}
