#pragma once

#include <optional>

namespace rhino::widgets {

struct Pane;

}

namespace rhino::input {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto pane_of(const CRhinoGumballFrame& base, const CRhinoGumballFrame& frame, int scale_mode, const CRhinoGumballPickResult& pick) -> std::optional<widgets::Pane>;

}
