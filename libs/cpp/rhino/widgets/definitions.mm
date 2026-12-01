#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <optional>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>
#include <vector>

#include "runtime/handles.hpp"
#include "runtime/interop.hpp"
#include "widgets/state.hpp"
#include "widgets/widgets.h"

namespace rasm::rhino::widgets {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PARTS]

template <typename Build, typename... Values>
    requires std::invocable<Build&, Values...>
auto build_from(Build build, std::expected<Values, Refusal>... parts) -> std::expected<std::invoke_result_t<Build&, Values...>, Refusal> {
    const std::array<std::optional<Refusal>, sizeof...(Values)> refusals{(parts ? std::optional<Refusal>{} : std::optional{parts.error()})...};
    const auto refused = std::ranges::find_if(refusals, [](const std::optional<Refusal>& refusal) { return refusal.has_value(); });
    return refused == refusals.end() ? std::expected<std::invoke_result_t<Build&, Values...>, Refusal>{std::invoke(build, *std::move(parts)...)} : std::unexpected{**refused};
}

// --- [VALUES]

auto validate(bool valid) -> std::expected<void, Refusal> { return valid ? std::expected<void, Refusal>{} : std::unexpected{Refusal::Invalid}; }

auto transparency_of(double value) -> std::expected<double, Refusal> { return value >= 0.0 && value <= 1.0 ? std::expected<double, Refusal>{value} : std::unexpected{Refusal::Invalid}; }

auto point_of(const RasmRhinoPoint& face) -> std::expected<ON_3dPoint, Refusal> { return check(std::bit_cast<ON_3dPoint>(face)); }

auto interval_of(const RasmRhinoInterval& face) -> std::expected<ON_Interval, Refusal> { return check(std::bit_cast<ON_Interval>(face)); }

auto description_of(const RasmRhinoShortDescription& face) -> Description {
    return {.singular = *static_cast<const ON_wString*>(face.singular), .plural = *static_cast<const ON_wString*>(face.plural)};
}

// --- [TEXTURES]

auto texture_of(const ON_wString& path) -> ON_Texture {
    ON_Texture texture;
    texture.m_image_file_reference.SetFullPath(static_cast<const wchar_t*>(path), false);
    return texture;
}

auto pick(std::span<const ON_Texture> textures, std::uint32_t index) -> std::expected<ON_Texture, Refusal> {
    return index < textures.size() ? std::expected<ON_Texture, Refusal>{textures[index]} : std::unexpected{Refusal::Outside};
}

auto unit_of(const RasmRhinoWidgetUnitShape& face, std::span<const ON_Texture> textures) -> std::expected<UnitShape, Refusal> {
    return build_from([](const ON_Xform& xform, std::vector<ON_Texture> picked) { return UnitShape{.xform = xform, .textures = std::move(picked)}; },
                      check(std::bit_cast<ON_Xform>(face.xform)),
                      elements_of(face.textures, face.texture_count).and_then([textures](std::span<const std::uint32_t> indices) { return decode_each(indices, std::bind_front(pick, textures)); }));
}

// --- [SHAPES]

auto normal_of(RasmRhinoWidgetNormal normal) -> std::expected<CRhinoWidgetGeometry::eDrawNormal, Refusal> {
    switch (normal) {
    case RasmRhinoWidgetNormalNone:
        return CRhinoWidgetGeometry::dn_none;
    case RasmRhinoWidgetNormalForward:
        return CRhinoWidgetGeometry::dn_forward;
    case RasmRhinoWidgetNormalBackward:
        return CRhinoWidgetGeometry::dn_backward;
    case RasmRhinoWidgetNormalBoth:
        return CRhinoWidgetGeometry::dn_both;
    }
    return std::unexpected{Refusal::Invalid};
}

auto sweep_of(std::optional<const RasmRhinoWidgetSweep&> face) -> std::expected<std::optional<CRhinoWidgetGeometry::CSweep>, Refusal> {
    if (!face) {
        return std::optional<CRhinoWidgetGeometry::CSweep>{};
    }
    return validate(face->latitudes >= 0 && face->longitudes >= 0 && face->latitude_highlight >= 0 && face->longitude_highlight >= 0).and_then([&face] {
        return build_from(
            [&face](const ON_Interval& horizontal, const ON_Interval& vertical) {
                CRhinoWidgetGeometry::CSweep sweep;
                sweep.angles = {.dHorzSweepSta = horizontal[0], .dHorzSweepEnd = horizontal[1], .dVertSweepSta = vertical[0], .dVertSweepEnd = vertical[1]};
                sweep.iNumLat = face->latitudes;
                sweep.iNumLon = face->longitudes;
                sweep.iHighlightLatMod = face->latitude_highlight;
                sweep.iHighlightLonMod = face->longitude_highlight;
                return std::optional{sweep};
            },
            interval_of(face->horizontal),
            interval_of(face->vertical));
    });
}

auto corners_of(const RasmRhinoWidgetCorners& face) -> std::expected<ClippingPlane, Refusal> {
    return build_from(
        [](const ON_3dPoint& corner_a, const ON_3dPoint& corner_b, const ON_3dPoint& corner_c, const ON_3dPoint& corner_d) {
            return ClippingPlane{.corner_a = corner_a, .corner_b = corner_b, .corner_c = corner_c, .corner_d = corner_d};
        },
        point_of(face.corner_a),
        point_of(face.corner_b),
        point_of(face.corner_c),
        point_of(face.corner_d));
}

auto text_shape_of(const RasmRhinoWidgetText& face) -> std::expected<Text, Refusal> {
    return build_from([&face](const ON_Plane& plane, double height) { return Text{.plane = plane, .text = *static_cast<const ON_wString*>(face.text), .height = height}; },
                      plane_of(face.plane),
                      positive(face.height));
}

auto plane_texture_of(const RasmRhinoWidgetPlaneTexture& face, std::span<const ON_Texture> textures) -> std::expected<PlaneTexture, Refusal> {
    return build_from(
        [](const ON_Plane& plane, const ON_Texture& texture, const ON_Interval& horizontal, const ON_Interval& vertical, double transparency) {
            return PlaneTexture{.plane = plane, .texture = texture, .x = horizontal, .y = vertical, .transparency = transparency};
        },
        plane_of(face.plane),
        pick(textures, face.texture),
        interval_of(face.x),
        interval_of(face.y),
        transparency_of(face.transparency));
}

auto sphere_texture_of(const RasmRhinoWidgetSphereTexture& face, std::span<const ON_Texture> textures) -> std::expected<SphereTexture, Refusal> {
    return build_from(
        [](const ON_Sphere& sphere, const ON_Texture& texture, const ON_Interval& horizontal, const ON_Interval& vertical, double transparency) {
            return SphereTexture{.sphere = sphere, .texture = texture, .horizontal = horizontal, .vertical = vertical, .transparency = transparency};
        },
        sphere_of(face.sphere),
        pick(textures, face.texture),
        interval_of(face.horizontal),
        interval_of(face.vertical),
        transparency_of(face.transparency));
}

auto cylinder_texture_of(const RasmRhinoWidgetCylinderTexture& face, std::span<const ON_Texture> textures) -> std::expected<CylinderTexture, Refusal> {
    return build_from(
        [](const ON_Cylinder& cylinder, const ON_Texture& texture, const ON_Interval& horizontal, double transparency) {
            return CylinderTexture{.cylinder = cylinder, .texture = texture, .horizontal = horizontal, .transparency = transparency};
        },
        cylinder_of(face.cylinder),
        pick(textures, face.texture),
        interval_of(face.horizontal),
        transparency_of(face.transparency));
}

auto cylinder_cap_texture_of(const RasmRhinoWidgetCylinderCapTexture& face, std::span<const ON_Texture> textures) -> std::expected<CylinderCapTexture, Refusal> {
    return build_from(
        [](const ON_Cylinder& cylinder, const ON_Texture& texture, double transparency, bool top) {
            return CylinderCapTexture{.cylinder = cylinder, .texture = texture, .transparency = transparency, .top = top};
        },
        cylinder_of(face.cylinder),
        pick(textures, face.texture),
        transparency_of(face.transparency),
        boolean_of<RasmRhinoWidgetEndBottom, RasmRhinoWidgetEndTop>(face.end));
}

auto plane_shape_of(const RasmRhinoWidgetPlane& face, std::span<const ON_Texture> textures) -> std::expected<Plane, Refusal> {
    return build_from([](UnitShape unit, CRhinoWidgetGeometry::eDrawNormal normal, bool capped) { return Plane{.unit = std::move(unit), .normal = normal, .capped = capped}; },
                      unit_of(face.unit, textures),
                      normal_of(face.normal),
                      boolean_of<RasmRhinoWidgetCapOpen, RasmRhinoWidgetCapCapped>(face.cap));
}

auto cylinder_shape_of(const RasmRhinoWidgetCylinder& face, std::span<const ON_Texture> textures) -> std::expected<Cylinder, Refusal> {
    return build_from([](UnitShape unit, const std::optional<CRhinoWidgetGeometry::CSweep>& sweep, bool capped) { return Cylinder{.unit = std::move(unit), .sweep = sweep, .capped = capped}; },
                      unit_of(face.unit, textures),
                      sweep_of(face.sweep == nullptr ? std::nullopt : std::optional<const RasmRhinoWidgetSweep&>{*face.sweep}),
                      boolean_of<RasmRhinoWidgetCapOpen, RasmRhinoWidgetCapCapped>(face.cap));
}

auto ellipsoid_of(const RasmRhinoWidgetEllipsoid& face, std::span<const ON_Texture> textures) -> std::expected<Ellipsoid, Refusal> {
    return build_from([](UnitShape unit, const std::optional<CRhinoWidgetGeometry::CSweep>& sweep) { return Ellipsoid{.unit = std::move(unit), .sweep = sweep}; },
                      unit_of(face.unit, textures),
                      sweep_of(face.sweep == nullptr ? std::nullopt : std::optional<const RasmRhinoWidgetSweep&>{*face.sweep}));
}

auto shape_of(const RasmRhinoWidgetPrimitive& face, std::span<const ON_Texture> textures) -> std::expected<Shape, Refusal> {
    const RasmRhinoWidgetShape& shape = face.shape;
    switch (face.kind) {
    case RasmRhinoWidgetPrimitiveKindLine:
        return line_of(shape.line);
    case RasmRhinoWidgetPrimitiveKindArrow:
        return line_of(shape.line).transform([](const ON_Line& line) { return Arrow{.line = line}; });
    case RasmRhinoWidgetPrimitiveKindDottedLine:
        return line_of(shape.line).transform([](const ON_Line& line) { return DottedLine{.line = line}; });
    case RasmRhinoWidgetPrimitiveKindArc:
        return arc_of(shape.arc);
    case RasmRhinoWidgetPrimitiveKindCircle:
        return circle_of(shape.circle);
    case RasmRhinoWidgetPrimitiveKindEllipse:
        return plane_of(shape.ellipse.plane).and_then([&shape](const ON_Plane& plane) { return check(ON_Ellipse{plane, shape.ellipse.radius1, shape.ellipse.radius2}); });
    case RasmRhinoWidgetPrimitiveKindClippingPlane:
        return corners_of(shape.clipping_plane);
    case RasmRhinoWidgetPrimitiveKindText:
        return text_shape_of(shape.text);
    case RasmRhinoWidgetPrimitiveKindPlaneTexture:
        return plane_texture_of(shape.plane_texture, textures);
    case RasmRhinoWidgetPrimitiveKindSphereTexture:
        return sphere_texture_of(shape.sphere_texture, textures);
    case RasmRhinoWidgetPrimitiveKindCylinderTexture:
        return cylinder_texture_of(shape.cylinder_texture, textures);
    case RasmRhinoWidgetPrimitiveKindCylinderCapTexture:
        return cylinder_cap_texture_of(shape.cylinder_cap_texture, textures);
    case RasmRhinoWidgetPrimitiveKindBox:
        return unit_of(shape.box, textures).transform([](UnitShape unit) { return Box{.unit = std::move(unit)}; });
    case RasmRhinoWidgetPrimitiveKindPlane:
        return plane_shape_of(shape.plane, textures);
    case RasmRhinoWidgetPrimitiveKindCylinder:
        return cylinder_shape_of(shape.cylinder, textures);
    case RasmRhinoWidgetPrimitiveKindEllipsoid:
        return ellipsoid_of(shape.ellipsoid, textures);
    case RasmRhinoWidgetPrimitiveKindAxes:
        return check(std::bit_cast<ON_Xform>(shape.axes)).transform([](const ON_Xform& xform) { return Axes{.xform = xform}; });
    }
    return std::unexpected{Refusal::Invalid};
}

// --- [PRIMITIVES]

auto style_of(std::optional<const RasmRhinoWidgetStyle&> face) -> std::expected<std::optional<CRhWidgetDrawAttr>, Refusal> {
    if (!face) {
        return std::optional<CRhWidgetDrawAttr>{};
    }
    return validate(face->thickness > 0).transform([&face] {
        CRhWidgetDrawAttr style;
        style.m_col = color_of(face->color);
        style.m_thickness = face->thickness;
        style.m_pattern = face->pattern;
        return std::optional{style};
    });
}

auto primitive_of(std::span<const ON_Texture> textures, const RasmRhinoWidgetPrimitive& face) -> std::expected<Primitive, Refusal> {
    return build_from(
        [&face](Shape shape, const std::optional<CRhWidgetDrawAttr>& style) { return Primitive{.shape = std::move(shape), .style = style, .object = std::bit_cast<ON_UUID>(face.object)}; },
        shape_of(face, textures),
        style_of(face.style == nullptr ? std::nullopt : std::optional<const RasmRhinoWidgetStyle&>{*face.style}));
}

auto primitives_of(const RasmRhinoWidgetDefinition& face) -> std::expected<std::vector<Primitive>, Refusal> {
    return elements_of(face.textures, face.texture_count)
        .transform([](std::span<const void* const> paths) {
            return paths | std::views::transform([](const void* path) { return texture_of(*static_cast<const ON_wString*>(path)); }) | std::ranges::to<std::vector>();
        })
        .and_then([&face](const std::vector<ON_Texture>& textures) {
            return elements_of(face.primitives, face.primitive_count).and_then([&textures](std::span<const RasmRhinoWidgetPrimitive> primitives) {
                return decode_each(primitives, std::bind_front(primitive_of, std::span{textures}));
            });
        });
}

// --- [GRIPS]

auto grip_color_of(RasmRhinoWidgetGripKind kind) -> std::expected<ON_Color, Refusal> {
    switch (kind) {
    case RasmRhinoWidgetGripKindStandard:
        return ON_Color::UnsetColor;
    case RasmRhinoWidgetGripKindAngle:
        return CRhinoWidgetGrip::AngleGripColor();
    case RasmRhinoWidgetGripKindSize:
        return CRhinoWidgetGrip::SizeGripColor();
    case RasmRhinoWidgetGripKindHeight:
        return CRhinoWidgetGrip::HeightGripColor();
    }
    return std::unexpected{Refusal::Invalid};
}

auto grip_of(std::size_t count, const RasmRhinoWidgetGrip& face) -> std::expected<Grip, Refusal> {
    if (face.opposite >= count) {
        return std::unexpected{Refusal::Outside};
    }
    return build_from(
        [&face](Constraint constraint, std::vector<ON_3dPoint> snaps, const ON_3dPoint& location, const ON_Color& color) {
            return Grip{.constraint = std::move(constraint), .snaps = std::move(snaps), .location = location, .color = color, .opposite = static_cast<int>(face.opposite)};
        },
        constraint_of(face.constraint),
        elements_of(face.snap_points, face.snap_point_count).and_then(points_of),
        point_of(face.location),
        grip_color_of(face.kind));
}

auto grips_of(const RasmRhinoWidgetDefinition& face) -> std::expected<std::vector<Grip>, Refusal> {
    return elements_of(face.grips, face.grip_count).and_then([&face](std::span<const RasmRhinoWidgetGrip> grips) {
        return std::in_range<int>(grips.size()) && (grips.empty() ? face.origin == 0 : face.origin < grips.size()) ? decode_each(grips, std::bind_front(grip_of, grips.size()))
                                                                                                                   : std::unexpected{Refusal::Outside};
    });
}

// --- [PHANTOMS]

auto curve_of(const ON_Geometry& geometry) -> std::expected<ON_NurbsCurve, Refusal> {
    return cast<ON_Curve>(geometry).and_then([](const ON_Curve& curve) {
        ON_NurbsCurve nurbs;
        return curve.GetNurbForm(nurbs) != 0 ? std::expected<ON_NurbsCurve, Refusal>{std::move(nurbs)} : std::unexpected{Refusal::Invalid};
    });
}

auto bounds_of(std::span<const ON_NurbsCurve> curves, std::span<const ON_3dPoint> points) -> ON_BoundingBox {
    const ON_BoundingBox curved = std::ranges::fold_left(curves, ON_BoundingBox::EmptyBoundingBox, [](ON_BoundingBox box, const ON_NurbsCurve& curve) {
        curve.GetTightBoundingBox(box, true);
        return box;
    });
    return std::ranges::fold_left(points, curved, [](ON_BoundingBox box, const ON_3dPoint& point) {
        box.Union(ON_BoundingBox{point, point});
        return box;
    });
}

}

auto widget_definition_of(const RasmRhinoWidgetDefinition& face) -> std::expected<WidgetDefinition, Refusal> {
    return build_from(
        [&face](std::vector<Primitive> primitives, std::vector<Grip> grips, std::span<const RasmRhinoUuid> associated, double transparency, bool follows) {
            return WidgetDefinition{
                .primitives = std::move(primitives),
                .grips = std::move(grips),
                .associated = associated | std::views::transform([](const RasmRhinoUuid& id) { return std::bit_cast<ON_UUID>(id); }) | std::ranges::to<std::vector>(),
                .description = description_of(face.description),
                .transparency = transparency,
                .origin = static_cast<int>(face.origin),
                .follows = follows,
            };
        },
        primitives_of(face),
        grips_of(face),
        elements_of(face.associated, face.associated_count),
        transparency_of(face.transparency),
        boolean_of<RasmRhinoWidgetMotionStays, RasmRhinoWidgetMotionFollows>(face.motion));
}

auto phantom_definition_of(const RasmRhinoPhantomDefinition& face) -> std::expected<PhantomDefinition, Refusal> {
    return build_from(
        [&face](std::vector<ON_NurbsCurve> curves, std::vector<ON_3dPoint> points) {
            const ON_BoundingBox box = bounds_of(curves, points);
            return PhantomDefinition{
                .curves = std::move(curves),
                .points = std::move(points),
                .description = face.description == nullptr ? std::nullopt : std::optional{description_of(*face.description)},
                .box = box,
            };
        },
        elements_of(face.curves, face.curve_count).and_then([](std::span<const void* const> curves) {
            return decode_each(curves, [](const void* curve) { return curve_of(*static_cast<const ON_Geometry*>(curve)); });
        }),
        elements_of(face.points, face.point_count).and_then(points_of));
}

}
