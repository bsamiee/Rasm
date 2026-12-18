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
    Snapshot_hold(std::uint32_t document, const ON_UUID& id, events::Close_listener listener) noexcept
        : listener_{std::move(listener)}, id_{id}, document_{document} {}

    Snapshot_hold(const Snapshot_hold&) = delete;
    auto operator=(const Snapshot_hold&) -> Snapshot_hold& = delete;
    Snapshot_hold(Snapshot_hold&&) = delete("a temporary snapshot has one owner");
    auto operator=(Snapshot_hold&&) -> Snapshot_hold& = delete("a temporary snapshot has one owner");

    ~Snapshot_hold() noexcept {
        listener_.reset();
        values::contain([this] { std::ranges::for_each(values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(document_)), [this](CRhinoDoc& found) { discard(found, id_); }); });
    }

    static auto create(CRhinoDoc& found) -> std::expected<std::shared_ptr<Snapshot_hold>, values::Rhino_error> {
        const auto document = found.RuntimeSerialNumber();
        return values::filled(ON_UUID{ON_nil_uuid}, values::Rhino_error::declined, [&found](ON_UUID& id) { return found.Properties().SnapshotsTemporarySave(id) && !ON_UuidIsNil(id); })
            .and_then([&found, document](const ON_UUID& id) {
                auto unowned = boost::scope::make_scope_exit([&found, &id] noexcept { values::contain([&] { discard(found, id); }); });
                return events::on_close_document([document, id](CRhinoDoc& closing) {
                    std::ranges::for_each(closing.RuntimeSerialNumber() == document ? std::optional<CRhinoDoc&>{closing} : std::nullopt, [&id](CRhinoDoc& held) { discard(held, id); });
                }).transform([&](events::Close_listener listener) {
                    auto held = std::make_shared<Snapshot_hold>(document, id, std::move(listener));
                    unowned.set_active(false);
                    return held;
                });
            });
    }

    auto restore() const -> std::expected<void, values::Rhino_error> {
        return values::document_of(document_).and_then([this](CRhinoDoc& found) { return values::require(found.Properties().SnapshotsTemporaryRestore(id_), values::Rhino_error::declined); });
    }

private:
    static auto discard(CRhinoDoc& found, const ON_UUID& id) -> void { found.Properties().SnapshotsDeleteTemporarySave(id); }

    events::Close_listener listener_;
    ON_UUID id_;
    std::uint32_t document_;
};

class History_pause {
public:
    History_pause(CRhinoHistoryManager& history, std::uint32_t document)
        : document_{document}, recording_{history.HistoryRecordingEnabled()}, next_command_{history.RecordNextCommand()} {
        history.EnableHistoryRecording(false);
        history.SetRecordNextCommand(false);
    }

    History_pause(const History_pause&) = delete;
    auto operator=(const History_pause&) -> History_pause& = delete;
    History_pause(History_pause&&) = delete("a history pause owns a recording setting");
    auto operator=(History_pause&&) -> History_pause& = delete("a history pause owns a recording setting");

    ~History_pause() noexcept {
        values::contain([this] {
            registry().erase(document_);
            const auto history = values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(document_)).and_then([](CRhinoDoc& found) static { return values::borrowed(RhinoHistoryManager(&found)); });
            std::ranges::for_each(history, [this](CRhinoHistoryManager& held) {
                held.EnableHistoryRecording(recording_);
                held.SetRecordNextCommand(next_command_);
            });
        });
    }

    static auto acquire(CRhinoHistoryManager& history, std::uint32_t document) -> std::shared_ptr<History_pause> {
        auto& shared = registry()[document];
        auto live = shared.lock();
        const auto start = [&] {
            auto pause = std::make_shared<History_pause>(history, document);
            shared = pause;
            return pause;
        };
        return live != nullptr ? std::move(live) : start();
    }

private:
    static auto registry() -> ankerl::unordered_dense::map<std::uint32_t, std::weak_ptr<History_pause>>& {
        [[clang::no_destroy]] static ankerl::unordered_dense::map<std::uint32_t, std::weak_ptr<History_pause>> held;
        return held;
    }

    std::uint32_t document_;
    bool recording_;
    bool next_command_;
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
