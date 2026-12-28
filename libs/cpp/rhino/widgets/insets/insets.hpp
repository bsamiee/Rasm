#include <expected>

#include "rhino/errors.hpp"
#include "rhino/widgets/lists.h"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Candidate;
class Reader;
struct Resolved_style;
struct Scene;
struct View;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto draw_effect(Scene& state, const Reader& reader, const rhino_inset& inset, const Candidate& candidate, const Resolved_style& style, const View& view, CRhinoDisplayPipeline& pipeline)
    -> std::expected<void, values::Rhino_error>;

}
