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
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/main_thread.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/session.hpp"
#include "rhino/runtime/status.hpp"
#include "rhino/widgets/state.hpp"
#include "rhino/widgets/widgets.h"

namespace rasm::rhino::widgets {

// --- [MODELS] --------------------------------------------------------------------------

struct ObjectBinding {
    std::weak_ptr<display::State> display;
    std::weak_ptr<State> widgets;
    RasmRhinoHandle list;
    std::vector<ON_UUID> associated;
    ON_UUID grips;
    ON_UUID object;
    unsigned int document;
    bool follows;
    bool hosted;
};

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct PendingDrop {
    ON_UUID source;
    std::vector<input::Hold> held;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [IDENTITIES]

auto network_order(ON_UUID id) noexcept -> ON_UUID {
    if constexpr (std::endian::native == std::endian::little) {
        id.Data1 = std::byteswap(id.Data1);
        id.Data2 = std::byteswap(id.Data2);
        id.Data3 = std::byteswap(id.Data3);
    }
    return id;
}

auto uuid_of(const ON_UUID& product, std::string_view name) -> ON_UUID {
    const auto space = std::bit_cast<std::array<std::byte, sizeof(ON_UUID)>>(network_order(product));
    ON_SHA1 digest;
    digest.AccumulateBytes(space.data(), space.size());
    digest.AccumulateBytes(name.data(), name.size());
    const ON_SHA1_Hash hash = digest.Hash();
    return network_order(std::bit_cast<ON_UUID>([&hash] {
        std::array<std::uint8_t, sizeof(ON_UUID)> bytes{};
        std::ranges::copy(std::span{hash.m_digest}.first<sizeof(ON_UUID)>(), bytes.begin());
        bytes[6] = static_cast<std::uint8_t>((bytes[6] & 0x0FU) | 0x50U);
        bytes[8] = static_cast<std::uint8_t>((bytes[8] & 0x3FU) | 0x80U);
        return bytes;
    }()));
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

auto raise(const ObjectBinding& binding, RasmRhinoDisplayEventKind kind, const ON_Xform& xform) -> void {
    if (const std::optional<display::ListAccess> shown = display::access_of(binding.display, binding.list); shown && binding.hosted) {
        RasmRhinoDisplayEvent event = input::event_of(kind, {.document = binding.document, .id = std::bit_cast<RasmRhinoUuid>(binding.object)}, ON_3dPoint::Origin, 0U);
        event.xform = std::bit_cast<RasmRhinoXform>(xform);
        static_cast<void>(input::raise(*shown->list, event));
    }
}

// --- [DOCUMENT]

auto delete_object(unsigned int serial, const ON_UUID& id) -> void {
    CRhinoDoc* const document = CRhinoDoc::FromRuntimeSerialNumber(serial);
    if (const CRhinoObject* const object = document == nullptr ? nullptr : CRhinoObject::FromId(serial, id); object != nullptr) {
        document->DeleteObject(CRhinoObjRef{object}, true, true);
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

class ObjectHost final : public display::Host {
public:
    explicit ObjectHost(std::shared_ptr<ObjectBinding> binding) noexcept
        : display::Host{binding->list}, binding_{std::move(binding)} {}

    ObjectHost(const ObjectHost&) = delete("host pool holds each host by address");
    ObjectHost(ObjectHost&&) = delete("host pool holds each host by address");
    auto operator=(const ObjectHost&) -> ObjectHost& = delete("host pool holds each host by address");
    auto operator=(ObjectHost&&) -> ObjectHost& = delete("host pool holds each host by address");

    ~ObjectHost() override {
        binding_->hosted = false;
        delete_object(binding_->document, binding_->object);
    }

    auto shows(const CRhinoViewport& viewport) const -> bool override {
        const CRhinoObject* const object = viewport.DocumentRuntimeSerialNumber() == binding_->document ? CRhinoObject::FromId(binding_->document, binding_->object) : nullptr;
        return object != nullptr && object->IsVisible() && object->IsActiveInViewport(viewport);
    }

    auto extends(const CRhinoViewport&) const -> bool override { return false; }

private:
    std::shared_ptr<ObjectBinding> binding_;
};

template <std::derived_from<CRhinoObject> Base>
class DefinedObject : public Base {
public:
    template <typename... Arguments>
    DefinedObject(std::shared_ptr<ObjectBinding> binding, const ON_ClassId& identity, Arguments&&... arguments)
        : Base{std::forward<Arguments>(arguments)...}, binding_{std::move(binding)}, identity_{identity} {}

    DefinedObject(const DefinedObject& other)
        : Base{}, binding_{other.binding_}, identity_{other.identity_} {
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
        binding_ = other.binding_;
        return true;
    }

    auto ShortDescription(bool plural) const -> const wchar_t* override {
        const std::optional<display::ListAccess> shown = access();
        const std::shared_ptr<State> widgets = binding_->widgets.lock();
        const RasmRhinoRange name = shown ? (plural ? shown->list->rows.plural : shown->list->rows.singular) : RasmRhinoRange{};
        return widgets != nullptr && name.count != 0U ? static_cast<const wchar_t*>(widgets->intern(display::text_of(shown->list->rows, name))) : L"";
    }

    // --- [DISPLAY]

    auto Draw(CRhinoDisplayPipeline& pipeline) const -> void override {
        if (const std::optional<display::ListAccess> shown = access()) {
            display::List& list = *shown->list;
            const std::uint32_t inputs = inputs_of();
            const display::MarkState marked{.selected = this->IsSelected() != 0};
            for (const std::uint32_t part :
                 std::views::indices(static_cast<std::uint32_t>(list.rows.parts.size())) | std::views::filter([&](std::uint32_t index) { return takes(list, inputs, index); })) {
                display::mark(list, part, marked);
            }
            display::draw(list, *shown->state, pipeline, {.inputs = inputs}, display::Clock::now());
        }
    }

    auto BoundingBox() const -> ON_BoundingBox override {
        const std::optional<display::ListAccess> shown = access();
        return shown ? display::bounds_of(*shown->list, std::nullopt, display::Clock::now()) : ON_BoundingBox::EmptyBoundingBox;
    }

    auto BoundingBox(const CRhinoViewport* viewport) const -> ON_BoundingBox override {
        const std::optional<display::ListAccess> shown = access();
        return shown ? display::bounds_of(*shown->list, viewport == nullptr ? std::nullopt : std::optional<const CRhinoViewport&>{*viewport}, display::Clock::now()) : ON_BoundingBox::EmptyBoundingBox;
    }

    // --- [SELECTION]

    auto Pick(const CRhinoPickContext& context, CRhinoObjRefArray& picked) const -> int override {
        const std::optional<display::ListAccess> shown = access();
        bool inside = false;
        if (!shown || !context.PickBox(display::bounds_of(*shown->list, std::nullopt, display::Clock::now()), &inside)) {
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
        unreachable_enumerator();
    }

    auto OnDoubleClick(const CRhinoDoubleClickContext& context) const -> ON_wString override {
        const std::optional<display::ListAccess> shown = access();
        const std::shared_ptr<State> widgets = binding_->widgets.lock();
        const CRhinoPickContext* const pick = context.PickContext();
        const std::optional<display::Hit> hit =
            shown && pick != nullptr ? display::pick(*shown->list, *pick, {.inputs = input::hold_inputs | (1U << std::to_underlying(RasmRhinoInputKindChoose))}) : std::nullopt;
        return hit && widgets != nullptr ? widgets->edit(binding_, hit->part) : ON_wString{};
    }

    auto SnapTo(const CRhinoSnapContext& context, CRhinoSnapEvent& event) const -> bool override {
        const std::optional<display::ListAccess> shown = access();
        const CRhinoViewport* const viewport = context.m_view != nullptr ? &context.m_view->ActiveViewport() : CRhinoViewport::FromViewportId(context.m_snap_viewport_id);
        if (!shown || viewport == nullptr) {
            return false;
        }
        display::List& list = *shown->list;
        const auto evaluation = std::ranges::find(list.evaluations, viewport->RuntimeSerialNumber(), &display::Evaluation::viewport);
        if (evaluation == list.evaluations.end()) {
            return false;
        }
        const std::uint32_t inputs = inputs_of();
        const auto snapping = [&](std::uint32_t part) { return evaluation->placements[part].visible && takes(list, inputs, part); };
        bool snapped = false;
        for (const std::uint32_t primitive : std::views::indices(static_cast<std::uint32_t>(list.rows.parts.size())) | std::views::filter(snapping)
                                                 | std::views::transform([&list](std::uint32_t part) { return display::indices_of(list.rows.parts[part].primitives); }) | std::views::join) {
            if (display::snap(list, *evaluation, primitive, *this, context, event)) {
                snapped = true;
            }
        }
        return snapped;
    }

    // --- [GRIPS]

    auto EnableGrips(bool enabled) -> void override {
        if (!enabled) {
            Base::EnableGrips(false);
            return;
        }
        std::unique_ptr<CRhinoObjectGrips> made = grips::grips_of(
            binding_->display,
            binding_->list,
            binding_->grips,
            input::hold_inputs,
            [this](display::List&, std::vector<input::Hold> held, display::Clock::time_point) -> std::unique_ptr<CRhinoObject> {
                std::unique_ptr<ON_Object> copied{this->Duplicate()};
                if (copied == nullptr || !copied->IsKindOf(&identity_.get())) {
                    return nullptr;
                }
                const ON_UUID source = this->ModelObjectId();
                static_cast<DefinedObject&>(*copied).pending_drop_ = PendingDrop{.source = source, .held = std::move(held)};
                return std::unique_ptr<CRhinoObject>{static_cast<DefinedObject*>(copied.release())};
            },
            display::Clock::now());
        if (CRhinoObjectGrips* const adopted = made.release(); !this->EnableCustomGrips(adopted)) {
            made.reset(adopted);
        }
    }

protected:
    // --- [DOCUMENT]

    auto complete_drop(display::Clock::time_point now) -> void {
        std::optional<PendingDrop> landed = std::exchange(pending_drop_, std::nullopt);
        const std::optional<display::ListAccess> shown = access();
        if (!landed || !shown) {
            return;
        }
        if (this->ModelObjectId() == landed->source) {
            input::drop(*shown->list, landed->held, std::nullopt, now);
            return;
        }
        for (input::Hold& held : landed->held) {
            input::cancel(*shown->list, std::move(held), now);
        }
        post([document = this->DocumentRuntimeSerialNumber(), copy = this->ModelObjectId()] { delete_object(document, copy); });
    }

    // --- [RESIDENCE]

    auto InternalVirtual_IsSelectable(bool selection, bool grips, bool locking, bool visibility) const -> bool override {
        return access().has_value() && Base::InternalVirtual_IsSelectable(selection, grips, locking, visibility);
    }

    auto access() const -> std::optional<display::ListAccess> { return display::access_of(binding_->display, binding_->list); }

    auto binding() const noexcept -> const std::shared_ptr<ObjectBinding>& { return binding_; }

private:
    std::shared_ptr<ObjectBinding> binding_;
    std::reference_wrapper<const ON_ClassId> identity_;
    std::optional<PendingDrop> pending_drop_;

    static auto takes(const display::List& list, std::uint32_t inputs, std::uint32_t part) noexcept -> bool {
        return ((inputs >> static_cast<std::uint32_t>(list.rows.parts[part].input.kind)) & 1U) != 0U;
    }

    auto inputs_of() const -> std::uint32_t { return this->m_grips != nullptr && this->m_grips->IsCustom(binding_->grips) ? ~input::hold_inputs : ~0U; }
};

class DefinedWidgetGeometry final : public CRhinoWidgetGeometry {
public:
    explicit DefinedWidgetGeometry(const ON_ClassId& identity) noexcept
        : identity_{identity} {}

    DefinedWidgetGeometry(const DefinedWidgetGeometry& other) = default;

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
    DefinedWidget(std::shared_ptr<ObjectBinding> binding, const ON_ClassId& identity, const ON_ClassId& geometry)
        : DefinedObject{std::move(binding), identity}, geometry_{geometry} {}

    DefinedWidget(const DefinedWidget& other)
        : DefinedObject{other}, geometry_{other.geometry_} {}

    DefinedWidget(DefinedWidget&&) = delete("Rhino duplicates widgets through Internal_DeepCopy alone");
    auto operator=(const DefinedWidget&) -> DefinedWidget& = delete("widgets copy through CopyFrom, which tests the class identity first");
    auto operator=(DefinedWidget&&) -> DefinedWidget& = delete("widgets copy through CopyFrom, which tests the class identity first");
    ~DefinedWidget() override = default;

    // --- [DOCUMENT]

    static auto insert(CRhinoDoc& document, const std::shared_ptr<ObjectBinding>& binding, const State& widgets) -> std::expected<ON_UUID, Refusal> {
        const ON_UUID id = RhCreateWidget(document, std::make_unique<DefinedWidget>(binding, widgets.widget(), widgets.geometry()).release());
        return present(CRhinoObject::FromId(document.RuntimeSerialNumber(), id), Refusal::Declined).transform([&id](const CRhinoObject& widget) {
            widget.Select(false);
            return id;
        });
    }

    auto OnWidgetDeleted() -> void override { deleted_ = true; }

    // --- [ASSOCIATION]

    auto IsAssociatedWithObject(const CRhinoObject& object) const -> bool override { return std::ranges::contains(binding()->associated, object.ModelObjectId()); }

    auto MovesWithAssociatedObjects() const -> bool override { return binding()->follows; }

    // --- [TRANSFORMS]

    auto VetoTransformObject(CRhinoDoc&, bool deletes, bool, bool) const -> bool override { return !deletes; }

    auto ApplyTransformation(const ON_Xform& xform) -> void override { raise(*binding(), RasmRhinoDisplayEventKindTransformed, xform); }

    auto GetXformTrans(ON_Xform& frame) const -> bool override {
        frame = ON_Xform::IdentityTransformation;
        return true;
    }

    auto GumballHack(const CRhinoDoc&, CRhinoGumball& gumball, bool) const -> bool override {
        const std::optional<display::ListAccess> shown = access();
        const RasmRhinoRange frame = shown ? shown->list->rows.frame : RasmRhinoRange{};
        if (frame.count != display::plane_components) {
            return false;
        }
        const std::span<const display::Value> values = display::slice(shown->list->values, frame);
        const auto at = [values](std::size_t first) { return ON_3dVector{values[first].current, values[first + 1U].current, values[first + 2U].current}; };
        const ON_Plane plane{ON_3dPoint{at(0U)}, at(3U), at(6U)};
        ON_BoundingBox local = display::bounds_of(*shown->list, std::nullopt, display::Clock::now());
        ON_Xform to_plane;
        return plane.IsValid() && to_plane.ChangeBasis(ON_Plane::World_xy, plane) && local.Transform(to_plane) && gumball.SetFromBoundingBox(plane, local);
    }

    // --- [GEOMETRY]

    auto NewGeometry() const -> CRhinoWidgetGeometry* override { return std::make_unique<DefinedWidgetGeometry>(geometry_).release(); }

    auto NewGeometryForMovedGrip(const CRhinoWidgetGrip&) const -> CRhinoWidgetGeometry* override { return nullptr; }

    auto SetGeometryWhenGripDropped(CRhinoWidgetGeometry&, bool) -> void override {}

    auto GetGripPoints(ON_3dPointArray&) const -> void override {}

    auto AddToDrawCache(CRhinoWidgetGeometry&) -> void override {}

    auto DrawFeedback(const ON_Xform&, CRhinoDisplayPipeline&) const -> void override {}

    auto UpdateFeedbackManager(const CRhinoWidgetGeometry&, const ON_Xform&) const -> void override {}

protected:
    // --- [NOTIFICATIONS]

    auto AddToDocNotification() -> void override {
        CRhinoWidget::AddToDocNotification();
        complete_drop(display::Clock::now());
        post([document = DocumentRuntimeSerialNumber(), id = ModelObjectId()] {
            if (const CRhinoObject* const object = CRhinoObject::FromId(document, id); object != nullptr && object->GripsOn() == 0) {
                const_cast<CRhinoObject&>(*object).EnableGrips(true);
            }
        });
    }

    auto DeleteFromDocNotification() -> void override {
        CRhinoWidget::DeleteFromDocNotification();
        post([binding = binding(), kind = std::exchange(deleted_, false) ? RasmRhinoDisplayEventKindRemoved : RasmRhinoDisplayEventKindDetached] {
            raise(*binding, kind, ON_Xform::IdentityTransformation);
        });
    }

private:
    std::reference_wrapper<const ON_ClassId> geometry_;
    bool deleted_{};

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

    // --- [DOCUMENT]

    static auto insert(CRhinoDoc& document, const std::shared_ptr<ObjectBinding>& binding, const State& widgets) -> std::expected<ON_UUID, Refusal> {
        auto made = std::make_unique<DefinedPhantomObject>(binding, widgets.phantom(), document.DefaultObjectAttributes());
        if (!document.AddObject(made.get())) {
            return std::unexpected{Refusal::Declined};
        }
        return made.release()->ModelObjectId();
    }

    // --- [NOTIFICATIONS]

    auto AddToDocNotification() -> void override {
        CRhinoPhantomObject::AddToDocNotification();
        complete_drop(display::Clock::now());
    }

    auto DeleteFromDocNotification() -> void override {
        CRhinoPhantomObject::DeleteFromDocNotification();
        post([binding = binding()] { raise(*binding, RasmRhinoDisplayEventKindRemoved, ON_Xform::IdentityTransformation); });
    }

private:
    auto Internal_DeepCopy() const -> ON_Object* override { return std::make_unique<DefinedPhantomObject>(*this).release(); }
};

class EditCommand final : public CRhinoCommand {
public:
    EditCommand(const CRhinoPlugIn& plugin, const ON_UUID& id, ON_wString name, std::weak_ptr<State> state)
        : CRhinoCommand{false, true, &plugin}, id_{id}, name_{std::move(name)}, state_{std::move(state)} {}

    auto CommandUUID() -> UUID override { return id_; }

    auto EnglishCommandName() -> const wchar_t* override { return static_cast<const wchar_t*>(name_); }

    auto RunCommand(const CRhinoCommandContext& context) -> CRhinoCommand::result override {
        const display::Clock::time_point now = display::Clock::now();
        const std::shared_ptr<State> state = state_.lock();
        const std::optional<PendingEdit> pending = state == nullptr ? std::nullopt : state->take();
        const std::optional<display::ListAccess> shown = pending.and_then([](const PendingEdit& held) { return display::access_of(held.binding->display, held.binding->list); });
        const CRhinoDoc* const document = context.Document();
        if (!pending || !shown || document == nullptr || pending->part >= shown->list->rows.parts.size()) {
            return CRhinoCommand::nothing;
        }
        display::List& list = *shown->list;
        const RasmRhinoPart& part = list.rows.parts[pending->part];
        std::expected<input::Hold, Refusal> pressed = part.input.kind != RasmRhinoInputKindHold
                                                          ? input::press(shown->list, std::span{&part.input.component, 1U}, document->RuntimeSerialNumber())
                                                          : present(document->ActiveView(), Refusal::Missing).and_then([&, index = pending->part, &owner = shown->list](const CRhinoView& view) {
                                                                const CRhinoViewport& viewport = view.ActiveViewport();
                                                                const std::optional<input::Pointer> pointer =
                                                                    input::pointer_at(viewport, display::viewless(list, now).placements[index].origin, std::nullopt, now);
                                                                return pointer ? input::press(owner, index, viewport, *pointer, document->RuntimeSerialNumber()) : std::unexpected{Refusal::Missing};
                                                            });
        if (!pressed) {
            return CRhinoCommand::failure;
        }
        input::Hold held = std::move(*pressed);
        const RasmRhinoRange named = part.tooltip.count != 0U ? part.tooltip : list.rows.singular;
        const ON_wString prompt = named.count != 0U ? display::text_of(list.rows, named) : ON_wString{};
        for (const std::uint32_t component : held.increments.keys()) {
            const RasmRhinoFormat& format = list.rows.formats[list.rows.components[component].format];
            ON_wString text = display::format(list, format, list.values[component].current, *document);
            const CRhinoCommand::result got = RhinoGetString(static_cast<const wchar_t*>(prompt), FALSE, text);
            const std::expected<double, display::ParseError> parsed = got == CRhinoCommand::success ? display::parse(list, format, text, *document) : std::unexpected{display::ParseError::Invalid};
            if (!parsed || !input::apply_move(list, held, component, display::typed_value(format, *parsed), now)) {
                input::cancel(list, std::move(held), now);
                return got == CRhinoCommand::success ? CRhinoCommand::failure : got;
            }
        }
        return input::drop(list, std::span{&held, 1U}, std::nullopt, now) == RasmRhinoStatusDone ? CRhinoCommand::success : CRhinoCommand::failure;
    }

private:
    ON_UUID id_;
    ON_wString name_;
    std::weak_ptr<State> state_;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

template <std::invocable<CRhinoDoc&, const std::shared_ptr<ObjectBinding>&, const State&> Insert>
auto attach(RasmRhinoSession& session, RasmRhinoHandle list, const RasmRhinoObjectHost& object_host, Insert insert) -> std::expected<RasmRhinoHandle, Refusal> {
    return build_from(
        [&](const std::shared_ptr<display::List>&, CRhinoDoc& document, std::span<const RasmRhinoUuid> associated) {
            return session.display->hosts.add([&](RasmRhinoHandle) {
                const auto binding = std::make_shared<ObjectBinding>(ObjectBinding{
                    .display = session.display,
                    .widgets = session.widgets,
                    .list = list,
                    .associated = associated | std::views::transform([](const RasmRhinoUuid& id) { return std::bit_cast<ON_UUID>(id); }) | std::ranges::to<std::vector>(),
                    .grips = session.grips->id(),
                    .object = ON_nil_uuid,
                    .document = document.RuntimeSerialNumber(),
                    .follows = object_host.follows != 0U,
                    .hosted = true,
                });
                return std::invoke(insert, document, binding, *session.widgets).transform([&binding](const ON_UUID& object) -> std::unique_ptr<display::Host> {
                    binding->object = object;
                    return std::make_unique<ObjectHost>(binding);
                });
            });
        },
        session.display->lists.find(list),
        document_of(object_host.document),
        elements_of(object_host.associated, object_host.associated_count));
}

}

// --- [SERVICES] ------------------------------------------------------------------------

State::State(const ON_UUID& product)
    : product_{product},
      widget_{class_of(product, ON_CLASS_RTTI(CRhinoWidget))},
      geometry_{class_of(product, ON_CLASS_RTTI(CRhinoWidgetGeometry))},
      phantom_{class_of(product, ON_CLASS_RTTI(CRhinoPhantomObject))} {}

auto State::edit(std::shared_ptr<ObjectBinding> binding, std::uint32_t part) -> ON_wString {
    macro_ = macro_.or_else([this] -> std::optional<ON_wString> {
        const CRhinoPlugInRecord* const record = CRhinoPlugIn::GetLoadedPlugIn(product_);
        const CRhinoPlugIn* const plugin = record == nullptr ? nullptr : record->PlugIn();
        if (plugin == nullptr) {
            return std::nullopt;
        }
        const std::wstring letters =
            std::wstring_view{plugin->PlugInName()} | std::views::filter([](wchar_t letter) { return std::iswalnum(static_cast<wint_t>(letter)) != 0; }) | std::ranges::to<std::wstring>();
        auto made = std::make_unique<EditCommand>(*plugin, uuid_of(product_, "CRhinoCommand"), ON_wString{letters.c_str()} + L"EditValue", weak_from_this());
        return RhinoApp().RegisterCommand(made.get()) != 0 ? std::optional{ON_wString{L"_-"} + made.release()->EnglishCommandName()} : std::nullopt;
    });
    pending_edit_ = macro_.transform([&binding, part](const ON_wString&) { return PendingEdit{.binding = std::move(binding), .part = part}; });
    return macro_.value_or(ON_wString{});
}

auto State::intern(const ON_wString& name) -> const ON_wString& {
    const auto found = std::ranges::find(names_, name);
    return found != names_.end() ? *found : names_.emplace_back(name);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_widgets_object_add(RasmRhinoSession* session, RasmRhinoHandle list, const RasmRhinoObjectHost* object_host, RasmRhinoHandle* host) noexcept {
    return status_of(attach(*session, list, *object_host, DefinedWidget::insert), *host);
}

extern "C" RasmRhinoStatus rasm_rhino_widgets_phantom_object_add(RasmRhinoSession* session, RasmRhinoHandle list, uint32_t document, RasmRhinoHandle* host) noexcept {
    return status_of(attach(*session, list, RasmRhinoObjectHost{.associated = nullptr, .associated_count = 0U, .document = document, .follows = 0U}, DefinedPhantomObject::insert), *host);
}

}
