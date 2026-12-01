#pragma once

#include <functional>
#include <memory>
#include <optional>
#include <vector>

#include "rhino/display/drawing.hpp"
#include "rhino/input/parameters.hpp"
#include "rhino/runtime/runtime.h"

namespace rasm::rhino::grips {

// --- [TYPES] ---------------------------------------------------------------------------

using Drop = std::function<CRhinoObject*(const CRhinoObject& owner, display::List& list, std::vector<input::Held> held)>;

// --- [MODELS] --------------------------------------------------------------------------

struct Shown {
    std::shared_ptr<display::State> state;
    std::shared_ptr<display::List> list;
};

struct Gripped {
    std::weak_ptr<display::State> display;
    RasmRhinoHandle list;
    unsigned int document;
    ON_UUID object;
};

// --- [SERVICES] ------------------------------------------------------------------------

class State {
public:
    explicit State(const ON_UUID& product);
    State(const State&) = delete("Rhino's grips enabler reads the open state by address");
    State(State&&) = delete("Rhino's grips enabler reads the open state by address");
    auto operator=(const State&) -> State& = delete("Rhino's grips enabler reads the open state by address");
    auto operator=(State&&) -> State& = delete("Rhino's grips enabler reads the open state by address");
    ~State();

    [[nodiscard]] auto id() const noexcept [[clang::lifetimebound]] -> const ON_UUID& { return id_; }

    [[nodiscard]] auto find(const CRhinoObject& object) const [[clang::lifetimebound]] -> std::optional<const Gripped&>;

    auto grip(Gripped gripped) -> void;

    auto release(unsigned int document, const ON_UUID& object) noexcept -> void;

private:
    ON_UUID id_;
    std::vector<Gripped> gripped_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto shown_of(const std::weak_ptr<display::State>& display, RasmRhinoHandle list) -> std::optional<Shown> {
    std::shared_ptr<display::State> state = display.lock();
    const auto found = state == nullptr ? std::unexpected{Refusal::Missing} : state->lists.find(list);
    return found ? std::optional{Shown{.state = std::move(state), .list = found->get()}} : std::nullopt;
}

inline auto writable_of(unsigned int document, const ON_UUID& object) -> CRhinoObject* _Nullable { return const_cast<CRhinoObject*>(CRhinoObject::FromId(document, object)); }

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

auto pointer_of(const CRhinoViewport& viewport, const ON_3dPoint& at, const CRhinoGetPoint* _Nullable getter) -> input::Pointer;

auto grips_of(std::weak_ptr<display::State> display, RasmRhinoHandle list, const ON_UUID& id, Drop drop) -> std::unique_ptr<CRhinoObjectGrips>;

}
