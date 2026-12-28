#include "widgets.hpp"

#include <boost/scope/scope_exit.hpp>

#include <algorithm>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <cwctype>
#include <expected>
#include <flat_map>
#include <format>
#include <functional>
#include <map>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "attachments.h"
#include "attachments.hpp"
#include "grips.hpp"
#include "interactions.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/buffers.h"
#include "rhino/values/callbacks.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.hpp"
#include "rhino/values/identities.h"
#include "rhino/values/identities.hpp"
#include "rhino/values/registrations.hpp"
#include "rhino/widgets/drawing/evaluations.hpp"
#include "rhino/widgets/drawing/formats.hpp"
#include "rhino/widgets/drawing/model.hpp"
#include "rhino/widgets/interaction/solvers.hpp"
#include "rhino/widgets/interaction/transforms.hpp"
#include "rhino/widgets/lists.h"

namespace rhino::widgets::hosts {

// --- [TYPES] ---------------------------------------------------------------------------

// --- [BINDINGS]

namespace {

enum class Membership : std::uint8_t { attached, detached, removed, released };

struct Transform_event {
    ON_Xform xform;
    std::optional<unsigned int> getter{};

    auto operator==(const Transform_event&) const -> bool = default;
};

struct Transforms {
    std::vector<Transform_event> queued;
    std::optional<Transform_event> feedback;
    bool delivering{};
};

struct Departure {
    int selected;
    bool edited;
    std::optional<CRhinoCopyGripsHelper> grips{};
};

}

struct Object_binding {
    std::weak_ptr<drawing::Scene> display;
    std::weak_ptr<Widgets> widgets;
    std::weak_ptr<Grips> registry;
    ON_UuidList associated;
    std::flat_map<unsigned int, std::reference_wrapper<CRhinoObject>> members{};
    Transforms transforms{};
    std::optional<Departure> departure{};
    ON_UUID grips;
    ON_UUID object;
    rhino_handle list;
    rhino_handle host;
    unsigned int document;
    Membership membership{Membership::attached};
    bool follows;
    bool deletable;
    bool editing{};

    auto hosted() const -> bool { return membership != Membership::released; }

    auto live() const -> bool { return membership == Membership::attached || membership == Membership::detached; }

    auto owns(const CRhinoObject& candidate) const -> bool { return candidate.DocumentRuntimeSerialNumber() == document && (ON_UuidIsNil(object) || object == candidate.ModelObjectId()); }

    template <std::invocable Work>
    auto edit(Work perform) -> std::invoke_result_t<Work> {
        const bool prior = std::exchange(editing, true);
        const auto restored = boost::scope::make_scope_exit([this, prior] noexcept { editing = prior; });
        return std::invoke(std::move(perform));
    }
};

namespace {

auto hosted_list(const Object_binding& binding) -> std::optional<drawing::List_access> { return binding.hosted() ? drawing::access_of(binding.display, binding.list) : std::nullopt; }

auto active_object(const Object_binding& binding) -> std::optional<CRhinoObject&> {
    return values::borrowed(CRhinoObject::FromId(binding.document, binding.object)).and_then([&binding](const CRhinoObject& object) {
        const auto member = binding.members.find(object.RuntimeSerialNumber());
        return member == binding.members.end() ? std::nullopt : std::optional<CRhinoObject&>{member->second.get()};
    });
}

// --- [EVENTS]

auto raise(Object_binding& binding, rhino_display_event_kind kind, const ON_Xform& xform) -> void {
    std::ranges::for_each(hosted_list(binding), [&](const drawing::List_access& shown) {
        const auto send = [&] { interaction::notify(*shown.list, {.xform = xform, .object = {.document = binding.document, .id = std::bit_cast<rhino_uuid>(binding.object)}, .kind = kind}); };
        kind == rhino_display_event_kind_transformed ? binding.edit(send) : send();
    });
}

auto publish_transforms(const std::weak_ptr<Object_binding>& held) -> void {
    const auto live = held.lock();
    std::ranges::for_each(values::borrowed(live.get()), [](Object_binding& binding) {
        auto& state = binding.transforms;
        const bool previous = std::exchange(state.delivering, true);
        const auto restored = boost::scope::make_scope_exit([&state, previous] noexcept { state.delivering = previous; });
        std::ranges::for_each(std::exchange(state.queued, {}),
            [&binding](const Transform_event& event) { raise(binding, event.getter ? rhino_display_event_kind_transforming : rhino_display_event_kind_transformed, event.xform); });
    });
}

auto queue_transform(std::shared_ptr<Object_binding> binding, const Transform_event& event) -> void {
    auto& state = binding->transforms;
    const auto enqueue = [&] {
        const bool first = state.queued.empty();
        const bool replaces = event.getter && !first && state.queued.back().getter == event.getter;
        (replaces ? state.queued.back() : state.queued.emplace_back()) = event;
        state.feedback = event.getter ? std::optional{event} : std::nullopt;
        return first || (!event.getter && !state.delivering) ? std::optional{std::weak_ptr{binding}} : std::nullopt;
    };
    const auto ready = state.feedback == event ? std::nullopt : enqueue();
    std::ranges::for_each(
        ready, [&](const std::weak_ptr<Object_binding>& held) { event.getter || state.delivering ? values::post(std::bind_front(publish_transforms, held)) : publish_transforms(held); });
}

constexpr values::Correspondence departures{
    values::Row{.encoded = rhino_display_event_kind_detached, .decoded = Membership::detached}, values::Row{.encoded = rhino_display_event_kind_removed, .decoded = Membership::removed}
};

auto reconcile(const std::weak_ptr<Object_binding>& held) -> void {
    const auto live = held.lock();
    const auto hosted = values::borrowed(live.get()).and_then([](Object_binding& bound) { return values::borrowed(bound.live() ? &bound : nullptr); });
    std::ranges::for_each(hosted, [](Object_binding& bound) {
        const bool edited = bound.departure.transform([](Departure& left) { return std::exchange(left.edited, false); }).value_or(false);
        const Membership next = active_object(bound) ? Membership::attached : bound.members.empty() || edited ? Membership::removed : Membership::detached;
        const Membership previous = std::exchange(bound.membership, next);
        const auto left = next == previous ? std::nullopt : departures.encode(next);
        std::ranges::for_each(left, [&bound](rhino_display_event_kind kind) {
            bound.transforms.feedback.reset();
            raise(bound, kind, ON_Xform::IdentityTransformation);
        });
    });
}

auto restore_added(const std::weak_ptr<Object_binding>& binding, unsigned int serial, bool enable_grips) -> void {
    const auto live = binding.lock();
    const auto active = live && live->hosted() ? active_object(*live) : std::nullopt;
    const auto added = active.and_then([serial](CRhinoObject& object) { return values::borrowed(object.RuntimeSerialNumber() == serial ? &object : nullptr); });
    std::ranges::for_each(added, [&](CRhinoObject& object) {
        auto left = std::exchange(live->departure, std::nullopt);
        const bool gripped = !left || left->grips;
        const auto restore = [&object](CRhinoCopyGripsHelper& saved) {
            saved.RestoreGripStatus(&object);
            return object.GripsOn();
        };
        const auto enable = [&object] {
            object.EnableGrips(true);
            return object.IsSelected();
        };
        const int initial = object.GripsOn();
        const int grips = initial == 0 && left && left->grips ? restore(*left->grips) : initial;
        const int selected = enable_grips && gripped && grips == 0 ? enable() : object.IsSelected();
        const auto persistence = left.and_then([selected](const Departure& departed) { return departed.selected != 0 && selected == 0 ? std::optional{departed.selected == 2} : std::nullopt; });
        std::ranges::for_each(persistence, [&object](bool persistent) { object.Select(true, true, persistent); });
    });
}

// --- [OBJECTS]

class Object_host final : public drawing::Host {
public:
    explicit Object_host(std::shared_ptr<Object_binding> binding) noexcept
        : drawing::Host{binding->list}, binding_{std::move(binding)} {}

    ~Object_host() override {
        values::contain([this] {
            binding_->membership = Membership::released;
            const auto retire = [binding = binding_](drawing::Clock::time_point) {
                const auto document = values::document_of(binding->document);
                const auto purge = [&](CRhinoDoc& doc) {
                    const auto members = binding->members | std::views::keys | std::ranges::to<std::vector>();
                    return std::ranges::fold_left(members, true, [&](bool retired, unsigned int serial) {
                        const auto found = binding->members.find(serial);
                        auto* object = found == binding->members.end() ? nullptr : &found->second.get();
                        const bool removed = object == nullptr || doc.PurgeObject(object);
                        return removed && retired;
                    });
                };
                return !document || document->get().IsClosing() || purge(document->get());
            };
            when_idle(binding_->grips, retire);
        });
    }

    auto attached(const CRhinoViewport& viewport) const -> bool override { return binding_->hosted() && covers(binding_->document, viewport); }

    auto shows(const CRhinoViewport& viewport) const -> bool override {
        return attached(viewport) && values::contain(false, [this, &viewport] {
            return active_object(*binding_).transform([&viewport](const CRhinoObject& object) { return covers(object, viewport); }).value_or(false);
        });
    }

private:
    std::shared_ptr<Object_binding> binding_;
};

template <std::derived_from<ON_Object> Object>
auto duplicate(const Object& object) noexcept -> std::unique_ptr<ON_Object> {
    return values::contain(std::unique_ptr<ON_Object>{}, [&object] -> std::unique_ptr<ON_Object> { return std::make_unique<Object>(object); });
}

template <std::derived_from<CRhinoObject> Base>
class Defined_object : public Base {
public:
    template <typename... Arguments>
    Defined_object(std::shared_ptr<Object_binding> binding, const ON_ClassId& identity, Arguments&&... arguments)
        : Base{std::forward<Arguments>(arguments)...}, binding_{std::move(binding)}, identity_{identity} {}

    Defined_object(const Defined_object& other)
        : Base{}, binding_{other.binding_}, identity_{other.identity_} {
        Base::operator=(other);
    }

    Defined_object(Defined_object&&) = delete("Rhino duplicates document objects through Internal_DeepCopy alone");
    auto operator=(const Defined_object&) -> Defined_object& = delete("document objects copy through CopyFrom, which tests the class identity first");
    auto operator=(Defined_object&&) -> Defined_object& = delete("document objects copy through CopyFrom, which tests the class identity first");

    ~Defined_object() override {
        values::contain([this] {
            const bool erased = binding_->members.erase(this->RuntimeSerialNumber()) != 0U;
            const bool orphaned = erased && binding_->hosted() && binding_->members.empty();
            const auto reconciliation = orphaned ? std::optional{std::bind_front(reconcile, std::weak_ptr{binding_})} : std::nullopt;
            std::ranges::for_each(reconciliation, [](const auto& command) static { values::post(command); });
        });
    }

    auto ClassId() const -> const ON_ClassId* override { return &identity_.get(); }

    auto CopyFrom(const ON_Object* source) -> bool override {
        return values::contain(false, [this, source] {
            return values::borrowed(source != nullptr && source->IsKindOf(&identity_.get()) ? static_cast<const Defined_object*>(source) : nullptr)
                .and_then([this](const Defined_object& other) { return values::borrowed(!member() || binding_ == other.binding_ ? &other : nullptr); })
                .transform([this](const Defined_object& other) {
                    Base::operator=(other);
                    binding_ = other.binding_;
                    return true;
                })
                .value_or(false);
        });
    }

    auto ShortDescription(bool plural) const -> const wchar_t* override {
        const auto interned = values::contain(std::nullopt, [this, plural] -> std::optional<const ON_wString&> {
            const auto shown = access();
            const auto widgets = binding_->widgets.lock();
            const rhino_range name = shown ? (plural ? shown->list->rows->plural : shown->list->rows->singular) : rhino_range{};
            return widgets && name.count != 0U ? values::borrowed(&widgets->intern(drawing::text_of(*shown->list->rows, name))) : std::nullopt;
        });
        return interned ? static_cast<const wchar_t*>(*interned) : L"";
    }

    auto Draw(CRhinoDisplayPipeline& pipeline) const -> void override {
        const drawing::Clock::time_point now = drawing::Clock::now();
        values::contain([&] {
            std::ranges::for_each(access(), [&](const drawing::List_access& shown) {
                drawing::List& list = *shown.list;
                const std::uint32_t inputs = inputs_of();
                const drawing::Mark_state marked{.selected = this->IsSelected() != 0};
                std::ranges::for_each(drawing::indices_of(list.rows->parts) | std::views::filter([&](std::uint32_t index) { return takes(list, inputs, index); }),
                    [&](std::uint32_t part) { drawing::mark(list, part, marked); });
                shown.draw(pipeline, {.inputs = inputs}, now);
            });
        });
    }

    auto BoundingBox() const -> ON_BoundingBox override { return BoundingBox(nullptr); }

    auto BoundingBox(const CRhinoViewport* viewport) const -> ON_BoundingBox override {
        const drawing::Clock::time_point now = drawing::Clock::now();
        return values::contain(ON_BoundingBox::EmptyBoundingBox, [this, viewport, now] {
            const std::optional<drawing::List_access> shown = access();
            return shown ? drawing::bounds_of(*shown->list, values::borrowed(viewport), now) : ON_BoundingBox::EmptyBoundingBox;
        });
    }

    auto Pick(const CRhinoPickContext& context, CRhinoObjRefArray& picked) const -> int override {
        const auto now = drawing::Clock::now();
        return values::contain(0, [&] {
            const std::optional<drawing::List_access> shown = access();
            return shown ? drawing::pick(*this, *shown->list, context, {.inputs = inputs_of()}, picked, now) : 0;
        });
    }

    auto OnDoubleClick(const CRhinoDoubleClickContext& context) const -> ON_wString override {
        const auto now = drawing::Clock::now();
        return values::contain(ON_wString{}, [&] {
            const std::optional<drawing::List_access> shown = access();
            const std::shared_ptr<Widgets> widgets = binding_->widgets.lock();
            const CRhinoPickContext* const pick = context.PickContext();
            const std::optional<drawing::Hit> hit =
                shown && pick != nullptr ? drawing::pick(*shown->list, *pick, {.inputs = interaction::hold_inputs | (1U << std::to_underlying(rhino_input_kind_choose))}, now) : std::nullopt;
            const auto target = hit && !shown->list->pending && widgets ? Held_part::at(shown->list, hit->part) : std::nullopt;
            return target
                .transform([&](const Held_part& held) {
                    const auto port = pick->m_view ? pick->m_view->ActiveViewport().RuntimeSerialNumber() : 0U;
                    return widgets->edit(binding_, held, port);
                })
                .value_or(ON_wString{});
        });
    }

    auto SnapTo(const CRhinoSnapContext& context, CRhinoSnapEvent& event) const -> bool override {
        const auto now = drawing::Clock::now();
        return values::contain(false, [&] {
            const std::optional<drawing::List_access> shown = access();
            return shown && drawing::snap(*shown->list, *this, context, event, {.inputs = inputs_of()}, now);
        });
    }

    auto EnableGrips(bool enabled) -> void override {
        const auto now = drawing::Clock::now();
        values::contain([&] {
            constexpr auto shell = [](const CRhinoObject& owner) static -> std::unique_ptr<CRhinoObject> {
                std::unique_ptr<ON_Object> copied{owner.Duplicate()};
                const auto* const object = CRhinoObject::Cast(copied.get());
                const bool same = object != nullptr && object->ClassId() == owner.ClassId();
                return std::unique_ptr<CRhinoObject>{same ? CRhinoObject::Cast(copied.release()) : nullptr};
            };
            const auto registry = binding_->registry.lock();
            const auto custom = [&] {
                return enable(*this,
                    binding_->grips,
                    {.display = binding_->display,
                        .list = binding_->list,
                        .shell = shell,
                        .inputs = interaction::hold_inputs,
                        .registration = registry,
                        .host = binding_->host,
                        .deletable = binding_->deletable},
                    now);
            };
            const bool retained = enabled && CRhinoObjectGrips::IsCustom(this->m_grips, binding_->grips);
            const auto authored = retained ? values::all() : values::require(enabled && registry && registry->registered() && access(), values::Rhino_error::declined).and_then(custom);
            return authored.or_else([&](values::Rhino_error) {
                Base::EnableGrips(enabled);
                return values::all();
            });
        });
    }

protected:
    auto enter_document() -> void {
        values::contain([this] {
            const auto claimed = binding_->hosted() && binding_->owns(*this) ? std::optional{this->RuntimeSerialNumber()} : std::nullopt;
            std::ranges::for_each(claimed, [&](unsigned int serial) {
                binding_->object = this->ModelObjectId();
                binding_->members.insert_or_assign(serial, std::ref<CRhinoObject>(*this));
                values::post(std::bind_front(reconcile, std::weak_ptr{binding_}));
                values::post(std::bind_front(restore_added, std::weak_ptr{binding_}, serial, std::derived_from<Base, CRhinoWidget>));
            });
        });
        values::contain([this] { Base::AddToDocNotification(); });
    }

    auto leave_document() -> void {
        values::contain([this] {
            const auto leaving = binding_->hosted() && member() ? std::optional{this->IsSelected()} : std::nullopt;
            std::ranges::for_each(leaving, [this](int selected) {
                const bool edited = binding_->editing || binding_->departure.transform([](const Departure& left) { return left.edited; }).value_or(false);
                auto grips = this->GripsOn() != 0 ? std::optional<CRhinoCopyGripsHelper>{std::in_place} : std::nullopt;
                auto& left = binding_->departure.emplace(Departure{.selected = selected, .edited = edited, .grips = std::move(grips)});
                std::ranges::for_each(left.grips, [this](CRhinoCopyGripsHelper& saved) { saved.SaveGripStatus(this); });
                values::post(std::bind_front(reconcile, std::weak_ptr{binding_}));
            });
        });
        values::contain([this] { Base::DeleteFromDocNotification(); });
    }

    auto InternalVirtual_IsSelectable(bool selection, bool grips, bool locking, bool visibility) const -> bool override {
        return values::contain(false, [this, selection, grips, locking, visibility] { return access().has_value() && Base::InternalVirtual_IsSelectable(selection, grips, locking, visibility); });
    }

    auto access() const -> std::optional<drawing::List_access> {
        const bool owned = this->DocumentRuntimeSerialNumber() == CRhinoDoc::NullRuntimeSerialNumber || binding_->owns(*this);
        return owned && binding_->live() ? drawing::access_of(binding_->display, binding_->list) : std::nullopt;
    }

    auto binding() const noexcept -> const std::shared_ptr<Object_binding>& { return binding_; }

private:
    std::shared_ptr<Object_binding> binding_;
    std::reference_wrapper<const ON_ClassId> identity_;

    auto member() const -> bool { return binding_->members.contains(this->RuntimeSerialNumber()); }

    static auto takes(const drawing::List& list, std::uint32_t inputs, std::uint32_t part) noexcept -> bool {
        return ((inputs >> static_cast<std::uint32_t>(list.rows->parts[part].input.kind)) & 1U) != 0U;
    }

    auto inputs_of() const -> std::uint32_t { return CRhinoObjectGrips::IsCustom(this->m_grips, binding_->grips) ? ~interaction::hold_inputs : ~0U; }
};

class Defined_widget_geometry final : public CRhinoWidgetGeometry {
public:
    explicit Defined_widget_geometry(const ON_ClassId& identity) noexcept
        : identity_{identity} {}

    Defined_widget_geometry(const Defined_widget_geometry& other) = default;

    Defined_widget_geometry(Defined_widget_geometry&&) = delete("Rhino duplicates widget geometry through Internal_DeepCopy alone");
    auto operator=(const Defined_widget_geometry&) -> Defined_widget_geometry& = delete("widget geometry copies through Internal_DeepCopy alone");
    auto operator=(Defined_widget_geometry&&) -> Defined_widget_geometry& = delete("widget geometry copies through Internal_DeepCopy alone");
    ~Defined_widget_geometry() override = default;

    auto ClassId() const -> const ON_ClassId* override { return &identity_.get(); }

    auto AddToDrawCache(IRhWidgetDrawCache&, const ON_Xform&, const UUID&) -> bool override { return true; }

private:
    std::reference_wrapper<const ON_ClassId> identity_;

    auto Internal_DeepCopy() const -> ON_Object* override { return duplicate(*this).release(); }
};

class Defined_widget final : public Defined_object<CRhinoWidget> {
public:
    Defined_widget(std::shared_ptr<Object_binding> binding, const ON_ClassId& identity, const ON_ClassId& geometry)
        : Defined_object{std::move(binding), identity}, geometry_{geometry} {}

    static auto insert(CRhinoDoc& document, const std::shared_ptr<Object_binding>& binding, const Widgets& widgets, std::optional<const ON_3dmObjectAttributes&> attributes)
        -> std::expected<ON_UUID, values::Rhino_error> {
        const auto native = attributes.transform([](const ON_3dmObjectAttributes& attrs) { return CRhinoObjectAttributes{attrs}; });
        const ON_UUID id = RhCreateWidget(document, std::make_unique<Defined_widget>(binding, widgets.widget(), widgets.geometry()).release(), native ? &*native : nullptr);
        return values::present(CRhinoObject::FromId(document.RuntimeSerialNumber(), id), values::Rhino_error::declined).transform([&id](const CRhinoObject& widget) {
            widget.Select(false);
            return id;
        });
    }

    auto IsAssociatedWithObject(const CRhinoObject& object) const -> bool override { return binding()->associated.FindUuid(object.ModelObjectId()); }

    auto list_in(const Widgets& widgets) const -> std::optional<rhino_handle> { return binding()->widgets.lock().get() == &widgets ? std::optional{binding()->list} : std::nullopt; }

    auto MovesWithAssociatedObjects() const -> bool override { return binding()->follows; }

    auto VetoTransformObject(CRhinoDoc&, bool deletes, bool, bool) const -> bool override { return !deletes; }

    auto ApplyTransformation(const ON_Xform& xform) -> void override {
        values::contain([&] { queue_transform(binding(), {.xform = xform}); });
    }

    auto ComputeFeedback(const ON_Xform& xform) const -> void override {
        values::contain([&] {
            const auto* const document = CRhinoDoc::FromRuntimeSerialNumber(binding()->document);
            const auto* const getter = document ? document->InGetPoint() : nullptr;
            queue_transform(binding(), {.xform = xform, .getter = getter ? getter->SerialNumber() : 0U});
        });
    }

    auto GetXformTrans(ON_Xform& frame) const -> bool override {
        frame = ON_Xform::IdentityTransformation;
        return true;
    }

    auto GumballHack(const CRhinoDoc&, CRhinoGumball& gumball, bool align) const -> bool override {
        const drawing::Clock::time_point now = drawing::Clock::now();
        return values::contain(false, [this, &gumball, align, now] {
            const std::optional<drawing::List_access> shown = align ? access() : std::nullopt;
            const rhino_range frame = shown ? shown->list->rows->frame : rhino_range{};
            return values::borrowed(frame.count == drawing::plane_components ? shown->list.get() : nullptr)
                .transform([&](drawing::List& list) {
                    const std::span<const drawing::Value> values = drawing::slice(list.values, frame);
                    const ON_Plane plane = drawing::plane_at([values](std::size_t index) { return values[index].current; });
                    ON_BoundingBox local = drawing::bounds_of(list, std::nullopt, now);
                    ON_Xform to_plane;
                    return plane.IsValid() && to_plane.ChangeBasis(ON_Plane::World_xy, plane) && local.Transform(to_plane) && gumball.SetFromBoundingBox(plane, local);
                })
                .value_or(false);
        });
    }

    auto NewGeometry() const -> CRhinoWidgetGeometry* override {
        return values::contain(std::unique_ptr<CRhinoWidgetGeometry>{}, [this] -> std::unique_ptr<CRhinoWidgetGeometry> { return std::make_unique<Defined_widget_geometry>(geometry_); }).release();
    }

    auto NewGeometryForMovedGrip(const CRhinoWidgetGrip&) const -> CRhinoWidgetGeometry* override { return nullptr; }

    auto SetGeometryWhenGripDropped(CRhinoWidgetGeometry&, bool) -> void override {}

    auto GetGripPoints(ON_3dPointArray&) const -> void override {}

    auto AddToDrawCache(CRhinoWidgetGeometry&) -> void override {}

    auto DrawFeedback(const ON_Xform&, CRhinoDisplayPipeline&) const -> void override {}

    auto UpdateFeedbackManager(const CRhinoWidgetGeometry&, const ON_Xform&) const -> void override {}

protected:
    auto AddToDocNotification() -> void override { enter_document(); }

    auto DeleteFromDocNotification() -> void override { leave_document(); }

private:
    std::reference_wrapper<const ON_ClassId> geometry_;

    auto Internal_DeepCopy() const -> ON_Object* override { return duplicate(*this).release(); }
};

class Defined_phantom_object final : public Defined_object<CRhinoPhantomObject> {
public:
    using Defined_object::Defined_object;

    static auto insert(CRhinoDoc& document, const std::shared_ptr<Object_binding>& binding, const Widgets& widgets, std::optional<const ON_3dmObjectAttributes&> attributes)
        -> std::expected<ON_UUID, values::Rhino_error> {
        auto made = std::make_unique<Defined_phantom_object>(binding, widgets.phantom(), attributes ? *attributes : document.DefaultObjectAttributes());
        return values::require(document.AddObject(made.get()), values::Rhino_error::declined).transform([&] { return made.release()->ModelObjectId(); });
    }

    auto AddToDocNotification() -> void override { enter_document(); }

    auto DeleteFromDocNotification() -> void override { leave_document(); }

private:
    auto Internal_DeepCopy() const -> ON_Object* override { return duplicate(*this).release(); }
};

// --- [COMMANDS]

struct Pending_edit {
    std::weak_ptr<Object_binding> binding;
    Part_reference target;
    unsigned int owner;
    unsigned int viewport;
};

struct Command_slot {
    std::optional<ON_wString> macro;
    std::map<unsigned int, Pending_edit> pending;
};

class Edit_command final : public CRhinoCommand {
public:
    Edit_command(const CRhinoPlugIn& plugin, const ON_UUID& id, ON_wString name, std::shared_ptr<Command_slot> slot)
        : CRhinoCommand{false, true, &plugin}, id_{id}, name_{std::move(name)}, slot_{std::move(slot)} {}

    auto CommandUUID() -> UUID override { return id_; }

    auto EnglishCommandName() -> const wchar_t* override { return static_cast<const wchar_t*>(name_); }

    auto RunCommand(const CRhinoCommandContext& context) -> CRhinoCommand::result override {
        const values::Protected_region region;
        return values::contain(CRhinoCommand::failure,
            [&] { return values::borrowed(context.Document()).transform([&](const CRhinoDoc& document) { return execute(document, drawing::Clock::now); }).value_or(CRhinoCommand::nothing); });
    }

private:
    auto execute(const CRhinoDoc& document, std::invocable auto clock) -> CRhinoCommand::result {
        const auto now = std::invoke(clock);
        const auto doc_serial = document.RuntimeSerialNumber();
        const auto pending = slot_->pending.extract(doc_serial);
        const std::shared_ptr<Object_binding> binding = pending.empty() ? nullptr : pending.mapped().binding.lock();
        const auto serial = binding ? pending.mapped().viewport : 0U;
        const auto current = [&] {
            const auto owner = binding && binding->live() ? active_object(*binding) : std::nullopt;
            const auto doc = values::document_of(doc_serial);
            const auto* const viewport = CRhinoViewport::FromRuntimeSerialNumber(serial);
            return owner && owner->RuntimeSerialNumber() == pending.mapped().owner && doc && !doc->get().IsClosing()
                   && (serial == 0U || (viewport != nullptr && viewport->DocumentRuntimeSerialNumber() == doc_serial));
        };
        const auto access = current() ? hosted_list(*binding) : std::nullopt;
        const auto* const port = CRhinoViewport::FromRuntimeSerialNumber(serial);
        const auto target = access && !access->list->pending ? pending.mapped().target.index_in(*access->list) : std::nullopt;
        return target.and_then([&](std::uint32_t index) { return Held_part::at(access->list, index); })
            .transform([&](const Held_part& shown) {
                drawing::List& list = *shown.list;
                const rhino_part& part = shown.row();
                const auto& rows = *shown.rows;
                const auto start = [&] {
                    const interaction::Pointer pointer{.point = drawing::viewless(list, now).placements[shown.index].frame.origin, .at = now};
                    return port != nullptr ? interaction::press(shown.list, shown.index, pointer, doc_serial, *port) : interaction::press(shown.list, shown.index, pointer, doc_serial);
                };
                const auto press = [&](rhino_input_kind kind) -> std::expected<interaction::Hold, values::Rhino_error> {
                    switch (kind) {
                    case rhino_input_kind_hold:
                        return start();
                    case rhino_input_kind_choose:
                        return interaction::press(shown.list, std::span{&part.input.component, 1U}, doc_serial, now, shown.index);
                    case rhino_input_kind_passive:
                    case rhino_input_kind_press:
                    case rhino_input_kind_enclose:
                    case rhino_input_kind_carry:
                        return std::unexpected{values::Rhino_error::declined};
                    }
                    return std::unexpected{values::Rhino_error::declined};
                };
                return press(part.input.kind)
                    .transform([&](interaction::Hold held) {
                        const rhino_range named = part.tooltip.count != 0U ? part.tooltip : rows.singular;
                        const ON_wString prompt = named.count != 0U ? drawing::text_of(rows, named) : ON_wString{};
                        held->viewport = port == nullptr ? ON_nil_uuid : port->ViewportId();
                        return run_prompt(*binding, document, prompt, std::move(held), drawing::format_space(serial), current, clock);
                    })
                    .value_or(CRhinoCommand::failure);
            })
            .value_or(CRhinoCommand::nothing);
    }

    static auto run_prompt(
        Object_binding& binding, const CRhinoDoc& document, const ON_wString& prompt, interaction::Hold held, ON::active_space space, std::predicate auto current, std::invocable auto clock)
        -> CRhinoCommand::result {
        const auto authority = held->authority;
        authority->announce();
        const auto available = [&] { return authority->active() && current() && !held->list->pending && held->part(); };
        const auto prompt_number = [&](std::uint32_t component) -> CRhinoCommand::result {
            const drawing::List& list = *held->list;
            const std::shared_ptr<const drawing::Rows> rows = list.rows;
            const std::uint32_t format_index = rows->components[component].format;
            const ON_wString initial = drawing::format(*rows, rows->formats[format_index], list.values[component].current, document, space);
            CRhinoGetString getter;
            getter.SetDocument(document.RuntimeSerialNumber());
            getter.SetCommandPrompt(prompt.Array());
            getter.SetDefaultString(initial.Array());
            const auto ended = [&] {
                const auto scope = interaction::bind_getter(authority, getter);
                return getter.GetLiteralString();
            }();
            const auto sampled = std::invoke(clock);
            const auto apply = [&] {
                const auto parsed = parse_value(list, *rows, component, format_index, getter.String(), document, space);
                return parsed && binding.edit([&] { return interaction::apply_move(*held, component, *parsed, sampled); }) ? CRhinoCommand::success : CRhinoCommand::failure;
            };
            return !available() ? CRhinoCommand::cancel : ended == CRhinoGet::string ? apply() : getter.CommandResult();
        };
        const auto apply_number = [&](std::uint32_t component) -> std::expected<void, CRhinoCommand::result> {
            const auto result = available() ? prompt_number(component) : CRhinoCommand::cancel;
            return result == CRhinoCommand::success ? std::expected<void, CRhinoCommand::result>{} : std::unexpected{result};
        };
        const auto entered = values::each(held->increments.keys(), apply_number);
        const auto ended = std::invoke(clock);
        return !entered ? entered.error() : available() ? binding.edit([&] { return interaction::result_of(interaction::drop(std::move(held), ended)); }) : CRhinoCommand::cancel;
    }

    ON_UUID id_;
    ON_wString name_;
    std::shared_ptr<Command_slot> slot_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto uuid_of(const ON_UUID& product, std::string_view name) -> ON_UUID {
    ON_MD5 digest;
    digest.AccumulateBytes(&product, sizeof(product));
    digest.AccumulateBytes(name.data(), name.size());
    return std::bit_cast<ON_UUID>(digest.Hash());
}

auto class_of(const ON_UUID& product, const ON_ClassId& base) -> const ON_ClassId& {
    const ON_UUID id = uuid_of(product, base.ClassName());
    const auto register_class = [&] -> const ON_ClassId& {
        ON_String product_text;
        ON_String id_text;
        const std::string class_name = std::format("{} {}", base.ClassName(), ON_UuidToString(product, product_text));
        return values::Process_slots<std::optional<ON_ClassId>>::slot_for(id)->emplace(class_name.c_str(), base.ClassName(), nullptr, ON_UuidToString(id, id_text));
    };
    const auto* const registered = ON_ClassId::ClassId(id);
    return registered == nullptr ? register_class() : *registered;
}

template <std::invocable<CRhinoDoc&, const std::shared_ptr<Object_binding>&, const Widgets&, std::optional<const ON_3dmObjectAttributes&>> Insert>
auto attach(drawing::Scene& display, Widgets& widgets, Grips& grips, rhino_handle list, const rhino_object_host& object_host, bool deletable, Insert insert)
    -> std::expected<rhino_handle, values::Rhino_error> {
    return values::build_from(
        [&](const std::shared_ptr<drawing::List>&, CRhinoDoc& document, std::span<const rhino_uuid> associated) {
            return drawing::add_host(display, [&](rhino_handle host) {
                const auto binding = std::make_shared<Object_binding>(Object_binding{
                    .display = display.weak_from_this(),
                    .widgets = widgets.weak_from_this(),
                    .registry = grips.weak_from_this(),
                    .associated = object_ids(associated),
                    .grips = grips.id(),
                    .object = ON_nil_uuid,
                    .list = list,
                    .host = host,
                    .document = document.RuntimeSerialNumber(),
                    .follows = object_host.follows,
                    .deletable = deletable
                });
                auto hosted = std::make_unique<Object_host>(binding);
                const auto stated = object_host.attributes.count == 0U ? std::nullopt : std::optional<const rhino_archive&>{object_host.attributes};
                return values::decode_optional(stated, [](const rhino_archive& archive) static { return values::archived<ON_3dmObjectAttributes>(archive); })
                    .and_then([&](const std::optional<std::unique_ptr<ON_3dmObjectAttributes>>& held) {
                        return std::invoke(insert, document, binding, widgets, held.and_then([](const auto& attributes) { return values::borrowed<const ON_3dmObjectAttributes>(attributes.get()); }));
                    })
                    .transform([&binding, &hosted](const ON_UUID& object) noexcept -> std::unique_ptr<drawing::Host> {
                        binding->object = object;
                        return std::move(hosted);
                    });
            });
        },
        display.lists.find(list),
        values::document_of(object_host.document),
        values::elements_of(object_host.associated, object_host.associated_count));
}

}

Widgets::Widgets(const ON_UUID& product)
    : product_{product},
      widget_{class_of(product, ON_CLASS_RTTI(CRhinoWidget))},
      geometry_{class_of(product, ON_CLASS_RTTI(CRhinoWidgetGeometry))},
      phantom_{class_of(product, ON_CLASS_RTTI(CRhinoPhantomObject))} {}

auto Widgets::intern(const ON_wString& name) -> const ON_wString& { return *names_.insert(name).first; }

auto Widgets::edit(const std::shared_ptr<Object_binding>& binding, const Held_part& target, unsigned int viewport) -> ON_wString {
    const ON_UUID id = uuid_of(product_, "CRhinoCommand");
    const auto slot = values::Process_slots<Command_slot>::slot_for(id);
    const auto register_command = [&] -> std::optional<CRhinoCommand&> {
        const CRhinoPlugInRecord* const record = CRhinoPlugIn::GetLoadedPlugIn(product_);
        return values::borrowed(record == nullptr ? nullptr : record->PlugIn()).and_then([&](const CRhinoPlugIn& plugin) {
            const std::wstring letters =
                std::wstring_view{plugin.PlugInName()} | std::views::filter([](wchar_t letter) { return std::iswalnum(static_cast<wint_t>(letter)) != 0; }) | std::ranges::to<std::wstring>();
            auto made = std::make_unique<Edit_command>(plugin, id, ON_wString{letters.c_str()} + L"EditValue", slot);
            return values::borrowed<CRhinoCommand>(RhinoApp().RegisterCommand(made.get()) != 0 ? made.release() : nullptr);
        });
    };
    slot->macro = slot->macro.or_else(
        [&] { return values::borrowed(RhinoApp().FindCommand(id)).or_else(register_command).transform([](CRhinoCommand& command) { return ON_wString{L"_-"} + command.EnglishCommandName(); }); });
    return active_object(*binding)
        .and_then([&](const CRhinoObject& object) {
            return slot->macro.transform([&](const ON_wString& macro) {
                slot->pending.insert_or_assign(binding->document, Pending_edit{.binding = binding, .target = target.reference(), .owner = object.RuntimeSerialNumber(), .viewport = viewport});
                return macro;
            });
        })
        .value_or(ON_wString{});
}

auto add_object(drawing::Scene& display, Widgets& widgets, Grips& grips, rhino_handle list, const rhino_object_host& object_host, bool deletable) -> std::expected<rhino_handle, values::Rhino_error> {
    return attach(display, widgets, grips, list, object_host, deletable, Defined_widget::insert);
}

auto add_phantom(drawing::Scene& display, Widgets& widgets, Grips& grips, rhino_handle list, std::uint32_t document, bool deletable) -> std::expected<rhino_handle, values::Rhino_error> {
    return attach(display,
        widgets,
        grips,
        list,
        rhino_object_host{.associated = nullptr, .attributes = {}, .associated_count = 0U, .document = document, .follows = false, .reserved = {}},
        deletable,
        Defined_phantom_object::insert);
}

auto widgets_of(const State& state, const CRhinoObject& object) -> std::vector<rhino_handle> {
    ON_SimpleArray<CRhinoWidget*> found;
    RhFindWidgetsAssociatedWithObject(object, found);
    return found
           | std::views::transform([&widgets = *state.widgets](const CRhinoWidget* widget) {
                 return values::borrowed(widget != nullptr && widget->IsKindOf(&widgets.widget()) ? static_cast<const Defined_widget*>(widget) : nullptr)
                     .and_then([&widgets](const Defined_widget& defined) { return defined.list_in(widgets); });
             })
           | std::views::join
           | std::ranges::to<std::vector>();
}

}
