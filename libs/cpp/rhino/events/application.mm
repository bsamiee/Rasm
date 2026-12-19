#include <algorithm>
#include <atomic>
#include <bit>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/events/events.h"
#include "rhino/events/watchers.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/callbacks.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/host.hpp"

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
        : Sdk_watcher{true, true} {}

    // --- [EVENTS]

    auto OnUpdateObjectMesh(CRhinoDoc& doc, CRhinoObject& object, ON::mesh_type mesh_type) -> void override {
        deliver(rhino_event_kind_update_object_mesh, [&] {
            return events::Event{
                .id = std::bit_cast<rhino_uuid>(object.ModelObjectId()),
                .document = doc.RuntimeSerialNumber(),
                .serial = object.RuntimeSerialNumber(),
                .value = static_cast<std::uint32_t>(mesh_type),
                .headless_document = doc.IsHeadless()
            };
        });
    }

    auto DeleteLayerCheck(CRhinoDoc& doc, ON_SimpleArray<int>& layer_index_list, bool quiet) -> int override {
        const auto unchanged = [&] { return CRhinoEventWatcher::DeleteLayerCheck(doc, layer_index_list, quiet); };
        return values::contain(unchanged, [&] {
            const auto answer = vote(layer_index_list, {.document = doc.RuntimeSerialNumber(), .flag = quiet, .headless_document = doc.IsHeadless()}).transform([&](const auto& layers) {
                const auto retained = std::ranges::count_if(layers, [](std::int32_t layer) static { return layer >= 0; });
                const auto partial = retained > 0 && retained != std::ranges::ssize(layers) ? std::optional{std::span{layers}} : std::nullopt;
                std::ranges::for_each(partial, [&](std::span<const std::int32_t> kept) { std::ranges::copy(kept, layer_index_list.begin()); });
                return retained == 0 ? 0 : partial ? 2 : 1;
            });
            return answer ? *answer : unchanged();
        });
    }

    auto AliasTableEvent(alias_event event, const CRhinoAppAliasList&, int alias_index, const CRhinoCommandAlias* old_settings) -> void override {
        deliver(rhino_event_kind_alias_table, [&] {
            return alias_events.encode(event).transform([&](rhino_alias_event encoded) {
                const auto value = std::to_underlying(encoded);
                return old_settings == nullptr
                           ? events::Event{.value = value, .index = alias_index}
                           : events::Event{.value = value, .previous = 1U, .index = alias_index, .flag = old_settings->IsInstant()}.with_texts(old_settings->m_alias, old_settings->m_macro);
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
        deliver(rhino_event_kind_clear_object_selection, [&] { return events::Event{.document = doc.RuntimeSerialNumber(), .index = count, .headless_document = doc.IsHeadless()}; });
    }

    auto OnCloseDocument(CRhinoDoc& doc) -> void override {
        values::contain([&] {
            const Callback region;
            const auto entries = close_gate_.run([this] { return close_entries_; });
            const auto accepts = [serial = doc.RuntimeSerialNumber()](const auto& entry) { return entry->active.load(std::memory_order_acquire) && entry->document.value_or(serial) == serial; };
            std::ranges::for_each(entries | std::views::filter(accepts), [&doc](const auto& entry) { values::contain(std::bind_front(std::cref(entry->callback), std::ref(doc))); });
        });
    }

    auto add_close(std::function<void(CRhinoDoc&)> callback, std::optional<std::uint32_t> document) -> std::expected<Close_listener, values::Rhino_error> {
        return ensure_attached().transform([&] {
            const auto entry = std::make_shared<Close_entry>(std::move(callback), document);
            close_gate_.run([&] { close_entries_.push_back(entry); });
            auto withdraw = [this, entry, owner = shared_from_this()](this auto&&, void* _Nullable) noexcept {
                entry->active.store(false, std::memory_order_release);
                close_gate_.run([&] noexcept { std::erase(close_entries_, entry); });
                retire(std::move(owner));
            };
            Close_listener listener{.registration = std::shared_ptr<void>{nullptr, std::move(withdraw)}};
            values::contain([this] { Enable(true); });
            return listener;
        });
    }

protected:
    auto needed() const noexcept -> bool override {
        return close_gate_.run([this] noexcept { return !close_entries_.empty(); });
    }

private:
    struct Close_entry {
        std::function<void(CRhinoDoc&)> callback;
        std::optional<std::uint32_t> document;
        std::atomic<bool> active{true};
    };

    std::vector<std::shared_ptr<Close_entry>> close_entries_{};
    values::Unfair_lock close_gate_{};
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto Watchers::application() -> std::shared_ptr<Sdk_watcher<CRhinoEventWatcher>> { return Watcher::shared<Application_watcher>(); }

auto on_close_document(std::function<void(CRhinoDoc&)> callback, std::optional<std::uint32_t> document) -> std::expected<Close_listener, values::Rhino_error> {
    return values::all(values::require_main_thread(), values::require(static_cast<bool>(callback), values::Rhino_error::invalid)).and_then([&] {
        return Watcher::shared<Application_watcher>()->add_close(std::move(callback), document);
    });
}

}
