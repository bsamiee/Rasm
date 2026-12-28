#include <algorithm>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "events.h"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/callbacks.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/errors.hpp"
#include "rhino/events.h"
#include "rhino/threads.hpp"
#include "watchers.hpp"

using data::outcomes::borrowed;

namespace rhino::events {

// --- [VALUES] --------------------------------------------------------------------------

namespace {

constexpr auto alias_events = values::Correspondence{
    values::Row{.encoded = rhino_alias_change_added, .decoded = CRhinoEventWatcher::alias_added},
    values::Row{.encoded = rhino_alias_change_deleted, .decoded = CRhinoEventWatcher::alias_deleted},
    values::Row{.encoded = rhino_alias_change_undeleted, .decoded = CRhinoEventWatcher::alias_undeleted},
    values::Row{.encoded = rhino_alias_change_modified, .decoded = CRhinoEventWatcher::alias_modified},
    values::Row{.encoded = rhino_alias_change_sorted, .decoded = CRhinoEventWatcher::alias_sorted},
    values::Row{.encoded = rhino_alias_change_current, .decoded = CRhinoEventWatcher::alias_current}
};

}

// --- [TYPES] ---------------------------------------------------------------------------

struct Close_observer {
    std::function<void(CRhinoDoc&)> callback;
    std::optional<std::uint32_t> document;

    auto notify(CRhinoDoc& closing) const noexcept -> void {
        const auto serial = closing.RuntimeSerialNumber();
        values::contain([&] { std::ranges::for_each(borrowed(document.value_or(serial) == serial ? &closing : nullptr), std::cref(callback)); });
    }
};

namespace {

class Application_watcher final : public Sdk_watcher<CRhinoEventWatcher> {
public:
    Application_watcher()
        : Sdk_watcher{true, true} {}

    auto OnUpdateObjectMesh(CRhinoDoc& doc, CRhinoObject& object, ON::mesh_type mesh_type) -> void override {
        deliver(rhino_event_flags_update_object_mesh, [&] {
            return rhino::events::Event{.data = rhino_object_event{.object = revision_of(object), .mesh_type = static_cast<std::uint32_t>(mesh_type)}, .document = Document_origin::from(doc)};
        });
    }

    auto DeleteLayerCheck(CRhinoDoc& doc, ON_SimpleArray<int>& layer_index_list, bool quiet) -> int override {
        const auto unchanged = [&] { return CRhinoEventWatcher::DeleteLayerCheck(doc, layer_index_list, quiet); };
        return values::contain(unchanged, [&] {
            const auto answer = vote(doc, layer_index_list, quiet);
            return answer ? *answer : unchanged();
        });
    }

    auto AliasTableEvent(alias_event event, const CRhinoAppAliasList&, int index, const CRhinoCommandAlias* previous) -> void override {
        deliver(rhino_event_flags_alias_table, [&] {
            return alias_events.encode(event).and_then([&](rhino_alias_change encoded) -> std::optional<rhino::events::Event> {
                const auto changed_from = [&](Event_text prior, bool instant) {
                    return rhino::events::Event{.data = Event_alias{.previous = std::move(prior), .alias = {.change = encoded, .index = index, .previous_instant = instant}}};
                };
                return previous != nullptr ? Event_text::from(previous->m_alias, previous->m_macro).transform([&](Event_text prior) { return changed_from(std::move(prior), previous->IsInstant()); })
                                           : std::optional{changed_from({}, false)};
            });
        });
    }

    auto OnObjectReplaced(unsigned int document, unsigned int deleted, unsigned int added) -> void override {
        deliver(rhino_event_flags_object_replaced, [&] {
            const auto lookup = [document](unsigned int serial) { return borrowed(CRhinoObject::FromRuntimeSerialNumber(document, serial)); };
            const auto previous = lookup(deleted);
            const auto current = lookup(added);
            const auto resolved = current.or_else([&] { return previous; }).transform(&CRhinoObject::Document).and_then(borrowed<CRhinoDoc>);
            const auto revision = [](std::optional<const CRhinoObject&> object, std::uint32_t serial) static {
                return object.transform(revision_of).value_or(rhino_object_revision{.id = {}, .serial = serial});
            };
            return rhino::events::Event{
                .data = rhino_object_event{.object = revision(current, added), .previous = revision(previous, deleted)},
                .document = resolved ? Document_origin::from(*resolved) : Document_origin::from(document)
            };
        });
    }

    auto OnDeselectAllObjects(CRhinoDoc& doc, int count) -> void override {
        deliver(rhino_event_flags_clear_object_selection, [&] { return rhino::events::Event{.data = Event_selection{.cleared = count}, .document = Document_origin::from(doc)}; });
    }

    auto OnCloseDocument(CRhinoDoc& doc) -> void override {
        protect([&] {
            closing(doc);
            notify_closing(doc);
            deliver(rhino_event_flags_document_closing, [&] { return rhino::events::Event{.document = Document_origin::from(doc)}; });
        });
    }

    auto observe_close(std::function<void(CRhinoDoc&)> callback, std::optional<std::uint32_t> document) -> std::expected<Close_listener, values::Rhino_error> {
        return ensure_attached().transform([&] {
            Close_listener listener{.observer = std::make_shared<const Close_observer>(std::move(callback), document)};
            close_gate_.run([&] {
                std::erase_if(close_observers_, [](const auto& held) static { return held.expired(); });
                close_observers_.emplace_back(listener.observer);
            });
            return listener;
        });
    }

private:
    auto notify_closing(CRhinoDoc& doc) const -> void {
        const auto observers = close_gate_.run([this] { return close_observers_; });
        std::ranges::for_each(observers, [&doc](const std::weak_ptr<const Close_observer>& held) {
            const auto observer = held.lock();
            std::ranges::for_each(borrowed(observer.get()), [&doc](const Close_observer& live) { live.notify(doc); });
        });
    }

    std::vector<std::weak_ptr<const Close_observer>> close_observers_{};
    values::Unfair_lock close_gate_{};
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto Watchers::application() -> std::shared_ptr<Sdk_watcher<CRhinoEventWatcher>> { return Watcher::shared<Application_watcher>(); }

auto on_close_document(std::function<void(CRhinoDoc&)> callback, std::optional<std::uint32_t> document) -> std::expected<Close_listener, values::Rhino_error> {
    return values::all(values::require_main_thread(), values::require(static_cast<bool>(callback), values::Rhino_error::invalid)).and_then(values::Protected_region::prepare).and_then([&] {
        return Watcher::shared<Application_watcher>()->observe_close(std::move(callback), document);
    });
}

}
