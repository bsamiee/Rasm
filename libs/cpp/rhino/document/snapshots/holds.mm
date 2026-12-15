#include "rhino/document/snapshots/holds.hpp"

#include <algorithm>
#include <cstdint>
#include <expected>
#include <memory>
#include <utility>

#include "rhino/document/state.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/handles.h"
#include "rhino/values/objects.hpp"
#include "rhino/values/outcomes.hpp"

namespace rhino::document {

// --- [SERVICES] ------------------------------------------------------------------------

Snapshot_hold::~Snapshot_hold() {
    std::ranges::for_each(id_,
        [this](const ON_UUID& id) { values::contain([&] { return values::document_of(serial_).transform([&](CRhinoDoc& found) { return found.Properties().SnapshotsDeleteTemporarySave(id); }); }); });
}

auto Snapshot_hold::restore() const -> std::expected<void, values::Rhino_error> {
    return values::document_of(serial_).and_then([this](CRhinoDoc& found) { return values::require(found.Properties().SnapshotsTemporaryRestore(*id_), values::Rhino_error::declined); });
}

auto Snapshot_hold::save(CRhinoDocProperties& properties) -> std::expected<void, values::Rhino_error> {
    ON_UUID id = ON_nil_uuid;
    return values::require(properties.SnapshotsTemporarySave(id) && !ON_UuidIsNil(id), values::Rhino_error::declined).transform([&] { id_ = id; });
}

auto State::hold_snapshot(std::uint32_t document) -> std::expected<rasm_rhino_handle, values::Rhino_error> {
    return values::document_of(document).and_then([this, document](CRhinoDoc& found) {
        return snapshot_holds_.add([&found, document](rasm_rhino_handle) {
            auto held = std::make_shared<Snapshot_hold>(document);
            return held->save(found.Properties()).transform([&held] { return std::move(held); });
        });
    });
}

auto State::restore_snapshot_hold(rasm_rhino_handle handle) -> std::expected<void, values::Rhino_error> {
    return snapshot_holds_.find(handle).and_then([](std::shared_ptr<Snapshot_hold> held) static { return held->restore(); });
}

}
