#pragma once

#include <ankerl/unordered_dense.h>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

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

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.hpp"

namespace rhino::interactive::gestures {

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

struct Settings {
    Constraint constraint{};
    std::optional<ON_3dPoint> base{};
    std::optional<CRhinoObjRef> base_object{};
    std::optional<double> distance{};
    std::optional<CRhinoObjRef> excluded{};
    std::optional<ON_BoundingBox> draw_bounds{};
    std::vector<ON_3dPoint> snap_points{};
    std::vector<ON_3dPoint> construction_points{};
    std::vector<CRhinoObjRef> previews{};
    rhino_drag_flags flags{};
    int elevator{};
    unsigned int viewport{};
    std::optional<ON_3dPoint> anchor{};

    auto sets(rhino_drag_flags bit) const -> bool { return magic_enum::enum_flags_test(flags, bit); }

    auto fixed_distance() const -> std::optional<double> { return base && distance > 0.0 ? distance : std::nullopt; }
};

class Snap_exclusions {
public:
    Snap_exclusions() = default;
    explicit Snap_exclusions(const Settings& settings);

    auto allows(const CRhinoSnapEvent& snap) const -> bool;

private:
    std::flat_map<unsigned int, ankerl::unordered_dense::set<ON_UUID, ON_UuidHasher>> objects_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DECODING]

auto constraint_of(const rhino_constraint& stated, std::invocable auto geometry) -> std::expected<Constraint, values::Rhino_error> {
    return values::visit_enumerator(stated.kind,
        values::Overloaded{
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

auto bounds_of(std::optional<const rhino_bounding_box&> stated) -> std::expected<std::optional<ON_BoundingBox>, values::Rhino_error>;

auto settings_of(const scene::Reader& reader, std::span<const Motion_start> starts, const ON_Xform& motions, const ON_3dPoint& start, std::uint32_t document)
    -> std::expected<Settings, values::Rhino_error>;

// --- [GETTERS]

auto aid(const Settings& settings [[clang::lifetime_capture_by(getter)]], CRhinoGetPoint& getter) -> std::expected<void, values::Rhino_error>;

auto apply(const Settings& settings [[clang::lifetime_capture_by(getter)]], CRhinoGetPoint& getter) -> std::expected<void, values::Rhino_error>;

auto add_previews(const Settings& settings, CRhinoXformObjectList& previews) -> void;

// --- [DIRECT_INPUT]

auto direct_constraint(const Settings& settings) -> std::expected<void, values::Rhino_error>;

auto projected_point(const Settings& settings, const CRhinoViewport& viewport, const ON_Line& sight, std::optional<ON_3dPoint> snapped = std::nullopt)
    -> std::expected<ON_3dPoint, values::Rhino_error>;

}
