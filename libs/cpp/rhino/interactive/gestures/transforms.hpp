#pragma once

#import <AppKit/NSEvent.h>
#include <boost/scope/scope_exit.hpp>
#include <boost/scope/unique_resource.hpp>
#include <dispatch/dispatch.h>

#include <array>
#include <concepts>
#include <cstdint>
#include <expected>
#include <flat_set>
#include <functional>
#include <memory>
#include <optional>
#include <span>
#include <type_traits>
#include <utility>

#include "rhino/interactive/gestures/constraints.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/errors.hpp"

namespace rhino::interactive::gestures {

// --- [MODELS] --------------------------------------------------------------------------

enum class Snap_source : std::uint8_t { geometry, added_point, construction_point, inference };

struct Snap_mark {
    ON_3dPoint point;
    CRhinoAppSettings::osnap_mode mode;
    Snap_source source{Snap_source::geometry};

    static auto observed(const CRhinoSnapEvent& event) -> bool {
        return event.m_snap_mode != CRhinoAppSettings::os_none || event.m_bInferred || event.m_bConstructionPointSnap || event.m_snap_point_index >= 0;
    }

    auto operator==(const Snap_mark&) const -> bool = default;
};

struct Pointer {
    ON_3dPoint point;
    ON_Line ray{};
    ON_2dPoint screen{};
    std::optional<Snap_mark> snap{};
    std::optional<double> typed{};
    std::optional<double> pressure{};
    std::optional<ON_2dPoint> device{};
    std::optional<double> dpi{};
    scene::Clock::time_point at;
    std::uint32_t modifiers{};

    auto same_input(const Pointer& other) const -> bool {
        return point == other.point && screen == other.screen && ray == other.ray && snap == other.snap && typed == other.typed && pressure == other.pressure
               && device == other.device && dpi == other.dpi && modifiers == other.modifiers;
    }
};

struct Pane {
    double value;
    bool distance;
    bool drawn;

    auto show() const -> void;
};

struct Movement {
    ON_Xform xform;
    std::optional<std::array<double, scene::coordinates>> grip_scales{};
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

// --- [SERVICES] ------------------------------------------------------------------------

// --- [LOWERING]

struct Authority;
struct Edit_sample;

struct Cancel_source {
    auto operator()(dispatch_source_t source) const noexcept -> void { dispatch_source_cancel(source); }
};

class Lowering {
public:
    Lowering(const std::shared_ptr<scene::List>& list, std::span<const std::uint32_t> components, std::optional<std::uint32_t> part);

    Lowering(Lowering&&) noexcept = default;
    auto operator=(Lowering&&) -> Lowering& = delete;
    ~Lowering();

    auto components() const noexcept [[clang::lifetimebound]] -> const std::flat_set<std::uint32_t>&;

    auto mark(scene::Clock::time_point at, const Edit_sample& sample, const std::shared_ptr<Authority>& authority) -> void;

    auto stop() noexcept -> void;

private:
    struct Loop;
    std::shared_ptr<Loop> loop_;
    boost::scope::unique_resource<dispatch_source_t, Cancel_source> source_;
};

// --- [GETTERS]

struct Unbind_getter {
    std::shared_ptr<Authority> authority;
    std::reference_wrapper<CRhinoGet> getter;

    auto operator()() const noexcept -> void;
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

    virtual auto on_draw(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& point, scene::Clock::time_point now) -> void = 0;

    virtual auto pane() const -> std::optional<Pane> = 0;

    virtual auto prompt() const -> ON_wString = 0;
};

class Defined_drag final : public CRhinoGetXform {
public:
    static auto elevator_of(const CRhinoGetPoint& getter) -> std::optional<ON_Line>;

    static auto run(Subject& subject, std::uint32_t document, std::optional<const Settings&> pressed = std::nullopt) -> std::expected<Drag_result, values::Rhino_error>;

    auto configure(const Settings& settings) -> std::expected<void, values::Rhino_error>;

    auto CalculateTransform(CRhinoViewport& viewport, const ON_3dPoint& point, ON_Xform& xform) -> BOOL32 override;

    auto OnMouseDown(CRhinoViewport& viewport, UINT flags, const ON_3dPoint& point, const ON_2iPoint* window) -> void override;

    auto OnMouseMove(CRhinoViewport& viewport, UINT flags, const ON_3dPoint& point, const ON_2iPoint* window) -> void override;

    auto DynamicDraw(CRhinoDisplayPipeline& pipeline, const ON_3dPoint& point) -> void override;

private:
    static thread_local const Defined_drag* active;

    struct Sampled {
        Pointer pointer;
        unsigned int viewport;
        std::optional<std::expected<std::optional<Movement>, values::Rhino_error>> motion{};
    };

    explicit Defined_drag(Subject& subject);

    auto get() -> std::expected<Drag_result, values::Rhino_error>;

    auto sample(const CRhinoViewport& viewport, const ON_3dPoint& point, std::optional<const ON_2iPoint&> window, scene::Clock::time_point now) const -> std::expected<Sampled, values::Rhino_error>;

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
    Resolver(const Settings& settings, std::uint32_t document);
    Resolver(Resolver&&) = delete("the getter and preview list belong to one hold");
    auto operator=(Resolver&&) -> Resolver& = delete("the getter and preview list belong to one hold");
    ~Resolver();

    auto configured() const noexcept -> std::expected<void, values::Rhino_error> { return configured_; }

    auto at(const CRhinoMouseEventArgs& mouse, ON_2dVector offset, scene::Clock::time_point now) -> std::expected<Pointer, values::Rhino_error>;

    auto preview(const ON_Xform& xform) -> void;

private:
    Snap_exclusions exclusions_;
    CRhinoXformObjectList previews_;
    Settings settings_;
    std::uint32_t document_;
    std::expected<void, values::Rhino_error> configured_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [POINTERS]

auto modifiers() -> std::uint32_t;

auto pointer_of(const CRhinoMouseEventArgs& mouse, const ON_3dPoint& point, scene::Clock::time_point now, std::optional<const CRhinoGetPoint&> getter = std::nullopt) -> Pointer;

auto pointer_at(
    const CRhinoViewport& viewport, const ON_3dPoint& point, std::optional<const CRhinoGetPoint&> getter, scene::Clock::time_point now, std::optional<const ON_2iPoint&> window = std::nullopt)
    -> std::expected<Pointer, values::Rhino_error>;

auto pointer_over(const CRhinoViewport& viewport, NSEvent* event, scene::Clock::time_point now) -> std::expected<Pointer, values::Rhino_error>;

auto context_at(const CRhinoViewport& viewport, ON_2dPoint screen, std::optional<ON_Line> ray = std::nullopt) -> std::optional<CRhinoPickContext>;

auto past_grip_threshold(const ON_2dPoint& origin, const CRhinoViewport& viewport, const Pointer& pointer) -> bool;

// --- [SUBJECTS]

auto format_of(const scene::List& list [[clang::lifetimebound]], std::uint32_t component) -> const rhino_format&;

auto step_of(const scene::List& list, std::uint32_t part) -> std::optional<std::uint32_t>;

// --- [ROUTES]

template <typename Step>
    requires std::invocable<Step&>
auto settle(Step step) -> std::invoke_result_t<Step&>::value_type {
    auto answer = std::invoke(step);
    while (!answer) {
        answer = std::invoke(step);
    }
    return *std::move(answer);
}

auto gizmo(scene::Scene& state, std::shared_ptr<scene::List> list, const CRhinoDoc& document, scene::Clock::time_point now) -> std::expected<void, values::Rhino_error>;

auto drag(scene::Scene& state,
    const std::shared_ptr<scene::List>& list,
    std::uint32_t part,
    const CRhinoDoc& document,
    const CRhinoMouseEventArgs& mouse,
    scene::Clock::time_point now,
    const std::shared_ptr<Authority>& authority = {})
    -> std::optional<CRhinoCommand::result>;

}
