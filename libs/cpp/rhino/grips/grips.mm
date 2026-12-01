#include "rhino/grips/grips.h"

#import <AppKit/NSApplication.h>
#import <AppKit/NSEvent.h>

#include <algorithm>
#include <chrono>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <utility>
#include <vector>

#include "rhino/display/drawing.h"
#include "rhino/display/drawing.hpp"
#include "rhino/display/state.hpp"
#include "rhino/grips/state.hpp"
#include "rhino/input/parameters.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/session.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::grips {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto pressed_events = std::to_array<NSEventType>({NSEventTypeLeftMouseDown, NSEventTypeLeftMouseDragged, NSEventTypeLeftMouseUp});

}

// --- [SERVICES] ------------------------------------------------------------------------

class Enabler final : public CRhinoGripsEnabler {
public:
    Enabler(const ON_UUID& id, State& owner)
        : state{owner} {
        m_grips_id = id;
    }

    Enabler(const Enabler&) = delete("Rhino's grips enabler list holds it by address");
    Enabler(Enabler&&) = delete("Rhino's grips enabler list holds it by address");
    auto operator=(const Enabler&) -> Enabler& = delete("Rhino's grips enabler list holds it by address");
    auto operator=(Enabler&&) -> Enabler& = delete("Rhino's grips enabler list holds it by address");
    ~Enabler() override = default;

    auto TurnOnGrips(CRhinoObject* object) const -> void override;

    std::optional<State&> state;
};

namespace {

class DefinedGrips;

class DefinedGrip final : public CRhinoGripObject {
public:
    DefinedGrip(DefinedGrips& owner, int index, std::uint32_t part, const ON_3dPoint& at);
    DefinedGrip(const DefinedGrip&) = delete("the grip list of its owner holds it by address");
    DefinedGrip(DefinedGrip&&) = delete("the grip list of its owner holds it by address");
    auto operator=(const DefinedGrip&) -> DefinedGrip& = delete("the grip list of its owner holds it by address");
    auto operator=(DefinedGrip&&) -> DefinedGrip& = delete("the grip list of its owner holds it by address");
    ~DefinedGrip() override = default;

    auto part() const noexcept -> std::uint32_t { return part_; }

    auto place(const ON_3dPoint& at) -> void {
        m_base_point = at;
        SetPoint(at);
    }

    // --- [DRAGGING]

    auto AddDragConstraints(CRhinoGetPoint& getter) const -> bool override;

    // --- [SELECTION]

    auto Pick(const CRhinoPickContext& context, CRhinoObjRefArray& picked) const -> int override;

private:
    DefinedGrips& owner_;
    std::uint32_t part_;
};

class DefinedGrips final : public CRhinoObjectGrips {
public:
    DefinedGrips(std::weak_ptr<display::State> display, RasmRhinoHandle list, const ON_UUID& id, std::optional<std::uint32_t> inputs, Drop drop, display::Clock::time_point now)
        : CRhinoObjectGrips{CRhinoGripObject::custom_grip}, display_{std::move(display)}, list_{list}, inputs_{inputs}, drop_{std::move(drop)} {
        m_grips_id = id;
        if (const std::optional<Shown> shown = shown_of(display_, list_)) {
            const display::Evaluation& evaluation = display::viewless(*shown->list, now);
            const auto holds = [&rows = shown->list->rows](std::uint32_t part) { return rows.parts[part].input.kind == RasmRhinoInputKindHold; };
            for (const std::uint32_t part : std::views::indices(static_cast<std::uint32_t>(shown->list->rows.parts.size())) | std::views::filter(holds)) {
                grips_.push_back(std::make_unique<DefinedGrip>(*this, static_cast<int>(grips_.size()), part, evaluation.placements[part].origin));
                m_grip_list.Append(grips_.back().get());
            }
            placed_ = shown->list->revision;
        }
    }

    DefinedGrips(const DefinedGrips&) = delete("Rhino holds grips by the address of their owner");
    DefinedGrips(DefinedGrips&&) = delete("Rhino holds grips by the address of their owner");
    auto operator=(const DefinedGrips&) -> DefinedGrips& = delete("Rhino holds grips by the address of their owner");
    auto operator=(DefinedGrips&&) -> DefinedGrips& = delete("Rhino holds grips by the address of their owner");
    ~DefinedGrips() override { end(display::Clock::now()); }

    // --- [LIST]

    auto shown() const -> std::optional<Shown> { return shown_of(display_, list_); }

    // --- [DRAGGING]

    auto begin(std::uint32_t part, const ON_3dPoint& at, display::Clock::time_point now) -> std::optional<const input::Settings&> {
        end(now);
        press(part, at, now);
        const auto held = std::ranges::find(held_, std::optional{part}, &input::Held::part);
        return held == held_.end() ? std::nullopt : std::optional<const input::Settings&>{held->settings};
    }

    auto Reset() -> void override {
        end(display::Clock::now());
        CRhinoObjectGrips::Reset();
    }

    auto ResetMeshes() -> void override {
        end(display::Clock::now());
        CRhinoObjectGrips::ResetMeshes();
    }

    auto UpdateMesh(ON::mesh_type) -> void override { update(display::Clock::now()); }

    auto UpdateWidgetGeometry() -> void override { update(display::Clock::now()); }

    auto NewObject() -> CRhinoObject* override {
        const display::Clock::time_point now = display::Clock::now();
        const std::optional<Shown> shown = this->shown();
        if (shown && m_bNewLocation) {
            follow(*shown->list, now);
        }
        return shown && m_owner_object != nullptr && !held_.empty() ? std::invoke(drop_, *m_owner_object, *shown->list, std::exchange(held_, {}), now).release() : nullptr;
    }

    // --- [DRAWING]

    auto Draw(CRhinoDrawGripsSettings& settings) -> void override {
        if (const std::optional<Shown> shown = this->shown()) {
            display::List& list = *shown->list;
            for (const std::unique_ptr<DefinedGrip>& grip : grips_) {
                const std::optional<CRhinoGripStatus> status = grip->m_grip_index < settings.m_grip_status.Count() ? std::optional{settings.m_grip_status[grip->m_grip_index]} : std::nullopt;
                display::mark(list, grip->part(), {.selected = status && status->m_bHighlighted, .locked = status && status->m_bLocked});
            }
            display::draw(list,
                          *shown->state,
                          settings.m_dp,
                          {.port = std::nullopt, .inputs = inputs_, .parts = {.first = 0U, .count = static_cast<std::uint32_t>(list.rows.parts.size())}, .depth = display::Depth::Every},
                          display::Clock::now());
        }
    }

private:
    std::weak_ptr<display::State> display_;
    RasmRhinoHandle list_;
    std::optional<std::uint32_t> inputs_;
    Drop drop_;
    std::vector<std::unique_ptr<DefinedGrip>> grips_;
    std::vector<input::Held> held_;
    std::uint64_t placed_{0U};

    auto viewport_of() const -> std::optional<CRhinoViewport&> {
        const CRhinoDoc* const document = m_owner_object == nullptr ? nullptr : m_owner_object->Document();
        const CRhinoGetPoint* const getter = document == nullptr ? nullptr : document->InGetPoint();
        const CRhinoView* const view = getter != nullptr && getter->View() != nullptr ? getter->View() : document == nullptr ? nullptr : document->ActiveView();
        return view == nullptr ? std::nullopt : std::optional<CRhinoViewport&>{view->ActiveViewport()};
    }

    auto getter() const -> std::optional<const CRhinoGetPoint&> {
        const CRhinoDoc* const document = m_owner_object == nullptr ? nullptr : m_owner_object->Document();
        const CRhinoGetPoint* const getter = document == nullptr ? nullptr : document->InGetPoint();
        return getter == nullptr ? std::nullopt : std::optional<const CRhinoGetPoint&>{*getter};
    }

    auto press(std::uint32_t part, const ON_3dPoint& at, display::Clock::time_point now) -> void {
        const std::optional<Shown> shown = this->shown();
        const std::optional<CRhinoViewport&> viewport = viewport_of();
        if (!shown || !viewport || m_owner_object == nullptr) {
            return;
        }
        if (const auto stale = std::ranges::find(held_, std::optional{part}, &input::Held::part); stale != held_.end()) {
            input::cancel(*shown->list, std::move(*stale), now);
            held_.erase(stale);
        }
        if (std::expected<input::Held, Refusal> pressed = input::press(shown->list, part, *viewport, grips::pointer_of(*viewport, at, getter(), now), m_owner_object->DocumentRuntimeSerialNumber());
            pressed) {
            held_.push_back(*std::move(pressed));
        }
    }

    auto carry() -> void {
        for (input::Held& held : held_) {
            held.carried = held_ | std::views::filter([&held](const input::Held& other) { return &other != &held; }) | std::views::transform(&input::Held::components) | std::views::join
                           | std::ranges::to<std::vector>();
        }
    }

    auto follow(display::List& list, display::Clock::time_point now) -> void {
        const std::optional<CRhinoViewport&> viewport = viewport_of();
        if (viewport) {
            m_bNewLocation = false;
            const std::vector<std::reference_wrapper<const DefinedGrip>> moved = grips_ | std::views::transform([](const std::unique_ptr<DefinedGrip>& grip) -> const DefinedGrip& { return *grip; })
                                                                                 | std::views::filter(&DefinedGrip::GripMoved)
                                                                                 | std::ranges::to<std::vector<std::reference_wrapper<const DefinedGrip>>>();
            for (const DefinedGrip& grip : moved | std::views::filter([this](const DefinedGrip& grip) { return !std::ranges::contains(held_, std::optional{grip.part()}, &input::Held::part); })) {
                press(grip.part(), grip.GripBasePoint(), now);
            }
            carry();
            for (const DefinedGrip& grip : moved) {
                if (const auto held = std::ranges::find(held_, std::optional{grip.part()}, &input::Held::part); held != held_.end()) {
                    input::move(list, *held, *viewport, grips::pointer_of(*viewport, grip.GripLocation(), getter(), now));
                }
            }
        }
    }

    auto update(display::Clock::time_point now) -> void {
        const std::optional<Shown> shown = this->shown();
        if (!shown) {
            return;
        }
        display::List& list = *shown->list;
        if (m_bNewLocation) {
            follow(list, now);
        } else if (held_.empty() && list.revision != placed_) {
            const display::Evaluation& evaluation = display::viewless(list, now);
            for (const std::unique_ptr<DefinedGrip>& grip : grips_) {
                grip->place(evaluation.placements[grip->part()].origin);
            }
            placed_ = list.revision;
        }
    }

    auto end(display::Clock::time_point now) -> void {
        std::vector<input::Held> ended = std::exchange(held_, {});
        if (const std::optional<Shown> shown = this->shown()) {
            for (input::Held& held : ended) {
                input::cancel(*shown->list, std::move(held), now);
            }
        }
    }
};

class ObjectGrips final : public display::Host {
public:
    ObjectGrips(RasmRhinoHandle list, std::weak_ptr<State> grips, unsigned int document, const ON_UUID& object) noexcept
        : display::Host{list}, grips_{std::move(grips)}, document_{document}, object_{object} {}

    ObjectGrips(const ObjectGrips&) = delete("the host pool holds a host by address");
    ObjectGrips(ObjectGrips&&) = delete("the host pool holds a host by address");
    auto operator=(const ObjectGrips&) -> ObjectGrips& = delete("the host pool holds a host by address");
    auto operator=(ObjectGrips&&) -> ObjectGrips& = delete("the host pool holds a host by address");

    ~ObjectGrips() override {
        const std::shared_ptr<State> grips = grips_.lock();
        if (grips == nullptr) {
            return;
        }
        if (const CRhinoObject* const owner = CRhinoObject::FromId(document_, object_); owner != nullptr && owner->m_grips != nullptr && owner->m_grips->IsCustom(grips->id())) {
            const_cast<CRhinoObject&>(*owner).EnableGrips(false);
        }
        grips->release(document_, object_);
    }

    // --- [HOST]

    auto shows(const CRhinoViewport& viewport) const -> bool override {
        const CRhinoObject* const owner = viewport.DocumentRuntimeSerialNumber() == document_ ? CRhinoObject::FromId(document_, object_) : nullptr;
        return owner != nullptr && owner->GripsOn() != 0 && owner->IsActiveInViewport(viewport);
    }

    auto extends(const CRhinoViewport&) const -> bool override { return false; }

private:
    std::weak_ptr<State> grips_;
    unsigned int document_;
    ON_UUID object_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto registered(const ON_UUID& id, State& state) -> std::optional<Enabler&> {
    auto made = std::make_unique<Enabler>(id, state);
    return RhinoApp().RegisterGripsEnabler(made.get()) ? std::optional<Enabler&>{*made.release()} : std::nullopt;
}

auto replacement_of(const CRhinoObject&, display::List& list, std::vector<input::Held> held, display::Clock::time_point now) -> std::unique_ptr<CRhinoObject> {
    void* replacement = nullptr;
    return input::drop(list, held, std::optional<void*&>{replacement}, now) == RasmRhinoStatusDone ? std::unique_ptr<CRhinoObject>{static_cast<CRhinoObject*>(replacement)} : nullptr;
}

auto enable(const CRhinoObject& owner, std::unique_ptr<CRhinoObjectGrips> grips) -> std::expected<std::reference_wrapper<CRhinoObjectGrips>, Refusal> {
    return const_cast<CRhinoObject&>(owner).EnableCustomGrips(grips.get()) ? std::expected<std::reference_wrapper<CRhinoObjectGrips>, Refusal>{*grips.release()} : std::unexpected{Refusal::Declined};
}

auto host_of(const std::shared_ptr<display::State>& display, const std::shared_ptr<State>& grips, RasmRhinoHandle list, const CRhinoObject& found, display::Clock::time_point now)
    -> std::expected<std::unique_ptr<display::Host>, Refusal> {
    const unsigned int document = found.DocumentRuntimeSerialNumber();
    const ON_UUID id = found.ModelObjectId();
    return enable(found, grips_of(display, list, grips->id(), std::nullopt, replacement_of, now)).transform([&](CRhinoObjectGrips&) -> std::unique_ptr<display::Host> {
        grips->grip({.display = display, .list = list, .document = document, .object = id});
        return std::make_unique<ObjectGrips>(list, grips, document, id);
    });
}

// --- [SERVICES] ------------------------------------------------------------------------

auto DefinedGrip::AddDragConstraints(CRhinoGetPoint& getter) const -> bool {
    return owner_.begin(part_, GripLocation(), display::Clock::now())
        .transform([&getter](const input::Settings& settings) {
            input::apply(settings, getter);
            return true;
        })
        .value_or(false);
}

auto DefinedGrip::Pick(const CRhinoPickContext& context, CRhinoObjRefArray& picked) const -> int {
    if (context.m_pick_style != CRhinoPickContext::point_pick) {
        return CRhinoGripObject::Pick(context, picked);
    }
    const std::optional<Shown> shown = owner_.shown();
    return shown ? grips::pick(*this, *shown->list, context, {.port = std::nullopt, .inputs = input::held_inputs, .parts = {.first = part_, .count = 1U}, .depth = display::Depth::Every}, picked) : 0;
}

DefinedGrip::DefinedGrip(DefinedGrips& owner, int index, std::uint32_t part, const ON_3dPoint& at)
    : owner_{owner}, part_{part} {
    m_grip_owner = &owner;
    m_grip_index = index;
    place(at);
}

}

// --- [SERVICES] ------------------------------------------------------------------------

auto Enabler::TurnOnGrips(CRhinoObject* object) const -> void {
    const std::optional<const Gripped&> gripped = object == nullptr || !state ? std::nullopt : state->find(*object);
    if (object != nullptr && !(gripped && enable(*object, grips_of(gripped->display, gripped->list, m_grips_id, std::nullopt, replacement_of, display::Clock::now())))) {
        object->EnableGrips(true);
    }
}

State::State(const ON_UUID& product)
    : id_{product}, enabler_{registered(product, *this)} {}

State::~State() {
    if (enabler_) {
        enabler_->state.reset();
    }
}

auto State::find(const CRhinoObject& object) const -> std::optional<const Gripped&> {
    const auto found = std::ranges::find_if(
        gripped_, [document = object.DocumentRuntimeSerialNumber(), id = object.ModelObjectId()](const Gripped& gripped) { return gripped.document == document && gripped.object == id; });
    return found == gripped_.end() ? std::nullopt : std::optional<const Gripped&>{*found};
}

auto State::grip(Gripped gripped) -> void {
    release(gripped.document, gripped.object);
    gripped_.push_back(std::move(gripped));
}

auto State::release(unsigned int document, const ON_UUID& object) noexcept -> void {
    std::erase_if(gripped_, [document, &object](const Gripped& gripped) { return gripped.document == document && gripped.object == object; });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto pointer_of(const CRhinoViewport& viewport, const ON_3dPoint& at, std::optional<const CRhinoGetPoint&> getter, display::Clock::time_point now) -> input::Pointer {
    ON_Xform screen;
    const ON_3dPoint pixel = viewport.VP().GetXform(ON::world_cs, ON::screen_cs, screen) ? screen * at : ON_3dPoint::UnsetPoint;
    ON_Line ray;
    static_cast<void>(viewport.VP().GetFrustumLine(pixel.x, pixel.y, ray));
    double number = 0.0;
    NSEvent* const event = NSApp.currentEvent;
    return {
        .point = at,
        .ray = ray,
        .pixel = ON_2dPoint{pixel.x, pixel.y},
        .snap = getter.and_then([](const CRhinoGetPoint& held) { return held.SnapEvent().m_snap_mode == CRhinoAppSettings::os_none ? std::nullopt : std::optional{held.SnapEvent()}; }),
        .typed = getter && getter->NumberPreview(&number) ? std::optional{number} : std::nullopt,
        .pressure = event != nil && std::ranges::contains(pressed_events, event.type) ? std::optional{static_cast<double>(event.pressure)} : std::nullopt,
        .at = now,
        .modifiers = static_cast<std::uint32_t>(event == nil ? 0U : event.modifierFlags),
    };
}

auto grips_of(std::weak_ptr<display::State> display, RasmRhinoHandle list, const ON_UUID& id, std::optional<std::uint32_t> inputs, Drop drop, display::Clock::time_point now)
    -> std::unique_ptr<CRhinoObjectGrips> {
    return std::make_unique<DefinedGrips>(std::move(display), list, id, inputs, std::move(drop), now);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_grips_enable(RasmRhinoSession* _Nonnull session, RasmRhinoHandle list, RasmRhinoObject object, RasmRhinoHandle* _Nonnull host) noexcept {
    const display::Clock::time_point now = display::Clock::now();
    const std::shared_ptr<display::State>& display = session->display;
    const std::shared_ptr<State>& grips = session->grips;
    return status_of(display->lists.find(list).and_then([&](const std::shared_ptr<display::List>&) {
        return object_of(object).and_then([&](const CRhinoObject& found) { return display->hosts.add([&](RasmRhinoHandle) { return host_of(display, grips, list, found, now); }); });
    }),
                     *host);
}

}
