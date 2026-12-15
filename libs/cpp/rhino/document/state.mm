#include "rhino/document/state.hpp"

#include <ankerl/unordered_dense.h>

#include <algorithm>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <utility>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::document {

// --- [SERVICES] ------------------------------------------------------------------------

namespace {

template <typename Saved, auto Revert>
    requires std::invocable<decltype(Revert), CRhinoDoc&, const Saved&>
class Document_hold {
public:
    explicit Document_hold(std::uint32_t document) noexcept
        : document_{document} {}

    Document_hold(Document_hold&&) = delete("a hold reverts its document once");
    auto operator=(Document_hold&&) -> Document_hold& = delete("a hold reverts its document once");

    ~Document_hold() {
        std::ranges::for_each(
            saved_, [this](const Saved& saved) { values::contain([&] { return values::document_of(document_).transform([&saved](CRhinoDoc& found) { std::invoke(Revert, found, saved); }); }); });
    }

protected:
    auto hold(Saved saved) -> void { saved_ = std::move(saved); }

    auto document() const noexcept -> std::uint32_t { return document_; }

    auto saved() const -> const Saved& { return *saved_; }

private:
    std::uint32_t document_;
    std::optional<Saved> saved_;
};

auto forget_snapshot(CRhinoDoc& found, const ON_UUID& id) -> void { found.Properties().SnapshotsDeleteTemporarySave(id); }

auto resume_history(CRhinoDoc& found, bool record_next) -> void {
    std::ranges::for_each(values::borrowed(RhinoHistoryManager(&found)), [record_next](CRhinoHistoryManager& live) {
        live.PopRecordSetting();
        live.SetRecordNextCommand(record_next);
    });
}

}

class Snapshot_hold : public Document_hold<ON_UUID, &forget_snapshot> {
public:
    using Document_hold::Document_hold;

    auto save(CRhinoDocProperties& properties) -> std::expected<void, values::Rhino_error> {
        ON_UUID id = ON_nil_uuid;
        return values::require(properties.SnapshotsTemporarySave(id) && !ON_UuidIsNil(id), values::Rhino_error::declined).transform([&] { hold(id); });
    }

    auto restore() const -> std::expected<void, values::Rhino_error> {
        return values::document_of(document()).and_then([this](CRhinoDoc& found) { return values::require(found.Properties().SnapshotsTemporaryRestore(saved()), values::Rhino_error::declined); });
    }
};

class History_pause : public Document_hold<bool, &resume_history> {
public:
    using Document_hold::Document_hold;

    static auto acquire(CRhinoHistoryManager& manager, std::uint32_t document) -> std::expected<std::shared_ptr<History_pause>, values::Rhino_error> {
        [[clang::no_destroy]] static ankerl::unordered_dense::map<std::uint32_t, std::weak_ptr<History_pause>> active;
        std::erase_if(active, [](const auto& entry) static { return entry.second.expired(); });
        const auto held = active.find(document);
        return held != active.end() ? std::expected<std::shared_ptr<History_pause>, values::Rhino_error>{held->second.lock()} : [&] {
            auto next = std::make_shared<History_pause>(document);
            const bool record_next = manager.RecordNextCommand();
            const auto count = manager.RecordSettingStackCount();
            manager.PushRecordSetting();
            return values::require(manager.RecordSettingStackCount() > count, values::Rhino_error::out_of_memory).transform([&] {
                next->hold(record_next);
                manager.EnableHistoryRecording(false);
                manager.SetRecordNextCommand(false);
                active.insert_or_assign(document, next);
                return std::move(next);
            });
        }();
    }
};

auto State::hold_snapshot(std::uint32_t document) -> std::expected<rasm_rhino_handle, values::Rhino_error> {
    return values::document_of(document).and_then([this, document](CRhinoDoc& found) {
        return snapshot_holds_.add([&found, document](rasm_rhino_handle) {
            auto held = std::make_shared<Snapshot_hold>(document);
            return held->save(found.Properties()).transform([&held] { return std::move(held); });
        });
    });
}

auto State::restore_snapshot_hold(rasm_rhino_handle handle) -> std::expected<void, values::Rhino_error> {
    return snapshot_holds_.find(handle).and_then([](const std::shared_ptr<Snapshot_hold>& held) static { return held->restore(); });
}

auto State::pause_history(std::uint32_t document) -> std::expected<rasm_rhino_handle, values::Rhino_error> {
    return values::document_of(document)
        .and_then([](CRhinoDoc& doc) static { return values::present(RhinoHistoryManager(&doc), values::Rhino_error::missing); })
        .and_then([this, document](CRhinoHistoryManager& manager) { return history_pauses_.add([&manager, document](rasm_rhino_handle) { return History_pause::acquire(manager, document); }); });
}

}
