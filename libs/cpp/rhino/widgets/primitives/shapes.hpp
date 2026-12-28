#pragma once

#include <array>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <span>
#include <vector>

#include "paints.hpp"
#include "rhino/errors.hpp"
#include "rhino/geometry.hpp"
#include "rhino/identities.h"
#include "rhino/viewport/passes.hpp"
#include "rhino/widgets/drawing/styles.hpp"
#include "rhino/widgets/lists/display_lists.h"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/text/lettering.hpp"
#include "rulers.hpp"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Capture;
struct Draw_pass;
struct List;
class Reader;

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

auto ask_picture(const Reader& reader, std::uint32_t primitive, const List& live, CRhinoDisplayPipeline& pipeline, const viewport::Pass& pass, const ON_BoundingBox& area)
    -> std::optional<rhino_picture_frame>;

auto leave_out_picture(const Reader& reader, std::uint32_t primitive, const List& live, CRhinoDisplayPipeline& pipeline) -> void;

// --- [BUILDS]

auto build(const Reader& reader, std::uint32_t primitive) -> const Primitive_cache&;

auto snaps_of(const rhino_shape& shape) noexcept -> eRhSnapGeom;

auto render_form(Solid& solid [[clang::lifetimebound]], CRhinoCacheHandle& filled, std::optional<const CRhinoDoc&> document) -> std::optional<const ON_Brep&>;

auto object_of(std::optional<const CRhinoDoc&> document, const rhino_uuid& id) -> std::optional<const CRhinoObject&>;

// --- [FILLS]

auto ramp_of(const Primitive_cache& built [[clang::lifetimebound]], const Resolved_style& style) -> std::optional<const Gradient&>;

auto fills(const Primitive_cache& built, const Resolved_style& style) -> bool;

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

// --- [DRAWING]

auto draw(const Draw_pass& target, const Reader& reader, std::uint32_t primitive, std::uint32_t copy, const Resolved_style& style) -> std::expected<void, values::Rhino_error>;

auto draw(CRhinoDisplayPipeline& pipeline, std::span<const ON_3dPoint> points, const Resolved_style& style) -> void;

}
