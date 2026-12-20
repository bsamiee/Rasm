#include "rhino/document/holds.hpp"

#include <ankerl/unordered_dense.h>

#include <algorithm>
#include <bit>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <utility>
#include <variant>

#include "rhino/events/watchers.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/callbacks.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"

namespace rhino::document {

// --- [SERVICES] ------------------------------------------------------------------------

class Holds::Hold {
    class [[clang::capability("mutex"), clang::reentrant_capability]] Document_lock {
    public:
        [[clang::acquire_capability]] auto lock() -> void { held_.lock(); }

        [[clang::release_capability]] auto unlock() noexcept -> void { held_.unlock(); }

    private:
        std::recursive_mutex held_;
    };

    struct History_pauses {
        values::Unfair_lock lock{};
        ankerl::unordered_dense::map<std::uint32_t, std::weak_ptr<Hold>> documents{};
    };

    static auto pauses() -> History_pauses& {
        [[clang::no_destroy]] static History_pauses active;
        return active;
    }

    struct Registration {
        events::Close_listener listener{};
        std::variant<std::monostate, ON_UUID, bool> saved{};
    };

    struct State {
        const std::uint32_t document;
        Document_lock gate{};
        std::optional<Registration> registration{std::in_place};

        auto with_document(std::invocable<CRhinoDoc&> auto use) {
            const std::scoped_lock guard{gate};
            return values::require(registration.has_value(), values::Rhino_error::missing).and_then([this] { return live_document(document); }).and_then(std::move(use));
        }

        auto end(bool closing) noexcept -> void {
            values::contain([&] {
                const std::scoped_lock guard{gate};
                std::ranges::for_each(std::exchange(registration, std::nullopt), [&](const Registration& retired) {
                    const auto live = values::borrowed(closing ? nullptr : CRhinoDoc::FromRuntimeSerialNumber(document));
                    auto current = live | std::views::filter([](const CRhinoDoc& doc) static { return !doc.IsClosing(); });
                    retired.saved.visit(values::Overloaded{
                        [](std::monostate) static {},
                        [&](ON_UUID id) { std::ranges::for_each(current, [id](CRhinoDoc& doc) { doc.Properties().SnapshotsDeleteTemporarySave(id); }); },
                        [&](bool next) {
                            auto& active = pauses();
                            active.lock.run([&] { active.documents.erase(document); });
                            std::ranges::for_each(current, [next](CRhinoDoc& doc) {
                                std::ranges::for_each(values::borrowed(RhinoHistoryManager(&doc)), [next](CRhinoHistoryManager& history) {
                                    history.PopRecordSetting();
                                    history.SetRecordNextCommand(next);
                                });
                            });
                        }
                    });
                });
            });
        }
    };

public:
    explicit Hold(std::uint32_t document)
        : state_{std::make_shared<State>(document)} {}

    Hold(const Hold&) = delete;
    auto operator=(const Hold&) -> Hold& = delete;

    ~Hold() noexcept { state_->end(false); }

    auto restore() const -> std::expected<void, values::Rhino_error> {
        return state_->with_document([this](CRhinoDoc& doc) {
            const auto snapshot = state_->registration->saved.visit(values::Overloaded{
                [](ON_UUID id) static { return std::optional{id}; },
                [](auto) static -> std::optional<ON_UUID> { return std::nullopt; }
            });
            return values::present(snapshot, values::Rhino_error::mismatched).and_then([&doc](ON_UUID id) {
                return values::require(doc.Properties().SnapshotsTemporaryRestore(id), values::Rhino_error::declined);
            });
        });
    }

    static auto snapshot(std::uint32_t document) -> std::expected<std::shared_ptr<Hold>, values::Rhino_error> {
        return open(document, [](CRhinoDoc& doc, const std::shared_ptr<Hold>& hold) static {
            return values::filled(ON_nil_uuid, values::Rhino_error::declined, [&doc](ON_UUID& id) {
                return doc.Properties().SnapshotsTemporarySave(id) && !ON_UuidIsNil(id);
            }).transform([&hold](ON_UUID id) { std::ranges::for_each(hold->state_->registration, [id](Registration& record) { record.saved = id; }); });
        });
    }

    static auto pause(std::uint32_t document) -> std::expected<std::shared_ptr<Hold>, values::Rhino_error> {
        auto& active = pauses();
        auto current = active.lock.run([&] noexcept {
            const auto found = active.documents.find(document);
            return found == active.documents.end() ? nullptr : found->second.lock();
        });
        return current ? current->state_->with_document([&](CRhinoDoc&) { return std::expected<std::shared_ptr<Hold>, values::Rhino_error>{std::move(current)}; })
                       : open(document, [&](CRhinoDoc& doc, const std::shared_ptr<Hold>& hold) {
                             return values::present(RhinoHistoryManager(&doc), values::Rhino_error::missing).and_then([&](CRhinoHistoryManager& history) {
                                 const bool next = history.RecordNextCommand();
                                 const auto depth = history.RecordSettingStackCount();
                                 history.PushRecordSetting();
                                 return values::require(history.RecordSettingStackCount() > depth, values::Rhino_error::out_of_memory).transform([&] {
                                     hold->state_->registration->saved = next;
                                     active.lock.run([&] { active.documents.insert_or_assign(document, hold); });
                                     history.EnableHistoryRecording(false);
                                 });
                             });
                         });
    }

private:
    static auto live_document(std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoDoc>, values::Rhino_error> {
        return document_at(serial).and_then([](CRhinoDoc& doc) static { return values::present(doc.IsClosing() ? nullptr : &doc, values::Rhino_error::missing); });
    }

    static auto open(std::uint32_t document, std::invocable<CRhinoDoc&, const std::shared_ptr<Hold>&> auto acquire) -> std::expected<std::shared_ptr<Hold>, values::Rhino_error> {
        auto hold = std::make_shared<Hold>(document);
        auto& state = *hold->state_;
        return events::on_close_document(
            [weak = std::weak_ptr{hold->state_}](CRhinoDoc&) {
                const auto active = weak.lock();
                std::ranges::for_each(values::borrowed(active.get()), [](State& held) static { held.end(true); });
            },
            document)
            .and_then([&](events::Close_listener listener) {
                return state.with_document([&](CRhinoDoc& doc) {
                    state.registration->listener = std::move(listener);
                    return std::invoke(acquire, doc, hold).and_then([&] {
                        return values::require(state.registration.has_value(), values::Rhino_error::missing).transform([&] { return std::move(hold); });
                    });
                });
            });
    }

    const std::shared_ptr<State> state_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto document_at(std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoDoc>, values::Rhino_error> {
    return values::require_main_thread().and_then([serial] { return values::document_of(serial); });
}

auto object_at(const rhino_object& object) -> std::expected<std::reference_wrapper<const CRhinoObject>, values::Rhino_error> {
    return values::require_main_thread().and_then([&object] { return values::object_of(object); });
}

auto viewport_in(const CRhinoDoc& document, const rhino_uuid& id) -> std::expected<std::reference_wrapper<const CRhinoViewport>, values::Rhino_error> {
    const auto wanted = std::bit_cast<ON_UUID>(id);
    const auto* const local = document.ViewportFromId(wanted);
    const auto resolve = [&] {
        const auto global = values::borrowed<const CRhinoViewport>(CRhinoViewport::FromViewportId(wanted));
        const auto detail = [&] {
            CRhinoObjectIterator objects{document, CRhinoObjectIterator::undeleted_objects, CRhinoObjectIterator::active_and_reference_objects};
            objects.SetObjectFilter(ON::detail_object);
            auto views = values::objects_in(objects) | std::views::transform([](const CRhinoObject& object) static {
                return values::borrowed(CRhinoDetailViewObject::Cast(&object)).transform([](const CRhinoDetailViewObject& row) static -> const CRhinoViewport& { return row.Viewport(); });
            }) | std::views::join;
            const auto found = std::ranges::find(views, wanted, &CRhinoViewport::ViewportId);
            return values::borrowed(found == views.end() ? nullptr : &*found);
        };
        return values::present(
            global && global->DocumentRuntimeSerialNumber() == document.RuntimeSerialNumber() ? global : detail(), global ? values::Rhino_error::mismatched : values::Rhino_error::missing);
    };
    return local != nullptr && local->ViewportId() == wanted ? values::present(local, values::Rhino_error::missing) : resolve();
}

auto viewport_at(std::uint32_t document, const rhino_uuid& id) -> std::expected<std::reference_wrapper<const CRhinoViewport>, values::Rhino_error> {
    return document_at(document).and_then(std::bind_back(viewport_in, std::cref(id)));
}

auto Holds::hold_snapshot(std::uint32_t document) -> std::expected<rhino_handle, values::Rhino_error> {
    return Hold::snapshot(document).and_then([this](std::shared_ptr<Hold> held) { return holds_.emplace(std::move(held)); });
}

auto Holds::restore_snapshot_hold(rhino_handle handle) -> std::expected<void, values::Rhino_error> {
    return values::require_main_thread().and_then([this, handle] { return holds_.find(handle); }).and_then([](std::shared_ptr<Hold> held) static { return held->restore(); });
}

auto Holds::pause_history(std::uint32_t document) -> std::expected<rhino_handle, values::Rhino_error> {
    return Hold::pause(document).and_then([this](std::shared_ptr<Hold> held) { return holds_.emplace(std::move(held)); });
}

auto Holds::release(rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error> {
    return values::all(values::require_main_thread().and_then([this, handle] { return holds_.take(handle); }));
}

}
