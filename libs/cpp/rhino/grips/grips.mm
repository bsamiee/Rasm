#include "rhino/grips/grips.h"

#include <algorithm>
#include <cstdint>
#include <deque>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <utility>
#include <vector>

#include "rhino/display/lists.h"
#include "rhino/display/lists.hpp"
#include "rhino/display/state.hpp"
#include "rhino/grips/state.hpp"
#include "rhino/input/drags.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/main_thread.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/session.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::grips {

// --- [SERVICES] ------------------------------------------------------------------------

class Enabler final : public CRhinoGripsEnabler {
public:
    explicit Enabler(State& owner)
        : state{owner} {
        m_grips_id = owner.id();
    }

    Enabler(const Enabler&) = delete("Rhino's grips enabler list holds each enabler by address");
    Enabler(Enabler&&) = delete("Rhino's grips enabler list holds each enabler by address");
    auto operator=(const Enabler&) -> Enabler& = delete("Rhino's grips enabler list holds each enabler by address");
    auto operator=(Enabler&&) -> Enabler& = delete("Rhino's grips enabler list holds each enabler by address");
    ~Enabler() override = default;

    auto TurnOnGrips(CRhinoObject* object) const -> void override;

    std::optional<State&> state;
};

namespace {

class Defined_grips;

class Defined_grip final : public CRhinoGripObject {
public:
    Defined_grip(Defined_grips& owner, int index, std::uint32_t part);
    Defined_grip(const Defined_grip&) = delete("owner's grip list holds each grip by address");
    Defined_grip(Defined_grip&&) = delete("owner's grip list holds each grip by address");
    auto operator=(const Defined_grip&) -> Defined_grip& = delete("owner's grip list holds each grip by address");
    auto operator=(Defined_grip&&) -> Defined_grip& = delete("owner's grip list holds each grip by address");
    ~Defined_grip() override = default;

    auto part() const noexcept -> std::uint32_t { return part_; }

    // --- [DRAGGING]

    auto AddDragConstraints(CRhinoGetPoint& getter) const -> bool override;

    // --- [SELECTION]

    auto Pick(const CRhinoPickContext& context, CRhinoObjRefArray& picked) const -> int override;

private:
    Defined_grips& owner_;
    std::uint32_t part_;
};

class Defined_grips final : public CRhinoObjectGrips {
public:
    // --- [PARTS]

    static auto holds(const display::Rows& rows, std::uint32_t part) -> bool { return part < rows.parts.size() && rows.parts[part].input.kind == rasm_rhino_input_kind_hold; }

    static auto holds_of(const display::Rows& rows [[clang::lifetimebound]]) {
        return display::indices_of(rows.parts) | std::views::filter([&rows](std::uint32_t part) { return holds(rows, part); });
    }

    // --- [LIFETIME]

    Defined_grips(std::weak_ptr<display::State> display, rasm_rhino_handle list, const ON_UUID& id, std::optional<std::uint32_t> inputs, Drop drop, display::Clock::time_point now)
        : CRhinoObjectGrips{CRhinoGripObject::custom_grip}, display_{std::move(display)}, list_{list}, inputs_{inputs}, drop_{std::move(drop)} {
        m_grips_id = id;
        if (const std::optional<display::List_access> shown = access()) {
            for (const std::uint32_t part : holds_of(shown->list->rows)) {
                m_grip_list.Append(&grips_.emplace_back(*this, m_grip_list.Count(), part));
            }
            place(*shown->list, now);
        }
    }

    Defined_grips(const Defined_grips&) = delete("Rhino holds grips by their owner's address");
    Defined_grips(Defined_grips&&) = delete("Rhino holds grips by their owner's address");
    auto operator=(const Defined_grips&) -> Defined_grips& = delete("Rhino holds grips by their owner's address");
    auto operator=(Defined_grips&&) -> Defined_grips& = delete("Rhino holds grips by their owner's address");

    ~Defined_grips() override { cancel(display::Clock::now()); }

    // --- [LIST]

    auto access() const -> std::optional<display::List_access> { return display::access_of(display_, list_); }

    auto live(this auto& self [[clang::lifetimebound]], const display::Rows& rows [[clang::lifetimebound]]) {
        return self.grips_ | std::views::filter([&rows](const Defined_grip& grip) { return holds(rows, grip.part()); });
    }

    // --- [DRAGGING]

    auto begin(std::uint32_t part, const ON_3dPoint& at, const CRhinoGetPoint& getter, display::Clock::time_point now) -> std::optional<const input::Settings&> {
        cancel(now);
        const std::optional<display::List_access> shown = access();
        if (const std::optional<const CRhinoViewport&> viewport = viewport_of(getter); shown && viewport && holds(shown->list->rows, part)) {
            press(shown->list, part, *viewport, input::pointer_at(*viewport, at, getter, now));
        }
        return held_.empty() || !held_.front().drag ? std::nullopt : std::optional<const input::Settings&>{held_.front().drag->settings};
    }

    auto Reset() -> void override {
        cancel(display::Clock::now());
        CRhinoObjectGrips::Reset();
    }

    auto ResetMeshes() -> void override {
        cancel(display::Clock::now());
        CRhinoObjectGrips::ResetMeshes();
    }

    auto UpdateMesh(ON::mesh_type) -> void override { update(display::Clock::now()); }

    auto UpdateWidgetGeometry() -> void override { update(display::Clock::now()); }

    auto NewObject() -> CRhinoObject* override {
        const display::Clock::time_point now = display::Clock::now();
        const std::optional<display::List_access> shown = access();
        if (!shown) {
            return nullptr;
        }
        if (m_bNewLocation) {
            follow(shown->list, now);
        }
        std::optional<input::Hold> ended = take();
        return ended ? drop_(*shown->list, *std::move(ended), now).release() : nullptr;
    }

    // --- [DRAWING]

    auto Draw(CRhinoDrawGripsSettings& settings) -> void override {
        if (const std::optional<display::List_access> shown = access()) {
            for (const Defined_grip& grip : live(shown->list->rows)) {
                const CRhinoGripStatus* const status = settings.m_grip_status.At(grip.m_grip_index);
                display::mark(*shown->list, grip.part(), {.selected = status != nullptr && status->m_bHighlighted, .locked = status != nullptr && status->m_bLocked});
            }
            display::draw(*shown->list, *shown->state, settings.m_dp, {.inputs = inputs_}, display::Clock::now());
        }
    }

private:
    std::weak_ptr<display::State> display_;
    rasm_rhino_handle list_;
    std::optional<std::uint32_t> inputs_;
    Drop drop_;
    std::deque<Defined_grip> grips_;
    std::vector<input::Hold> held_;
    std::uint64_t revision_{};
    std::shared_ptr<Defined_grips* const> self_{std::make_shared<Defined_grips* const>(this)};

    auto document() const -> std::optional<const CRhinoDoc&> {
        const CRhinoDoc* const found = m_owner_object == nullptr ? nullptr : m_owner_object->Document();
        return borrowed<const CRhinoDoc>(found);
    }

    auto viewport_of(std::optional<const CRhinoGetPoint&> getter) const -> std::optional<const CRhinoViewport&> {
        const CRhinoView* const view = getter && getter->View() != nullptr ? getter->View() : document().transform(&CRhinoDoc::ActiveView).value_or(nullptr);
        return borrowed<const CRhinoViewport>(view == nullptr ? nullptr : &view->ActiveViewport());
    }

    auto press(const std::shared_ptr<display::List>& list, std::uint32_t part, const CRhinoViewport& viewport, const std::expected<input::Pointer, Refusal>& pointer) -> void {
        std::expected<input::Hold, Refusal> pressed = pointer.and_then([&](const input::Pointer& at) { return input::press(list, part, viewport, at, viewport.DocumentRuntimeSerialNumber()); });
        if (!pressed) {
            return;
        }
        held_.push_back(*std::move(pressed));
        for (input::Hold& held : held_ | std::views::filter([](const input::Hold& other) { return other.drag.has_value(); })) {
            held.drag->carried = held_
                                 | std::views::filter([&held](const input::Hold& other) { return &other != &held; })
                                 | std::views::transform([](const input::Hold& other) -> const std::vector<std::uint32_t>& { return other.increments.keys(); })
                                 | std::views::join
                                 | std::ranges::to<std::vector>();
        }
    }

    auto take() -> std::optional<input::Hold> {
        std::vector<input::Hold> ended = std::exchange(held_, {});
        return ended.empty() ? std::nullopt : std::optional{std::move(ended.front())};
    }

    auto follow(const std::shared_ptr<display::List>& list, display::Clock::time_point now) -> void {
        const CRhinoGetPoint* const running = document().transform(&CRhinoDoc::InGetPoint).value_or(nullptr);
        const std::optional<const CRhinoGetPoint&> getter = borrowed<const CRhinoGetPoint>(running);
        const std::optional<const CRhinoViewport&> viewport = viewport_of(getter);
        if (!viewport) {
            return;
        }
        m_bNewLocation = false;
        const std::vector<std::reference_wrapper<const Defined_grip>> moved =
            live(list->rows) | std::views::filter(&Defined_grip::GripMoved) | std::ranges::to<std::vector<std::reference_wrapper<const Defined_grip>>>();
        for (const Defined_grip& grip : moved | std::views::filter([this](const Defined_grip& grip) { return !std::ranges::contains(held_, std::optional{grip.part()}, &input::Hold::part); })) {
            press(list, grip.part(), *viewport, input::pointer_at(*viewport, grip.GripBasePoint(), getter, now));
        }
        for (const Defined_grip& grip : moved) {
            const auto held = std::ranges::find(held_, std::optional{grip.part()}, &input::Hold::part);
            if (const std::expected<input::Pointer, Refusal> pointer = input::pointer_at(*viewport, grip.GripLocation(), getter, now); pointer && held != held_.end()) {
                input::move(*list, *held, *viewport, *pointer);
            }
        }
    }

    auto update(display::Clock::time_point now) -> void {
        const std::optional<display::List_access> shown = access();
        if (!shown) {
            return;
        }
        if (m_bNewLocation) {
            follow(shown->list, now);
        } else if (held_.empty() && shown->list->revision != revision_) {
            place(*shown->list, now);
            if (stale(shown->list->rows)) {
                post(std::bind_front(&Defined_grips::renew, std::weak_ptr{self_}, now));
            }
        }
    }

    auto stale(const display::Rows& rows) const -> bool { return !std::ranges::equal(grips_ | std::views::transform(&Defined_grip::part), holds_of(rows)); }

    static auto renew(const std::weak_ptr<Defined_grips* const>& self, display::Clock::time_point now) -> void {
        const std::shared_ptr<Defined_grips* const> alive = self.lock();
        if (alive == nullptr) {
            return;
        }
        const Defined_grips& grips = **alive;
        const std::optional<display::List_access> shown = grips.access();
        if (!shown || grips.m_owner_object == nullptr || !grips.held_.empty() || !grips.stale(shown->list->rows)) {
            return;
        }
        std::unique_ptr<CRhinoObjectGrips> next = std::make_unique<Defined_grips>(grips.display_, grips.list_, grips.m_grips_id, grips.inputs_, grips.drop_, now);
        if (CRhinoObjectGrips* const adopted = next.release(); !grips.m_owner_object->EnableCustomGrips(adopted)) {
            next.reset(adopted);
        }
        display::redraw(*shown->list);
    }

    auto place(display::List& list, display::Clock::time_point now) -> void {
        const display::Evaluation& evaluation = display::viewless(list, now);
        for (Defined_grip& grip : live(list.rows)) {
            grip.m_base_point = evaluation.placements[grip.part()].origin;
            grip.SetPoint(grip.m_base_point);
        }
        revision_ = list.revision;
    }

    auto cancel(display::Clock::time_point now) -> void {
        std::optional<input::Hold> ended = take();
        if (const std::optional<display::List_access> shown = access(); shown && ended) {
            input::cancel(*shown->list, *std::move(ended), now);
        }
    }
};

Defined_grip::Defined_grip(Defined_grips& owner, int index, std::uint32_t part)
    : owner_{owner}, part_{part} {
    m_grip_owner = &owner;
    m_grip_index = index;
}

auto Defined_grip::AddDragConstraints(CRhinoGetPoint& getter) const -> bool {
    return owner_.begin(part_, GripLocation(), getter, display::Clock::now())
        .transform([&getter](const input::Settings& settings) {
            input::apply(settings, getter);
            return true;
        })
        .value_or(false);
}

auto Defined_grip::Pick(const CRhinoPickContext& context, CRhinoObjRefArray& picked) const -> int {
    if (context.m_pick_style != CRhinoPickContext::point_pick) {
        return CRhinoGripObject::Pick(context, picked);
    }
    const std::optional<display::List_access> shown = owner_.access();
    return shown && Defined_grips::holds(shown->list->rows, part_)
               ? display::pick(*this, *shown->list, context, {.inputs = input::hold_inputs, .parts = rasm_rhino_range{.first = part_, .count = 1U}}, picked)
               : 0;
}

class Grips_host final : public display::Host {
public:
    Grips_host(Grip_owner owner, std::weak_ptr<State> grips) noexcept
        : display::Host{owner.list}, owner_{std::move(owner)}, grips_{std::move(grips)} {}

    Grips_host(const Grips_host&) = delete("host pool holds each host by address");
    Grips_host(Grips_host&&) = delete("host pool holds each host by address");
    auto operator=(const Grips_host&) -> Grips_host& = delete("host pool holds each host by address");
    auto operator=(Grips_host&&) -> Grips_host& = delete("host pool holds each host by address");

    ~Grips_host() override {
        const std::shared_ptr<State> grips = grips_.lock();
        if (grips == nullptr) {
            return;
        }
        if (const CRhinoObject* const object = CRhinoObject::FromId(owner_.document, owner_.object); object != nullptr && object->m_grips != nullptr && object->m_grips->IsCustom(grips->id())) {
            const_cast<CRhinoObject&>(*object).EnableGrips(false);
        }
        grips->release(owner_);
    }

    // --- [HOST]

    auto shows(const CRhinoViewport& viewport) const -> bool override {
        const CRhinoObject* const object = viewport.DocumentRuntimeSerialNumber() == owner_.document ? CRhinoObject::FromId(owner_.document, owner_.object) : nullptr;
        return object != nullptr && object->GripsOn() != 0 && object->IsActiveInViewport(viewport);
    }

    auto extends(const CRhinoViewport&) const -> bool override { return false; }

private:
    Grip_owner owner_;
    std::weak_ptr<State> grips_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto enable(const CRhinoObject& object, const Grip_owner& owner, const ON_UUID& id, display::Clock::time_point now) -> std::expected<std::reference_wrapper<CRhinoObjectGrips>, Refusal> {
    std::unique_ptr<CRhinoObjectGrips> grips = grips_of(
        owner.display,
        owner.list,
        id,
        std::nullopt,
        [](display::List& list, input::Hold held, display::Clock::time_point at) {
            void* replacement = nullptr;
            return input::drop(list, std::move(held), at, replacement) ? std::unique_ptr<CRhinoObject>{static_cast<CRhinoObject*>(replacement)} : nullptr;
        },
        now);
    return const_cast<CRhinoObject&>(object).EnableCustomGrips(grips.get()) ? std::expected<std::reference_wrapper<CRhinoObjectGrips>, Refusal>{*grips.release()} : std::unexpected{Refusal::declined};
}

}

// --- [SERVICES] ------------------------------------------------------------------------

auto Enabler::TurnOnGrips(CRhinoObject* object) const -> void {
    const std::optional<const Grip_owner&> owner = object != nullptr && state ? state->find(*object) : std::nullopt;
    if (object != nullptr && !(owner && enable(*object, *owner, m_grips_id, display::Clock::now()))) {
        object->EnableGrips(true);
    }
}

State::State(const ON_UUID& product)
    : id_{product},
      enabler_{
          [this] -> std::optional<Enabler&> {
              auto made = std::make_unique<Enabler>(*this);
              return RhinoApp().RegisterGripsEnabler(made.get()) ? std::optional<Enabler&>{*made.release()} : std::nullopt;
          }(),
      } {}

State::~State() {
    if (enabler_) {
        enabler_->state.reset();
    }
}

auto State::find(const CRhinoObject& object) const -> std::optional<const Grip_owner&> {
    const auto found = std::ranges::find_if(
        owners_, [document = object.DocumentRuntimeSerialNumber(), id = object.ModelObjectId()](const Grip_owner& owner) { return owner.document == document && owner.object == id; });
    return found == owners_.end() ? std::nullopt : std::optional<const Grip_owner&>{*found};
}

auto State::add(Grip_owner owner) -> void {
    release(owner);
    owners_.push_back(std::move(owner));
}

auto State::release(const Grip_owner& owner) noexcept -> void {
    std::erase_if(owners_, [&owner](const Grip_owner& held) { return held.document == owner.document && held.object == owner.object; });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto grips_of(std::weak_ptr<display::State> display, rasm_rhino_handle list, const ON_UUID& id, std::optional<std::uint32_t> inputs, Drop drop, display::Clock::time_point now)
    -> std::unique_ptr<CRhinoObjectGrips> {
    return std::make_unique<Defined_grips>(std::move(display), list, id, inputs, std::move(drop), now);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_grips_enable(rasm_rhino_session* session, rasm_rhino_handle list, rasm_rhino_object object, rasm_rhino_handle* host) noexcept {
    const display::Clock::time_point now = display::Clock::now();
    const std::shared_ptr<display::State>& display = session->display;
    const std::shared_ptr<State>& grips = session->grips;
    return status_of(build_from(
                         [&](const std::shared_ptr<display::List>&, const CRhinoObject& found) {
                             const Grip_owner owner{.display = display, .list = list, .document = found.DocumentRuntimeSerialNumber(), .object = found.ModelObjectId()};
                             return add_host(*display, [&](rasm_rhino_handle) {
                                 return enable(found, owner, grips->id(), now).transform([&](CRhinoObjectGrips&) -> std::unique_ptr<display::Host> {
                                     grips->add(owner);
                                     return std::make_unique<Grips_host>(owner, grips);
                                 });
                             });
                         },
                         display->lists.find(list),
                         object_of(object)),
                     *host);
}

}
