#pragma once

#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <variant>

#include "data/handles/slot_map.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/identities.h"

class CRhinoDoc;
class CRhinoObject;

namespace rhino::document {

// --- [SERVICES] ------------------------------------------------------------------------

class Snapshot_hold;
class History_pause;

class Holds {
public:
    static constexpr std::uint32_t pool_count{1U};

    explicit Holds(std::uint32_t pool) noexcept
        : holds_{pool} {}

    auto hold_snapshot(std::uint32_t document) -> std::expected<rhino_handle, values::Rhino_error>;
    auto restore_snapshot_hold(rhino_handle handle) -> std::expected<void, values::Rhino_error>;
    auto pause_history(std::uint32_t document) -> std::expected<rhino_handle, values::Rhino_error>;

    auto release(rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error> { return holds_.remove(handle); }

private:
    data::handles::Slot_map<std::variant<std::shared_ptr<Snapshot_hold>, std::shared_ptr<History_pause>>, rhino_handle, values::Rhino_error> holds_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto document_at(std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoDoc>, values::Rhino_error>;
auto object_at(const rhino_object& object) -> std::expected<std::reference_wrapper<const CRhinoObject>, values::Rhino_error>;

}
