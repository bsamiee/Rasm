#pragma once

#include <ankerl/unordered_dense.h>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <bit>
#include <concepts>
#include <cstdint>
#include <expected>
#include <flat_map>
#include <memory>
#include <optional>
#include <span>
#include <utility>
#include <variant>
#include <vector>

#include "data/outcomes/overloaded.hpp"
#include "rhino/arguments.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/errors.hpp"
#include "rhino/geometry.h"
#include "rhino/geometry.hpp"
#include "rhino/guides.h"
#include "rhino/identities.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/readers.hpp"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Motion_start;

struct Geometric {
    std::shared_ptr<const ON_Geometry> shape;
    double offset{};
    int wire_density{-1};
    int face{-1};
};

struct Construction_plane {};

struct Target_plane {};

struct Virtual_plane {
    ON_Plane plane;
};

struct Constraint final : std::variant<std::monostate, ON_Line, ON_Arc, ON_Circle, ON_Plane, ON_Sphere, ON_Cylinder, Geometric, Construction_plane, Target_plane, Virtual_plane> {
    using variant::variant;
};

struct Guide {
    Constraint constraint{};
    std::optional<ON_3dPoint> base{};
    std::optional<CRhinoObjRef> base_object{};
    std::optional<double> distance{};
    std::optional<CRhinoObjRef> excluded{};
    std::optional<ON_BoundingBox> draw_bounds{};
    std::vector<ON_3dPoint> snap_points{};
    std::vector<ON_3dPoint> construction_points{};
    std::vector<CRhinoObjRef> previews{};
    rhino_guide_flags flags{};
    rhino_drag_flags drag_flags{};
    int elevator{};
    unsigned int viewport{};
    std::optional<ON_3dPoint> anchor{};

    auto sets(rhino_guide_flags bit) const -> bool { return magic_enum::enum_flags_test(flags, bit); }

    auto sets(rhino_drag_flags bit) const -> bool { return magic_enum::enum_flags_test(drag_flags, bit); }

    auto fixed_distance() const -> std::optional<double> { return base && distance > 0.0 ? distance : std::nullopt; }
};

class Snap_exclusions {
public:
    Snap_exclusions() = default;
    explicit Snap_exclusions(const Guide& guide);

    auto allows(const CRhinoSnapEvent& snap) const -> bool;

private:
    std::flat_map<unsigned int, ankerl::unordered_dense::set<ON_UUID, ON_UuidHasher>> objects_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DECODING]

auto constraint_of(const rhino_constraint& stated, std::invocable auto geometry) -> std::expected<Constraint, values::Rhino_error> {
    return values::visit_enumerator(stated.kind,
        data::outcomes::Overloaded{
            [](magic_enum::enum_constant<rhino_constraint_kind_none>) static -> std::expected<Constraint, values::Rhino_error> { return {}; },
            [&stated](magic_enum::enum_constant<rhino_constraint_kind_line>) { return values::line_of(stated.data.line); },
            [&stated](magic_enum::enum_constant<rhino_constraint_kind_arc>) { return values::arc_of(stated.data.arc); },
            [&stated](magic_enum::enum_constant<rhino_constraint_kind_circle>) { return values::circle_of(stated.data.circle); },
            [&stated](magic_enum::enum_constant<rhino_constraint_kind_plane>) { return values::plane_of(stated.data.plane); },
            [&stated](magic_enum::enum_constant<rhino_constraint_kind_sphere>) { return values::sphere_of(stated.data.sphere); },
            [&stated](magic_enum::enum_constant<rhino_constraint_kind_cylinder>) { return values::cylinder_of(stated.data.cylinder); },
            [&](magic_enum::enum_constant<rhino_constraint_kind_geometry>) {
                return values::build_from([&stated](std::shared_ptr<const ON_Geometry> shape,
                                              double offset) { return Geometric{.shape = std::move(shape), .offset = offset, .wire_density = stated.wire_density, .face = stated.face}; },
                    geometry(),
                    values::valid(stated.offset));
            },
            [](magic_enum::enum_constant<rhino_constraint_kind_construction_plane>) static { return Construction_plane{}; },
            [](magic_enum::enum_constant<rhino_constraint_kind_target_plane>) static { return Target_plane{}; },
            [&stated](magic_enum::enum_constant<rhino_constraint_kind_virtual_plane>) {
                return values::plane_of(stated.data.plane).transform([](const ON_Plane& plane) static { return Virtual_plane{.plane = plane}; });
            }
        });
}

auto guide_of(const rhino_guide& stated, std::invocable auto geometry) -> std::expected<Guide, values::Rhino_error> {
    const auto bounds = magic_enum::enum_flags_test(stated.flags, rhino_guide_flags_draw_bounds) ? std::optional<const rhino_bounding_box&>{stated.draw_bounds} : std::nullopt;
    return values::build_from(
        [&stated](Constraint constraint, std::optional<CRhinoObjRef> base_object, std::optional<ON_BoundingBox> drawn, rhino_guide_flags flags) {
            const auto excluded = std::bit_cast<ON_UUID>(stated.excluded.id);
            return Guide{
                .constraint = std::move(constraint),
                .base_object = std::move(base_object),
                .excluded = ON_UuidIsNil(excluded) ? std::nullopt : std::optional{CRhinoObjRef{stated.excluded.document, excluded}},
                .draw_bounds = drawn,
                .flags = flags,
                .elevator = stated.elevator
            };
        },
        constraint_of(stated.constraint, std::move(geometry)),
        values::reference_of(stated.base_object),
        values::decode_optional(bounds, values::bounding_box_of),
        values::flag_set_of(stated.flags));
}

auto guide_of(const Reader& reader, std::span<const Motion_start> starts, const ON_Xform& motions, const ON_3dPoint& start, std::uint32_t document) -> std::expected<Guide, values::Rhino_error>;

// --- [GETTERS]

auto aid(const Guide& guide [[clang::lifetime_capture_by(getter)]], CRhinoGetPoint& getter) -> std::expected<void, values::Rhino_error>;

auto apply(const Guide& guide [[clang::lifetime_capture_by(getter)]], CRhinoGetPoint& getter) -> std::expected<void, values::Rhino_error>;

auto add_previews(const Guide& guide, CRhinoXformObjectList& previews) -> void;

// --- [DIRECT_INPUT]

auto direct_constraint(const Guide& guide) -> std::expected<void, values::Rhino_error>;

auto projected_point(const Guide& guide, const CRhinoViewport& viewport, const ON_Line& sight, std::optional<ON_3dPoint> snapped = std::nullopt) -> std::expected<ON_3dPoint, values::Rhino_error>;

}
