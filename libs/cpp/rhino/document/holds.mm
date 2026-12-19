#include "rhino/document/holds.hpp"

#include <ankerl/unordered_dense.h>

#include <algorithm>
#include <bit>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <utility>
#include <variant>

#include "rhino/events/watchers.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"

namespace rhino::document {

// --- [SERVICES] ------------------------------------------------------------------------

class Holds::Hold {
public:
    explicit Hold(std::uint32_t document) noexcept
        : document_{document} {}

    Hold(const Hold&) = delete;
    auto operator=(const Hold&) -> Hold& = delete;

    ~Hold() noexcept {
        values::contain([this] { end(document_.and_then([](std::uint32_t serial) static { return values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(serial)); })); });
    }

    static auto live_document(std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoDoc>, values::Rhino_error> {
        return document_at(serial).and_then([](CRhinoDoc& doc) static { return values::require(!doc.IsClosing(), values::Rhino_error::missing).transform([&doc] { return std::ref(doc); }); });
    }

    static auto snapshot(CRhinoDoc& doc) -> std::expected<std::shared_ptr<Hold>, values::Rhino_error> {
        return open(doc, [&doc](const std::shared_ptr<Hold>& hold) {
            return values::filled(ON_nil_uuid, values::Rhino_error::declined, [&doc](ON_UUID& id) {
                return doc.Properties().SnapshotsTemporarySave(id) && !ON_UuidIsNil(id);
            }).transform([&hold](ON_UUID id) { hold->saved_ = id; });
        });
    }

    static auto pause(CRhinoDoc& doc) -> std::expected<std::shared_ptr<Hold>, values::Rhino_error> {
        const auto serial = doc.RuntimeSerialNumber();
        auto& pauses = registry();
        const auto found = pauses.find(serial);
        auto current = found == pauses.end() ? nullptr : found->second.lock();
        return current ? std::expected<std::shared_ptr<Hold>, values::Rhino_error>{std::move(current)} : open(doc, [&doc, serial](const std::shared_ptr<Hold>& hold) {
            return values::present(RhinoHistoryManager(&doc), values::Rhino_error::missing).and_then([&hold, serial](CRhinoHistoryManager& history) {
                const bool next_command = history.RecordNextCommand();
                const auto depth = history.RecordSettingStackCount();
                history.PushRecordSetting();
                return values::require(history.RecordSettingStackCount() > depth, values::Rhino_error::out_of_memory).transform([&] {
                    hold->saved_ = next_command;
                    registry().insert_or_assign(serial, hold);
                    history.EnableHistoryRecording(false);
                    history.SetRecordNextCommand(false);
                });
            });
        });
    }

    auto restore() const -> std::expected<void, values::Rhino_error> {
        return saved_.visit(values::Overloaded{
            [this](ON_UUID id) {
                return values::present(document_, values::Rhino_error::missing).and_then(live_document).and_then([id](CRhinoDoc& doc) {
                    return values::require(doc.Properties().SnapshotsTemporaryRestore(id), values::Rhino_error::declined);
                });
            },
            [](bool) static -> std::expected<void, values::Rhino_error> { return std::unexpected{values::Rhino_error::mismatched}; }
        });
    }

private:
    static auto registry() -> ankerl::unordered_dense::map<std::uint32_t, std::weak_ptr<Hold>>& {
        [[clang::no_destroy]] static ankerl::unordered_dense::map<std::uint32_t, std::weak_ptr<Hold>> pauses;
        return pauses;
    }

    static auto open(CRhinoDoc& doc, std::invocable<const std::shared_ptr<Hold>&> auto acquire) -> std::expected<std::shared_ptr<Hold>, values::Rhino_error> {
        auto hold = std::make_shared<Hold>(doc.RuntimeSerialNumber());
        return events::on_close_document(
            [weak = std::weak_ptr{hold}](CRhinoDoc& closing) {
                const auto active = weak.lock();
                std::ranges::for_each(values::borrowed(active.get()), [&closing](Hold& held) { held.end(closing); });
            },
            hold->document_)
            .and_then([&](events::Close_listener listener) {
                hold->listener_ = std::move(listener);
                return std::invoke(acquire, hold);
            })
            .and_then([&hold] { return values::require(hold->document_.has_value(), values::Rhino_error::missing).transform([&hold] { return std::move(hold); }); });
    }

    auto end(std::optional<CRhinoDoc&> doc) -> void {
        std::ranges::for_each(std::exchange(document_, std::nullopt), [&](std::uint32_t serial) {
            saved_.visit(values::Overloaded{
                [&](const ON_UUID& id) {
                    auto writable = doc | std::views::filter([&id](const CRhinoDoc& live) { return !live.IsClosing() && !ON_UuidIsNil(id); });
                    std::ranges::for_each(writable, [&id](CRhinoDoc& live) { live.Properties().SnapshotsDeleteTemporarySave(id); });
                },
                [&](bool next_command) {
                    registry().erase(serial);
                    const auto history = doc.and_then([](CRhinoDoc& live) static { return values::borrowed(RhinoHistoryManager(&live)); });
                    std::ranges::for_each(history, [next_command](CRhinoHistoryManager& manager) {
                        manager.PopRecordSetting();
                        manager.SetRecordNextCommand(next_command);
                    });
                }
            });
            listener_.reset();
        });
    }

    events::Close_listener listener_{};
    std::optional<std::uint32_t> document_;
    std::variant<ON_UUID, bool> saved_{ON_nil_uuid};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto document_at(std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoDoc>, values::Rhino_error> {
    return values::require_main_thread().and_then([serial] { return values::document_of(serial); });
}

auto object_at(const rhino_object& object) -> std::expected<std::reference_wrapper<const CRhinoObject>, values::Rhino_error> {
    return values::require_main_thread().and_then([&object] { return values::object_of(object); });
}

auto viewport_at(std::uint32_t document, const rhino_uuid& id) -> std::expected<std::reference_wrapper<CRhinoViewport>, values::Rhino_error> {
    return values::require_main_thread()
        .and_then([&id] { return values::present(CRhinoViewport::FromViewportId(std::bit_cast<ON_UUID>(id)), values::Rhino_error::missing); })
        .and_then([document](CRhinoViewport& found) {
            return values::require(found.DocumentRuntimeSerialNumber() == document, values::Rhino_error::mismatched).transform([&found] { return std::ref(found); });
        });
}

auto Holds::hold_snapshot(std::uint32_t document) -> std::expected<rhino_handle, values::Rhino_error> {
    return Hold::live_document(document).and_then([this](CRhinoDoc& doc) { return holds_.add([&doc] { return Hold::snapshot(doc); }); });
}

auto Holds::restore_snapshot_hold(rhino_handle handle) -> std::expected<void, values::Rhino_error> {
    return values::require_main_thread().and_then([this, handle] { return holds_.find(handle); }).and_then([](std::shared_ptr<Hold> held) static { return held->restore(); });
}

auto Holds::pause_history(std::uint32_t document) -> std::expected<rhino_handle, values::Rhino_error> {
    return Hold::live_document(document).and_then([this](CRhinoDoc& doc) { return holds_.add([&doc] { return Hold::pause(doc); }); });
}

auto Holds::release(rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error> {
    return values::require_main_thread().and_then([this, handle] { return holds_.remove(handle); });
}

}
