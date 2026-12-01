#pragma once

#include <concepts>
#include <cstdint>
#include <deque>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <utility>
#include <vector>

#include "rhino/display/drawing.h"
#include "rhino/display/drawing.hpp"
#include "rhino/grips/state.hpp"
#include "rhino/input/parameters.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/status.hpp"
#include "rhino/widgets/widgets.h"

namespace rasm::rhino::widgets {

// --- [CONSTANTS] -----------------------------------------------------------------------

inline constexpr std::uint32_t body_inputs = ~(1U << static_cast<std::uint32_t>(RasmRhinoInputKindHold));

inline constexpr std::uint32_t entered_inputs = (1U << static_cast<std::uint32_t>(RasmRhinoInputKindHold)) | (1U << static_cast<std::uint32_t>(RasmRhinoInputKindChoose));

inline constexpr std::uint32_t frame_components = 9U;

// --- [MODELS] --------------------------------------------------------------------------

class State;

struct Residence {
    std::weak_ptr<display::State> display;
    std::weak_ptr<State> widgets;
    RasmRhinoHandle list;
    std::vector<ON_UUID> associated;
    std::optional<std::uint32_t> frame;
    ON_UUID grips;
    ON_UUID object;
    unsigned int document;
    bool follows;
    bool hosted;
};

struct Pending {
    std::shared_ptr<Residence> residence;
    std::uint32_t part;
};

struct Dropped {
    ON_UUID source;
    std::vector<input::Held> held;
};

// --- [SERVICES] ------------------------------------------------------------------------

class State {
public:
    explicit State(const ON_UUID& product);
    State(const State&) = delete("objects of the document read the names this state interns by address");
    State(State&&) = delete("objects of the document read the names this state interns by address");
    auto operator=(const State&) -> State& = delete("objects of the document read the names this state interns by address");
    auto operator=(State&&) -> State& = delete("objects of the document read the names this state interns by address");
    ~State();

    [[nodiscard]] auto widget() const noexcept -> const ON_ClassId& { return widget_; }

    [[nodiscard]] auto geometry() const noexcept -> const ON_ClassId& { return geometry_; }

    [[nodiscard]] auto phantom() const noexcept -> const ON_ClassId& { return phantom_; }

    [[nodiscard]] auto intern(const ON_wString& name) [[clang::lifetimebound]] -> const wchar_t*;

    [[nodiscard]] auto edit(std::shared_ptr<Residence> residence, std::uint32_t part) -> ON_wString;

    [[nodiscard]] auto take() noexcept -> std::optional<Pending> { return std::exchange(pending_, std::nullopt); }

private:
    ON_UUID product_;
    std::reference_wrapper<const ON_ClassId> widget_;
    std::reference_wrapper<const ON_ClassId> geometry_;
    std::reference_wrapper<const ON_ClassId> phantom_;
    std::deque<ON_wString> names_;
    std::optional<Pending> pending_;
};

class Resident final : public display::Host {
public:
    explicit Resident(std::shared_ptr<Residence> residence) noexcept
        : display::Host{residence->list}, residence_{std::move(residence)} {}

    Resident(const Resident&) = delete("the host pool holds a host by address");
    Resident(Resident&&) = delete("the host pool holds a host by address");
    auto operator=(const Resident&) -> Resident& = delete("the host pool holds a host by address");
    auto operator=(Resident&&) -> Resident& = delete("the host pool holds a host by address");
    ~Resident() override;

    auto shows(const CRhinoViewport& viewport) const -> bool override;

    auto extends(const CRhinoViewport&) const -> bool override { return false; }

private:
    std::shared_ptr<Residence> residence_;
};

template <std::derived_from<CRhinoObject> Base>
class DefinedObject : public Base {
public:
    template <typename... Arguments>
        requires std::constructible_from<Base, Arguments...>
    DefinedObject(std::shared_ptr<Residence> residence, const ON_ClassId& identity, Arguments&&... arguments)
        : Base{std::forward<Arguments>(arguments)...}, residence_{std::move(residence)}, identity_{identity} {}

    DefinedObject(const DefinedObject& other)
        : Base{}, residence_{other.residence_}, identity_{other.identity_} {
        Base::operator=(other);
    }

    DefinedObject(DefinedObject&&) = delete("Rhino duplicates document objects through Internal_DeepCopy alone");
    auto operator=(const DefinedObject&) -> DefinedObject& = delete("document objects copy through CopyFrom, which tests the class identity first");
    auto operator=(DefinedObject&&) -> DefinedObject& = delete("document objects copy through CopyFrom, which tests the class identity first");
    ~DefinedObject() override = default;

    // --- [IDENTITY]

    auto ClassId() const -> const ON_ClassId* override { return &identity_.get(); }

    auto CopyFrom(const ON_Object* source) -> bool override {
        if (source == nullptr || !source->IsKindOf(&identity_.get())) {
            return false;
        }
        const auto& other = static_cast<const DefinedObject&>(*source);
        Base::operator=(other);
        residence_ = other.residence_;
        return true;
    }

    auto ShortDescription(bool plural) const -> const wchar_t* override {
        const std::optional<grips::Shown> shown = this->shown();
        const std::shared_ptr<State> widgets = residence_->widgets.lock();
        const RasmRhinoRange name = shown ? (plural ? shown->list->rows.plural : shown->list->rows.singular) : RasmRhinoRange{};
        return widgets != nullptr && name.count != 0U ? widgets->intern(display::text_of(shown->list->rows, name)) : L"";
    }

    // --- [DISPLAY]

    auto Draw(CRhinoDisplayPipeline& pipeline) const -> void override {
        if (const std::optional<grips::Shown> shown = this->shown()) {
            display::List& list = *shown->list;
            const std::uint32_t inputs = inputs_of();
            for (const std::uint32_t part :
                 std::views::indices(static_cast<std::uint32_t>(list.rows.parts.size())) | std::views::filter([&](std::uint32_t index) { return takes(list, inputs, index); })) {
                display::mark(list, part, {.selected = this->IsSelected() != 0, .locked = false});
            }
            display::draw(list, *shown->state, pipeline, selection_of(list));
        }
    }

    auto BoundingBox() const -> ON_BoundingBox override {
        const std::optional<grips::Shown> shown = this->shown();
        return shown ? display::bounds_of(*shown->list, std::nullopt) : ON_BoundingBox::EmptyBoundingBox;
    }

    auto BoundingBox(const CRhinoViewport* viewport) const -> ON_BoundingBox override {
        const std::optional<grips::Shown> shown = this->shown();
        return shown ? display::bounds_of(*shown->list, viewport == nullptr ? std::nullopt : std::optional<const CRhinoViewport&>{*viewport}) : ON_BoundingBox::EmptyBoundingBox;
    }

    // --- [SELECTION]

    auto Pick(const CRhinoPickContext& context, CRhinoObjRefArray& picked) const -> int override {
        const std::optional<grips::Shown> shown = this->shown();
        bool inside = false;
        if (!shown || !context.PickBox(display::bounds_of(*shown->list, std::nullopt), &inside)) {
            return 0;
        }
        switch (context.m_pick_style) {
        case CRhinoPickContext::no_pick:
            return 0;
        case CRhinoPickContext::point_pick:
            return grips::pick(*this, *shown->list, context, selection_of(*shown->list), picked);
        case CRhinoPickContext::window_pick:
        case CRhinoPickContext::crossing_pick:
            if (context.m_pick_style == CRhinoPickContext::window_pick && !inside) {
                return 0;
            }
            picked.Append(CRhinoObjRef{this, context});
            return 1;
        }
        __builtin_verbose_trap("rasm-rhino", "a pick style past its cases reached a resident object");
    }

    auto OnDoubleClick(const CRhinoDoubleClickContext& context) const -> ON_wString override {
        const std::optional<grips::Shown> shown = this->shown();
        const std::shared_ptr<State> widgets = residence_->widgets.lock();
        const CRhinoPickContext* const pick = context.PickContext();
        const std::optional<display::Hit> hit =
            shown && pick != nullptr
                ? grips::hit_of(
                      *shown->list,
                      *pick,
                      {.port = std::nullopt, .inputs = entered_inputs, .parts = {.first = 0U, .count = static_cast<std::uint32_t>(shown->list->rows.parts.size())}, .depth = display::Depth::Every})
                : std::nullopt;
        return hit && widgets != nullptr ? widgets->edit(residence_, hit->part) : ON_wString{};
    }

    auto SnapTo(const CRhinoSnapContext& context, CRhinoSnapEvent& event) const -> bool override {
        const std::optional<grips::Shown> shown = this->shown();
        const CRhinoViewport* const viewport = context.m_view != nullptr ? &context.m_view->ActiveViewport() : CRhinoViewport::FromViewportId(context.m_snap_viewport_id);
        if (!shown || viewport == nullptr) {
            return false;
        }
        const display::List& list = *shown->list;
        const auto evaluation = std::ranges::find(shown->list->evaluations, viewport->RuntimeSerialNumber(), &display::Evaluation::viewport);
        const std::uint32_t inputs = inputs_of();
        const auto snapping = [&](std::uint32_t part) { return evaluation->placements[part].visible && takes(list, inputs, part); };
        return evaluation != shown->list->evaluations.end()
               && std::ranges::fold_left(std::views::indices(static_cast<std::uint32_t>(list.rows.parts.size())) | std::views::filter(snapping), false, [&](bool snapped, std::uint32_t part) {
                      const RasmRhinoRange primitives = list.rows.parts[part].primitives;
                      return std::ranges::fold_left(std::views::iota(primitives.first, primitives.first + primitives.count),
                                                    false,
                                                    [&](bool held, std::uint32_t primitive) { return display::snap(list, *evaluation, primitive, *this, context, event) || held; })
                             || snapped;
                  });
    }

    // --- [GRIPS]

    auto EnableGrips(bool enabled) -> void override;

    [[nodiscard]] auto candidate(display::List& list, std::vector<input::Held> held) const -> CRhinoObject*;

protected:
    // --- [DOCUMENT]

    auto AddToDocNotification() -> void override;

    // --- [RESIDENCE]

    auto InternalVirtual_IsSelectable(bool selection, bool grips, bool locking, bool visibility) const -> bool override {
        return shown().has_value() && Base::InternalVirtual_IsSelectable(selection, grips, locking, visibility);
    }

    [[nodiscard]] auto shown() const -> std::optional<grips::Shown> { return grips::shown_of(residence_->display, residence_->list); }

    [[nodiscard]] auto residence() const noexcept -> const std::shared_ptr<Residence>& { return residence_; }

    [[nodiscard]] auto identity() const noexcept -> const ON_ClassId& { return identity_; }

private:
    std::shared_ptr<Residence> residence_;
    std::reference_wrapper<const ON_ClassId> identity_;
    std::optional<Dropped> dropped_;

    static auto takes(const display::List& list, std::uint32_t inputs, std::uint32_t part) noexcept -> bool {
        return ((inputs >> static_cast<std::uint32_t>(list.rows.parts[part].input.kind)) & 1U) != 0U;
    }

    [[nodiscard]] auto inputs_of() const -> std::uint32_t { return this->m_grips != nullptr && this->m_grips->IsCustom(residence_->grips) ? body_inputs : ~0U; }

    [[nodiscard]] auto selection_of(const display::List& list) const -> display::Selection {
        return {.port = std::nullopt, .inputs = inputs_of(), .parts = {.first = 0U, .count = static_cast<std::uint32_t>(list.rows.parts.size())}, .depth = display::Depth::Every};
    }
};

class DefinedWidgetGeometry final : public CRhinoWidgetGeometry {
public:
    explicit DefinedWidgetGeometry(const ON_ClassId& identity) noexcept
        : identity_{identity} {}

    DefinedWidgetGeometry(const DefinedWidgetGeometry& other)
        : CRhinoWidgetGeometry{other}, identity_{other.identity_} {}

    DefinedWidgetGeometry(DefinedWidgetGeometry&&) = delete("Rhino duplicates widget geometry through Internal_DeepCopy alone");
    auto operator=(const DefinedWidgetGeometry&) -> DefinedWidgetGeometry& = delete("widget geometry copies through Internal_DeepCopy alone");
    auto operator=(DefinedWidgetGeometry&&) -> DefinedWidgetGeometry& = delete("widget geometry copies through Internal_DeepCopy alone");
    ~DefinedWidgetGeometry() override = default;

    auto ClassId() const -> const ON_ClassId* override { return &identity_.get(); }

    auto AddToDrawCache(IRhWidgetDrawCache&, const ON_Xform&, const UUID&) -> bool override { return true; }

private:
    std::reference_wrapper<const ON_ClassId> identity_;

    auto Internal_DeepCopy() const -> ON_Object* override { return std::make_unique<DefinedWidgetGeometry>(*this).release(); }
};

class DefinedWidget final : public DefinedObject<CRhinoWidget> {
public:
    DefinedWidget(std::shared_ptr<Residence> residence, const ON_ClassId& identity, const ON_ClassId& geometry)
        : DefinedObject{std::move(residence), identity}, geometry_{geometry} {}

    DefinedWidget(const DefinedWidget& other)
        : DefinedObject{other}, geometry_{other.geometry_} {}

    DefinedWidget(DefinedWidget&&) = delete("Rhino duplicates widgets through Internal_DeepCopy alone");
    auto operator=(const DefinedWidget&) -> DefinedWidget& = delete("widgets copy through CopyFrom, which tests the class identity first");
    auto operator=(DefinedWidget&&) -> DefinedWidget& = delete("widgets copy through CopyFrom, which tests the class identity first");
    ~DefinedWidget() override = default;

    // --- [ASSOCIATION]

    auto IsAssociatedWithObject(const CRhinoObject& object) const -> bool override { return std::ranges::contains(residence()->associated, object.ModelObjectId()); }

    auto MovesWithAssociatedObjects() const -> bool override { return residence()->follows; }

    // --- [TRANSFORMS]

    auto VetoTransformObject(CRhinoDoc&, bool deletes, bool, bool) const -> bool override { return !deletes; }

    auto ApplyTransformation(const ON_Xform& xform) -> void override;

    auto GetXformTrans(ON_Xform& frame) const -> bool override {
        frame = ON_Xform::IdentityTransformation;
        return true;
    }

    auto GumballHack(const CRhinoDoc& document, CRhinoGumball& gumball, bool aligned) const -> bool override;

    // --- [DOCUMENT]

    auto OnWidgetDeleted() -> void override { deleted_ = true; }

    // --- [GEOMETRY]

    auto NewGeometry() const -> CRhinoWidgetGeometry* override { return std::make_unique<DefinedWidgetGeometry>(geometry_).release(); }

    auto NewGeometryForMovedGrip(const CRhinoWidgetGrip&) const -> CRhinoWidgetGeometry* override { return nullptr; }

    auto SetGeometryWhenGripDropped(CRhinoWidgetGeometry&, bool) -> void override {}

    auto GetGripPoints(ON_3dPointArray&) const -> void override {}

    auto AddToDrawCache(CRhinoWidgetGeometry&) -> void override {}

    auto DrawFeedback(const ON_Xform&, CRhinoDisplayPipeline&) const -> void override {}

    auto UpdateFeedbackManager(const CRhinoWidgetGeometry&, const ON_Xform&) const -> void override {}

protected:
    auto AddToDocNotification() -> void override;
    auto DeleteFromDocNotification() -> void override;

private:
    std::reference_wrapper<const ON_ClassId> geometry_;
    bool deleted_{false};

    auto Internal_DeepCopy() const -> ON_Object* override { return std::make_unique<DefinedWidget>(*this).release(); }
};

class DefinedPhantomObject final : public DefinedObject<CRhinoPhantomObject> {
public:
    using DefinedObject::DefinedObject;

    DefinedPhantomObject(const DefinedPhantomObject& other) = default;
    DefinedPhantomObject(DefinedPhantomObject&&) = delete("Rhino duplicates phantoms through Internal_DeepCopy alone");
    auto operator=(const DefinedPhantomObject&) -> DefinedPhantomObject& = delete("phantoms copy through CopyFrom, which tests the class identity first");
    auto operator=(DefinedPhantomObject&&) -> DefinedPhantomObject& = delete("phantoms copy through CopyFrom, which tests the class identity first");
    ~DefinedPhantomObject() override = default;

protected:
    auto DeleteFromDocNotification() -> void override;

private:
    auto Internal_DeepCopy() const -> ON_Object* override { return std::make_unique<DefinedPhantomObject>(*this).release(); }
};

extern template class DefinedObject<CRhinoWidget>;
extern template class DefinedObject<CRhinoPhantomObject>;

// --- [OPERATIONS] ----------------------------------------------------------------------

using Insert = auto (*)(CRhinoDoc& document, const std::shared_ptr<Residence>& residence, const State& widgets) -> std::expected<ON_UUID, Refusal>;

auto attach(RasmRhinoSession& session, RasmRhinoHandle list, const RasmRhinoResident& resident, Insert insert) -> std::expected<RasmRhinoHandle, Refusal>;

auto post(std::function<void()> work) -> void;

auto raise_removal(const std::shared_ptr<Residence>& residence) -> void;

}
