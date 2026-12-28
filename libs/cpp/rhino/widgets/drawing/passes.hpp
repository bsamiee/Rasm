#pragma once

#include <cstdint>
#include <expected>
#include <span>

#include "rhino/errors.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/styles/styles.hpp"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct List;
struct Scene;
struct Selection;

enum class Occlusion : std::uint8_t { hidden, tested, front };

struct Staged {
    Resolved_style style;
    std::span<const Occlusion> passes;
    std::uint32_t part;
    bool passive;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto passes_of(bool always_in_front, const rhino_style& row) noexcept -> std::span<const Occlusion>;

auto draw(List& list, Scene& state, CRhinoDisplayPipeline& pipeline, const Selection& selection, Clock::time_point now) -> std::expected<void, values::Rhino_error>;

}
