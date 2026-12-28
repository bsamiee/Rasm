#include <array>
#include <expected>

#include "rhino/errors.hpp"
#include "rhino/geometry.hpp"
#include "rhino/viewport/passes.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/styles/styles.hpp"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

class Reader;
struct Scene;
struct View;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto draw_effect(Scene& state, const Reader& reader, const rhino_field& field, const Resolved_style& style, viewport::Depth_test::Shown shown, const View& view, CRhinoDisplayPipeline& pipeline)
    -> std::expected<void, values::Rhino_error>;

inline auto corners_of(const rhino_field& field) {
    const ON_Plane plane = *values::plane_of(field.plane);
    return std::array{plane.PointAt(field.left, field.bottom), plane.PointAt(field.right, field.bottom), plane.PointAt(field.right, field.top), plane.PointAt(field.left, field.top)};
}

}
