#pragma once

#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <flat_map>
#include <flat_set>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/interactive/gestures/constraints.hpp"
#include "rhino/interactive/gestures/transforms.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/identities.h"

namespace rhino::interactive::gestures {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr std::uint32_t hold_inputs = 1U << std::to_underlying(rhino_input_kind_hold);

// --- [TYPES] ---------------------------------------------------------------------------

// --- [MOTION]

struct Frame {
    ON_Plane plane;
    std::array<ON_3dVector, scene::coordinates> directions;
    std::array<std::size_t, scene::coordinates> slots;
    std::size_t count;

    auto axes() const [[clang::lifetimebound]] -> std::span<const std::size_t> { return std::span{slots}.first(count); }
};

struct Rail_position {
    double parameter;
    double fraction;
};

struct Motion_start {
    Frame frame;
    ON_Xform inverse;
    ON_3dPoint station;
    std::optional<scene::Track> track{};
    std::optional<double> length{};
    std::optional<Rail_position> rail_position{};

    static auto at(const scene::Reader& reader, const rhino_motion& motion, std::span<const double> initials) -> Motion_start;
};

struct Sample {
    ON_Line ray;
    std::optional<std::array<ON_3dVector, 2>> trackball;
    std::optional<ON_Xform> transform{};
    bool constrained{};
    bool snapped{};
    bool reacquire{};
};

// --- [SNAPPING]

struct Located_ruler {
    std::uint32_t primitive;
    std::reference_wrapper<const rhino_ruler> row;
};

struct Candidate {
    double value;
    std::optional<std::uint32_t> landmark{};
    std::optional<std::uint32_t> ruler{};
    ON_2dPoint point{};
};

struct Magnet {
    std::shared_ptr<const scene::Rows> rows;
    std::optional<std::uint32_t> landmark;
    std::optional<std::uint32_t> ruler;
    std::uint32_t component;
    double value;

    auto operator==(const Magnet& other) const -> bool {
        return rows == other.rows && landmark == other.landmark && ruler == other.ruler && component == other.component && scene::identical(value, other.value);
    }
};

struct Capture {
    ON_3dPoint at;
    ON_wString name;
    std::optional<Magnet> magnet{};
};

struct Anchor_key {
    std::shared_ptr<const scene::Rows> rows;
    ON_Xform before;
    ON_3dPoint after;
    ON_Interval limit;
    std::uint32_t component;
    std::uint64_t held;
    std::uint64_t marks;

    auto operator==(const Anchor_key&) const -> bool = default;
};

struct Anchors {
    Anchor_key key;
    std::vector<Candidate> points;
};

struct Planar_grid {
    ON_Plane plane;
    double spacing;
};

struct Snap_grid : std::variant<ON_Line, Planar_grid> {
    using variant::variant;

    auto snapped(const ON_3dPoint& point) const -> ON_3dPoint;
};

// --- [HOLDS]

struct Drag {
    Settings settings;
    scene::Drag_base base;
    std::vector<double> initials;
    std::vector<double> workspace;
    std::vector<Motion_start> motions;
    std::vector<std::optional<Rail_position>> rail_candidates{};
    std::vector<rhino_motion> outer;
    std::vector<rhino_range> frames;
    std::vector<std::uint32_t> order;
    std::vector<std::uint32_t> joined{};
    std::vector<std::uint32_t> candidates{};
    std::optional<Anchors> anchors{};
    std::optional<Capture> capture{};
    ON_Xform inverse;
    ON_3dPoint start;
    ON_3dPoint sampled;
    ON_3dPoint geared;
    ON_2dPoint screen{};
    std::optional<ON_2dVector> pull{};
    std::optional<Snap_grid> grid{};
    std::uint32_t part;
    std::uint32_t primary;
    bool clamped{};
};

struct Part_origin {
    std::shared_ptr<const scene::Rows> rows;
    std::uint32_t part;
};

struct Authority final {
    scene::Clock::time_point at;
    std::optional<CRhinoGet&> getter{};
    std::uint64_t getter_generation{};
    std::uint64_t sample_version{};
    std::weak_ptr<scene::List> list;
    std::vector<std::uint32_t> claimed{};
    std::flat_set<std::uint32_t> superseded_columns{};
    rhino_display_contact contact;
    std::uint32_t document;
    bool revoked{};
    bool finished{};
    bool announced{};
    bool superseded_press{};

    auto active() const -> bool;
    auto retarget(std::uint32_t part) -> void;
    auto announce() -> void;
    auto claim(std::span<const std::uint32_t> columns) -> void;
    auto finish() noexcept -> bool;
    auto revoke() -> void;
};

struct Edit_sample {
    std::vector<std::uint32_t> components;
    std::vector<double> requested;
    std::vector<double> values;
    std::optional<rhino_display_contact> contact;
};

struct Pointer_observation {
    scene::Clock::time_point at;
    rhino_display_pointer pointer;
};

struct Holding {
    std::shared_ptr<scene::List> list;
    Lowering lowering;
    std::flat_map<std::uint32_t, double> increments;
    std::optional<Drag> drag{};
    std::uint32_t document;
    ON_UUID viewport{};
    std::optional<Part_origin> origin{};
    std::shared_ptr<Authority> authority{};
    std::optional<Edit_sample> accepted{};
    std::optional<Pointer_observation> observation{};

    auto part() const -> std::optional<std::uint32_t> {
        return drag ? list->part_from(*drag->base.snapshot.rows, drag->part) : origin.and_then([this](const Part_origin& held) { return list->part_from(*held.rows, held.part); });
    }
};

struct Cancel_hold {
    auto operator()(Holding* _Nonnull held) const noexcept -> void;
};

struct Hold final : std::unique_ptr<Holding, Cancel_hold> {
    using unique_ptr::unique_ptr;
};

// --- [FEEDBACK]

struct Caption_key {
    ON_wString text;
    std::shared_ptr<const scene::Rows> rows;
    const rhino_style* _Nonnull style;
    std::array<double, 2> measures;

    auto operator==(const Caption_key&) const -> bool = default;
};

struct Caption {
    Caption_key key;
    scene::Run run;
};

struct Event {
    ON_Xform xform{ON_Xform::IdentityTransformation};
    ON_3dPoint point{ON_3dPoint::Origin};
    std::span<const std::uint16_t> text{};
    std::optional<void*&> replacement{};
    rhino_object object{};
    rhino_component_index component{std::bit_cast<rhino_component_index>(ON_COMPONENT_INDEX::UnsetComponentIndex)};
    std::uint32_t edit{};
    rhino_display_event_kind kind;
    ON_UUID viewport{};
    std::optional<const rhino_grip_replacement&> grip_replacement{};
    std::optional<std::uint32_t> part{};

    std::optional<rhino_display_contact> contact{};
    std::optional<std::uint64_t> definition{};

    static auto in(rhino_display_event_kind kind, std::optional<const CRhinoViewport&> view, ON_3dPoint point = ON_3dPoint::Origin, std::uint32_t edit = {}, std::optional<std::uint32_t> part = {})
        -> Event {
        return {
            .point = point,
            .object = {.document = view.transform(&CRhinoViewport::DocumentRuntimeSerialNumber).value_or(CRhinoDoc::NullRuntimeSerialNumber), .id = {}},
            .edit = edit,
            .kind = kind,
            .viewport = view.transform(&CRhinoViewport::ViewportId).value_or(ON_nil_uuid),
            .part = part
        };
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto result_of(const std::expected<void, values::Rhino_error>& outcome) noexcept -> CRhinoCommand::result;

constexpr auto refusal_of(CRhinoCommand::result ended) noexcept -> values::Rhino_error { return ended == CRhinoCommand::failure ? values::Rhino_error::failed : values::Rhino_error::declined; }

// --- [MOTION]

inline auto signed_turn(const ON_3dVector& from, const ON_3dVector& to, const ON_3dVector& axis) noexcept -> double {
    const ON_3dVector start = from.UnitVector();
    const ON_3dVector end = to.UnitVector();
    return std::atan2(ON_CrossProduct(start, end) * axis, start * end);
}

inline auto stepped(double value, double increment) noexcept -> double {
    const double snapped = increment > 0.0 ? std::round(value / increment) * increment : value;
    return std::isfinite(snapped) ? snapped : value;
}

inline auto stepped_turn(const ON_Plane& base, const ON_3dVector& axis, const ON_3dVector& from, const ON_3dVector& to, double step) -> std::optional<ON_Plane> {
    ON_Plane plane = base;
    return plane.Rotate(stepped(signed_turn(from, to, axis), step), axis, base.origin) ? std::optional{plane} : std::nullopt;
}

auto placement_of(std::span<const rhino_motion> motions, std::invocable<const rhino_motion&> auto transform) -> ON_Xform {
    return std::ranges::fold_left(motions | std::views::transform(transform), ON_Xform::IdentityTransformation, std::multiplies{});
}

auto placement_of(const scene::Reader& reader, std::span<const rhino_motion> motions, std::span<const double> values) -> ON_Xform;

auto outer_of(const scene::Reader& reader) -> std::vector<rhino_motion>;

inline auto carriers_of(const scene::Rows& rows [[clang::lifetimebound]], std::uint32_t part) -> std::span<const rhino_motion> {
    const std::span<const rhino_motion> own = scene::slice(rows.motions, rows.parts[part].motions);
    const std::span<const rhino_motion> dragged = scene::drag_motions(rows, part);
    const auto carries = [dragged](const rhino_motion& motion) { return std::ranges::contains(dragged, motion.components.first, [](const rhino_motion& held) { return held.components.first; }); };
    return dragged.empty() || std::ranges::any_of(own, carries) ? own : dragged;
}

auto motion_input_of(const scene::Reader& reader, const rhino_motion& motion, std::size_t index, double placed) -> std::optional<double>;

auto invert(const scene::Reader& reader,
    const Drag& drag,
    const Sample& sample,
    std::span<const double> currents,
    std::span<double> requested,
    const std::flat_map<std::uint32_t, double>& increments,
    std::span<std::optional<Rail_position>> rail_candidates) -> std::expected<void, values::Rhino_error>;

// --- [SNAPPING]

inline auto rulers_of(const scene::Rows& rows [[clang::lifetimebound]], std::optional<std::uint32_t> part, std::uint32_t component) {
    const auto motions = scene::drag_motions(rows, part);
    return rows.rulers | std::views::transform([&rows](std::uint32_t primitive) {
        const auto ruler = scene::as<rhino_ruler>(rows.primitives[primitive]);
        return Located_ruler{.primitive = primitive, .row = std::cref(*ruler)};
    }) | std::views::filter([motions, component](const Located_ruler& located) {
        const rhino_ruler& ruler = located.row;
        return scene::contains(ruler.component, component) || std::ranges::any_of(motions, [&](const rhino_motion& motion) {
            return motion.kind == rhino_motion_kind_along && scene::contains(motion.components, component) && ruler.rail == motion.rail;
        });
    });
}

auto tick_of(const scene::Reader& reader, std::uint32_t component, bool major = false) -> std::optional<double>;

auto tick_value_of(const scene::Reader& reader, std::uint32_t component, double value, bool major) -> std::optional<double>;

auto increment_of(const scene::Reader& reader, std::uint32_t component) -> double;

inline auto increment_of(const std::flat_map<std::uint32_t, double>& increments, std::uint32_t component) -> double {
    const auto found = increments.find(component);
    return found == increments.end() ? 0.0 : found->second;
}

auto steps_of(const rhino_component& component, double increment, double value) -> std::optional<double>;

auto round_to(const rhino_component& component, double increment, double value, double steps) -> double;

constexpr auto discrete(const rhino_format& format) noexcept -> bool { return format.kind == rhino_format_kind_item || (format.kind == rhino_format_kind_number && format.digits == 0); }

auto crosses_step(const scene::Rows& rows, std::uint32_t component, double from, double to) -> bool;

auto step_value(const scene::List& list, std::uint32_t component, double value, double steps) -> double;

auto increments_across(const scene::List& list, std::uint32_t component) -> double;

auto rest_of(const scene::List_snapshot& list, std::uint32_t component) -> std::optional<double>;

auto gear_of(std::uint32_t modifiers) -> double;

auto name_of(const scene::Reader& reader, const Magnet& magnet, std::optional<const CRhinoDoc&> document) -> ON_wString;

auto attract(const scene::Reader& reader, const scene::Reader& base, Drag& drag, std::uint32_t component, std::span<double> trial, const ON_Interval& limit) -> std::optional<Magnet>;

// --- [HOLDS]

auto press(const std::shared_ptr<scene::List>& list,
    std::uint32_t part,
    const Pointer& pointer,
    std::uint32_t document,
    std::optional<const CRhinoViewport&> viewport = std::nullopt,
    const std::shared_ptr<Authority>& authority = {}) -> std::expected<Hold, values::Rhino_error>;

auto press(const std::shared_ptr<scene::List>& list,
    std::span<const std::uint32_t> components,
    std::uint32_t document,
    scene::Clock::time_point now,
    std::optional<std::uint32_t> part = std::nullopt,
    const std::shared_ptr<Authority>& authority = {}) -> std::expected<Hold, values::Rhino_error>;

auto move(Holding& held, const CRhinoViewport& viewport, const Pointer& pointer) -> std::expected<void, values::Rhino_error>;

auto apply_move(Holding& held, const CRhinoViewport& viewport, const Pointer& pointer) -> std::expected<ON_Xform, values::Rhino_error>;

auto apply_move(Holding& held, const ON_Xform& from_start, scene::Clock::time_point now) -> std::expected<void, values::Rhino_error>;

auto apply_move(Holding& held, std::uint32_t component, double value, scene::Clock::time_point now) -> std::expected<void, values::Rhino_error>;

auto apply_move(Holding& held, rhino_range columns, std::span<const double> requested, scene::Clock::time_point now) -> std::expected<void, values::Rhino_error>;

auto acquire(const std::shared_ptr<scene::List>& list, std::optional<std::uint32_t> part, std::uint32_t document, scene::Clock::time_point now, rhino_display_pointer origin = {})
    -> std::shared_ptr<Authority>;

auto authority_for(const std::shared_ptr<scene::List>& list, std::uint64_t hold) -> std::optional<std::shared_ptr<Authority>>;

auto bind_getter(const std::shared_ptr<Authority>& authority, CRhinoGet& getter) -> boost::scope::scope_exit<Unbind_getter>;

auto record(Holding& held, const CRhinoViewport& viewport, const Pointer& pointer) -> void;

auto contact_of(const Holding& held) -> std::optional<rhino_display_contact>;

auto resolve(Holding& held, std::span<const std::uint32_t> components, std::span<const double> requested, std::span<double> resolved) -> std::expected<void, values::Rhino_error>;

auto drop(Hold held, scene::Clock::time_point now, std::optional<void*&> replacement = std::nullopt) -> std::expected<void, values::Rhino_error>;

auto dismiss(Hold held, scene::Clock::time_point now) -> void;

// --- [FEEDBACK]

auto measured(std::optional<Caption>& held [[clang::lifetimebound]], const Caption_key& caption) -> const scene::Run&;

auto notify(const scene::List& list, const Event& event) -> void;

template <std::invocable<scene::Interaction&> Change>
auto interact(scene::List& list, scene::Clock::time_point now, Change change) -> void {
    const auto changed = [&] -> std::optional<scene::Interaction> {
        scene::Interaction next = list.interaction;
        std::invoke(change, next);
        return next == list.interaction ? std::nullopt : std::optional{next};
    };
    std::ranges::for_each(changed(), [&](const scene::Interaction& next) {
        const auto prior = list.interaction;
        const auto entered = [&](rhino_display_event_kind kind, auto part, auto viewport) -> std::optional<Event> {
            const auto& current = list.interaction;
            const bool moved = prior.*part != next.*part || prior.*viewport != next.*viewport;
            const bool retained = current.*part == next.*part && current.*viewport == next.*viewport;
            const bool observed = moved && retained && magic_enum::enum_flags_test(list.rows->presence, rhino_presence_flags_observe);
            const auto serial = next.*part ? next.*viewport : prior.*viewport;
            return observed ? std::optional{Event::in(kind, values::borrowed<const CRhinoViewport>(CRhinoViewport::FromRuntimeSerialNumber(serial)))} : std::nullopt;
        };
        const auto announce = [&list](const Event& event) { notify(list, event); };
        scene::enter(list, next, now);
        std::ranges::for_each(entered(rhino_display_event_kind_hovered, &scene::Interaction::hovered, &scene::Interaction::hover_viewport), announce);
        std::ranges::for_each(entered(rhino_display_event_kind_focused, &scene::Interaction::focused, &scene::Interaction::focus_viewport), announce);
        scene::redraw(list);
    });
}

auto pointer_contact(std::optional<const CRhinoViewport&> viewport,
    std::optional<const Pointer&> pointer = {},
    std::optional<ON_2dPoint> device = {},
    std::optional<double> dpi = {},
    std::optional<ON_2dPoint> source = {}) -> rhino_display_pointer;

auto raise(const scene::List& list, const Event& event, std::optional<const Edit_sample&> sample = {}) -> std::expected<void, values::Rhino_error>;

auto scrub(const scene::List& list, std::uint32_t part, double initial, const ON_2dVector& delta, const ON_2dVector& axis, const CRhinoViewport& viewport, const rhino_display_contact& contact)
    -> std::expected<double, values::Rhino_error>;

}
