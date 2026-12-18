#include <algorithm>
#include <atomic>
#include <bit>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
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

class Close_registration {
public:
    Close_registration(std::function<void(CRhinoDoc&)> callback, std::optional<std::uint32_t> document) noexcept
        : callback_{std::move(callback)}, document_{document} {}

    auto notify(CRhinoDoc& doc) const noexcept -> void {
        const bool accepts = active_.load(std::memory_order_acquire) && (!document_ || *document_ == doc.RuntimeSerialNumber());
        const auto callback = accepts ? std::optional{std::cref(callback_)} : std::nullopt;
        std::ranges::for_each(callback, [&doc](const auto& held) { values::contain(std::bind_front(held, std::ref(doc))); });
    }

    auto withdraw() noexcept -> void { active_.store(false, std::memory_order_release); }

private:
    std::function<void(CRhinoDoc&)> callback_;
    std::optional<std::uint32_t> document_;
    std::atomic<bool> active_{true};
};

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

}

// --- [SERVICES] ------------------------------------------------------------------------

class Application_watcher final : public Sdk_watcher<CRhinoEventWatcher> {
public:
    Application_watcher()
        : Sdk_watcher{application_kinds, true, true} {}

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
        deliver(rhino_event_kind_clear_object_selection, [&] { return events::Event{.document = doc.RuntimeSerialNumber(), .index = count, .headless_document = doc.IsHeadless()}; });
    }

    auto OnCloseDocument(CRhinoDoc& doc) -> void override;

    auto add_close(std::function<void(CRhinoDoc&)> callback, std::optional<std::uint32_t> document) -> std::expected<std::shared_ptr<Close_registration>, values::Rhino_error> {
        return ensure_attached().transform([&] {
            auto registration = std::make_shared<Close_registration>(std::move(callback), document);
            close_gate_.run([&] { close_entries_.push_back(registration); });
            values::contain([this] { Enable(true); });
            return registration;
        });
    }

    auto remove_close(const std::shared_ptr<Close_registration>& registration) noexcept -> void {
        registration->withdraw();
        close_gate_.run([&] noexcept { std::erase(close_entries_, registration); });
    }

    auto prune_watcher() noexcept -> void { prune(); }

protected:
    auto needed() const noexcept -> bool override {
        return close_gate_.run([this] noexcept { return !close_entries_.empty(); });
    }

private:
    std::vector<std::shared_ptr<Close_registration>> close_entries_{};
    values::Unfair_lock close_gate_{};
};

auto Application_watcher::OnCloseDocument(CRhinoDoc& doc) -> void {
    values::contain([&] {
        const Callback region;
        const auto self = weak_from_this().lock();
        const auto callbacks = self ? close_gate_.run([this] { return close_entries_; }) : std::vector<std::shared_ptr<Close_registration>>{};
        std::ranges::for_each(callbacks, [&doc](const auto& registration) { registration->notify(doc); });
    });
}

namespace {

auto application_singleton() -> std::shared_ptr<Application_watcher> {
    [[clang::no_destroy]] static constinit const values::Unfair_lock gate{};
    [[clang::no_destroy]] static constinit std::weak_ptr<Application_watcher> current{};
    return gate.run([] {
        auto held = current.lock();
        const auto install = [] {
            auto watcher = std::make_shared<Application_watcher>();
            current = watcher;
            return watcher;
        };
        return held ? std::move(held) : install();
    });
}

}

// --- [SERVICES] ------------------------------------------------------------------------

Close_listener::Close_listener(std::shared_ptr<Application_watcher> watcher, std::shared_ptr<Close_registration> registration) noexcept
    : watcher_{std::move(watcher)}, registration_{std::move(registration)} {}

Close_listener::Close_listener(Close_listener&& other) noexcept = default;

auto Close_listener::operator=(Close_listener&& other) noexcept -> Close_listener& {
    Close_listener previous{std::move(other)};
    watcher_.swap(previous.watcher_);
    registration_.swap(previous.registration_);
    return *this;
}

Close_listener::~Close_listener() noexcept { reset(); }

auto Close_listener::reset() noexcept -> void {
    const values::Protected_region region;
    auto held = std::exchange(watcher_, nullptr);
    const auto registration = std::exchange(registration_, nullptr);
    std::ranges::for_each(values::borrowed(held.get()), [&](Application_watcher& app) noexcept {
        app.remove_close(registration);
        const auto prune_now = [&app] noexcept { app.prune_watcher(); };
        const auto prune_later = [&held] noexcept {
            values::contain([kept = held] {
                values::post([kept] {
                    const values::Protected_region retiring;
                    kept->prune_watcher();
                    values::Protected_region::end(kept);
                });
            });
        };
        values::on_main_thread() ? prune_now() : prune_later();
    });
    values::Protected_region::end(std::move(held));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto Watchers::application() -> std::shared_ptr<Sdk_watcher<CRhinoEventWatcher>> { return application_singleton(); }

auto on_close_document(std::function<void(CRhinoDoc&)> callback, std::optional<std::uint32_t> document) -> std::expected<Close_listener, values::Rhino_error> {
    return values::all(values::require_main_thread(), values::require(static_cast<bool>(callback), values::Rhino_error::invalid)).and_then([&] -> std::expected<Close_listener, values::Rhino_error> {
        auto watcher = application_singleton();
        return watcher->add_close(std::move(callback), document).transform([&](auto registration) { return Close_listener{std::move(watcher), std::move(registration)}; });
    });
}

}
