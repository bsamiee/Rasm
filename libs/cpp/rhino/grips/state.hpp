#pragma once

#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <vector>

#include "rhino/display/drawing.hpp"
#include "rhino/input/parameters.hpp"
#include "rhino/runtime/runtime.h"

namespace rasm::rhino::grips {

// --- [TYPES] ---------------------------------------------------------------------------

using Drop = std::function<std::unique_ptr<CRhinoObject>(const CRhinoObject& owner, display::List& list, std::vector<input::Hold> held, display::Clock::time_point now)>;

// --- [MODELS] --------------------------------------------------------------------------

struct ListAccess {
    std::shared_ptr<display::State> state;
    std::shared_ptr<display::List> list;
};

struct GripOwner {
    std::weak_ptr<display::State> display;
    RasmRhinoHandle list;
    unsigned int document;
    ON_UUID object;
};

// --- [SERVICES] ------------------------------------------------------------------------

class Enabler;

class State {
public:
    explicit State(const ON_UUID& product);
    State(const State&) = delete("Rhino's grips enabler reads the open state by address");
    State(State&&) = delete("Rhino's grips enabler reads the open state by address");
    auto operator=(const State&) -> State& = delete("Rhino's grips enabler reads the open state by address");
    auto operator=(State&&) -> State& = delete("Rhino's grips enabler reads the open state by address");
    ~State();

    auto id() const noexcept [[clang::lifetimebound]] -> const ON_UUID& { return id_; }

    auto find(const CRhinoObject& object) const [[clang::lifetimebound]] -> std::optional<const GripOwner&>;

    auto add(GripOwner owner) -> void;

    auto release(unsigned int document, const ON_UUID& object) noexcept -> void;

private:
    ON_UUID id_;
    std::optional<Enabler&> enabler_;
    std::vector<GripOwner> owners_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto access_of(const std::weak_ptr<display::State>& display, RasmRhinoHandle list) -> std::optional<ListAccess> {
    std::shared_ptr<display::State> state = display.lock();
    const auto found = state == nullptr ? std::unexpected{Refusal::Missing} : state->lists.find(list);
    return found ? std::optional{ListAccess{.state = std::move(state), .list = found->get()}} : std::nullopt;
}

inline auto hit_of(display::List& list, const CRhinoPickContext& context, const display::Selection& selection) -> std::optional<display::Hit> {
    const CRhinoViewport* const viewport = context.m_view == nullptr ? nullptr : &context.m_view->ActiveViewport();
    ON_Xform screen;
    if (viewport == nullptr || !viewport->VP().GetXform(ON::world_cs, ON::screen_cs, screen)) {
        return std::nullopt;
    }
    const ON_3dPoint pointer = screen * context.m_pick_line.from;
    return display::pick(list, *viewport, ON_2dPoint{pointer.x, pointer.y}, selection);
}

inline auto pick(const CRhinoObject& object, display::List& list, const CRhinoPickContext& context, const display::Selection& selection, CRhinoObjRefArray& picked) -> int {
    return hit_of(list, context, selection)
        .transform([&](const display::Hit& hit) {
            const unsigned int viewport = context.m_view->ActiveViewport().RuntimeSerialNumber();
            const auto evaluation = std::ranges::find(list.evaluations, viewport, &display::Evaluation::viewport);
            CRhinoObjRef reference{&object, context};
            reference.SetSelectionPoint(evaluation == list.evaluations.end() ? context.m_pick_line.from : evaluation->placements[hit.part].origin);
            reference.SetSelectionDepth(hit.depth);
            reference.SetSelectionDistance(hit.distance);
            picked.Append(reference);
            return 1;
        })
        .value_or(0);
}

auto pointer_of(const CRhinoViewport& viewport, const ON_3dPoint& at, std::optional<const CRhinoGetPoint&> getter, display::Clock::time_point now) -> input::Pointer;

auto grips_of(std::weak_ptr<display::State> display, RasmRhinoHandle list, const ON_UUID& id, std::optional<std::uint32_t> inputs, Drop drop, display::Clock::time_point now)
    -> std::unique_ptr<CRhinoObjectGrips>;

}
