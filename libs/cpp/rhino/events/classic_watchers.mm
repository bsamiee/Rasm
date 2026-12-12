#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <algorithm>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <ranges>
#include <vector>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/core/status.hpp"
#include "rhino/events/events.h"
#include "rhino/events/watcher.hpp"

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
        deliver(rasm_rhino_event_kind_update_object_mesh,
            [&] { return events::Event{.document = doc.RuntimeSerialNumber(), .serial = object.RuntimeSerialNumber(), .value = static_cast<std::uint32_t>(mesh_type)}; });
    }

    auto DeleteLayerCheck(CRhinoDoc& doc, ON_SimpleArray<int>& layer_index_list, bool quiet) -> int override {
        return contain([&] { return CRhinoEventWatcher::DeleteLayerCheck(doc, layer_index_list, quiet); },
            [&] {
                const auto unchanged = [&] { return CRhinoEventWatcher::DeleteLayerCheck(doc, layer_index_list, quiet); };
                return interested(rasm_rhino_event_kind_delete_layer_check) ? [&] {
                    auto staged = layer_index_list | std::ranges::to<std::vector>();
                    return !ask(rasm_rhino_event_kind_delete_layer_check, staged, {.document = doc.RuntimeSerialNumber(), .flag = quiet}) ? unchanged()
                           : std::ranges::all_of(staged, [](std::int32_t layer) static { return layer < 0; })                             ? 0
                           : std::ranges::equal(staged, layer_index_list)                                                                 ? 1
                                                                                                                                          : [&] {
                                                                                std::ranges::copy(staged, layer_index_list.begin());
                                                                                return 2;
                                                                            }();
                }()
                                                                            : unchanged();
            });
    }

    auto AliasTableEvent(alias_event event, const CRhinoAppAliasList&, int alias_index, const CRhinoCommandAlias* old_settings) -> void override {
        deliver(rasm_rhino_event_kind_alias_table, [&] {
            return alias_events.encode(event).transform([&](rasm_rhino_alias_event encoded) {
                const auto previous = borrowed(old_settings);
                return events::Event{
                    .value = static_cast<std::uint32_t>(encoded),
                    .previous = previous ? 1U : 0U,
                    .index = alias_index,
                    .flag = previous.transform(&CRhinoCommandAlias::IsInstant).value_or(false),
                }
                    .with_groups(&events::Event::text,
                        previous.transform([](const CRhinoCommandAlias& settings) static { return utf16_of(settings.m_alias); }).value_or(std::vector<std::uint16_t>{}),
                        previous.transform([](const CRhinoCommandAlias& settings) static { return utf16_of(settings.m_macro); }).value_or(std::vector<std::uint16_t>{}));
            });
        });
    }

    auto OnObjectReplaced(unsigned int rhino_doc_serial_number, unsigned int deleted_object_sn, unsigned int added_object_sn) -> void override {
        deliver(rasm_rhino_event_kind_object_replaced, [&] { return events::Event{.document = rhino_doc_serial_number, .serial = added_object_sn, .previous = deleted_object_sn}; });
    }

    // --- [LIFETIME]

    auto enable() -> std::expected<void, Refusal> override {
        this->Register();
        this->Enable(TRUE);
        return require(this->IsEnabled(), Refusal::declined);
    }

    auto disable() -> void override {
        this->Enable(FALSE);
        this->UnRegister();
    }
};

auto start_classic_watcher(const Watch& watch) -> std::shared_ptr<Watcher> {
    return std::make_shared<Classic_watcher>(watch, (watch.headless & rasm_rhino_headless_flags_documents) != 0U, (watch.headless & rasm_rhino_headless_flags_application) != 0U);
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto classic_factory(rasm_rhino_event_kind kind) -> std::optional<Watcher_factory> {
    constexpr auto kinds = bits_between(rasm_rhino_event_kind_update_object_mesh, rasm_rhino_event_kind_object_replaced);
    return (kinds & bit_for(kind)) == 0U ? std::nullopt : std::optional{Watcher_factory{.kinds = kinds, .make = start_classic_watcher}};
}

}
