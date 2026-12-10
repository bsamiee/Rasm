#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include "rhino/grips/grips.h"

#import <AppKit/NSApplication.h>
#import <Foundation/NSDictionary.h>
#import <Foundation/NSString.h>
#import <Foundation/NSUUID.h>
#import <objc/runtime.h>

#include <algorithm>
#include <bit>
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
#include "rhino/runtime/boundary.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/main_thread.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/session.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::grips {

// --- [SERVICES] ------------------------------------------------------------------------

}

@interface RASMGripsSlot : NSObject
@property (nonatomic) std::shared_ptr<rasm::rhino::grips::Enabler_slot> slot;
@end

@implementation RASMGripsSlot

- (instancetype)init {
    self = [super init];
    if (self != nil) {
        self.slot = std::make_shared<rasm::rhino::grips::Enabler_slot>();
    }
    return self;
}

@end

namespace rasm::rhino::grips {

namespace {

constexpr char enabler_slots_key{};

auto slot_for(const ON_UUID& id) -> std::shared_ptr<Enabler_slot> {
    NSMutableDictionary<NSString*, RASMGripsSlot*>* table = objc_getAssociatedObject(NSApplication.class, &enabler_slots_key);
    if (table == nil) {
        table = [NSMutableDictionary dictionary];
        objc_setAssociatedObject(NSApplication.class, &enabler_slots_key, table, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    NSString* const key = [[NSUUID alloc] initWithUUIDBytes:std::bit_cast<std::array<unsigned char, 16>>(id).data()].UUIDString;
    RASMGripsSlot* entry = table[key];
    if (entry == nil) {
        entry = [RASMGripsSlot new];
        table[key] = entry;
    }
    return entry.slot;
}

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

    auto AddDragConstraints(CRhinoGetPoint& getter) const -> bool override;

    auto Pick(const CRhinoPickContext& context, CRhinoObjRefArray& picked) const -> int override;

private:
    Defined_grips& owner_;
    std::uint32_t part_;
};

class Defined_grips final : public CRhinoObjectGrips {
public:
    // --- [PARTS]

    static auto holds(const display::Rows& rows, std::uint32_t part) -> bool { return part < rows.parts.size() && rows.parts[part].input.kind == rasm_rhino_input_kind_hold; }

    auto access() const -> std::optional<display::List_access> { return display::access_of(display_, list_); }

    auto UpdateMesh(ON::mesh_type) -> void override {
        const display::Clock::time_point now = display::Clock::now();
        contain([this, now] { update(now); });
    }

    auto UpdateWidgetGeometry() -> void override {
        const display::Clock::time_point now = display::Clock::now();
        contain([this, now] { update(now); });
    }

private:
    static auto holds_of(const display::Rows& rows [[clang::lifetimebound]]) {
        return display::indices_of(rows.parts) | std::views::filter([&rows](std::uint32_t part) { return holds(rows, part); });
    }

    auto live(this auto& self [[clang::lifetimebound]], const display::Rows& rows [[clang::lifetimebound]]) {
        return self.grips_ | std::views::filter([&rows](const Defined_grip& grip) { return holds(rows, grip.part()); });
    }

    auto stale(const display::Rows& rows) const -> bool { return !std::ranges::equal(grips_ | std::views::transform(&Defined_grip::part), holds_of(rows)); }

    auto place(display::List& list, display::Clock::time_point now) -> void {
        const display::Evaluation& evaluation = display::viewless(list, now);
        for (Defined_grip& grip : live(list.rows)) {
            grip.m_base_point = evaluation.placements[grip.part()].origin;
            grip.SetPoint(grip.m_base_point);
        }
        revision_ = list.revision;
    }

    static auto renew(const std::weak_ptr<Defined_grips* const>& self, display::Clock::time_point now) -> void {
        const std::shared_ptr<Defined_grips* const> alive = self.lock();
        if (alive == nullptr) {
            return;
        }
        const Defined_grips& grips = **alive;
        const std::optional<display::List_access> shown = grips.access();
        if (shown && grips.m_owner_object != nullptr && grips.held_.empty() && grips.stale(shown->list->rows)
            && grips::enable(*grips.m_owner_object, grips.display_, grips.list_, grips.m_grips_id, grips.inputs_, grips.drop_, now, grips.token_)) {
            display::redraw(*shown->list);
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

    // --- [LIFETIME]

    std::weak_ptr<display::State> display_;
    rasm_rhino_handle list_;
    std::optional<std::uint32_t> inputs_;
    Drop drop_;
    std::deque<Defined_grip> grips_;
    std::vector<input::Hold> held_;
    std::uint64_t revision_{};
    std::uint64_t token_{};
    std::shared_ptr<Defined_grips* const> self_{std::make_shared<Defined_grips* const>(this)};

public:
    Defined_grips(std::weak_ptr<display::State> display, rasm_rhino_handle list, const ON_UUID& id, std::optional<std::uint32_t> inputs, Drop drop, display::Clock::time_point now, std::uint64_t token)
        : CRhinoObjectGrips{CRhinoGripObject::custom_grip}, display_{std::move(display)}, list_{list}, inputs_{inputs}, drop_{std::move(drop)}, token_{token} {
        m_grips_id = id;
        if (const std::optional<display::List_access> shown = access()) {
            for (const std::uint32_t part : holds_of(shown->list->rows)) {
                m_grip_list.Append(&grips_.emplace_back(*this, m_grip_list.Count(), part));
            }
            place(*shown->list, now);
        }
        if (token_ != 0U) {
            if (const std::shared_ptr<Enabler_slot> slot = slot_for(m_grips_id); slot != nullptr && slot->state) {
                slot->state->register_grips(*this, token_);
            }
        }
    }

    ~Defined_grips() override {
        const display::Clock::time_point now = display::Clock::now();
        contain([&] {
            if (token_ != 0U) {
                if (const std::shared_ptr<Enabler_slot> slot = slot_for(m_grips_id); slot != nullptr && slot->state) {
                    slot->state->unregister_grips(*this);
                }
            }
            cancel(now);
        });
    }

    static auto enable(const CRhinoObject& object, const Grip_owner& owner, const ON_UUID& id, display::Clock::time_point now) -> std::expected<std::reference_wrapper<CRhinoObjectGrips>, Refusal> {
        return grips::enable(
            object,
            owner.display,
            owner.list,
            id,
            std::nullopt,
            [](display::List& list, input::Hold held, display::Clock::time_point at) {
                void* replacement = nullptr;
                return input::drop(list, std::move(held), at, replacement) ? std::unique_ptr<CRhinoObject>{static_cast<CRhinoObject*>(replacement)} : nullptr;
            },
            now,
            owner.token);
    }

    // --- [DRAWING]

    auto Draw(CRhinoDrawGripsSettings& settings) -> void override {
        const display::Clock::time_point now = display::Clock::now();
        contain([&] {
            if (const std::optional<display::List_access> shown = access()) {
                for (const Defined_grip& grip : live(shown->list->rows)) {
                    const CRhinoGripStatus* const status = settings.m_grip_status.At(grip.m_grip_index);
                    display::mark(*shown->list, grip.part(), status == nullptr ? display::Mark_state{} : display::Mark_state{.selected = status->m_bHighlighted, .locked = status->m_bLocked});
                }
                display::draw(*shown->list, *shown->state, settings.m_dp, {.inputs = inputs_}, now);
            }
        });
    }

    // --- [DRAGGING]

    auto begin(const Defined_grip& grip, const CRhinoGetPoint& getter, display::Clock::time_point now) -> std::optional<const input::Settings&> {
        cancel(now);
        const std::optional<display::List_access> shown = access();
        if (const std::optional<const CRhinoViewport&> viewport = viewport_of(getter); shown && viewport && holds(shown->list->rows, grip.part())) {
            press(shown->list, grip.part(), *viewport, input::pointer_at(*viewport, grip.GripLocation(), getter, now));
        }
        return held_.empty() || !held_.front().drag ? std::nullopt : std::optional<const input::Settings&>{held_.front().drag->settings};
    }

    auto Reset() -> void override {
        const display::Clock::time_point now = display::Clock::now();
        contain([this, now] {
            cancel(now);
            CRhinoObjectGrips::Reset();
        });
    }

    auto ResetMeshes() -> void override {
        const display::Clock::time_point now = display::Clock::now();
        contain([this, now] {
            cancel(now);
            CRhinoObjectGrips::ResetMeshes();
        });
    }

    auto NewObject() -> CRhinoObject* override {
        const display::Clock::time_point now = display::Clock::now();
        return contain(std::unique_ptr<CRhinoObject>{}, [this, now] -> std::unique_ptr<CRhinoObject> { return finish_new_object(now); }).release();
    }

private:
    auto finish_new_object(display::Clock::time_point now) -> std::unique_ptr<CRhinoObject> {
        const std::optional<display::List_access> shown = access();
        if (!shown) {
            return nullptr;
        }
        if (m_bNewLocation) {
            follow(shown->list, now);
        }
        std::vector<input::Hold> ended = std::exchange(held_, {});
        if (ended.empty()) {
            return nullptr;
        }
        input::Hold primary = std::move(ended.front());
        for (input::Hold& extra : ended | std::views::drop(1)) {
            extra.lowering.stop();
            for (const auto [component, increment] : extra.increments) {
                primary.increments.try_emplace(component, increment);
            }
        }
        return drop_(*shown->list, std::move(primary), now);
    }

    auto document() const -> std::optional<const CRhinoDoc&> { return borrowed<const CRhinoDoc>(m_owner_object == nullptr ? nullptr : m_owner_object->Document()); }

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

    auto follow(const std::shared_ptr<display::List>& list, display::Clock::time_point now) -> void {
        const std::optional<const CRhinoGetPoint&> getter = borrowed<const CRhinoGetPoint>(document().transform(&CRhinoDoc::InGetPoint).value_or(nullptr));
        const std::optional<const CRhinoViewport&> viewport = viewport_of(getter);
        if (!viewport) {
            return;
        }
        m_bNewLocation = false;
        const auto moved = live(list->rows) | std::views::filter(&Defined_grip::GripMoved) | std::ranges::to<std::vector<std::reference_wrapper<const Defined_grip>>>();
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

    auto cancel(display::Clock::time_point now) -> void {
        std::vector<input::Hold> ended = std::exchange(held_, {});
        if (ended.empty()) {
            return;
        }
        if (const std::optional<display::List_access> shown = access()) {
            if (ended.front().drag) {
                for (auto&& [value, initial] : std::views::zip(shown->list->values, ended.front().drag->base.values)) {
                    value.initial = initial.initial;
                }
            }
            for (input::Hold& extra : ended | std::views::drop(1)) {
                extra.lowering.stop();
            }
            input::cancel(*shown->list, std::move(ended.front()), now);
        } else {
            for (input::Hold& hold : ended) {
                hold.lowering.stop();
            }
        }
    }
};

Defined_grip::Defined_grip(Defined_grips& owner, int index, std::uint32_t part)
    : owner_{owner}, part_{part} {
    m_grip_owner = &owner;
    m_grip_index = index;
}

auto Defined_grip::AddDragConstraints(CRhinoGetPoint& getter) const -> bool {
    const display::Clock::time_point now = display::Clock::now();
    return contain(false, [this, &getter, now] {
        return owner_.begin(*this, getter, now)
            .transform([&getter](const input::Settings& settings) {
                input::apply(settings, getter);
                return true;
            })
            .value_or(false);
    });
}

auto Defined_grip::Pick(const CRhinoPickContext& context, CRhinoObjRefArray& picked) const -> int {
    return contain(0, [this, &context, &picked] {
        if (context.m_pick_style != CRhinoPickContext::point_pick) {
            return CRhinoGripObject::Pick(context, picked);
        }
        const std::optional<display::List_access> shown = owner_.access();
        return shown && Defined_grips::holds(shown->list->rows, part_)
                   ? display::pick(*this, *shown->list, context, {.inputs = input::hold_inputs, .parts = rasm_rhino_range{.first = part_, .count = 1U}}, picked)
                   : 0;
    });
}

class Grips_host final : public display::Host {
public:
    Grips_host(Grip_owner owner, std::weak_ptr<State> grips) noexcept
        : display::Host{owner.list}, owner_{std::move(owner)}, grips_{std::move(grips)} {}

    ~Grips_host() override {
        contain([this] {
            const std::shared_ptr<State> grips = grips_.lock();
            if (grips == nullptr) {
                return;
            }
            if (const CRhinoObject* const object = CRhinoObject::FromId(owner_.document, owner_.object);
                object != nullptr && object->m_grips != nullptr && grips->owns_grips(*object->m_grips, owner_.token)) {
                const_cast<CRhinoObject&>(*object).EnableGrips(false);
            }
            grips->release(owner_);
        });
    }

    auto shows(const CRhinoViewport& viewport) const -> bool override {
        return contain(false, [this, &viewport] {
            const CRhinoObject* const object = viewport.DocumentRuntimeSerialNumber() == owner_.document ? CRhinoObject::FromId(owner_.document, owner_.object) : nullptr;
            return object != nullptr && object->GripsOn() != 0 && object->IsActiveInViewport(viewport);
        });
    }

private:
    Grip_owner owner_;
    std::weak_ptr<State> grips_;
};

class Enabler final : public CRhinoGripsEnabler {
public:
    Enabler(const ON_UUID& id, std::shared_ptr<Enabler_slot> slot)
        : slot_{std::move(slot)} {
        m_grips_id = id;
    }

    Enabler(const Enabler&) = delete("Rhino's grips enabler list holds each enabler by address");
    Enabler(Enabler&&) = delete("Rhino's grips enabler list holds each enabler by address");
    auto operator=(const Enabler&) -> Enabler& = delete("Rhino's grips enabler list holds each enabler by address");
    auto operator=(Enabler&&) -> Enabler& = delete("Rhino's grips enabler list holds each enabler by address");
    ~Enabler() override = default;

    auto TurnOnGrips(CRhinoObject* object) const -> void override;

private:
    std::shared_ptr<Enabler_slot> slot_;
};

auto Enabler::TurnOnGrips(CRhinoObject* object) const -> void {
    const display::Clock::time_point now = display::Clock::now();
    contain([&] {
        const std::optional<const Grip_owner&> owner = object != nullptr && slot_->state ? slot_->state->find(*object) : std::nullopt;
        if (object != nullptr && !(owner && Defined_grips::enable(*object, *owner, m_grips_id, now))) {
            object->EnableGrips(true);
        }
    });
}

}

State::State(const ON_UUID& product)
    : id_{product}, slot_{slot_for(product)} {
    slot_->state.emplace(*this);
    if (RhinoApp().FindGripsEnabler(id_) == nullptr) {
        auto made = std::make_unique<Enabler>(id_, slot_);
        if (RhinoApp().RegisterGripsEnabler(made.get())) {
            slot_->registered = made.release() != nullptr;
        }
    }
}

State::~State() { slot_->state.reset(); }

auto State::find(const CRhinoObject& object) const -> std::optional<const Grip_owner&> {
    const auto found = std::ranges::find_if(
        owners_, [document = object.DocumentRuntimeSerialNumber(), id = object.ModelObjectId()](const Grip_owner& owner) { return owner.document == document && owner.object == id; });
    return found == owners_.end() ? std::nullopt : std::optional<const Grip_owner&>{*found};
}

auto State::add(Grip_owner owner) -> void {
    std::erase_if(owners_, [&owner](const Grip_owner& held) { return held.document == owner.document && held.object == owner.object; });
    owners_.push_back(std::move(owner));
}

auto State::release(const Grip_owner& owner) noexcept -> void {
    std::erase_if(owners_, [&owner](const Grip_owner& held) { return held.document == owner.document && held.object == owner.object && held.token == owner.token; });
}

auto State::register_grips(const CRhinoObjectGrips& grips, std::uint64_t token) -> void {
    unregister_grips(grips);
    active_.push_back({.address = std::bit_cast<std::uintptr_t>(&grips), .token = token});
}

auto State::unregister_grips(const CRhinoObjectGrips& grips) noexcept -> void {
    const auto address = std::bit_cast<std::uintptr_t>(&grips);
    std::erase_if(active_, [address](const Active_grips& held) { return held.address == address; });
}

auto State::owns_grips(const CRhinoObjectGrips& grips, std::uint64_t token) const noexcept -> bool {
    const auto address = std::bit_cast<std::uintptr_t>(&grips);
    return std::ranges::any_of(active_, [address, token](const Active_grips& held) { return held.address == address && held.token == token; });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto enable(const CRhinoObject& object,
            std::weak_ptr<display::State> display,
            rasm_rhino_handle list,
            const ON_UUID& id,
            std::optional<std::uint32_t> inputs,
            Drop drop,
            display::Clock::time_point now,
            std::uint64_t token) -> std::expected<std::reference_wrapper<CRhinoObjectGrips>, Refusal> {
    std::unique_ptr<CRhinoObjectGrips> grips = std::make_unique<Defined_grips>(std::move(display), list, id, inputs, std::move(drop), now, token);
    return require(const_cast<CRhinoObject&>(object).EnableCustomGrips(grips.get()), Refusal::declined).transform([&grips] { return std::ref(*grips.release()); });
}

namespace {

auto attach_grips(rasm_rhino_session& session, rasm_rhino_handle list, const CRhinoObject& found, display::Clock::time_point now) -> std::expected<rasm_rhino_handle, Refusal> {
    const Grip_owner owner{
        .display = session.display,
        .list = list,
        .document = found.DocumentRuntimeSerialNumber(),
        .object = found.ModelObjectId(),
        .token = session.grips->allocate_token(),
    };
    return add_host(*session.display, [&](rasm_rhino_handle) {
        session.grips->reserve_owner();
        auto grips_host = std::make_unique<Grips_host>(owner, session.grips);
        return Defined_grips::enable(found, owner, session.grips->id(), now).transform([&](CRhinoObjectGrips&) {
            session.grips->add(owner);
            return std::unique_ptr<display::Host>{std::move(grips_host)};
        });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_grips_enable(rasm_rhino_session* session, rasm_rhino_handle list, rasm_rhino_object object, rasm_rhino_handle* host) noexcept {
    const display::Clock::time_point now = display::Clock::now();
    return boundary(borrowed(host), [session, list, object, now] {
        return present(session, Refusal::invalid).and_then([list, object, now](rasm_rhino_session& held) {
            return build_from([&held, list, now](const std::shared_ptr<display::List>&, const CRhinoObject& found) { return attach_grips(held, list, found, now); },
                              held.display->lists.find(list),
                              object_of(object));
        });
    });
}

}
