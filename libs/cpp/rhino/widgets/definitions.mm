#include <rasm/rhino/widgets.h>

#include <algorithm>
#include <bit>
#include <cmath>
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

#include "../scripting/handles.hpp"
#include "../scripting/interop.hpp"
#include "engines.hpp"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace rasm::rhino::widgets {

namespace {

// --- [ELEMENTS]

#pragma clang unsafe_buffer_usage begin
template <typename Face, typename Element>
auto elements_of(const Face& face, const Element* Face::* first, std::size_t Face::* count) noexcept -> std::expected<std::span<const Element>, Refusal> {
    const Element* const elements = face.*first;
    const std::size_t size = face.*count;
    return elements == nullptr && size != 0 ? std::unexpected{Refusal::Invalid} : std::expected<std::span<const Element>, Refusal>{std::span<const Element>{elements, size}};
}
#pragma clang unsafe_buffer_usage end

template <typename Value>
auto collect(std::vector<std::expected<Value, Refusal>> results) -> std::expected<std::vector<Value>, Refusal> {
    const auto failed = std::ranges::find_if(results, [](const std::expected<Value, Refusal>& result) { return !result.has_value(); });
    return failed != results.end()
               ? std::expected<std::vector<Value>, Refusal>{std::unexpected{failed->error()}}
               : std::expected<std::vector<Value>, Refusal>{results | std::views::as_rvalue | std::views::transform([](std::expected<Value, Refusal>&& result) { return *std::move(result); })
                                                            | std::ranges::to<std::vector>()};
}

template <typename Element, std::invocable<const Element&> Decode>
auto decode_each(std::span<const Element> elements, Decode decode) {
    return collect(elements | std::views::transform(decode) | std::ranges::to<std::vector>());
}

// --- [VALUES]

auto validate(bool valid) -> std::expected<void, Refusal> { return valid ? std::expected<void, Refusal>{} : std::unexpected{Refusal::Invalid}; }

template <typename Geometry>
    requires requires(const Geometry& geometry) {
        { geometry.IsValid() } -> std::convertible_to<bool>;
    }
auto check(Geometry geometry) -> std::expected<Geometry, Refusal> {
    return geometry.IsValid() ? std::expected<Geometry, Refusal>{std::move(geometry)} : std::unexpected{Refusal::Invalid};
}

auto unit(double value) -> std::expected<double, Refusal> { return std::isfinite(value) && value >= 0.0 && value <= 1.0 ? std::expected<double, Refusal>{value} : std::unexpected{Refusal::Invalid}; }

auto positive(double value) -> std::expected<double, Refusal> { return std::isfinite(value) && value > 0.0 ? std::expected<double, Refusal>{value} : std::unexpected{Refusal::Invalid}; }

auto points_of(std::span<const RasmRhinoPoint> points) -> std::expected<std::vector<ON_3dPoint>, Refusal> {
    std::vector<ON_3dPoint> converted = points | std::views::transform([](const RasmRhinoPoint& point) { return std::bit_cast<ON_3dPoint>(point); }) | std::ranges::to<std::vector>();
    return std::ranges::all_of(converted, &ON_3dPoint::IsValid) ? std::expected<std::vector<ON_3dPoint>, Refusal>{std::move(converted)} : std::unexpected{Refusal::Invalid};
}

auto text_of(const void* const& text) -> ON_wString { return *static_cast<const ON_wString*>(text); }

// --- [TEXTURES]

auto texture_of(const void* const& path) -> ON_Texture {
    ON_Texture texture;
    texture.m_image_file_reference.SetFullPath(static_cast<const wchar_t*>(text_of(path)), false);
    return texture;
}

auto pick(std::span<const ON_Texture> textures, std::uint32_t index) -> std::expected<ON_Texture, Refusal> {
    return index < textures.size() ? std::expected<ON_Texture, Refusal>{textures[index]} : std::unexpected{Refusal::Outside};
}

template <typename Face>
auto picks(std::span<const ON_Texture> textures, const Face& face) -> std::expected<std::vector<ON_Texture>, Refusal> {
    return elements_of(face, &Face::textures, &Face::texture_count).and_then([textures](std::span<const std::uint32_t> indices) { return decode_each(indices, std::bind_front(pick, textures)); });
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

auto capped_of(RasmRhinoWidgetCap cap) -> std::expected<bool, Refusal> {
    switch (cap) {
    case RasmRhinoWidgetCapOpen:
        return false;
    case RasmRhinoWidgetCapCapped:
        return true;
    }
    return std::unexpected{Refusal::Invalid};
}

auto top_of(RasmRhinoWidgetEnd end) -> std::expected<bool, Refusal> {
    switch (end) {
    case RasmRhinoWidgetEndBottom:
        return false;
    case RasmRhinoWidgetEndTop:
        return true;
    }
    return std::unexpected{Refusal::Invalid};
}

auto sweep_of(const RasmRhinoWidgetSweep& face) -> std::expected<CRhinoWidgetGeometry::CSweep, Refusal> {
    return validate(std::isfinite(face.horizontal.t0) && std::isfinite(face.horizontal.t1) && std::isfinite(face.vertical.t0) && std::isfinite(face.vertical.t1) && face.latitudes >= 0
                    && face.longitudes >= 0 && face.latitude_highlight >= 0 && face.longitude_highlight >= 0)
        .transform([&face] {
            CRhinoWidgetGeometry::CSweep sweep;
            sweep.angles = {.dHorzSweepSta = face.horizontal.t0, .dHorzSweepEnd = face.horizontal.t1, .dVertSweepSta = face.vertical.t0, .dVertSweepEnd = face.vertical.t1};
            sweep.iNumLat = face.latitudes;
            sweep.iNumLon = face.longitudes;
            sweep.iHighlightLatMod = face.latitude_highlight;
            sweep.iHighlightLonMod = face.longitude_highlight;
            return sweep;
        });
}

auto optional_sweep_of(const RasmRhinoWidgetSweep* _Nullable const& face) -> std::expected<std::optional<CRhinoWidgetGeometry::CSweep>, Refusal> {
    return face == nullptr ? std::expected<std::optional<CRhinoWidgetGeometry::CSweep>, Refusal>{std::nullopt}
                           : sweep_of(*face).transform([](const CRhinoWidgetGeometry::CSweep& sweep) { return std::optional{sweep}; });
}

auto corners_of(const RasmRhinoWidgetCorners& face) -> std::expected<ClippingPlane, Refusal> {
    const ClippingPlane plane{
        .corner_a = std::bit_cast<ON_3dPoint>(face.corner_a),
        .corner_b = std::bit_cast<ON_3dPoint>(face.corner_b),
        .corner_c = std::bit_cast<ON_3dPoint>(face.corner_c),
        .corner_d = std::bit_cast<ON_3dPoint>(face.corner_d),
    };
    return validate(plane.corner_a.IsValid() && plane.corner_b.IsValid() && plane.corner_c.IsValid() && plane.corner_d.IsValid()).transform([&plane] { return plane; });
}

auto text_shape_of(const RasmRhinoWidgetText& face) -> std::expected<Text, Refusal> {
    return check(plane_of(face.plane)).and_then([&face](const ON_Plane& plane) {
        return positive(face.height).transform([&face, &plane](double height) { return Text{.plane = plane, .text = text_of(face.text), .height = height}; });
    });
}

auto plane_texture_of(const RasmRhinoWidgetPlaneTexture& face, std::span<const ON_Texture> textures) -> std::expected<PlaneTexture, Refusal> {
    const ON_Interval x = std::bit_cast<ON_Interval>(face.x);
    const ON_Interval y = std::bit_cast<ON_Interval>(face.y);
    return validate(x.IsValid() && y.IsValid()).and_then([&face] { return check(plane_of(face.plane)); }).and_then([&face, textures, &x, &y](const ON_Plane& plane) {
        return pick(textures, face.texture).and_then([&face, &plane, &x, &y](const ON_Texture& texture) {
            return unit(face.transparency).transform([&plane, &texture, &x, &y](double transparency) {
                return PlaneTexture{.plane = plane, .texture = texture, .x = x, .y = y, .transparency = transparency};
            });
        });
    });
}

auto sphere_texture_of(const RasmRhinoWidgetSphereTexture& face, std::span<const ON_Texture> textures) -> std::expected<SphereTexture, Refusal> {
    return check(sphere_of(face.sphere)).and_then([&face, textures](const ON_Sphere& sphere) {
        return pick(textures, face.texture).and_then([&face, &sphere](const ON_Texture& texture) {
            return unit(face.transparency).transform([&face, &sphere, &texture](double transparency) {
                return SphereTexture{.sphere = sphere,
                                     .texture = texture,
                                     .horizontal = std::bit_cast<ON_Interval>(face.horizontal),
                                     .vertical = std::bit_cast<ON_Interval>(face.vertical),
                                     .transparency = transparency};
            });
        });
    });
}

auto cylinder_texture_of(const RasmRhinoWidgetCylinderTexture& face, std::span<const ON_Texture> textures) -> std::expected<CylinderTexture, Refusal> {
    return check(cylinder_of(face.cylinder)).and_then([&face, textures](const ON_Cylinder& cylinder) {
        return pick(textures, face.texture).and_then([&face, &cylinder](const ON_Texture& texture) {
            return unit(face.transparency).transform([&face, &cylinder, &texture](double transparency) {
                return CylinderTexture{.cylinder = cylinder, .texture = texture, .horizontal = std::bit_cast<ON_Interval>(face.horizontal), .transparency = transparency};
            });
        });
    });
}

auto cylinder_cap_texture_of(const RasmRhinoWidgetCylinderCapTexture& face, std::span<const ON_Texture> textures) -> std::expected<CylinderCapTexture, Refusal> {
    return check(cylinder_of(face.cylinder))
        .and_then([&face, textures](const ON_Cylinder& cylinder) {
            return pick(textures, face.texture).transform([&cylinder](const ON_Texture& texture) {
                return CylinderCapTexture{.cylinder = cylinder, .texture = texture, .transparency = 0.0, .top = false};
            });
        })
        .and_then([&face](CylinderCapTexture shape) {
            return unit(face.transparency).and_then([&face, &shape](double transparency) {
                return top_of(face.end).transform([&shape, transparency](bool top) {
                    shape.transparency = transparency;
                    shape.top = top;
                    return std::move(shape);
                });
            });
        });
}

auto box_of(const RasmRhinoWidgetBox& face, std::span<const ON_Texture> textures) -> std::expected<Box, Refusal> {
    return check(std::bit_cast<ON_Xform>(face.xform)).and_then([&face, textures](const ON_Xform& xform) {
        return picks(textures, face).transform([&xform](std::vector<ON_Texture> picked) { return Box{.xform = xform, .textures = std::move(picked)}; });
    });
}

auto plane_shape_of(const RasmRhinoWidgetPlane& face, std::span<const ON_Texture> textures) -> std::expected<Plane, Refusal> {
    return normal_of(face.normal)
        .and_then([&face](CRhinoWidgetGeometry::eDrawNormal normal) {
            return capped_of(face.cap).transform([normal](bool capped) { return Plane{.xform = ON_Xform::IdentityTransformation, .textures = {}, .normal = normal, .capped = capped}; });
        })
        .and_then([&face, textures](Plane shape) {
            return check(std::bit_cast<ON_Xform>(face.xform)).and_then([&face, textures, &shape](const ON_Xform& xform) {
                return picks(textures, face).transform([&shape, &xform](std::vector<ON_Texture> picked) {
                    shape.xform = xform;
                    shape.textures = std::move(picked);
                    return std::move(shape);
                });
            });
        });
}

auto cylinder_shape_of(const RasmRhinoWidgetCylinder& face, std::span<const ON_Texture> textures) -> std::expected<Cylinder, Refusal> {
    return optional_sweep_of(face.sweep)
        .and_then([&face](std::optional<CRhinoWidgetGeometry::CSweep> sweep) {
            return capped_of(face.cap).transform([&sweep](bool capped) { return Cylinder{.xform = ON_Xform::IdentityTransformation, .textures = {}, .sweep = std::move(sweep), .capped = capped}; });
        })
        .and_then([&face, textures](Cylinder shape) {
            return check(std::bit_cast<ON_Xform>(face.xform)).and_then([&face, textures, &shape](const ON_Xform& xform) {
                return picks(textures, face).transform([&shape, &xform](std::vector<ON_Texture> picked) {
                    shape.xform = xform;
                    shape.textures = std::move(picked);
                    return std::move(shape);
                });
            });
        });
}

auto ellipsoid_of(const RasmRhinoWidgetEllipsoid& face, std::span<const ON_Texture> textures) -> std::expected<Ellipsoid, Refusal> {
    return check(std::bit_cast<ON_Xform>(face.xform)).and_then([&face, textures](const ON_Xform& xform) {
        return picks(textures, face).and_then([&face, &xform](std::vector<ON_Texture> picked) {
            return optional_sweep_of(face.sweep).transform([&xform, &picked](std::optional<CRhinoWidgetGeometry::CSweep> sweep) {
                return Ellipsoid{.xform = xform, .textures = std::move(picked), .sweep = std::move(sweep)};
            });
        });
    });
}

auto shape_of(const RasmRhinoWidgetPrimitive& face, std::span<const ON_Texture> textures) -> std::expected<Shape, Refusal> {
    const RasmRhinoWidgetShape& shape = face.shape;
    switch (face.kind) {
    case RasmRhinoWidgetPrimitiveKindLine:
        return check(line_of(shape.line));
    case RasmRhinoWidgetPrimitiveKindArrow:
        return check(line_of(shape.arrow)).transform([](const ON_Line& line) { return Arrow{.line = line}; });
    case RasmRhinoWidgetPrimitiveKindDottedLine:
        return check(line_of(shape.dotted_line)).transform([](const ON_Line& line) { return DottedLine{.line = line}; });
    case RasmRhinoWidgetPrimitiveKindArc:
        return check(arc_of(shape.arc));
    case RasmRhinoWidgetPrimitiveKindCircle:
        return check(circle_of(shape.circle));
    case RasmRhinoWidgetPrimitiveKindEllipse:
        return check(ON_Ellipse{plane_of(shape.ellipse.plane), shape.ellipse.radius1, shape.ellipse.radius2});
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
        return box_of(shape.box, textures);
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

auto style_of(const RasmRhinoWidgetStyle& face, const ON_UUID& object) -> std::expected<CRhWidgetDrawAttr, Refusal> {
    return validate(face.thickness > 0).transform([&face, &object] {
        CRhWidgetDrawAttr style;
        style.m_col = color_of(face.color);
        style.m_thickness = face.thickness;
        style.m_pattern = face.pattern;
        style.m_uuid_object = object;
        return style;
    });
}

auto optional_style_of(const RasmRhinoWidgetPrimitive& face) -> std::expected<std::optional<CRhWidgetDrawAttr>, Refusal> {
    return face.style == nullptr ? std::expected<std::optional<CRhWidgetDrawAttr>, Refusal>{std::nullopt}
                                 : style_of(*face.style, std::bit_cast<ON_UUID>(face.object)).transform([](const CRhWidgetDrawAttr& style) { return std::optional{style}; });
}

auto primitive_of(std::span<const ON_Texture> textures, const RasmRhinoWidgetPrimitive& face) -> std::expected<Primitive, Refusal> {
    return shape_of(face, textures).and_then([&face](Shape shape) {
        return optional_style_of(face).transform(
            [&face, &shape](std::optional<CRhWidgetDrawAttr> style) { return Primitive{.shape = std::move(shape), .style = std::move(style), .object = std::bit_cast<ON_UUID>(face.object)}; });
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

auto grip_from(std::size_t count, const RasmRhinoWidgetGrip& face) -> std::expected<Grip, Refusal> {
    return validate(std::bit_cast<ON_3dPoint>(face.location).IsValid())
        .and_then([&face, count] { return face.opposite < count ? std::expected<void, Refusal>{} : std::unexpected{Refusal::Outside}; })
        .and_then([&face] { return grip_color_of(face.kind); })
        .and_then([&face](const ON_Color& color) {
            return constraint_of(face.constraint).and_then([&face, &color](Constraint constraint) {
                return elements_of(face, &RasmRhinoWidgetGrip::snap_points, &RasmRhinoWidgetGrip::snap_point_count)
                    .and_then(points_of)
                    .transform([&face, &color, &constraint](std::vector<ON_3dPoint> snaps) {
                        return Grip{
                            .constraint = std::move(constraint),
                            .snaps = std::move(snaps),
                            .location = std::bit_cast<ON_3dPoint>(face.location),
                            .color = color,
                            .opposite = static_cast<int>(face.opposite),
                        };
                    });
            });
        });
}

// --- [DEFINITIONS]

auto motion_of(RasmRhinoWidgetMotion motion) -> std::expected<bool, Refusal> {
    switch (motion) {
    case RasmRhinoWidgetMotionStays:
        return false;
    case RasmRhinoWidgetMotionFollows:
        return true;
    }
    return std::unexpected{Refusal::Invalid};
}

auto uuids_of(std::span<const RasmRhinoUuid> ids) -> std::vector<ON_UUID> {
    return ids | std::views::transform([](const RasmRhinoUuid& id) { return std::bit_cast<ON_UUID>(id); }) | std::ranges::to<std::vector>();
}

auto base_of(const RasmRhinoWidgetDefinition& face) -> std::expected<WidgetDefinition, Refusal> {
    return unit(face.transparency).and_then([&face](double transparency) {
        return motion_of(face.motion).and_then([&face, transparency](bool follows) {
            return elements_of(face, &RasmRhinoWidgetDefinition::associated, &RasmRhinoWidgetDefinition::associated_count)
                .transform([&face, transparency, follows](std::span<const RasmRhinoUuid> ids) {
                    return WidgetDefinition{
                        .primitives = {},
                        .grips = {},
                        .associated = uuids_of(ids),
                        .description = {.singular = text_of(face.singular), .plural = text_of(face.plural)},
                        .transparency = transparency,
                        .origin = 0,
                        .follows = follows,
                    };
                });
        });
    });
}

auto with_grips(WidgetDefinition definition, const RasmRhinoWidgetDefinition& face) -> std::expected<WidgetDefinition, Refusal> {
    return elements_of(face, &RasmRhinoWidgetDefinition::grips, &RasmRhinoWidgetDefinition::grip_count)
        .and_then([&face](std::span<const RasmRhinoWidgetGrip> grips) {
            return std::in_range<int>(grips.size()) && (grips.empty() ? face.origin == 0 : face.origin < grips.size()) ? decode_each(grips, std::bind_front(grip_from, grips.size()))
                                                                                                                       : std::unexpected{Refusal::Outside};
        })
        .transform([&definition, &face](std::vector<Grip> grips) {
            definition.grips = std::move(grips);
            definition.origin = static_cast<int>(face.origin);
            return std::move(definition);
        });
}

auto with_primitives(WidgetDefinition definition, const RasmRhinoWidgetDefinition& face) -> std::expected<WidgetDefinition, Refusal> {
    return elements_of(face, &RasmRhinoWidgetDefinition::textures, &RasmRhinoWidgetDefinition::texture_count)
        .transform([](std::span<const void* const> paths) { return paths | std::views::transform(texture_of) | std::ranges::to<std::vector>(); })
        .and_then([&face](const std::vector<ON_Texture>& textures) {
            return elements_of(face, &RasmRhinoWidgetDefinition::primitives, &RasmRhinoWidgetDefinition::primitive_count).and_then([&textures](std::span<const RasmRhinoWidgetPrimitive> primitives) {
                return decode_each(primitives, std::bind_front(primitive_of, std::span<const ON_Texture>{textures}));
            });
        })
        .transform([&definition](std::vector<Primitive> primitives) {
            definition.primitives = std::move(primitives);
            return std::move(definition);
        });
}

// --- [PHANTOMS]

auto curve_of(const void* const& geometry) -> std::expected<ON_NurbsCurve, Refusal> {
    return cast<ON_Curve>(*static_cast<const ON_Geometry*>(geometry)).and_then([](const ON_Curve& curve) {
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

auto description_of(const RasmRhinoPhantomDefinition& face) -> std::expected<std::optional<Description>, Refusal> {
    return (face.singular == nullptr) != (face.plural == nullptr) ? std::unexpected{Refusal::Invalid}
           : face.singular == nullptr                             ? std::expected<std::optional<Description>, Refusal>{std::nullopt}
                                                                  : std::expected<std::optional<Description>, Refusal>{Description{.singular = text_of(face.singular), .plural = text_of(face.plural)}};
}

}

auto widget_definition_of(const RasmRhinoWidgetDefinition& face) -> std::expected<WidgetDefinition, Refusal> {
    return base_of(face).and_then([&face](WidgetDefinition definition) { return with_grips(std::move(definition), face); }).and_then([&face](WidgetDefinition definition) {
        return with_primitives(std::move(definition), face);
    });
}

auto phantom_definition_of(const RasmRhinoPhantomDefinition& face) -> std::expected<PhantomDefinition, Refusal> {
    return elements_of(face, &RasmRhinoPhantomDefinition::curves, &RasmRhinoPhantomDefinition::curve_count)
        .and_then([](std::span<const void* const> curves) { return decode_each(curves, curve_of); })
        .and_then([&face](std::vector<ON_NurbsCurve> curves) {
            return elements_of(face, &RasmRhinoPhantomDefinition::points, &RasmRhinoPhantomDefinition::point_count).and_then(points_of).and_then([&face, &curves](std::vector<ON_3dPoint> points) {
                return description_of(face).transform([&curves, &points](std::optional<Description> description) {
                    const ON_BoundingBox box = bounds_of(curves, points);
                    return PhantomDefinition{.curves = std::move(curves), .points = std::move(points), .description = std::move(description), .box = box};
                });
            });
        });
}

}
