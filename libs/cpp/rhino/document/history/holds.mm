#include <ankerl/unordered_dense.h>

#include <algorithm>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <utility>

#include "rhino/document/state.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::document {

// --- [SERVICES] ------------------------------------------------------------------------

class History_pause {
public:
    History_pause(std::uint32_t document, bool record_next) noexcept
        : document_{document}, record_next_{record_next} {}

    History_pause(History_pause&&) = delete("the history stack owns one saved value");
    auto operator=(History_pause&&) -> History_pause& = delete("the history stack owns one saved value");

    ~History_pause() {
        values::contain([this] {
            const auto manager =
                pushed_ ? values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(document_)).and_then([](CRhinoDoc& doc) static { return values::borrowed(RhinoHistoryManager(&doc)); }) : std::nullopt;
            std::ranges::for_each(manager, [this](CRhinoHistoryManager& live) {
                live.PopRecordSetting();
                live.SetRecordNextCommand(record_next_);
            });
        });
    }

    static auto acquire(CRhinoHistoryManager& manager, std::uint32_t document) -> std::expected<std::shared_ptr<History_pause>, values::Rhino_error> {
        [[clang::no_destroy]] static ankerl::unordered_dense::map<std::uint32_t, std::weak_ptr<History_pause>> active;
        std::erase_if(active, [](const auto& entry) static { return entry.second.expired(); });
        const auto held = active.find(document);
        return held != active.end() ? std::expected<std::shared_ptr<History_pause>, values::Rhino_error>{held->second.lock()} : [&] {
            auto next = std::make_shared<History_pause>(document, manager.RecordNextCommand());
            const auto count = manager.RecordSettingStackCount();
            manager.PushRecordSetting();
            next->pushed_ = manager.RecordSettingStackCount() > count;
            return values::require(next->pushed_, values::Rhino_error::out_of_memory).transform([&] {
                manager.EnableHistoryRecording(false);
                manager.SetRecordNextCommand(false);
                active.insert_or_assign(document, next);
                return std::move(next);
            });
        }();
    }

private:
    std::uint32_t document_;
    bool record_next_;
    bool pushed_{};
};

auto State::pause_history(std::uint32_t document) -> std::expected<rasm_rhino_handle, values::Rhino_error> {
    return values::document_of(document)
        .and_then([](CRhinoDoc& doc) static { return values::present(RhinoHistoryManager(&doc), values::Rhino_error::missing); })
        .and_then([this, document](CRhinoHistoryManager& manager) { return history_pauses_.add([&manager, document](rasm_rhino_handle) { return History_pause::acquire(manager, document); }); });
}

}
