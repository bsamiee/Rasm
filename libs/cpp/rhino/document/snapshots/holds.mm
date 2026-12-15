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

class Snapshot_hold {
public:
    explicit Snapshot_hold(std::uint32_t serial) noexcept
        : serial_{serial} {}

    Snapshot_hold(Snapshot_hold&&) = delete("a temporary snapshot has one owner");
    auto operator=(Snapshot_hold&&) -> Snapshot_hold& = delete("a temporary snapshot has one owner");

    ~Snapshot_hold() {
        std::ranges::for_each(id_, [this](const ON_UUID& id) {
            values::contain([&] { return values::document_of(serial_).transform([&id](CRhinoDoc& found) { return found.Properties().SnapshotsDeleteTemporarySave(id); }); });
        });
    }

    auto save(CRhinoDocProperties& properties) -> std::expected<void, values::Rhino_error> {
        ON_UUID id = ON_nil_uuid;
        return values::require(properties.SnapshotsTemporarySave(id) && !ON_UuidIsNil(id), values::Rhino_error::declined).transform([&] { id_ = id; });
    }

    auto restore() const -> std::expected<void, values::Rhino_error> {
        return values::document_of(serial_).and_then([this](CRhinoDoc& found) { return values::require(found.Properties().SnapshotsTemporaryRestore(*id_), values::Rhino_error::declined); });
    }

private:
    std::optional<ON_UUID> id_;
    std::uint32_t serial_;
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

}
