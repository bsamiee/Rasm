#include <expected>

#include "rhino/errors.hpp"
#include "rhino/widgets/lists.h"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

class Reader;
struct Resolved_style;
struct Scene;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto draw_effect(Scene& state, const Reader& reader, const rhino_burst& burst, const ON_3dPoint& at, const Resolved_style& style, CRhinoDisplayPipeline& pipeline)
    -> std::expected<void, values::Rhino_error>;

}
