#pragma once

#include <boost/scope/scope_exit.hpp>

#include <array>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <type_traits>
#include <utility>

#include "captures.hpp"
#include "constraints.hpp"
#include "holds.hpp"
#include "pointers.hpp"
#include "rhino/errors.hpp"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/styles/transitions.hpp"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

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
