#pragma once

#include <memory>
#include <optional>
#include <span>

#include "rhino/identities.h"
#include "rhino/widgets/lists.h"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Primitive;
struct Primitive_cache;
class Reader;
struct Resolved_style;
struct Stroke;
struct View;

struct Gradient {
    ON_GradientType type;
    ON_SimpleArray<ON_ColorStop> stops;
    ON_3dPoint from;
    ON_3dPoint to;
    double repeat;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto ramp_of(const Primitive_cache& built [[clang::lifetimebound]], const Resolved_style& style) -> std::optional<const Gradient&>;

auto panel_box_of(const rhino_path& path, const Primitive_cache& built, const Resolved_style& style, const ON_Xform& device) -> std::optional<ON_BoundingBox>;

auto fills(const Primitive_cache& built, const Resolved_style& style) -> bool;

// --- [FILLS]

auto gradient_of(const Reader& reader, rhino_range fill) -> std::optional<Gradient>;

auto gradient_of(const ON_Hatch& hatch) -> std::optional<Gradient>;

auto fill_of(const ON_Plane& plane, std::span<const Stroke> loops) -> std::unique_ptr<ON_Hatch, std::default_delete<ON_Object>>;

auto outlined(std::optional<Stroke> stroke) -> Primitive_cache;

// --- [GRADIENTS]

auto sample_gradient(const Gradient& gradient, double along, const ON_3dPoint& point, double opacity) -> ON_Color;

auto faded(ON_SimpleArray<ON_ColorStop> stops, double opacity) -> ON_SimpleArray<ON_ColorStop>;

auto draw_gradient_lines(CRhinoDisplayPipeline& pipeline,
    std::span<const ON_Line> lines,
    float width,
    const Gradient& gradient,
    const ON_SimpleArray<ON_ColorStop>& stops,
    std::optional<CRhinoCacheHandle&> cache = std::nullopt) -> void;

// --- [DRAWING]

auto draw_fill(CRhinoDisplayPipeline& pipeline, Primitive_cache& built, std::optional<const Gradient&> ramp, const Resolved_style& style) -> void;

auto draw_hatch(CRhinoDisplayPipeline& pipeline, Primitive_cache& built, const Primitive& row, std::optional<const Gradient&> ramp, const Resolved_style& style, const View& view) -> void;

}
