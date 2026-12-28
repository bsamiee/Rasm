#pragma once

#include <array>

#include "rhino/geometry.hpp"
#include "rhino/widgets/drawing/passes.hpp"
#include "rhino/widgets/lists.h"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

class Reader;
struct Scene;
struct View;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto draw_effect(Scene& state, const Reader& reader, const rhino_field& field, const Resolved_style& style, Occlusion occlusion, const View& view, CRhinoDisplayPipeline& pipeline) -> bool;

inline auto corners_of(const rhino_field& field) {
    const ON_Plane plane = *values::plane_of(field.plane);
    return std::array{plane.PointAt(field.left, field.bottom), plane.PointAt(field.right, field.bottom), plane.PointAt(field.right, field.top), plane.PointAt(field.left, field.top)};
}

}
