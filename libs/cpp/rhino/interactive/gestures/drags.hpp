#pragma once

#import <AppKit/NSEvent.h>
#include <ankerl/unordered_dense.h>
#include <boost/scope/unique_resource.hpp>
#include <dispatch/dispatch.h>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <flat_map>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/core/decoding.hpp"
#include "rhino/core/status.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/model.hpp"

namespace rasm::rhino::input {

// --- [CONSTANTS] -----------------------------------------------------------------------

inline constexpr std::uint32_t hold_inputs = 1U << std::to_underlying(rasm_rhino_input_kind_hold);

// --- [MODELS] --------------------------------------------------------------------------

// --- [CONSTRAINTS]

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

// --- [POINTERS]

struct Snap_mark {
    ON_3dPoint point;
    CRhinoAppSettings::osnap_mode mode;

    auto operator==(const Snap_mark&) const -> bool = default;
};

struct Pointer {
    ON_3dPoint point;
    ON_Line ray{};
    ON_2dPoint screen{};
    std::optional<Snap_mark> snap{};
    std::optional<double> typed{};
    std::optional<double> pressure{};
    scene::Clock::time_point at;
    std::uint32_t modifiers{};

    auto operator==(const Pointer&) const -> bool = default;
};

struct Magnet {
    std::shared_ptr<const scene::Rows> rows;
    std::optional<std::uint32_t> ruler;
    std::uint32_t component;
    double value;

    auto operator==(const Magnet& other) const -> bool { return rows == other.rows && ruler == other.ruler && component == other.component && scene::identical(value, other.value); }
};

struct Capture {
    ON_3dPoint at;
    ON_wString name;
    std::optional<Magnet> magnet{};
};

struct Pane {
    double value;
    bool distance;
    bool drawn;
};

struct Drag_result {
    CRhinoGet::result result;
    CRhinoCommand::result command;
    std::optional<ON_Xform> transform{};
    std::optional<double> number{};
    std::optional<CRhinoView&> view{};
};

// --- [MOTION]

struct Frame {
    ON_Plane plane;
    std::array<ON_3dVector, scene::coordinates> directions;
    std::array<std::size_t, scene::coordinates> slots;
    std::size_t count;

    auto axes() const [[clang::lifetimebound]] -> std::span<const std::size_t> { return std::span{slots}.first(count); }
};

struct Motion_start {
    Frame frame;
    ON_Xform inverse;
    std::shared_ptr<const ON_Curve> rail{};
    std::optional<double> length{};
};

struct Located_ruler {
    std::uint32_t primitive;
    std::reference_wrapper<const rasm_rhino_ruler> row;
};

struct Candidate {
    double value;
    std::optional<Located_ruler> ruler{};
};

struct Sample {
    ON_Line ray;
    std::optional<std::array<ON_3dVector, 2>> trackball;
    std::optional<ON_Xform> transform{};
    bool constrained{};
    bool snapped{};
};

// --- [EVENTS]

struct Event {
    ON_Xform xform{ON_Xform::IdentityTransformation};
    ON_3dPoint point{ON_3dPoint::Origin};
    std::span<const std::uint16_t> text{};
    std::optional<void*&> replacement{};
    rasm_rhino_object object{};
    std::uint32_t edit{};
    rasm_rhino_display_event_kind kind;
};

// --- [SERVICES] ------------------------------------------------------------------------

// --- [LOWERING]

struct Cancel_source {
    auto operator()(dispatch_source_t source) const noexcept -> void { dispatch_source_cancel(source); }
};

class Lowering {
public:
    Lowering(const std::shared_ptr<scene::List>& list, std::span<const std::uint32_t> components, std::optional<std::uint32_t> part);

    auto components() const noexcept -> const auto& { return edit_->components; }

    auto mark(scene::Clock::time_point at) -> void;

    auto stop() -> void;

private:
    struct Loop;
    std::shared_ptr<Loop> loop_;
    boost::scope::unique_resource<dispatch_source_t, Cancel_source> source_;
    std::shared_ptr<scene::Active_edit> edit_;
};

// --- [HOLDING]

struct Anchor_key {
    ON_Xform before;
    ON_3dPoint after;
    std::uint64_t held;
    std::uint64_t candidates;

    auto operator==(const Anchor_key&) const -> bool = default;
};

struct Anchors {
    Anchor_key key;
    std::vector<ON_2dPoint> points;
};

struct Caption_key {
    ON_wString text;
    std::shared_ptr<const scene::Rows> rows;
    const rasm_rhino_style* style;
    std::array<double, 2> measures;

    auto operator==(const Caption_key&) const -> bool = default;
};

struct Caption {
    Caption_key key;
    scene::Run run;
};

struct Drag {
    Settings settings;
    scene::Drag_base base;
    std::vector<double> initials;
    std::vector<double> workspace;
    std::vector<Motion_start> motions;
    std::vector<rasm_rhino_motion> outer;
    std::vector<rasm_rhino_range> frames;
    std::vector<std::uint32_t> order;
    std::vector<rasm_rhino_join> joins;
    std::vector<Candidate> candidates{};
    std::optional<Anchors> anchors{};
    std::optional<Capture> capture{};
    ON_Xform inverse;
    ON_3dPoint start;
    ON_3dPoint sampled;
    ON_3dPoint geared;
    std::uint32_t part;
    std::uint32_t primary;
    bool clamped{};
};

struct Holding {
    std::shared_ptr<scene::List> list;
    Lowering lowering;
    std::flat_map<std::uint32_t, double> increments;
    std::optional<Drag> drag{};
    std::uint32_t document;

    auto part() const -> std::optional<std::uint32_t> {
        return drag.transform([](const Drag& held) { return held.part; });
    }
};

struct Cancel_hold {
    auto operator()(Holding* held) const noexcept -> void;
};

struct Hold final : std::unique_ptr<Holding, Cancel_hold> {
    using unique_ptr::unique_ptr;
};

// --- [GESTURES]

struct Remove_monitor {
    auto operator()(id monitor) const noexcept -> void { [NSEvent removeMonitor:monitor]; }
};

struct Gesture;

class Gestures {
public:
    Gestures(std::weak_ptr<scene::List> list,
        std::uint32_t document,
        std::function<bool(std::uint32_t part, CRhinoDoc& document, scene::Clock::time_point now)> entered,
        std::function<void(Hold held, scene::Clock::time_point now)> ended);
    Gestures(Gestures&&) = delete("one event monitor serves one owner");
    auto operator=(Gestures&&) -> Gestures& = delete("one event monitor serves one owner");
    ~Gestures();

private:
    std::shared_ptr<Gesture> gesture_;
    boost::scope::unique_resource<id, Remove_monitor> monitor_;
};

// --- [GETTERS]

class Defined_drag;

class Subject {
public:
    Subject() = default;
    Subject(Subject&&) = delete("getter holds the subject by reference");
    auto operator=(Subject&&) -> Subject& = delete("getter holds the subject by reference");
    virtual ~Subject();

    virtual auto on_press(Defined_drag& getter, CRhinoViewport& viewport, const Pointer& pointer) -> void = 0;

    virtual auto on_move(CRhinoViewport& viewport, const Pointer& pointer) -> std::expected<std::optional<ON_Xform>, Refusal> = 0;

    virtual auto on_draw(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& point, scene::Clock::time_point now) -> void = 0;

    virtual auto pane() const -> std::optional<Pane> = 0;

    virtual auto prompt() const -> ON_wString = 0;
};

class Defined_drag final : public CRhinoGetXform {
public:
    static auto run(Subject& subject, std::uint32_t document, std::optional<const Settings&> pressed = std::nullopt) -> std::expected<Drag_result, Refusal>;

    auto configure(const Settings& settings) -> std::expected<void, Refusal>;

    auto CalculateTransform(CRhinoViewport& viewport, const ON_3dPoint& point, ON_Xform& xform) -> BOOL32 override;

    auto OnMouseDown(CRhinoViewport& viewport, UINT flags, const ON_3dPoint& point, const ON_2iPoint* window) -> void override;

    auto OnMouseMove(CRhinoViewport& viewport, UINT flags, const ON_3dPoint& point, const ON_2iPoint* window) -> void override;

    auto DynamicDraw(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& point) -> void override;

private:
    struct Sampled {
        Pointer pointer;
        unsigned int viewport;
        std::optional<std::expected<std::optional<ON_Xform>, Refusal>> motion{};
    };

    explicit Defined_drag(Subject& subject);

    auto get(decltype(scene::Clock::now)& clock) -> std::expected<Drag_result, Refusal>;

    auto sample(const CRhinoViewport& viewport, const ON_3dPoint& point, std::optional<const ON_2iPoint&> window, scene::Clock::time_point now) const -> std::expected<Sampled, Refusal>;

    auto show_feedback(bool shown) -> void { const_cast<CRhinoXformObjectList&>(ObjectList()).EnableDisplayFeedback(shown); }

    Subject& subject_;
    Snap_exclusions exclusions_;
    std::expected<Sampled, Refusal> sampled_{std::unexpect, Refusal::missing};
};

class Resolver final {
public:
    Resolver(const Settings& settings, std::uint32_t document);
    Resolver(Resolver&&) = delete("the getter and preview list belong to one hold");
    auto operator=(Resolver&&) -> Resolver& = delete("the getter and preview list belong to one hold");
    ~Resolver();

    auto configured() const noexcept -> std::expected<void, Refusal> { return configured_; }

    auto at(const CRhinoMouseEventArgs& mouse, scene::Clock::time_point now) -> std::expected<Pointer, Refusal>;

    auto preview(const ON_Xform& xform) -> void;

private:
    CRhinoGetPoint getter_;
    CRhinoXformObjectList previews_;
    Snap_exclusions exclusions_;
    std::expected<void, Refusal> configured_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto measured(std::optional<Caption>& held [[clang::lifetimebound]], const Caption_key& caption) -> const scene::Run&;

template <std::invocable<scene::Interaction&> Change>
auto interact(scene::List& list, scene::Clock::time_point now, Change change) -> void {
    const auto changed = [&] -> std::optional<scene::Interaction> {
        scene::Interaction next = list.interaction;
        std::invoke(change, next);
        return next == list.interaction ? std::nullopt : std::optional{next};
    };
    std::ranges::for_each(changed(), [&](const scene::Interaction& next) {
        scene::enter(list, next, now);
        scene::redraw(list);
    });
}

// --- [CONSTRAINTS]

auto frame_of(const scene::Reader& reader, const rasm_rhino_motion& motion) -> Frame;

auto rail_of(const scene::Reader& reader, const rasm_rhino_rail& rail) -> std::shared_ptr<const ON_Curve>;

auto settings_of(const scene::Reader& reader, std::span<const Motion_start> starts, const ON_Xform& motions, const ON_3dPoint& start, std::uint32_t document) -> std::expected<Settings, Refusal>;

// --- [SOLVING]

inline auto signed_turn(const ON_3dVector& from, const ON_3dVector& to, const ON_3dVector& axis) noexcept -> double {
    const ON_3dVector start = from.UnitVector();
    const ON_3dVector end = to.UnitVector();
    return std::atan2(ON_CrossProduct(start, end) * axis, start * end);
}

inline auto stepped(double value, double increment) noexcept -> double {
    const double snapped = increment > 0.0 ? std::round(value / increment) * increment : value;
    return std::isfinite(snapped) ? snapped : value;
}

auto placement_of(const scene::Reader& reader, std::span<const rasm_rhino_motion> motions, std::span<const double> values) -> ON_Xform;

auto outer_of(const scene::Reader& reader) -> std::vector<rasm_rhino_motion>;

inline auto rulers_of(const scene::Rows& rows [[clang::lifetimebound]], std::optional<std::uint32_t> part, std::uint32_t component) {
    return scene::drag_slice(rows, part, rows.motions, &rasm_rhino_drag::motions) | std::views::filter([component](const rasm_rhino_motion& motion) {
        return motion.kind == rasm_rhino_motion_kind_along && scene::contains(motion.components, component);
    }) | std::views::transform([&rows](const rasm_rhino_motion& motion) {
        return rows.rulers | std::views::transform([&rows](std::uint32_t primitive) {
            const auto ruler = scene::as<rasm_rhino_ruler>(rows.primitives[primitive]);
            return Located_ruler{.primitive = primitive, .row = std::cref(*ruler)};
        }) | std::views::filter([rail = motion.rail](const Located_ruler& ruler) { return ruler.row.get().rail == rail; });
    }) | std::views::join;
}

inline auto gauge_of(const scene::Reader& reader) -> const ON_Xform& { return reader.row().frame_kind == rasm_rhino_frame_kind_screen ? ON_Xform::IdentityTransformation : reader.evaluation().screen; }

auto increment_of(const scene::Reader& reader, std::uint32_t component) -> double;

auto invert(const scene::Reader& reader, const Drag& drag, const Sample& sample, std::span<const double> currents, std::span<double> requested, const std::flat_map<std::uint32_t, double>& increments)
    -> void;

// --- [VALUES]

auto press(const std::shared_ptr<scene::List>& list, std::uint32_t part, const CRhinoViewport& viewport, const Pointer& pointer, std::uint32_t document) -> std::expected<Hold, Refusal>;

auto press(const std::shared_ptr<scene::List>& list, std::uint32_t part, const ON_3dPoint& origin, std::uint32_t document, scene::Clock::time_point now) -> std::expected<Hold, Refusal>;

auto press(const std::shared_ptr<scene::List>& list, std::span<const std::uint32_t> components, std::uint32_t document) -> std::expected<Hold, Refusal>;

auto move(Holding& held, const CRhinoViewport& viewport, const Pointer& pointer) -> std::expected<void, Refusal>;

auto apply_move(Holding& held, const CRhinoViewport& viewport, const Pointer& pointer) -> std::expected<ON_Xform, Refusal>;

auto apply_move(Holding& held, const ON_Xform& from_start, scene::Clock::time_point now) -> std::expected<void, Refusal>;

auto apply_move(Holding& held, std::uint32_t component, double value, scene::Clock::time_point now) -> std::expected<void, Refusal>;

auto step_value(const scene::List& list, std::uint32_t component, double value, double steps) -> double;

auto increments_across(const scene::List& list, std::uint32_t component) -> double;

auto rest_of(const scene::List_snapshot& list, std::uint32_t component) -> std::optional<double>;

auto gear_of(std::uint32_t modifiers) -> double;

// --- [POINTERS]

auto monitor_of(NSEventMask mask, std::function<bool(NSEvent* event, scene::Clock::time_point now)> consumes) -> boost::scope::unique_resource<id, Remove_monitor>;

auto modifiers() -> std::uint32_t;

auto pointer_of(const CRhinoMouseEventArgs& mouse, const ON_3dPoint& point, scene::Clock::time_point now) -> Pointer;

auto pointer_at(const CRhinoViewport& viewport, const ON_3dPoint& point, std::optional<const CRhinoGetPoint&> getter, scene::Clock::time_point now) -> std::expected<Pointer, Refusal>;

auto context_at(const CRhinoViewport& viewport, ON_2dPoint screen) -> std::optional<CRhinoPickContext>;

// --- [GETTERS]

auto apply(const Settings& settings, CRhinoGetPoint& getter) -> std::expected<void, Refusal>;

// --- [EVENTS]

auto raise(const scene::List& list, const Event& event) -> std::expected<void, Refusal>;

auto notify(const scene::List& list, const Event& event) -> void;

auto result_of(const std::expected<void, Refusal>& outcome) noexcept -> CRhinoCommand::result;

auto drop(Hold held, scene::Clock::time_point now, std::optional<void*&> replacement = std::nullopt) -> std::expected<void, Refusal>;

auto dismiss(Hold held, scene::Clock::time_point now) -> void;

// --- [ROUTES]

template <std::invocable Step>
auto settle(Step& step) -> std::invoke_result_t<Step&>::value_type {
    auto settled = std::views::iota(std::uint64_t{0}) | std::views::transform([&step](std::uint64_t) { return std::invoke(step); }) | std::views::join;
    return *settled.begin();
}

auto gizmo(scene::State& state, std::shared_ptr<scene::List> list, const CRhinoDoc& document, scene::Clock::time_point now) -> std::expected<void, Refusal>;

auto drag(scene::State& state, const std::shared_ptr<scene::List>& list, std::uint32_t part, const CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, scene::Clock::time_point now)
    -> CRhinoCommand::result;

}
