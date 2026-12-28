#include <algorithm>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <utility>
#include <vector>

#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/callbacks.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/events.h"
#include "rhino/values/identities.h"
#include "rhino/values/identities.hpp"
#include "rhino/values/threads.hpp"
#include "watchers.hpp"

namespace rhino::events {

// --- [VALUES] --------------------------------------------------------------------------

namespace {

constexpr auto alias_events = values::Correspondence{
    values::Row{.encoded = rhino_alias_event_added, .decoded = CRhinoEventWatcher::alias_added},
    values::Row{.encoded = rhino_alias_event_deleted, .decoded = CRhinoEventWatcher::alias_deleted},
    values::Row{.encoded = rhino_alias_event_undeleted, .decoded = CRhinoEventWatcher::alias_undeleted},
    values::Row{.encoded = rhino_alias_event_modified, .decoded = CRhinoEventWatcher::alias_modified},
    values::Row{.encoded = rhino_alias_event_sorted, .decoded = CRhinoEventWatcher::alias_sorted},
    values::Row{.encoded = rhino_alias_event_current, .decoded = CRhinoEventWatcher::alias_current}
};

}

// --- [TYPES] ---------------------------------------------------------------------------

class Close_observer {
public:
    Close_observer(std::function<void(CRhinoDoc&)> callback, std::optional<std::uint32_t> document, std::shared_ptr<Watcher> source) noexcept
        : callback_{std::move(callback)}, document_{document}, source_{std::move(source)} {}

    Close_observer(Close_observer&&) = delete("the observer owns one watcher attachment");
    auto operator=(Close_observer&&) -> Close_observer& = delete("the observer owns one watcher attachment");

    ~Close_observer() noexcept { values::Protected_region::end(std::move(source_)); }

    auto notify(CRhinoDoc& closing) const noexcept -> void {
        const auto serial = closing.RuntimeSerialNumber();
        values::contain([&] { std::ranges::for_each(values::borrowed(document_.value_or(serial) == serial ? &closing : nullptr), std::cref(callback_)); });
    }

private:
    std::function<void(CRhinoDoc&)> callback_;
    std::optional<std::uint32_t> document_;
    std::shared_ptr<Watcher> source_;
};

namespace {

class Application_watcher final : public Sdk_watcher<CRhinoEventWatcher> {
public:
    Application_watcher()
        : Sdk_watcher{true, true} {}

    auto OnUpdateObjectMesh(CRhinoDoc& doc, CRhinoObject& object, ON::mesh_type mesh_type) -> void override {
        deliver(rhino_event_kind_update_object_mesh, [&] {
            return rhino::events::Event{
                .id = values::identity_of(object).id, .document = Document_origin::from(doc), .serial = object.RuntimeSerialNumber(), .value = static_cast<std::uint32_t>(mesh_type)
            };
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
        deliver(rhino_event_kind_alias_table, [&] {
            return alias_events.encode(event).and_then([&](rhino_alias_event encoded) -> std::optional<rhino::events::Event> {
                const auto value = std::to_underlying(encoded);
                const auto changed_from = [&](const CRhinoCommandAlias& prior) {
                    return Event_text::from(prior.m_alias, prior.m_macro).transform([&](Event_text text) {
                        return rhino::events::Event{.rows = std::move(text), .value = value, .previous = 1U, .index = index, .flag = prior.IsInstant()};
                    });
                };
                return previous != nullptr ? changed_from(*previous) : std::optional{rhino::events::Event{.value = value, .index = index}};
            });
        });
    }

    auto OnObjectReplaced(unsigned int document, unsigned int deleted, unsigned int added) -> void override {
        deliver(rhino_event_kind_object_replaced, [&] {
            const auto lookup = [document](unsigned int serial) { return values::borrowed(CRhinoObject::FromRuntimeSerialNumber(document, serial)); };
            const auto previous = lookup(deleted);
            const auto current = lookup(added);
            const auto active = current.or_else([&] { return previous; });
            const auto resolved = active.transform(&CRhinoObject::Document).and_then(values::borrowed<CRhinoDoc>);
            const auto identity = [](std::optional<const CRhinoObject&> object) static {
                return object.transform([](const CRhinoObject& held) static { return values::identity_of(held).id; }).value_or(rhino_uuid{});
            };
            return rhino::events::Event{
                .rows = Event_objects{.ids = {identity(previous)}},
                .id = identity(current),
                .document = resolved ? Document_origin::from(*resolved) : Document_origin::from(document),
                .serial = added,
                .previous = deleted
            };
        });
    }

    auto OnDeselectAllObjects(CRhinoDoc& doc, int count) -> void override {
        deliver(rhino_event_kind_clear_object_selection, [&] { return rhino::events::Event{.document = Document_origin::from(doc), .index = count}; });
    }

    auto OnCloseDocument(CRhinoDoc& doc) -> void override {
        protect([&] {
            notify_closing(doc);
            deliver(rhino_event_kind_document_closing, [&] { return rhino::events::Event{.document = Document_origin::from(doc)}; });
        });
    }

    auto observe_close(std::function<void(CRhinoDoc&)> callback, std::optional<std::uint32_t> document) -> std::expected<Close_listener, values::Rhino_error> {
        return ensure_attached().transform([&] {
            Close_listener listener{.observer = std::make_shared<const Close_observer>(std::move(callback), document, shared_from_this())};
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
            std::ranges::for_each(values::borrowed(observer.get()), [&doc](const Close_observer& live) { live.notify(doc); });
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
