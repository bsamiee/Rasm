#include "rhino/document/holds.hpp"

#include <ankerl/unordered_dense.h>

#include <algorithm>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <utility>
#include <variant>

#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"

namespace rhino::document {

// --- [SERVICES] ------------------------------------------------------------------------

class Snapshot_hold {
public:
    explicit Snapshot_hold(std::uint32_t document) noexcept
        : document_{document} {}

    Snapshot_hold(const Snapshot_hold&) = delete;
    auto operator=(const Snapshot_hold&) -> Snapshot_hold& = delete;
    Snapshot_hold(Snapshot_hold&&) = delete("a temporary snapshot has one owner");
    auto operator=(Snapshot_hold&&) -> Snapshot_hold& = delete("a temporary snapshot has one owner");

    ~Snapshot_hold() noexcept {
        std::ranges::for_each(snapshot_,
            [this](const ON_UUID& id) { values::contain([&] { return values::document_of(document_).transform([&id](CRhinoDoc& found) { found.Properties().SnapshotsDeleteTemporarySave(id); }); }); });
    }

    auto save(CRhinoDocProperties& properties) -> std::expected<void, values::Rhino_error> {
        ON_UUID id = ON_nil_uuid;
        const bool accepted = properties.SnapshotsTemporarySave(id);
        snapshot_ = ON_UuidIsNil(id) ? std::nullopt : std::optional{id};
        return values::require(accepted && snapshot_.has_value(), values::Rhino_error::declined);
    }

    auto restore() const -> std::expected<void, values::Rhino_error> {
        return values::document_of(document_).and_then([this](CRhinoDoc& found) { return values::require(found.Properties().SnapshotsTemporaryRestore(*snapshot_), values::Rhino_error::declined); });
    }

private:
    std::uint32_t document_;
    std::optional<ON_UUID> snapshot_;
};

class History_pause {
public:
    explicit History_pause(std::uint32_t document) noexcept
        : document_{document} {}

    History_pause(const History_pause&) = delete;
    auto operator=(const History_pause&) -> History_pause& = delete;
    History_pause(History_pause&&) = delete("a history pause owns a recording setting");
    auto operator=(History_pause&&) -> History_pause& = delete("a history pause owns a recording setting");

    ~History_pause() noexcept {
        std::ranges::for_each(record_next_, [this](bool record_next) {
            values::contain([&] {
                active().erase(document_);
                return values::document_of(document_).transform([record_next](CRhinoDoc& found) {
                    std::ranges::for_each(values::borrowed(RhinoHistoryManager(&found)), [record_next](CRhinoHistoryManager& history) {
                        history.PopRecordSetting();
                        history.SetRecordNextCommand(record_next);
                    });
                });
            });
        });
    }

    static auto acquire(CRhinoHistoryManager& history, std::uint32_t document) -> std::expected<std::shared_ptr<History_pause>, values::Rhino_error> {
        auto& entries = active();
        const auto found = entries.find(document);
        const auto held = found != entries.end() ? found->second.lock() : std::shared_ptr<History_pause>{};
        return held != nullptr ? std::expected<std::shared_ptr<History_pause>, values::Rhino_error>{held} : [&] {
            auto pause = std::make_shared<History_pause>(document);
            const bool record_next = history.RecordNextCommand();
            const auto count = history.RecordSettingStackCount();
            history.PushRecordSetting();
            return values::require(history.RecordSettingStackCount() > count, values::Rhino_error::out_of_memory).transform([&] {
                pause->record_next_.emplace(record_next);
                entries.insert_or_assign(document, pause);
                history.EnableHistoryRecording(false);
                history.SetRecordNextCommand(false);
                return std::move(pause);
            });
        }();
    }

private:
    static auto active() -> ankerl::unordered_dense::map<std::uint32_t, std::weak_ptr<History_pause>>& {
        [[clang::no_destroy]] static ankerl::unordered_dense::map<std::uint32_t, std::weak_ptr<History_pause>> entries;
        return entries;
    }

    std::uint32_t document_;
    std::optional<bool> record_next_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto document_at(std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoDoc>, values::Rhino_error> {
    return values::require_main_thread().and_then([serial] { return values::document_of(serial); });
}

auto object_at(const rhino_object& object) -> std::expected<std::reference_wrapper<const CRhinoObject>, values::Rhino_error> {
    return values::require_main_thread().and_then([&object] { return values::object_of(object); });
}

auto Holds::hold_snapshot(std::uint32_t document) -> std::expected<rhino_handle, values::Rhino_error> {
    return values::document_of(document).and_then([this, document](CRhinoDoc& found) {
        return holds_.add([&found, document](rhino_handle) -> std::expected<std::variant<std::shared_ptr<Snapshot_hold>, std::shared_ptr<History_pause>>, values::Rhino_error> {
            auto held = std::make_shared<Snapshot_hold>(document);
            return held->save(found.Properties()).transform([&held] { return std::move(held); });
        });
    });
}

auto Holds::restore_snapshot_hold(rhino_handle handle) -> std::expected<void, values::Rhino_error> {
    return holds_.find(handle)
        .and_then([](const auto& held) static {
            return held.get().visit(values::Overloaded{
                [](const std::shared_ptr<Snapshot_hold>& snapshot) static -> std::expected<std::shared_ptr<Snapshot_hold>, values::Rhino_error> { return snapshot; },
                [](const std::shared_ptr<History_pause>&) static -> std::expected<std::shared_ptr<Snapshot_hold>, values::Rhino_error> { return std::unexpected{values::Rhino_error::mismatched}; }
            });
        })
        .and_then([](const std::shared_ptr<Snapshot_hold>& snapshot) static { return snapshot->restore(); });
}

auto Holds::pause_history(std::uint32_t document) -> std::expected<rhino_handle, values::Rhino_error> {
    return values::document_of(document)
        .and_then([](CRhinoDoc& doc) static { return values::present(RhinoHistoryManager(&doc), values::Rhino_error::missing); })
        .and_then([this, document](CRhinoHistoryManager& history) {
            return holds_.add([&history, document](rhino_handle) -> std::expected<std::variant<std::shared_ptr<Snapshot_hold>, std::shared_ptr<History_pause>>, values::Rhino_error> {
                return History_pause::acquire(history, document);
            });
        });
}

}
