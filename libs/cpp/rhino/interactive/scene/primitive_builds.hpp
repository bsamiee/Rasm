#pragma once

#include <optional>

#include "rhino/interactive/scene/evaluations.hpp"

namespace rhino::interactive::scene {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto ramp_of(const Primitive_cache& built [[clang::lifetimebound]], const Look& look) -> std::optional<const Primitive_cache::Gradient&>;

auto panel_box_of(const rhino_path& path, const Primitive_cache& built, const Look& look, const ON_Xform& device) -> std::optional<ON_BoundingBox>;

auto fills(const Primitive_cache& built, const Look& look) -> bool;

auto polyline_of(const ON_Curve& curve, ON_Interval span) -> std::optional<ON_PolylineCurve>;

}
