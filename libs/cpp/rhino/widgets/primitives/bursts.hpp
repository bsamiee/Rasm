#pragma once

#include "rhino/widgets/lists.h"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

class Reader;
struct Resolved_style;
struct Scene;
struct View;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto draw_effect(Scene& state, const Reader& reader, const rhino_burst& burst, const ON_3dPoint& at, const Resolved_style& style, const View& view, CRhinoDisplayPipeline& pipeline) -> bool;

}
