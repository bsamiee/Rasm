#include "rhino/document/holds.hpp"

#include <ankerl/unordered_dense.h>
#include <boost/scope/scope_exit.hpp>

#include <algorithm>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <utility>

#include "rhino/events/watchers.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"

namespace rhino::document {

// --- [SERVICES] ------------------------------------------------------------------------

class Snapshot_hold {
public:
    Snapshot_hold(std::uint32_t document, std::shared_ptr<std::optional<ON_UUID>> state, events::Close_listener listener) noexcept
        : state_{std::move(state)}, listener_{std::move(listener)}, document_{document} {}

    Snapshot_hold(const Snapshot_hold&) = delete;
    auto operator=(const Snapshot_hold&) -> Snapshot_hold& = delete;
    Snapshot_hold(Snapshot_hold&&) = delete("a temporary snapshot has one owner");
    auto operator=(Snapshot_hold&&) -> Snapshot_hold& = delete("a temporary snapshot has one owner");

    ~Snapshot_hold() noexcept {
        listener_.reset();
        values::contain([this] { std::ranges::for_each(values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(document_)), [this](CRhinoDoc& found) { discard(found, *state_); }); });
    }

    static auto create(CRhinoDoc& found) -> std::expected<std::shared_ptr<Snapshot_hold>, values::Rhino_error> {
        const auto document = found.RuntimeSerialNumber();
        return values::filled(ON_UUID{ON_nil_uuid}, values::Rhino_error::declined, [&found](ON_UUID& id) {
            return found.Properties().SnapshotsTemporarySave(id) && !ON_UuidIsNil(id);
        }).and_then([&found, document](const ON_UUID& id) {
            auto state = std::make_shared<std::optional<ON_UUID>>(id);
            auto unowned = boost::scope::make_scope_exit([&found, state] noexcept { values::contain([&] { discard(found, *state); }); });
            return events::on_close_document(
                [weak = std::weak_ptr<std::optional<ON_UUID>>{state}](CRhinoDoc& closing) {
                    const auto active = weak.lock();
                    std::ranges::for_each(values::borrowed(active.get()), [&closing](std::optional<ON_UUID>& held) { discard(closing, held); });
                },
                document)
                .transform([&](events::Close_listener listener) {
                    auto held = std::make_shared<Snapshot_hold>(document, std::move(state), std::move(listener));
                    unowned.set_active(false);
                    return held;
                });
        });
    }

    auto restore() const -> std::expected<void, values::Rhino_error> {
        return values::present(*state_, values::Rhino_error::missing).and_then([this](const ON_UUID& id) {
            return values::document_of(document_).and_then([&id](CRhinoDoc& found) { return values::require(found.Properties().SnapshotsTemporaryRestore(id), values::Rhino_error::declined); });
        });
    }

private:
    static auto discard(CRhinoDoc& found, std::optional<ON_UUID>& state) -> void {
        std::ranges::for_each(std::exchange(state, std::nullopt), [&found](const ON_UUID& id) { found.Properties().SnapshotsDeleteTemporarySave(id); });
    }

    std::shared_ptr<std::optional<ON_UUID>> state_;
    events::Close_listener listener_;
    std::uint32_t document_;
};

class History_pause {
public:
    struct State {
        std::optional<std::uint32_t> document;
        bool next_command;
    };

    History_pause(std::shared_ptr<State> state, events::Close_listener listener) noexcept
        : state_{std::move(state)}, listener_{std::move(listener)} {}

    History_pause(const History_pause&) = delete;
    auto operator=(const History_pause&) -> History_pause& = delete;
    History_pause(History_pause&&) = delete("a history pause owns a recording setting");
    auto operator=(History_pause&&) -> History_pause& = delete("a history pause owns a recording setting");

    ~History_pause() noexcept {
        listener_.reset();
        values::contain([this] { finish(*state_, state_->document.and_then([](std::uint32_t document) static { return values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(document)); })); });
    }

    static auto acquire(CRhinoHistoryManager& history, std::uint32_t document) -> std::expected<std::shared_ptr<History_pause>, values::Rhino_error> {
        auto& entries = registry();
        const auto found = entries.find(document);
        auto live = found != entries.end() ? found->second.lock() : std::shared_ptr<History_pause>{};
        const auto start = [&] -> std::expected<std::shared_ptr<History_pause>, values::Rhino_error> {
            const bool next_command = history.RecordNextCommand();
            const auto depth = history.RecordSettingStackCount();
            history.PushRecordSetting();
            return values::require(history.RecordSettingStackCount() > depth, values::Rhino_error::out_of_memory).and_then([&] {
                auto rollback = boost::scope::make_scope_exit([&history, next_command] noexcept {
                    values::contain([&] {
                        history.PopRecordSetting();
                        history.SetRecordNextCommand(next_command);
                    });
                });
                auto state = std::make_shared<State>(State{.document = document, .next_command = next_command});
                return events::on_close_document(
                    [weak = std::weak_ptr<State>{state}](CRhinoDoc& closing) {
                        const auto held = weak.lock();
                        std::ranges::for_each(values::borrowed(held.get()), [&closing](State& current) { finish(current, closing); });
                    },
                    document)
                    .transform([&](events::Close_listener listener) {
                        history.EnableHistoryRecording(false);
                        history.SetRecordNextCommand(false);
                        auto pause = std::make_shared<History_pause>(std::move(state), std::move(listener));
                        rollback.set_active(false);
                        entries.insert_or_assign(document, pause);
                        return pause;
                    });
            });
        };
        return live != nullptr ? std::expected<std::shared_ptr<History_pause>, values::Rhino_error>{std::move(live)} : start();
    }

private:
    static auto registry() -> ankerl::unordered_dense::map<std::uint32_t, std::weak_ptr<History_pause>>& {
        [[clang::no_destroy]] static ankerl::unordered_dense::map<std::uint32_t, std::weak_ptr<History_pause>> held;
        return held;
    }

    static auto finish(State& state, std::optional<CRhinoDoc&> doc) -> void {
        std::ranges::for_each(std::exchange(state.document, std::nullopt), [&state, &doc](std::uint32_t document) {
            registry().erase(document);
            const auto history = doc.and_then([](CRhinoDoc& found) static { return values::borrowed(RhinoHistoryManager(&found)); });
            std::ranges::for_each(history, [&state](CRhinoHistoryManager& held) {
                held.PopRecordSetting();
                held.SetRecordNextCommand(state.next_command);
            });
        });
    }

    std::shared_ptr<State> state_;
    events::Close_listener listener_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto document_at(std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoDoc>, values::Rhino_error> {
    return values::require_main_thread().and_then([serial] { return values::document_of(serial); });
}

auto object_at(const rhino_object& object) -> std::expected<std::reference_wrapper<const CRhinoObject>, values::Rhino_error> {
    return values::require_main_thread().and_then([&object] { return values::object_of(object); });
}

auto Holds::hold_snapshot(std::uint32_t document) -> std::expected<rhino_handle, values::Rhino_error> {
    return document_at(document).and_then([this](CRhinoDoc& found) { return holds_.add([&found] { return Snapshot_hold::create(found); }); });
}

auto Holds::restore_snapshot_hold(rhino_handle handle) -> std::expected<void, values::Rhino_error> {
    return values::require_main_thread().and_then([this, handle] { return holds_.find(handle); }).and_then([](const auto& held) static {
        return held.get().visit(values::Overloaded{
            [](const std::shared_ptr<Snapshot_hold>& snapshot) static { return snapshot->restore(); },
            [](const std::shared_ptr<History_pause>&) static -> std::expected<void, values::Rhino_error> { return std::unexpected{values::Rhino_error::mismatched}; }
        });
    });
}

auto Holds::pause_history(std::uint32_t document) -> std::expected<rhino_handle, values::Rhino_error> {
    return document_at(document)
        .and_then([](CRhinoDoc& found) static { return values::present(RhinoHistoryManager(&found), values::Rhino_error::missing); })
        .and_then([this, document](CRhinoHistoryManager& history) { return holds_.add([&history, document] { return History_pause::acquire(history, document); }); });
}

auto Holds::release(rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error> {
    return values::require_main_thread().and_then([this, handle] { return holds_.remove(handle); });
}

}
