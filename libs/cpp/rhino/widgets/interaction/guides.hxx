#pragma once

#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstdint>
#include <expected>
#include <flat_map>
#include <functional>
#include <memory>
#include <optional>
#include <span>
#include <utility>
#include <variant>
#include <vector>

#include <ankerl/unordered_dense.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/requirements.hxx"
#include "rhino/enumerations.hxx"
#include "rhino/errors.hxx"
#include "rhino/geometry.h"
#include "rhino/geometry.hxx"
#include "rhino/guides.h"
#include "rhino/identities.hxx"
#include "rhino/widgets/drawing/styles.hxx"
#include "rhino/widgets/lists/display_lists.h"
#include "rhino/widgets/lists/display_lists.hxx"
#include "rhino/widgets/lists/rows.hxx"

#include "events.hxx"
#include "pointers.hxx"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Motion_start;

// --- [CONSTRAINTS]

struct Geometric {
    std::shared_ptr<const ON_Geometry> shape;
    double offset{};
    int wire_density{-1};
    int face{-1};

    auto plain() const -> bool { return !std::islessgreater(offset, 0.0) && face < 0 && wire_density < 0; }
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

// --- [GETTERS]

struct Pane {
    double value;
    bool distance;
    bool drawn;

    auto show() const -> void;
};

struct Movement {
    ON_Xform xform;
    std::optional<std::array<double, coordinates>> grip_scales{};
};

struct Drag_result {
    CRhinoGet::result result;
    CRhinoCommand::result command;
    std::optional<ON_Xform> transform{};
    std::optional<double> number{};
    std::optional<CRhinoView&> view{};
    std::optional<ON_Xform> last_transform{};
    unsigned int viewport{};
};

class Defined_drag;

class Subject {
public:
    Subject() = default;
    Subject(Subject&&) = delete("getter holds the subject by reference");
    auto operator=(Subject&&) -> Subject& = delete("getter holds the subject by reference");
    virtual ~Subject();

    virtual auto authority() const -> std::shared_ptr<Authority> { return {}; }

    virtual auto on_press(Defined_drag& getter, CRhinoViewport& viewport, const Pointer& pointer) -> void = 0;

    virtual auto on_move(CRhinoViewport& viewport, const Pointer& pointer) -> std::expected<std::optional<Movement>, values::Rhino_error> = 0;

    virtual auto on_draw(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& point, Clock::time_point now) -> void = 0;

    virtual auto pane() const -> std::optional<Pane> = 0;

    virtual auto prompt() const -> ON_wString = 0;
};

class Defined_drag final : public CRhinoGetXform {
public:
    static auto elevator_of(const CRhinoGetPoint& getter) -> std::optional<ON_Line>;

    static auto run(Subject& subject, std::uint32_t document, std::optional<const Guide&> pressed = std::nullopt) -> std::expected<Drag_result, values::Rhino_error>;

    auto configure(const Guide& guide) -> std::expected<void, values::Rhino_error>;

    auto CalculateTransform(CRhinoViewport& viewport, const ON_3dPoint& point, ON_Xform& xform) -> BOOL32 override;

    auto OnMouseDown(CRhinoViewport& viewport, UINT flags, const ON_3dPoint& point, const ON_2iPoint* window) -> void override;

    auto OnMouseMove(CRhinoViewport& viewport, UINT flags, const ON_3dPoint& point, const ON_2iPoint* window) -> void override;

    auto DynamicDraw(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& point) -> void override;

private:
    struct Sampled {
        Pointer pointer;
        unsigned int viewport;
        std::optional<std::expected<std::optional<Movement>, values::Rhino_error>> motion{};

        auto matches(const Sampled& next) const -> bool { return viewport == next.viewport && pointer.same_input(next.pointer); }
    };

    static thread_local const Defined_drag* active;

    explicit Defined_drag(Subject& subject);

    auto get() -> std::expected<Drag_result, values::Rhino_error>;

    auto sample(const CRhinoViewport& viewport, const ON_3dPoint& point, std::optional<const ON_2iPoint&> window, Clock::time_point now) const -> std::expected<Sampled, values::Rhino_error>;

    auto resolve(CRhinoViewport& viewport, Sampled& sample) -> const std::expected<std::optional<Movement>, values::Rhino_error>&;

    auto show_feedback(bool shown) -> void { const_cast<CRhinoXformObjectList&>(ObjectList()).EnableDisplayFeedback(shown); }

    Subject& subject_;
    Snap_exclusions exclusions_;
    std::optional<boost::scope::scope_exit<Unbind_getter>> binding_{};
    std::expected<Sampled, values::Rhino_error> sampled_{std::unexpect, values::Rhino_error::missing};
    std::optional<Movement> accepted_;
    unsigned int event_viewport_{};
    bool resolving_{};
};

class Resolver final {
public:
    Resolver(const Guide& guide, std::uint32_t document);
    Resolver(Resolver&&) = delete("the getter and preview list belong to one hold");
    auto operator=(Resolver&&) -> Resolver& = delete("the getter and preview list belong to one hold");
    ~Resolver();

    auto configured() const noexcept -> std::expected<void, values::Rhino_error> { return configured_; }

    auto at(const CRhinoMouseEventArgs& mouse, ON_2dVector offset, Clock::time_point now) -> std::expected<Pointer, values::Rhino_error>;

    auto preview(const ON_Xform& xform) -> void;

private:
    Snap_exclusions exclusions_;
    CRhinoXformObjectList previews_;
    Guide guide_;
    std::uint32_t document_;
    std::expected<void, values::Rhino_error> configured_;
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
                return data::outcomes::build_from([&stated](std::shared_ptr<const ON_Geometry> shape,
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
    return data::outcomes::build_from(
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
        data::outcomes::decode_optional(
            ON_UuidIsNil(std::bit_cast<ON_UUID>(stated.base_object.object.id)) ? std::nullopt : std::optional<const rhino_object_component&>{stated.base_object}, values::reference_of),
        data::outcomes::decode_optional(bounds, values::bounding_box_of),
        values::flag_set_of(stated.flags));
}

auto guide_of(const Reader& reader, std::span<const Motion_start> starts, const ON_Xform& motions, const ON_3dPoint& start, std::uint32_t document) -> std::expected<Guide, values::Rhino_error>;

auto snap_tracks_of(const Reader& reader, const ON_Xform& motions) -> std::vector<Snap_track>;

// --- [GETTERS]

auto aid(const Guide& guide [[clang::lifetime_capture_by(getter)]], CRhinoGetPoint& getter) -> std::expected<void, values::Rhino_error>;

auto apply(const Guide& guide [[clang::lifetime_capture_by(getter)]], CRhinoGetPoint& getter) -> std::expected<void, values::Rhino_error>;

template <typename Step>
    requires std::invocable<Step&>
auto first_answer(Step step) -> std::invoke_result_t<Step&>::value_type {
    auto answer = std::invoke(step);
    while (!answer) {
        answer = std::invoke(step);
    }
    return *std::move(answer);
}

}
