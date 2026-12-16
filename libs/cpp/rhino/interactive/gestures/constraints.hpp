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
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"

namespace rhino::interactive::gestures {

// --- [GETTERS]

class Elevated {
public:
    Elevated() = default;
    Elevated(Elevated&&) = delete("an elevated getter is a Rhino getter held by address");
    auto operator=(Elevated&&) -> Elevated& = delete("an elevated getter is a Rhino getter held by address");
    virtual ~Elevated();

    virtual auto elevator() const -> std::optional<ON_Line> = 0;
};

// --- [MODELS] --------------------------------------------------------------------------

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
    rasm_rhino_drag_flags flags{};
    int elevator{};

    auto sets(rasm_rhino_drag_flags bit) const -> bool { return magic_enum::enum_flags_test(flags, bit); }
};

class Snap_exclusions {
public:
    Snap_exclusions() = default;
    explicit Snap_exclusions(const Settings& settings);

    auto allows(const CRhinoGetPoint& getter) const -> bool;

private:
    std::flat_map<unsigned int, ankerl::unordered_dense::set<ON_UUID, ON_UuidHasher>> objects_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DECODING]

auto constraint_of(const rasm_rhino_constraint& stated, std::invocable auto geometry) -> std::expected<Constraint, values::Rhino_error> {
    static constexpr auto shaped = [](auto shape) static { return Constraint{std::move(shape)}; };
    return values::visit_enumerator(stated.kind,
        values::Overloaded{
            [](magic_enum::enum_constant<rasm_rhino_constraint_kind_none>) { return Constraint{}; },
            [&stated](magic_enum::enum_constant<rasm_rhino_constraint_kind_line>) { return values::line_of(stated.data.line).transform(shaped); },
            [&stated](magic_enum::enum_constant<rasm_rhino_constraint_kind_arc>) { return values::arc_of(stated.data.arc).transform(shaped); },
            [&stated](magic_enum::enum_constant<rasm_rhino_constraint_kind_circle>) { return values::circle_of(stated.data.circle).transform(shaped); },
            [&stated](magic_enum::enum_constant<rasm_rhino_constraint_kind_plane>) { return values::plane_of(stated.data.plane).transform(shaped); },
            [&stated](magic_enum::enum_constant<rasm_rhino_constraint_kind_sphere>) { return values::sphere_of(stated.data.sphere).transform(shaped); },
            [&stated](magic_enum::enum_constant<rasm_rhino_constraint_kind_cylinder>) { return values::cylinder_of(stated.data.cylinder).transform(shaped); },
            [&](magic_enum::enum_constant<rasm_rhino_constraint_kind_geometry>) {
                return values::build_from([&stated](std::shared_ptr<const ON_Geometry> shape,
                                              double offset) { return Constraint{Geometric{.shape = std::move(shape), .offset = offset, .wire_density = stated.wire_density, .face = stated.face}}; },
                    geometry(),
                    values::valid(stated.offset));
            },
            [](magic_enum::enum_constant<rasm_rhino_constraint_kind_construction_plane>) { return Constraint{Construction_plane{}}; },
            [](magic_enum::enum_constant<rasm_rhino_constraint_kind_target_plane>) { return Constraint{Target_plane{}}; },
            [&stated](magic_enum::enum_constant<rasm_rhino_constraint_kind_virtual_plane>) {
                return values::plane_of(stated.data.plane).transform([](const ON_Plane& plane) { return Constraint{Virtual_plane{.plane = plane}}; });
            }
        });
}

auto bounds_of(std::optional<const rasm_rhino_bounding_box&> stated) -> std::expected<std::optional<ON_BoundingBox>, values::Rhino_error>;

// --- [SHAPES]

auto rail_of(const scene::Reader& reader, const rasm_rhino_rail& rail) -> std::shared_ptr<const ON_Curve>;

auto settings_of(const scene::Reader& reader, std::span<const Motion_start> starts, const ON_Xform& motions, const ON_3dPoint& start, std::uint32_t document)
    -> std::expected<Settings, values::Rhino_error>;

// --- [GETTERS]

auto aid(const Settings& settings, CRhinoGetPoint& getter) -> std::expected<void, values::Rhino_error>;

auto apply(const Settings& settings, CRhinoGetPoint& getter) -> std::expected<void, values::Rhino_error>;

}
