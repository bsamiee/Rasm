#include "leases.hpp"

#include <ankerl/unordered_dense.h>

#include <algorithm>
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

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "documents.hpp"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/callbacks.hpp"
#include "rhino/errors.hpp"
#include "rhino/events/watchers.hpp"
#include "rhino/identities.h"
#include "rhino/threads.hpp"

using data::outcomes::borrowed;
using data::outcomes::Overloaded;

namespace rhino::document {

// --- [TYPES] ---------------------------------------------------------------------------

class Leases::Lease {
    class [[clang::capability("mutex"), clang::reentrant_capability]] Document_lock {
    public:
        [[clang::acquire_capability]] auto lock() -> void { held_.lock(); }

        [[clang::release_capability]] auto unlock() noexcept -> void { held_.unlock(); }

    private:
        std::recursive_mutex held_;
    };

    struct History_pauses {
        values::Unfair_lock lock{};
        ankerl::unordered_dense::map<std::uint32_t, std::weak_ptr<Lease>> documents{};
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
                    const auto live = borrowed(closing ? nullptr : CRhinoDoc::FromRuntimeSerialNumber(document));
                    auto current = live | std::views::filter([](const CRhinoDoc& doc) static { return !doc.IsClosing(); });
                    retired.saved.visit(Overloaded{
                        [](std::monostate) static {},
                        [&](ON_UUID id) { std::ranges::for_each(current, [id](CRhinoDoc& doc) { doc.Properties().SnapshotsDeleteTemporarySave(id); }); },
                        [&](bool next) {
                            auto& active = pauses();
                            active.lock.run([&] { active.documents.erase(document); });
                            std::ranges::for_each(current, [next](CRhinoDoc& doc) {
                                std::ranges::for_each(borrowed(RhinoHistoryManager(&doc)), [next](CRhinoHistoryManager& history) {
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

    const std::shared_ptr<State> state_;

public:
    explicit Lease(std::uint32_t document)
        : state_{std::make_shared<State>(document)} {}

    Lease(const Lease&) = delete;
    auto operator=(const Lease&) -> Lease& = delete;

    ~Lease() noexcept { state_->end(false); }

    // --- [SNAPSHOTS]

    auto restore() const -> std::expected<void, values::Rhino_error> {
        return state_->with_document([this](CRhinoDoc& doc) {
            const auto snapshot =
                state_->registration->saved.visit(Overloaded{[](ON_UUID id) static { return std::optional{id}; }, [](auto) static -> std::optional<ON_UUID> { return std::nullopt; }});
            return values::present(snapshot, values::Rhino_error::mismatched).and_then([&doc](ON_UUID id) {
                return values::require(doc.Properties().SnapshotsTemporaryRestore(id), values::Rhino_error::declined);
            });
        });
    }

    static auto snapshot(std::uint32_t document) -> std::expected<std::shared_ptr<Lease>, values::Rhino_error> {
        return open(document, [](CRhinoDoc& doc, const std::shared_ptr<Lease>& lease) static {
            return values::filled(ON_nil_uuid, values::Rhino_error::declined, [&doc](ON_UUID& id) {
                return doc.Properties().SnapshotsTemporarySave(id) && !ON_UuidIsNil(id);
            }).transform([&lease](ON_UUID id) { std::ranges::for_each(lease->state_->registration, [id](Registration& record) { record.saved = id; }); });
        });
    }

    // --- [HISTORY]

    static auto pause_history(std::uint32_t document) -> std::expected<std::shared_ptr<Lease>, values::Rhino_error> {
        auto& active = pauses();
        auto current = active.lock.run([&] noexcept {
            const auto found = active.documents.find(document);
            return found == active.documents.end() ? nullptr : found->second.lock();
        });
        return current ? current->state_->with_document([&](CRhinoDoc&) { return std::expected<std::shared_ptr<Lease>, values::Rhino_error>{std::move(current)}; })
                       : open(document, [&](CRhinoDoc& doc, const std::shared_ptr<Lease>& lease) {
                             return values::present(RhinoHistoryManager(&doc), values::Rhino_error::missing).and_then([&](CRhinoHistoryManager& history) {
                                 const bool next = history.RecordNextCommand();
                                 const auto depth = history.RecordSettingStackCount();
                                 history.PushRecordSetting();
                                 return values::require(history.RecordSettingStackCount() > depth, values::Rhino_error::out_of_memory).transform([&] {
                                     lease->state_->registration->saved = next;
                                     active.lock.run([&] { active.documents.insert_or_assign(document, lease); });
                                     history.EnableHistoryRecording(false);
                                 });
                             });
                         });
    }

private:
    // --- [LIFETIME]

    static auto live_document(std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoDoc>, values::Rhino_error> {
        return document_at(serial).and_then([](CRhinoDoc& doc) static { return values::present(doc.IsClosing() ? nullptr : &doc, values::Rhino_error::missing); });
    }

    static auto open(std::uint32_t document, std::invocable<CRhinoDoc&, const std::shared_ptr<Lease>&> auto acquire) -> std::expected<std::shared_ptr<Lease>, values::Rhino_error> {
        auto lease = std::make_shared<Lease>(document);
        auto& state = *lease->state_;
        return events::on_close_document(
            [weak = std::weak_ptr{lease->state_}](CRhinoDoc&) {
                const auto active = weak.lock();
                std::ranges::for_each(borrowed(active.get()), [](State& held) static { held.end(true); });
            },
            document)
            .and_then([&](events::Close_listener listener) {
                return state.with_document([&](CRhinoDoc& doc) {
                    state.registration->listener = std::move(listener);
                    return std::invoke(acquire, doc, lease).and_then([&] {
                        return values::require(state.registration.has_value(), values::Rhino_error::missing).transform([&] { return std::move(lease); });
                    });
                });
            });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto Leases::save_snapshot(std::uint32_t document) -> std::expected<rhino_handle, values::Rhino_error> {
    return Lease::snapshot(document).and_then([this](std::shared_ptr<Lease> lease) { return leases_.emplace(std::move(lease)); });
}

auto Leases::restore_snapshot(rhino_handle handle) -> std::expected<void, values::Rhino_error> {
    return values::require_main_thread().and_then([this, handle] { return leases_.copy(handle); }).and_then([](const std::shared_ptr<Lease>& lease) static { return lease->restore(); });
}

auto Leases::pause_history(std::uint32_t document) -> std::expected<rhino_handle, values::Rhino_error> {
    return Lease::pause_history(document).and_then([this](std::shared_ptr<Lease> lease) { return leases_.emplace(std::move(lease)); });
}

auto Leases::release(rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error> {
    return values::all(values::require_main_thread().and_then([this, handle] { return leases_.take(handle); }));
}

}
