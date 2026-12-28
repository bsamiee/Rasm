#pragma once

#include <cstdint>
#include <expected>
#include <memory>
#include <optional>

#include "captures.hpp"
#include "rhino/errors.hpp"
#include "rhino/widgets/lists/lists.hpp"
#include "rhino/widgets/lists/scenes.hpp"
#include "rhino/widgets/styles/transitions.hpp"

namespace rhino::widgets {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto gizmo(Scene& state, std::shared_ptr<List> list, const CRhinoDoc& document, Clock::time_point now) -> std::expected<void, values::Rhino_error>;

auto drag(Scene& state,
    const std::shared_ptr<List>& list,
    std::uint32_t part,
    const CRhinoDoc& document,
    const CRhinoMouseEventArgs& mouse,
    Clock::time_point now,
    const std::shared_ptr<Authority>& authority = {}) -> std::optional<CRhinoCommand::result>;

}
