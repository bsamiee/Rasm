#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#import <AppKit/NSApplication.h>
#import <Foundation/NSDictionary.h>
#import <Foundation/NSString.h>
#import <Foundation/NSUUID.h>
#include <boost/scope/scope_exit.hpp>
#import <objc/runtime.h>

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <cwctype>
#include <expected>
#include <format>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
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
#include "rhino/widgets/state.hpp"
#include "rhino/widgets/widgets.h"

@interface RASMCommandSlot : NSObject
@property (nonatomic) std::weak_ptr<rasm::rhino::widgets::State> state;
@end

@implementation RASMCommandSlot
@end

namespace rasm::rhino::widgets {

// --- [MODELS] --------------------------------------------------------------------------

struct Object_binding {
    std::weak_ptr<display::State> display;
    std::weak_ptr<State> widgets;
    rasm_rhino_handle list;
    std::vector<ON_UUID> associated;
    ON_UUID grips;
    ON_UUID object;
    unsigned int document;
    bool follows;
    bool hosted;
    bool transforming{};
};

namespace {

struct Pending_drop {
    ON_UUID source;
    input::Hold held;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [IDENTITIES]

auto uuid_of(const ON_UUID& product, std::string_view name) -> ON_UUID {
    ON_MD5 digest;
    digest.AccumulateBytes(&product, sizeof(product));
    digest.AccumulateBytes(name.data(), name.size());
    return std::bit_cast<ON_UUID>(digest.Hash());
}

auto class_of(const ON_UUID& product, const ON_ClassId& base) -> const ON_ClassId& {
    const ON_UUID id = uuid_of(product, base.ClassName());
    if (const ON_ClassId* const registered = ON_ClassId::ClassId(id); registered != nullptr) {
        return *registered;
    }
    ON_String product_text;
    ON_String id_text;
    const std::string class_name = std::format("{} {}", base.ClassName(), ON_UuidToString(product, product_text));
    return *std::make_unique<ON_ClassId>(class_name.c_str(), base.ClassName(), nullptr, ON_UuidToString(id, id_text)).release();
}

// --- [EVENTS]

auto raise(const Object_binding& binding, rasm_rhino_display_event_kind kind, const ON_Xform& xform) -> void {
    if (const std::optional<display::List_access> shown = display::access_of(binding.display, binding.list); shown && binding.hosted) {
        input::notify(*shown->list, {.xform = xform, .object = {.document = binding.document, .id = std::bit_cast<rasm_rhino_uuid>(binding.object)}, .kind = kind});
    }
}

// --- [DOCUMENT]

auto delete_object(unsigned int serial, const ON_UUID& id) -> void {
    if (ON_UuidIsNil(id)) {
        return;
    }
    CRhinoDoc* const document = CRhinoDoc::FromRuntimeSerialNumber(serial);
    if (const CRhinoObject* const object = document == nullptr ? nullptr : CRhinoObject::FromId(serial, id); object != nullptr) {
        document->DeleteObject(CRhinoObjRef{object}, true, true);
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

class Object_host final : public display::Host {
public:
    explicit Object_host(std::shared_ptr<Object_binding> binding) noexcept
        : display::Host{binding->list}, binding_{std::move(binding)} {}

    ~Object_host() override {
        contain([this] {
            binding_->hosted = false;
            delete_object(binding_->document, binding_->object);
        });
    }

    auto shows(const CRhinoViewport& viewport) const -> bool override {
        return contain(false, [this, &viewport] {
            const CRhinoObject* const object = viewport.DocumentRuntimeSerialNumber() == binding_->document ? CRhinoObject::FromId(binding_->document, binding_->object) : nullptr;
            return object != nullptr && object->IsVisible() && object->IsActiveInViewport(viewport);
        });
    }

private:
    std::shared_ptr<Object_binding> binding_;
};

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
    ~Defined_object() override = default;

    // --- [IDENTITY]

    auto ClassId() const -> const ON_ClassId* override { return &identity_.get(); }

    auto CopyFrom(const ON_Object* source) -> bool override {
        return contain(false, [this, source] {
            if (source == nullptr || !source->IsKindOf(&identity_.get())) {
                return false;
            }
            const auto& other = static_cast<const Defined_object&>(*source);
            Base::operator=(other);
            binding_ = other.binding_;
            return true;
        });
    }

    auto ShortDescription(bool plural) const -> const wchar_t* override {
        const std::optional<std::reference_wrapper<const ON_wString>> interned =
            contain(std::optional<std::reference_wrapper<const ON_wString>>{}, [this, plural] -> std::optional<std::reference_wrapper<const ON_wString>> {
                const std::optional<display::List_access> shown = access();
                const std::shared_ptr<State> widgets = binding_->widgets.lock();
                const rasm_rhino_range name = shown ? (plural ? shown->list->rows.plural : shown->list->rows.singular) : rasm_rhino_range{};
                return widgets != nullptr && name.count != 0U ? std::optional{std::cref(widgets->intern(display::text_of(shown->list->rows, name)))} : std::nullopt;
            });
        return interned ? static_cast<const wchar_t*>(interned->get()) : L"";
    }

    // --- [DISPLAY]

    auto Draw(CRhinoDisplayPipeline& pipeline) const -> void override {
        const display::Clock::time_point now = display::Clock::now();
        contain([&] {
            if (const std::optional<display::List_access> shown = access()) {
                display::List& list = *shown->list;
                const std::uint32_t inputs = inputs_of();
                const display::Mark_state marked{.selected = this->IsSelected() != 0};
                for (const std::uint32_t part : display::indices_of(list.rows.parts) | std::views::filter([&](std::uint32_t index) { return takes(list, inputs, index); })) {
                    display::mark(list, part, marked);
                }
                display::draw(list, *shown->state, pipeline, {.inputs = inputs}, now);
            }
        });
    }

    auto BoundingBox() const -> ON_BoundingBox override {
        const display::Clock::time_point now = display::Clock::now();
        return contain(ON_BoundingBox::EmptyBoundingBox, [this, now] {
            const std::optional<display::List_access> shown = access();
            return shown ? display::bounds_of(*shown->list, std::nullopt, now) : ON_BoundingBox::EmptyBoundingBox;
        });
    }

    auto BoundingBox(const CRhinoViewport* viewport) const -> ON_BoundingBox override {
        const display::Clock::time_point now = display::Clock::now();
        return contain(ON_BoundingBox::EmptyBoundingBox, [this, viewport, now] {
            const std::optional<display::List_access> shown = access();
            return shown ? display::bounds_of(*shown->list, borrowed(viewport), now) : ON_BoundingBox::EmptyBoundingBox;
        });
    }

    // --- [SELECTION]

    auto Pick(const CRhinoPickContext& context, CRhinoObjRefArray& picked) const -> int override {
        const display::Clock::time_point now = display::Clock::now();
        return contain(0, [&] {
            const std::optional<display::List_access> shown = access();
            bool inside = false;
            if (!shown || !context.PickBox(display::bounds_of(*shown->list, std::nullopt, now), &inside)) {
                return 0;
            }
            switch (context.m_pick_style) {
            case CRhinoPickContext::no_pick:
                return 0;
            case CRhinoPickContext::point_pick:
                return display::pick(*this, *shown->list, context, {.inputs = inputs_of()}, picked);
            case CRhinoPickContext::window_pick:
            case CRhinoPickContext::crossing_pick:
                if (context.m_pick_style == CRhinoPickContext::window_pick && !inside) {
                    return 0;
                }
                picked.Append(CRhinoObjRef{this, context});
                return 1;
            }
            return 0;
        });
    }

    auto OnDoubleClick(const CRhinoDoubleClickContext& context) const -> ON_wString override {
        return contain(ON_wString{}, [&] {
            const std::optional<display::List_access> shown = access();
            const std::shared_ptr<State> widgets = binding_->widgets.lock();
            const CRhinoPickContext* const pick = context.PickContext();
            const std::optional<display::Hit> hit =
                shown && pick != nullptr ? display::pick(*shown->list, *pick, {.inputs = input::hold_inputs | (1U << std::to_underlying(rasm_rhino_input_kind_choose))}) : std::nullopt;
            return hit && widgets != nullptr ? widgets->edit(binding_, hit->part) : ON_wString{};
        });
    }

    auto SnapTo(const CRhinoSnapContext& context, CRhinoSnapEvent& event) const -> bool override {
        return contain(false, [&] {
            const std::optional<display::List_access> shown = access();
            const CRhinoViewport* const viewport = context.m_view != nullptr ? &context.m_view->ActiveViewport() : CRhinoViewport::FromViewportId(context.m_snap_viewport_id);
            if (!shown || viewport == nullptr) {
                return false;
            }
            display::List& list = *shown->list;
            const std::optional<display::Evaluation&> evaluation = list.evaluation(viewport->RuntimeSerialNumber());
            if (!evaluation) {
                return false;
            }
            const std::uint32_t inputs = inputs_of();
            return std::ranges::any_of(display::indices_of(list.rows.parts), [&](std::uint32_t part) {
                const display::Reader reader{list, *evaluation, part};
                return reader.placement().visible && takes(list, inputs, part)
                       && std::ranges::any_of(display::indices_of(reader.row().primitives), [&](std::uint32_t primitive) { return snap(reader, primitive, *this, context, event); });
            });
        });
    }

    // --- [GRIPS]

    auto EnableGrips(bool enabled) -> void override {
        const display::Clock::time_point now = display::Clock::now();
        contain([&] {
            if (!enabled
                || !grips::enable(
                    *this,
                    binding_->display,
                    binding_->list,
                    binding_->grips,
                    input::hold_inputs,
                    [this](display::List&, input::Hold held, display::Clock::time_point) -> std::unique_ptr<CRhinoObject> {
                        std::unique_ptr<ON_Object> copied{this->Duplicate()};
                        if (copied == nullptr || !copied->IsKindOf(&identity_.get())) {
                            return nullptr;
                        }
                        static_cast<Defined_object&>(*copied).pending_drop_ = Pending_drop{.source = this->ModelObjectId(), .held = std::move(held)};
                        return std::unique_ptr<CRhinoObject>{static_cast<Defined_object*>(copied.release())};
                    },
                    now)) {
                Base::EnableGrips(enabled);
            }
        });
    }

protected:
    // --- [DOCUMENT]

    auto complete_drop(display::Clock::time_point now) -> void {
        std::optional<Pending_drop> landed = std::exchange(pending_drop_, std::nullopt);
        const std::optional<display::List_access> shown = access();
        if (!landed || !shown) {
            return;
        }
        if (this->ModelObjectId() != landed->source) {
            input::cancel(*shown->list, std::move(landed->held), now);
            post([document = this->DocumentRuntimeSerialNumber(), copy = this->ModelObjectId()] { delete_object(document, copy); });
        } else if (!input::drop(*shown->list, std::move(landed->held), now)) {
            display::redraw(*shown->list);
        }
    }

    // --- [RESIDENCE]

    auto InternalVirtual_IsSelectable(bool selection, bool grips, bool locking, bool visibility) const -> bool override {
        return contain(false, [this, selection, grips, locking, visibility] { return access().has_value() && Base::InternalVirtual_IsSelectable(selection, grips, locking, visibility); });
    }

    auto access() const -> std::optional<display::List_access> { return display::access_of(binding_->display, binding_->list); }

    auto binding() const noexcept -> const std::shared_ptr<Object_binding>& { return binding_; }

private:
    std::shared_ptr<Object_binding> binding_;
    std::reference_wrapper<const ON_ClassId> identity_;
    std::optional<Pending_drop> pending_drop_;

    static auto takes(const display::List& list, std::uint32_t inputs, std::uint32_t part) noexcept -> bool {
        return ((inputs >> static_cast<std::uint32_t>(list.rows.parts[part].input.kind)) & 1U) != 0U;
    }

    auto inputs_of() const -> std::uint32_t { return CRhinoObjectGrips::IsCustom(this->m_grips, binding_->grips) ? ~input::hold_inputs : ~0U; }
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

    auto Internal_DeepCopy() const -> ON_Object* override {
        return contain(std::unique_ptr<ON_Object>{}, [this] -> std::unique_ptr<ON_Object> { return std::make_unique<Defined_widget_geometry>(*this); }).release();
    }
};

class Defined_widget final : public Defined_object<CRhinoWidget> {
public:
    Defined_widget(std::shared_ptr<Object_binding> binding, const ON_ClassId& identity, const ON_ClassId& geometry)
        : Defined_object{std::move(binding), identity}, geometry_{geometry} {}

    Defined_widget(const Defined_widget& other)
        : Defined_object{other}, geometry_{other.geometry_} {}

    Defined_widget(Defined_widget&&) = delete("Rhino duplicates widgets through Internal_DeepCopy alone");
    auto operator=(const Defined_widget&) -> Defined_widget& = delete("widgets copy through CopyFrom, which tests the class identity first");
    auto operator=(Defined_widget&&) -> Defined_widget& = delete("widgets copy through CopyFrom, which tests the class identity first");
    ~Defined_widget() override = default;

    // --- [DOCUMENT]

    static auto insert(CRhinoDoc& document, const std::shared_ptr<Object_binding>& binding, const State& widgets) -> std::expected<ON_UUID, Refusal> {
        const ON_UUID id = RhCreateWidget(document, std::make_unique<Defined_widget>(binding, widgets.widget(), widgets.geometry()).release());
        return present(CRhinoObject::FromId(document.RuntimeSerialNumber(), id), Refusal::declined).transform([&id](const CRhinoObject& widget) {
            widget.Select(false);
            return id;
        });
    }

    auto OnWidgetDeleted() -> void override { deleted_ = true; }

    // --- [ASSOCIATION]

    auto IsAssociatedWithObject(const CRhinoObject& object) const -> bool override {
        return contain(false, [this, &object] { return std::ranges::contains(binding()->associated, object.ModelObjectId()); });
    }

    auto MovesWithAssociatedObjects() const -> bool override { return binding()->follows; }

    // --- [TRANSFORMS]

    auto VetoTransformObject(CRhinoDoc&, bool deletes, bool, bool) const -> bool override { return !deletes; }

    auto ApplyTransformation(const ON_Xform& xform) -> void override {
        contain([this, &xform] {
            const std::shared_ptr<Object_binding> held = binding();
            const bool prior = std::exchange(held->transforming, true);
            const auto restored = boost::scope::make_scope_exit([&held, prior] noexcept { held->transforming = prior; });
            raise(*held, rasm_rhino_display_event_kind_transformed, xform);
        });
    }

    auto GetXformTrans(ON_Xform& frame) const -> bool override {
        frame = ON_Xform::IdentityTransformation;
        return true;
    }

    auto GumballHack(const CRhinoDoc&, CRhinoGumball& gumball, bool) const -> bool override {
        const display::Clock::time_point now = display::Clock::now();
        return contain(false, [this, &gumball, now] {
            const std::optional<display::List_access> shown = access();
            const rasm_rhino_range frame = shown ? shown->list->rows.frame : rasm_rhino_range{};
            if (frame.count != display::plane_components) {
                return false;
            }
            const std::span<const display::Value> values = display::slice(shown->list->values, frame);
            const ON_Plane plane = display::plane_at([values](std::size_t index) { return values[index].current; });
            ON_BoundingBox local = display::bounds_of(*shown->list, std::nullopt, now);
            ON_Xform to_plane;
            return plane.IsValid() && to_plane.ChangeBasis(ON_Plane::World_xy, plane) && local.Transform(to_plane) && gumball.SetFromBoundingBox(plane, local);
        });
    }

    // --- [GEOMETRY]

    auto NewGeometry() const -> CRhinoWidgetGeometry* override {
        return contain(std::unique_ptr<CRhinoWidgetGeometry>{}, [this] -> std::unique_ptr<CRhinoWidgetGeometry> { return std::make_unique<Defined_widget_geometry>(geometry_); }).release();
    }

    auto NewGeometryForMovedGrip(const CRhinoWidgetGrip&) const -> CRhinoWidgetGeometry* override { return nullptr; }

    auto SetGeometryWhenGripDropped(CRhinoWidgetGeometry&, bool) -> void override {}

    auto GetGripPoints(ON_3dPointArray&) const -> void override {}

    auto AddToDrawCache(CRhinoWidgetGeometry&) -> void override {}

    auto DrawFeedback(const ON_Xform&, CRhinoDisplayPipeline&) const -> void override {}

    auto UpdateFeedbackManager(const CRhinoWidgetGeometry&, const ON_Xform&) const -> void override {}

protected:
    // --- [NOTIFICATIONS]

    auto AddToDocNotification() -> void override {
        const display::Clock::time_point now = display::Clock::now();
        contain([this, now] {
            CRhinoWidget::AddToDocNotification();
            complete_drop(now);
            post([document = DocumentRuntimeSerialNumber(), id = ModelObjectId()] {
                if (const CRhinoObject* const object = CRhinoObject::FromId(document, id); object != nullptr && object->GripsOn() == 0) {
                    const_cast<CRhinoObject&>(*object).EnableGrips(true);
                }
            });
        });
    }

    auto DeleteFromDocNotification() -> void override {
        contain([this] {
            CRhinoWidget::DeleteFromDocNotification();
            const bool removed = std::exchange(deleted_, false) || binding()->transforming;
            const auto kind = removed ? rasm_rhino_display_event_kind_removed : rasm_rhino_display_event_kind_detached;
            post([binding = binding(), kind] { raise(*binding, kind, ON_Xform::IdentityTransformation); });
        });
    }

private:
    std::reference_wrapper<const ON_ClassId> geometry_;
    bool deleted_{};

    auto Internal_DeepCopy() const -> ON_Object* override {
        return contain(std::unique_ptr<ON_Object>{}, [this] -> std::unique_ptr<ON_Object> { return std::make_unique<Defined_widget>(*this); }).release();
    }
};

class Defined_phantom_object final : public Defined_object<CRhinoPhantomObject> {
public:
    using Defined_object::Defined_object;

    Defined_phantom_object(const Defined_phantom_object& other) = default;
    Defined_phantom_object(Defined_phantom_object&&) = delete("Rhino duplicates phantoms through Internal_DeepCopy alone");
    auto operator=(const Defined_phantom_object&) -> Defined_phantom_object& = delete("phantoms copy through CopyFrom, which tests the class identity first");
    auto operator=(Defined_phantom_object&&) -> Defined_phantom_object& = delete("phantoms copy through CopyFrom, which tests the class identity first");
    ~Defined_phantom_object() override = default;

    // --- [DOCUMENT]

    static auto insert(CRhinoDoc& document, const std::shared_ptr<Object_binding>& binding, const State& widgets) -> std::expected<ON_UUID, Refusal> {
        auto made = std::make_unique<Defined_phantom_object>(binding, widgets.phantom(), document.DefaultObjectAttributes());
        if (!document.AddObject(made.get())) {
            return std::unexpected{Refusal::declined};
        }
        return made.release()->ModelObjectId();
    }

    // --- [NOTIFICATIONS]

    auto AddToDocNotification() -> void override {
        const display::Clock::time_point now = display::Clock::now();
        contain([this, now] {
            CRhinoPhantomObject::AddToDocNotification();
            complete_drop(now);
        });
    }

    auto DeleteFromDocNotification() -> void override {
        contain([this] {
            CRhinoPhantomObject::DeleteFromDocNotification();
            post([binding = binding()] { raise(*binding, rasm_rhino_display_event_kind_removed, ON_Xform::IdentityTransformation); });
        });
    }

private:
    auto Internal_DeepCopy() const -> ON_Object* override {
        return contain(std::unique_ptr<ON_Object>{}, [this] -> std::unique_ptr<ON_Object> { return std::make_unique<Defined_phantom_object>(*this); }).release();
    }
};

constexpr char command_slots_key{};

auto command_slot_for(const ON_UUID& id) -> RASMCommandSlot* {
    NSMutableDictionary<NSString*, RASMCommandSlot*>* table = objc_getAssociatedObject(NSApplication.class, &command_slots_key);
    if (table == nil) {
        table = [NSMutableDictionary dictionary];
        objc_setAssociatedObject(NSApplication.class, &command_slots_key, table, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    NSString* const key = [[NSUUID alloc] initWithUUIDBytes:std::bit_cast<std::array<unsigned char, 16>>(id).data()].UUIDString;
    RASMCommandSlot* entry = table[key];
    if (entry == nil) {
        entry = [RASMCommandSlot new];
        table[key] = entry;
    }
    return entry;
}

class Edit_command final : public CRhinoCommand {
public:
    Edit_command(const CRhinoPlugIn& plugin, const ON_UUID& id, ON_wString name, RASMCommandSlot* slot)
        : CRhinoCommand{false, true, &plugin}, id_{id}, name_{std::move(name)}, slot_{slot} {}

    auto CommandUUID() -> UUID override { return id_; }

    auto EnglishCommandName() -> const wchar_t* override { return static_cast<const wchar_t*>(name_); }

    auto RunCommand(const CRhinoCommandContext& context) -> CRhinoCommand::result override {
        const display::Clock::time_point now = display::Clock::now();
        return contain(CRhinoCommand::failure, [&] { return execute(context, now); });
    }

private:
    auto execute(const CRhinoCommandContext& context, display::Clock::time_point now) -> CRhinoCommand::result {
        const std::shared_ptr<State> state = slot_.state.lock();
        const std::optional<Pending_edit> pending = state == nullptr ? std::nullopt : state->take();
        const std::optional<display::List_access> shown = pending.and_then([](const Pending_edit& held) { return display::access_of(held.binding->display, held.binding->list); });
        const CRhinoDoc* const document = context.Document();
        if (!pending || !shown || document == nullptr || pending->part >= shown->list->rows.parts.size()) {
            return CRhinoCommand::nothing;
        }
        display::List& list = *shown->list;
        const rasm_rhino_part& part = list.rows.parts[pending->part];
        std::expected<input::Hold, Refusal> pressed =
            part.input.kind != rasm_rhino_input_kind_hold
                ? input::press(shown->list, std::span{&part.input.component, 1U}, document->RuntimeSerialNumber())
                : present(document->ActiveView(), Refusal::missing).and_then([&, index = pending->part, &owner = shown->list](const CRhinoView& view) {
                      const CRhinoViewport& viewport = view.ActiveViewport();
                      return input::pointer_at(viewport, display::viewless(list, now).placements[index].origin, std::nullopt, now).and_then([&](const input::Pointer& pointer) {
                          return input::press(owner, index, viewport, pointer, document->RuntimeSerialNumber());
                      });
                  });
        if (!pressed) {
            return CRhinoCommand::failure;
        }
        return run_prompt(list, *document, part, *std::move(pressed), now);
    }

    static auto run_prompt(display::List& list, const CRhinoDoc& document, const rasm_rhino_part& part, input::Hold held, display::Clock::time_point now) -> CRhinoCommand::result {
        const rasm_rhino_range named = part.tooltip.count != 0U ? part.tooltip : list.rows.singular;
        const ON_wString prompt = named.count != 0U ? display::text_of(list.rows, named) : ON_wString{};
        for (const std::uint32_t component : held.increments.keys()) {
            const rasm_rhino_format& format = list.rows.formats[list.rows.components[component].format];
            ON_wString text = display::format(list, format, list.values[component].current, document);
            const CRhinoCommand::result got = RhinoGetString(static_cast<const wchar_t*>(prompt), FALSE, text);
            const std::expected<double, display::Parse_error> parsed = got == CRhinoCommand::success ? display::parse(list, format, text, document) : std::unexpected{display::Parse_error::invalid};
            if (!parsed || !input::apply_move(list, held, component, *parsed, now)) {
                input::cancel(list, std::move(held), now);
                return got == CRhinoCommand::success ? CRhinoCommand::failure : got;
            }
        }
        return input::result_of(input::drop(list, std::move(held), now));
    }

    ON_UUID id_;
    ON_wString name_;
    RASMCommandSlot* slot_;
};

template <std::invocable<CRhinoDoc&, const std::shared_ptr<Object_binding>&, const State&> Insert>
auto attach(rasm_rhino_session& session, rasm_rhino_handle list, const rasm_rhino_object_host& object_host, Insert insert) -> std::expected<rasm_rhino_handle, Refusal> {
    return build_from(
        [&](const std::shared_ptr<display::List>&, CRhinoDoc& document, std::span<const rasm_rhino_uuid> associated) {
            return display::add_host(*session.display, [&](rasm_rhino_handle) {
                const auto binding = std::make_shared<Object_binding>(Object_binding{
                    .display = session.display,
                    .widgets = session.widgets,
                    .list = list,
                    .associated = associated | std::views::transform([](const rasm_rhino_uuid& id) { return std::bit_cast<ON_UUID>(id); }) | std::ranges::to<std::vector>(),
                    .grips = session.grips->id(),
                    .object = ON_nil_uuid,
                    .document = document.RuntimeSerialNumber(),
                    .follows = object_host.follows,
                    .hosted = true,
                });
                auto host = std::make_unique<Object_host>(binding);
                return std::invoke(insert, document, binding, *session.widgets).transform([&binding, &host](const ON_UUID& object) noexcept -> std::unique_ptr<display::Host> {
                    binding->object = object;
                    return std::move(host);
                });
            });
        },
        session.display->lists.find(list),
        document_of(object_host.document),
        elements_of(object_host.associated, object_host.associated_count));
}

}

State::State(const ON_UUID& product)
    : product_{product},
      widget_{class_of(product, ON_CLASS_RTTI(CRhinoWidget))},
      geometry_{class_of(product, ON_CLASS_RTTI(CRhinoWidgetGeometry))},
      phantom_{class_of(product, ON_CLASS_RTTI(CRhinoPhantomObject))} {}

auto State::edit(std::shared_ptr<Object_binding> binding, std::uint32_t part) -> ON_wString {
    macro_ = macro_.or_else([this] -> std::optional<ON_wString> {
        const ON_UUID id = uuid_of(product_, "CRhinoCommand");
        RASMCommandSlot* const slot = command_slot_for(id);
        slot.state = weak_from_this();
        if (CRhinoCommand* const existing = RhinoApp().FindCommand(id); existing != nullptr) {
            return ON_wString{L"_-"} + existing->EnglishCommandName();
        }
        const CRhinoPlugInRecord* const record = CRhinoPlugIn::GetLoadedPlugIn(product_);
        const CRhinoPlugIn* const plugin = record == nullptr ? nullptr : record->PlugIn();
        if (plugin == nullptr) {
            return std::nullopt;
        }
        const std::wstring letters =
            std::wstring_view{plugin->PlugInName()} | std::views::filter([](wchar_t letter) { return std::iswalnum(static_cast<wint_t>(letter)) != 0; }) | std::ranges::to<std::wstring>();
        auto made = std::make_unique<Edit_command>(*plugin, id, ON_wString{letters.c_str()} + L"EditValue", slot);
        return RhinoApp().RegisterCommand(made.get()) != 0 ? std::optional{ON_wString{L"_-"} + made.release()->EnglishCommandName()} : std::nullopt;
    });
    pending_edit_ = macro_.transform([&binding, part](const ON_wString&) { return Pending_edit{.binding = std::move(binding), .part = part}; });
    return macro_.value_or(ON_wString{});
}

auto State::intern(const ON_wString& name) -> const ON_wString& {
    const auto found = std::ranges::find(names_, name);
    return found != names_.end() ? *found : names_.emplace_back(name);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_widgets_object_add(rasm_rhino_session* session, rasm_rhino_handle list, const rasm_rhino_object_host* object_host, rasm_rhino_handle* host) noexcept {
    return boundary(borrowed(host), [session, list, object_host] {
        return build_from([list](rasm_rhino_session& held, const rasm_rhino_object_host& spec) { return attach(held, list, spec, Defined_widget::insert); },
                          present(session, Refusal::invalid),
                          present(object_host, Refusal::invalid));
    });
}

extern "C" rasm_rhino_status rasm_rhino_widgets_phantom_object_add(rasm_rhino_session* session, rasm_rhino_handle list, uint32_t document, rasm_rhino_handle* host) noexcept {
    return boundary(borrowed(host), [session, list, document] {
        return present(session, Refusal::invalid).and_then([list, document](rasm_rhino_session& held) {
            return attach(held, list, rasm_rhino_object_host{.associated = nullptr, .associated_count = 0U, .document = document, .follows = false}, Defined_phantom_object::insert);
        });
    });
}

}
