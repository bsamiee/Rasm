#pragma once

#include <cstdint>
#include <optional>

#include "rhino/widgets/styles/transitions.hpp"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct List;
class Reader;

// --- [OPERATIONS] ----------------------------------------------------------------------

inline constexpr auto united = [](ON_BoundingBox box, const ON_BoundingBox& next) static {
    box.Union(next);
    return box;
};

auto bounds_of(const Reader& reader, std::uint32_t primitive) -> ON_BoundingBox;

auto bounds_of(List& list, std::optional<const CRhinoViewport&> viewport, Clock::time_point now) -> ON_BoundingBox;

auto bounds_of(List& list, const CRhinoDisplayPipeline& pipeline, Clock::time_point now) -> ON_BoundingBox;

auto span_of(List& list, const CRhinoViewport& viewport, std::uint32_t part, Clock::time_point now) -> std::optional<double>;

}
