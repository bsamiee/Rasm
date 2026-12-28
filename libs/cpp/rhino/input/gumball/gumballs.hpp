#pragma once

#include <cstdint>
#include <expected>
#include <optional>
#include <span>

#include "gumballs.h"
#include "rhino/buffers.h"
#include "rhino/errors.hpp"

namespace rhino::widgets {

struct Pane;

}

namespace rhino::input {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr int axes = gb_mode_translatexy - gb_mode_translatex;
inline constexpr std::uint32_t all_axes = (1U << static_cast<unsigned int>(axes)) - 1U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Drag_options {
    std::optional<rhino_gumball_steps> steps;
    std::optional<ON_Xform> pre_transform;
    ON_wString prompt;
    rhino_gumball_preview preview;
    std::optional<const CRhinoViewport&> viewport{};
    std::uint32_t scale_axes{};
    bool geometry_actions{};

    auto scope() const -> unsigned int { return viewport ? viewport->RuntimeSerialNumber() : 0U; }

    auto run(CRhinoDoc& document, const CRhinoGumball& base, std::span<const CRhinoObjRef> objects, rhino_rows command_text) const -> std::expected<rhino_gumball_drag, values::Rhino_error>;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto encode(const CRhinoGumballFrame& frame) -> rhino_gumball_frame;

auto realigned(CRhinoGumballFrame frame, std::span<const CRhinoObjRef> subjects, const CRhinoViewport& viewport, std::optional<ON_Plane> basis, std::uint32_t scale_axes)
    -> std::expected<CRhinoGumballFrame, values::Rhino_error>;

auto pane_of(const CRhinoGumballFrame& base, const CRhinoGumballFrame& frame, int scale_mode, const CRhinoGumballPickResult& pick) -> std::optional<widgets::Pane>;

}
