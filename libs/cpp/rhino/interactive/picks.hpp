#pragma once

#include <atomic>
#include <cstdint>
#include <expected>
#include <memory>

#include "data/handles/slot_map.hpp"
#include "rhino/interactive/picks.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/identities.h"

class CRhinoPickContext;
class CRhinoViewport;

namespace rhino::interactive::picks {

// --- [TYPES] ---------------------------------------------------------------------------

class Defined_pick_filter;

struct Pick_filters {
    explicit Pick_filters(std::uint32_t serial);

    auto add(const rhino_pick_filter& described, rhino_pick_filter_callbacks callbacks) -> std::expected<rhino_handle, values::Rhino_error>;

    auto release(rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error>;

    auto close() noexcept -> void;

private:
    std::shared_ptr<std::atomic<bool>> open_;
    data::handles::Slot_map<std::shared_ptr<Defined_pick_filter>, rhino_handle, values::Rhino_error> filters_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto set_clipping(CRhinoPickContext& context, const CRhinoViewport& viewport) -> void;

}
