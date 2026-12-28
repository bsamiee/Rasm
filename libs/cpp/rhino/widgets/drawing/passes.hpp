#include <cstdint>
#include <expected>
#include <span>

#include "rhino/errors.hpp"
#include "rhino/viewport/passes.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/styles/styles.hpp"
#include "rhino/widgets/styles/transitions.hpp"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct List;
struct Scene;
struct Selection;

struct Staged {
    Resolved_style style;
    std::span<const viewport::Depth_test::Shown> passes;
    std::uint32_t part;
    bool passive;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto passes_of(bool always_in_front, const rhino_style& row) noexcept -> std::span<const viewport::Depth_test::Shown>;

auto draw(List& list, Scene& state, CRhinoDisplayPipeline& pipeline, const Selection& selection, Clock::time_point now) -> std::expected<void, values::Rhino_error>;

}
