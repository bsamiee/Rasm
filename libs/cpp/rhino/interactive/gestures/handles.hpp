#pragma once

#include <cstddef>
#include <cstdint>
#include <expected>
#include <optional>
#include <span>

#include "rhino/interactive/gumball.h"
#include "rhino/values/buffers.h"
#include "rhino/values/errors.hpp"

namespace rhino::interactive::gestures {

struct Pane;

}

namespace rhino::interactive::gumball {

// --- [CONSTANTS] -----------------------------------------------------------------------

inline constexpr int axes = gb_mode_translatexy - gb_mode_translatex;
inline constexpr std::size_t compass = gb_mode_uvn_extraordinary - gb_mode_uvn_east;

// --- [MODELS] --------------------------------------------------------------------------

struct Steps {
    double move;
    double turn;
    double scale;
    rhino_gumball_object_snap object_snap;
    rhino_gumball_drag_style style;
    rhino_gumball_menu_flags menu;
    bool prefer_geometry;
};

struct Drag_options {
    std::optional<Steps> steps;
    std::optional<ON_Xform> pre_transform;
    ON_wString prompt;
    rhino_gumball_preview preview;
    const CRhinoViewport* viewport{};
    bool geometry_actions{};
    std::uint32_t scale_axes{};

    auto run(CRhinoDoc& document, const CRhinoGumball& base, std::span<const CRhinoObjRef> objects, rhino_rows command_text) const -> std::expected<rhino_gumball_drag, values::Rhino_error>;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto encode(const CRhinoGumballFrame& frame) -> rhino_gumball_frame;

auto pane_of(const CRhinoGumballFrame& base, const CRhinoGumballFrame& frame, int scale_mode, const CRhinoGumballPickResult& pick) -> std::optional<gestures::Pane>;

}
