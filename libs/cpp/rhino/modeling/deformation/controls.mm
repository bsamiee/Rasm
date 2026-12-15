#include "rhino/modeling/deformation/controls.h"

#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <iterator>
#include <memory>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>
#include <vector>

#include "rhino/modeling/deformation/cages.h"
#include "rhino/modeling/deformation/cages.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::modeling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto add_localizer(ON_MorphControl& control, const rasm_rhino_localizer& localizer) -> std::expected<void, values::Rhino_error> {
    const auto& [kind, _, support, falloff, shape] = localizer;
    const auto add = [&] {
        return values::visit_enumerator(kind,
            values::Overloaded{
                [&](magic_enum::enum_constant<rasm_rhino_localizer_kind_control>) -> std::expected<bool, values::Rhino_error> { return control.AddControlLocalizer(support, falloff); },
                [&](magic_enum::enum_constant<rasm_rhino_localizer_kind_sphere>) -> std::expected<bool, values::Rhino_error> {
                    return values::point_of(shape.center).transform([&](ON_3dPoint point) { return control.AddSphereLocalizer(point, support, falloff); });
                },
                [&](magic_enum::enum_constant<rasm_rhino_localizer_kind_cylinder>) -> std::expected<bool, values::Rhino_error> {
                    return values::line_of(shape.axis).transform([&](ON_Line axis) { return control.AddCylinderLocalizer(axis, support, falloff); });
                },
                [&](magic_enum::enum_constant<rasm_rhino_localizer_kind_box>) -> std::expected<bool, values::Rhino_error> {
                    return values::check(std::bit_cast<ON_BoundingBox>(shape.box)).transform([&](ON_BoundingBox box) { return control.AddBoxLocalizer(box, support, falloff); });
                },
                [&](magic_enum::enum_constant<rasm_rhino_localizer_kind_plane>) -> std::expected<bool, values::Rhino_error> {
                    return values::plane_of(shape.plane).transform([&](const ON_Plane& plane) { return control.AddPlaneLocalizer(plane, support, falloff); });
                },
                [&](magic_enum::enum_constant<rasm_rhino_localizer_kind_convex>) -> std::expected<bool, values::Rhino_error> {
                    return values::elements_of(shape.convex.planes, shape.convex.count)
                        .and_then([](std::span<const rasm_rhino_plane> planes) { return values::traverse(planes, values::plane_of); })
                        .and_then([](const std::vector<ON_Plane>& planes) { return values::simple_array_of(planes); })
                        .transform([&](const ON_SimpleArray<ON_Plane>& planes) { return planes.Count() > 0 && control.AddConvexPolygonLocalizer(planes, support, falloff); });
                }
            });
    };
    return values::require(ON_IsValid(support) && support >= 0.0 && ON_IsValidPositiveNumber(falloff) && ON_IsValid(support + falloff), values::Rhino_error::invalid)
        .and_then(add)
        .and_then([](bool accepted) static { return values::require(accepted, values::Rhino_error::invalid); });
}

auto shape_volume(ON_MorphControl& control, const rasm_rhino_cage_definition& definition) -> std::expected<void, values::Rhino_error> {
    control.m_varient = std::to_underlying(Control_kind::cage);
    return build_cage(control.m_nurbs_cage, definition)
        .and_then([&] { return rest_transform(control.m_nurbs_cage, definition.dimensions); })
        .transform([&control](ON_Xform transform) { control.m_nurbs_cage0 = transform; })
        .and_then([&] { return values::elements_of(definition.localizers, definition.localizer_size); })
        .and_then([&](std::span<const std::uint8_t> bytes) { return inherited_localizers(control, bytes); });
}

auto shape_control(ON_MorphControl& control, const rasm_rhino_control_definition& definition) -> std::expected<void, values::Rhino_error> {
    const auto& geometry = definition.geometry;
    return values::visit_enumerator(definition.kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rasm_rhino_control_kind_cage>) -> std::expected<void, values::Rhino_error> { return shape_volume(control, geometry.cage); },
            [&](magic_enum::enum_constant<rasm_rhino_control_kind_curves>) -> std::expected<void, values::Rhino_error> {
                return values::build_from(
                    [&](const ON_NurbsCurve& origin, const ON_NurbsCurve& target) {
                        control.m_varient = std::to_underlying(Control_kind::curves);
                        control.m_nurbs_curve0 = origin;
                        control.m_nurbs_curve = target;
                        control.m_nurbs_curve_domain = origin.Domain();
                        return values::require(control.IsValid(), values::Rhino_error::invalid);
                    },
                    values::as<ON_NurbsCurve>(geometry.pair.origin),
                    values::as<ON_NurbsCurve>(geometry.pair.target));
            },
            [&](magic_enum::enum_constant<rasm_rhino_control_kind_surfaces>) -> std::expected<void, values::Rhino_error> {
                return values::build_from(
                    [&](const ON_Surface& origin, const ON_Surface& target) {
                        control.m_varient = std::to_underlying(Control_kind::surfaces);
                        const bool converted = origin.GetNurbForm(control.m_nurbs_surface0) != 0 && target.GetNurbForm(control.m_nurbs_surface) != 0;
                        std::ranges::transform(std::views::indices(int{std::extent_v<decltype(control.m_nurbs_surface_domain)>}), std::ranges::begin(control.m_nurbs_surface_domain), [&](int axis) {
                            return control.m_nurbs_surface0.Domain(axis);
                        });
                        return values::require(converted && control.IsValid(), values::Rhino_error::invalid);
                    },
                    values::as<ON_Surface>(geometry.pair.origin),
                    values::as<ON_Surface>(geometry.pair.target));
            }
        });
}

auto create_control(const rasm_rhino_control_definition& definition, std::span<const rasm_rhino_localizer> localizers) -> std::expected<std::unique_ptr<ON_MorphControl>, values::Rhino_error> {
    auto made = std::make_unique<ON_MorphControl>();
    return shape_control(*made, definition).and_then([&] { return values::each(localizers, [&](const rasm_rhino_localizer& row) { return add_localizer(*made, row); }); }).transform([&] {
        return std::move(made);
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_morph_control_create(
    const rasm_rhino_control_definition* definition, const rasm_rhino_localizer* _Nullable localizers, size_t count, void* _Nullable* _Nonnull control) noexcept {
    return values::boundary(
        values::borrowed(control),
        [=](const rasm_rhino_control_definition& data) {
            return values::elements_of(localizers, count).and_then([&](std::span<const rasm_rhino_localizer> rows) { return create_control(data, rows); });
        },
        values::borrowed(definition));
}

}
