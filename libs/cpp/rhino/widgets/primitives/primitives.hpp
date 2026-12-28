#pragma once

#include <array>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <span>
#include <vector>

#include "rhino/errors.hpp"
#include "rhino/geometry.hpp"
#include "rhino/identities.h"
#include "rhino/viewport/passes.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/styles/styles.hpp"
#include "rhino/widgets/styles/transitions.hpp"
#include "rhino/widgets/text/lettering.hpp"
#include "rulers.hpp"
#include "strokes.hpp"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Capture;
struct List;
class Reader;
struct Scene;
struct Selection;
struct View;

struct Render_form {
    std::shared_ptr<const ON_Brep> form;
    ON_SHA1_Hash parameters;
};

struct Solid {
    std::unique_ptr<ON_Annotation, std::default_delete<ON_Object>> annotation{};
    std::shared_ptr<const ON_Brep> form{};
    std::vector<ON_NurbsCurve> edges{};
    std::unique_ptr<CRhinoObject> silhouette{};
    CRhinoSubDDisplay subd{};
    CRhinoCacheHandle wires{};
    std::optional<CDisplayPipelineMaterial> material{};
    std::optional<Render_form> rendered{};
};

struct Primitive_cache {
    std::optional<Primitive_key> key{};
    std::vector<Stroke> strokes{};
    std::optional<Text> text{};
    std::unique_ptr<ON_Hatch, std::default_delete<ON_Object>> fill{};
    std::optional<Gradient> gradient{};
    std::unique_ptr<ON_HatchPattern> hatch{};
    std::unique_ptr<Solid> solid{};
    CRhinoCacheHandle filled{};
    Marks marks{};
    std::shared_ptr<Capture> capture{};
    ON_BoundingBox bounds{};
    ON_3dPoint anchor{ON_3dPoint::UnsetPoint};
    std::optional<ON_2dVector> image_half{};
    std::optional<ON_Xform> pictured{};

    auto image_box(const ON_Xform& screen, double dpi) const -> ON_BoundingBox;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PICTURES]

constexpr auto lies_flat(const rhino_picture& picture) noexcept -> bool { return picture.projection == rhino_picture_projection_matched || picture.projection == rhino_picture_projection_screen; }

auto sheet_of(const rhino_picture& picture) -> ON_Xform;

auto ask_picture(const Reader& reader,
    std::uint32_t primitive,
    const List& live,
    CRhinoDisplayPipeline& pipeline,
    std::optional<const viewport::Pass&> pass = std::nullopt,
    const ON_BoundingBox& area = ON_BoundingBox::EmptyBoundingBox) -> std::optional<rhino_picture_frame>;

// --- [BUILDS]

auto build(const Reader& reader, std::uint32_t primitive) -> const Primitive_cache&;

auto build_shape(const rhino_shape& shape) -> Primitive_cache;

auto build_geometry(const Reader& reader, const rhino_geometry_primitive& geometry) -> Primitive_cache;

auto outlined(std::optional<Stroke> stroke) -> Primitive_cache;

auto fill_of(const ON_Plane& plane, std::span<const Stroke> loops) -> std::unique_ptr<ON_Hatch, std::default_delete<ON_Object>>;

auto snaps_of(const rhino_shape& shape) noexcept -> eRhSnapGeom;

// --- [GRADIENTS]

auto gradient_of(const Reader& reader, rhino_range fill) -> std::optional<Gradient>;

auto gradient_of(const ON_Hatch& hatch) -> std::optional<Gradient>;

auto ramp_of(const Primitive_cache& built [[clang::lifetimebound]], const Resolved_style& style) -> std::optional<const Gradient&>;

auto sample_gradient(const Gradient& gradient, double along, const ON_3dPoint& point, double opacity) -> ON_Color;

auto faded(ON_SimpleArray<ON_ColorStop> stops, double opacity) -> ON_SimpleArray<ON_ColorStop>;

auto draw_gradient_lines(CRhinoDisplayPipeline& pipeline,
    std::span<const ON_Line> lines,
    float width,
    const Gradient& gradient,
    const ON_SimpleArray<ON_ColorStop>& stops,
    std::optional<CRhinoCacheHandle&> cache = std::nullopt) -> void;

// --- [SOLIDS]

auto render_form(Solid& solid [[clang::lifetimebound]], CRhinoCacheHandle& filled, std::optional<const CRhinoDoc&> document) -> std::optional<const ON_Brep&>;

auto object_of(std::optional<const CRhinoDoc&> document, const rhino_uuid& id) -> std::optional<const CRhinoObject&>;

// --- [BOUNDS]

inline constexpr auto united = [](ON_BoundingBox box, const ON_BoundingBox& next) static {
    box.Union(next);
    return box;
};

inline auto corners_of(const rhino_field& field) {
    const ON_Plane plane = *values::plane_of(field.plane);
    return std::array{plane.PointAt(field.left, field.bottom), plane.PointAt(field.right, field.bottom), plane.PointAt(field.right, field.top), plane.PointAt(field.left, field.top)};
}

auto panel_box_of(const rhino_path& path, const Primitive_cache& built, const Resolved_style& style, const ON_Xform& device) -> std::optional<ON_BoundingBox>;

auto bounds_of(const Reader& reader, std::uint32_t primitive) -> ON_BoundingBox;

auto bounds_of(List& list, std::optional<const CRhinoViewport&> viewport, Clock::time_point now) -> ON_BoundingBox;

auto bounds_of(List& list, const CRhinoDisplayPipeline& pipeline, Clock::time_point now) -> ON_BoundingBox;

auto span_of(List& list, const CRhinoViewport& viewport, std::uint32_t part, Clock::time_point now) -> std::optional<double>;

// --- [SNAPS]

auto snap(List& list, const CRhinoObject& object, const CRhinoSnapContext& context, CRhinoSnapEvent& event, const Selection& selection, Clock::time_point now) -> bool;

// --- [DRAWING]

auto draw(Scene& state,
    const Reader& reader,
    std::uint32_t primitive,
    std::uint32_t copy,
    const Resolved_style& style,
    viewport::Depth_test::Shown shown,
    const View& view,
    CRhinoDisplayPipeline& pipeline,
    std::optional<const List&> live) -> std::expected<void, values::Rhino_error>;

auto draw(CRhinoDisplayPipeline& pipeline, std::span<const ON_3dPoint> points, const Resolved_style& style) -> void;

auto draw_cache(Scene& state, const Reader& reader, std::uint32_t primitive, const Resolved_style& style, viewport::Depth_test::Shown shown, const View& view, CRhinoDisplayPipeline& pipeline) -> void;

auto draw_geometry(Scene& state,
    const Reader& reader,
    const rhino_geometry_primitive& row,
    std::uint32_t primitive,
    const Resolved_style& style,
    viewport::Depth_test::Shown shown,
    const View& view,
    CRhinoDisplayPipeline& pipeline,
    std::optional<const List&> live) -> void;

auto draw_effect(Scene& state, const Reader& reader, const rhino_field& field, const Resolved_style& style, viewport::Depth_test::Shown shown, const View& view, CRhinoDisplayPipeline& pipeline)
    -> std::expected<void, values::Rhino_error>;

auto draw_effect(Scene& state, const Reader& reader, const rhino_burst& burst, const ON_3dPoint& at, const Resolved_style& style, CRhinoDisplayPipeline& pipeline)
    -> std::expected<void, values::Rhino_error>;

auto draw_effect(Scene& state,
    const Reader& reader,
    const rhino_picture& picture,
    std::uint32_t primitive,
    const Resolved_style& style,
    viewport::Depth_test::Shown shown,
    const View& view,
    CRhinoDisplayPipeline& pipeline,
    const List& live) -> std::expected<void, values::Rhino_error>;

auto fills(const Primitive_cache& built, const Resolved_style& style) -> bool;

auto draw_fill(CRhinoDisplayPipeline& pipeline, Primitive_cache& built, std::optional<const Gradient&> ramp, const Resolved_style& style) -> void;

auto draw_hatch(CRhinoDisplayPipeline& pipeline, Primitive_cache& built, const Primitive& row, std::optional<const Gradient&> ramp, const Resolved_style& style, const View& view) -> void;

auto draw_panel(CRhinoDisplayPipeline& pipeline, const ON_4fRect& box, const Resolved_style& style, std::optional<const Rows&> rows) -> void;

auto draw_rounded_rectangle(CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, std::optional<double> spread, const Resolved_style& style, std::optional<ON_Color> fill = std::nullopt)
    -> void;

auto blit(const Rows& rows, const rhino_image& image, CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, const Resolved_style& style) -> void;

}
