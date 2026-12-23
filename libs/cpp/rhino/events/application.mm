#include <algorithm>
#include <atomic>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <utility>
#include <vector>

#include "rhino/events/watchers.hpp"
#include "rhino/values/enumerations.hpp"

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

class Close_registration {
public:
    struct Observer {
        std::function<void(CRhinoDoc&)> callback;
        std::optional<std::uint32_t> document;
        std::atomic<bool> active{true};

        auto notify(CRhinoDoc& doc, std::uint32_t serial) const noexcept -> void {
            const bool listening = document.value_or(serial) == serial && active.load(std::memory_order_acquire);
            std::ranges::for_each(values::borrowed(listening ? &callback : nullptr), [&doc](const auto& held) { values::contain(std::bind_front(std::cref(held), std::ref(doc))); });
        }
    };

    Close_registration(std::shared_ptr<Observer> observer, std::shared_ptr<Watcher> source) noexcept
        : observer_{std::move(observer)}, source_{std::move(source)} {}

    Close_registration(Close_registration&&) = delete("the registration owns one watcher attachment");
    auto operator=(Close_registration&&) -> Close_registration& = delete("the registration owns one watcher attachment");

    ~Close_registration() noexcept {
        observer_->active.store(false, std::memory_order_release);
        values::Protected_region::end(std::move(source_));
    }

private:
    std::shared_ptr<Observer> observer_;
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

    auto add_close(std::function<void(CRhinoDoc&)> callback, std::optional<std::uint32_t> document) -> std::expected<Close_listener, values::Rhino_error> {
        return ensure_attached().transform([&] {
            const auto observer = std::make_shared<Close_registration::Observer>(std::move(callback), document);
            Close_listener listener{.registration = std::make_shared<Close_registration>(observer, shared_from_this())};
            close_gate_.run([&] {
                auto next = close_entries_ ? *close_entries_ : std::vector<std::weak_ptr<Close_registration::Observer>>{};
                std::erase_if(next, [](const auto& row) static { return row.expired(); });
                next.emplace_back(observer);
                close_entries_ = std::make_shared<const std::vector<std::weak_ptr<Close_registration::Observer>>>(std::move(next));
            });
            return listener;
        });
    }

private:
    auto notify_closing(CRhinoDoc& doc) const -> void {
        const auto observers = close_gate_.run([this] noexcept { return close_entries_; });
        std::ranges::for_each(values::borrowed(observers.get()), [&doc](const auto& entries) {
            const auto serial = doc.RuntimeSerialNumber();
            std::ranges::for_each(entries, [&doc, serial](const auto& weak) {
                const auto listener = weak.lock();
                std::ranges::for_each(values::borrowed(listener.get()), [&doc, serial](const auto& held) { held.notify(doc, serial); });
            });
        });
    }

    std::shared_ptr<const std::vector<std::weak_ptr<Close_registration::Observer>>> close_entries_{};
    values::Unfair_lock close_gate_{};
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto Watchers::application() -> std::shared_ptr<Sdk_watcher<CRhinoEventWatcher>> { return Watcher::shared<Application_watcher>(); }

auto on_close_document(std::function<void(CRhinoDoc&)> callback, std::optional<std::uint32_t> document) -> std::expected<Close_listener, values::Rhino_error> {
    return values::all(values::require_main_thread(), values::require(static_cast<bool>(callback), values::Rhino_error::invalid)).and_then(values::Protected_region::prepare).and_then([&] {
        return Watcher::shared<Application_watcher>()->add_close(std::move(callback), document);
    });
}

}
