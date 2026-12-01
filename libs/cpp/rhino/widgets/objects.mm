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

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::uint32_t body_inputs = ~input::hold_inputs;

constexpr std::uint32_t entry_inputs = input::hold_inputs | (1U << std::to_underlying(RasmRhinoInputKindChoose));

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
    const std::string_view name{base.ClassName()};
    const ON_UUID id = uuid_of(product, name);
    if (const ON_ClassId* const registered = ON_ClassId::ClassId(id); registered != nullptr) {
        return *registered;
    }
    ON_String product_text;
    ON_String id_text;
    const std::string class_name = std::format("{} {}", name, std::string_view{ON_UuidToString(product, product_text)});
    if (class_name.size() > 79U) {
        verbose_abort("ON_ClassId name past 79 characters");
    }
    return *std::make_unique<ON_ClassId>(class_name.c_str(), name.data(), nullptr, ON_UuidToString(id, id_text)).release();
}

// --- [EVENTS]

auto event_of(RasmRhinoDisplayEventKind kind, const ObjectBinding& binding, const ON_Xform& xform) -> RasmRhinoDisplayEvent {
    return {
        .values = nullptr,
        .text = nullptr,
        .replacement = nullptr,
        .value_count = 0U,
        .text_count = 0U,
        .xform = std::bit_cast<RasmRhinoXform>(xform),
        .point = std::bit_cast<RasmRhinoPoint>(ON_3dPoint::Origin),
        .object = {.document = binding.document, .id = std::bit_cast<RasmRhinoUuid>(binding.object)},
        .edit = 0U,
        .kind = kind,
    };
}

auto notify_end(const std::shared_ptr<ObjectBinding>& binding, RasmRhinoDisplayEventKind kind) -> void {
    if (const std::optional<grips::ListAccess> shown = grips::access_of(binding->display, binding->list); shown && binding->hosted) {
        input::notify(*shown->list, event_of(kind, *binding, ON_Xform::IdentityTransformation));
    }
}

// --- [EDITS]

auto edit_values(const CRhinoDoc& document, const grips::ListAccess& shown, std::uint32_t index, display::Clock::time_point now) -> CRhinoCommand::result {
    display::List& list = *shown.list;
    const RasmRhinoPart& part = list.rows.parts[index];
    const std::optional<const CRhinoDoc&> held_document{document};
    const CRhinoView* const view = document.ActiveView();
    std::expected<input::Hold, Refusal> pressed = part.input.kind != RasmRhinoInputKindHold ? input::press(shown.list, std::span{&part.input.component, 1U}, document.RuntimeSerialNumber())
                                                  : view == nullptr ? std::expected<input::Hold, Refusal>{std::unexpected{Refusal::Missing}}
                                                                    : input::press(shown.list,
                                                                                   index,
                                                                                   view->ActiveViewport(),
                                                                                   grips::pointer_of(view->ActiveViewport(), display::viewless(list, now).placements[index].origin, std::nullopt, now),
                                                                                   document.RuntimeSerialNumber());
    if (!pressed) {
        return CRhinoCommand::failure;
    }
    input::Hold held = std::move(*pressed);
    const RasmRhinoRange named = part.tooltip.count != 0U ? part.tooltip : list.rows.singular;
    const ON_wString prompt = named.count != 0U ? display::text_of(list.rows, named) : ON_wString{};
    for (const std::uint32_t component : held.components) {
        const RasmRhinoFormat& format = list.rows.formats[list.rows.components[component].format];
        ON_wString text = display::format(list, format, list.values[component].current, held_document);
        const CRhinoCommand::result got = RhinoGetString(static_cast<const wchar_t*>(prompt), FALSE, text);
        const std::expected<double, input::ParseError> parsed = got == CRhinoCommand::success ? input::parse(list, format, text, held_document) : std::unexpected{input::ParseError::Invalid};
        if (!parsed || !input::apply_move(list, held, component, input::typed_value(format, *parsed), now)) {
            input::cancel(list, std::move(held), now);
            return got == CRhinoCommand::success ? CRhinoCommand::failure : got;
        }
    }
    return input::drop(list, std::span{&held, 1U}, std::nullopt, now) == RasmRhinoStatusDone ? CRhinoCommand::success : CRhinoCommand::failure;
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
        CRhinoDoc* const document = CRhinoDoc::FromRuntimeSerialNumber(binding_->document);
        if (const CRhinoObject* const object = document == nullptr ? nullptr : CRhinoObject::FromId(binding_->document, binding_->object); object != nullptr) {
            document->DeleteObject(CRhinoObjRef{object}, true, true);
        }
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
        const std::optional<grips::ListAccess> shown = access();
        const std::shared_ptr<State> widgets = binding_->widgets.lock();
        const RasmRhinoRange name = shown ? (plural ? shown->list->rows.plural : shown->list->rows.singular) : RasmRhinoRange{};
        return widgets != nullptr && name.count != 0U ? static_cast<const wchar_t*>(widgets->intern(display::text_of(shown->list->rows, name))) : L"";
    }

    // --- [DISPLAY]

    auto Draw(CRhinoDisplayPipeline& pipeline) const -> void override {
        if (const std::optional<grips::ListAccess> shown = access()) {
            display::List& list = *shown->list;
            const std::uint32_t inputs = inputs_of();
            for (const std::uint32_t part :
                 std::views::indices(static_cast<std::uint32_t>(list.rows.parts.size())) | std::views::filter([&](std::uint32_t index) { return takes(list, inputs, index); })) {
                display::mark(list, part, {.selected = this->IsSelected() != 0, .locked = false});
            }
            display::draw(list, *shown->state, pipeline, selection_of(list), display::Clock::now());
        }
    }

    auto BoundingBox() const -> ON_BoundingBox override {
        const std::optional<grips::ListAccess> shown = access();
        return shown ? display::bounds_of(*shown->list, std::nullopt, display::Clock::now()) : ON_BoundingBox::EmptyBoundingBox;
    }

    auto BoundingBox(const CRhinoViewport* viewport) const -> ON_BoundingBox override {
        const std::optional<grips::ListAccess> shown = access();
        return shown ? display::bounds_of(*shown->list, viewport == nullptr ? std::nullopt : std::optional<const CRhinoViewport&>{*viewport}, display::Clock::now()) : ON_BoundingBox::EmptyBoundingBox;
    }

    // --- [SELECTION]

    auto Pick(const CRhinoPickContext& context, CRhinoObjRefArray& picked) const -> int override {
        const std::optional<grips::ListAccess> shown = access();
        bool inside = false;
        if (!shown || !context.PickBox(display::bounds_of(*shown->list, std::nullopt, display::Clock::now()), &inside)) {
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
        unreachable_enumerator();
    }

    auto OnDoubleClick(const CRhinoDoubleClickContext& context) const -> ON_wString override {
        const std::optional<grips::ListAccess> shown = access();
        const std::shared_ptr<State> widgets = binding_->widgets.lock();
        const CRhinoPickContext* const pick = context.PickContext();
        const std::optional<display::Hit> hit =
            shown && pick != nullptr
                ? grips::hit_of(
                      *shown->list,
                      *pick,
                      {.port = std::nullopt, .inputs = entry_inputs, .parts = {.first = 0U, .count = static_cast<std::uint32_t>(shown->list->rows.parts.size())}, .depth = display::Depth::Every})
                : std::nullopt;
        return hit && widgets != nullptr ? widgets->edit(binding_, hit->part) : ON_wString{};
    }

    auto SnapTo(const CRhinoSnapContext& context, CRhinoSnapEvent& event) const -> bool override {
        const std::optional<grips::ListAccess> shown = access();
        const CRhinoViewport* const viewport = context.m_view != nullptr ? &context.m_view->ActiveViewport() : CRhinoViewport::FromViewportId(context.m_snap_viewport_id);
        if (!shown || viewport == nullptr) {
            return false;
        }
        const display::List& list = *shown->list;
        const auto evaluation = std::ranges::find(shown->list->evaluations, viewport->RuntimeSerialNumber(), &display::Evaluation::viewport);
        if (evaluation == shown->list->evaluations.end()) {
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
            [this](const CRhinoObject&, display::List&, std::vector<input::Hold> held, display::Clock::time_point) { return candidate(std::move(held)); },
            display::Clock::now());
        if (CRhinoObjectGrips* const adopted = made.release(); !this->EnableCustomGrips(adopted)) {
            made.reset(adopted);
        }
    }

protected:
    // --- [DOCUMENT]

    auto complete_drop(display::Clock::time_point now) -> void {
        std::optional<PendingDrop> landed = std::exchange(pending_drop_, std::nullopt);
        const std::optional<grips::ListAccess> shown = access();
        if (!landed || !shown) {
            return;
        }
        if (this->ModelObjectId() == landed->source) {
            input::drop(*shown->list, landed->held, now);
        } else {
            for (input::Hold& held : landed->held) {
                input::cancel(*shown->list, std::move(held), now);
            }
            post([document = this->DocumentRuntimeSerialNumber(), copy = this->ModelObjectId()] {
                CRhinoDoc* const held = CRhinoDoc::FromRuntimeSerialNumber(document);
                if (const CRhinoObject* const object = held == nullptr ? nullptr : CRhinoObject::FromId(document, copy); object != nullptr) {
                    held->DeleteObject(CRhinoObjRef{object}, true, true);
                }
            });
        }
    }

    // --- [RESIDENCE]

    auto InternalVirtual_IsSelectable(bool selection, bool grips, bool locking, bool visibility) const -> bool override {
        return access().has_value() && Base::InternalVirtual_IsSelectable(selection, grips, locking, visibility);
    }

    auto access() const -> std::optional<grips::ListAccess> { return grips::access_of(binding_->display, binding_->list); }

    auto binding() const noexcept -> const std::shared_ptr<ObjectBinding>& { return binding_; }

private:
    std::shared_ptr<ObjectBinding> binding_;
    std::reference_wrapper<const ON_ClassId> identity_;
    std::optional<PendingDrop> pending_drop_;

    static auto takes(const display::List& list, std::uint32_t inputs, std::uint32_t part) noexcept -> bool {
        return ((inputs >> static_cast<std::uint32_t>(list.rows.parts[part].input.kind)) & 1U) != 0U;
    }

    auto inputs_of() const -> std::uint32_t { return this->m_grips != nullptr && this->m_grips->IsCustom(binding_->grips) ? body_inputs : ~0U; }

    auto selection_of(const display::List& list) const -> display::Selection {
        return {.port = std::nullopt, .inputs = inputs_of(), .parts = {.first = 0U, .count = static_cast<std::uint32_t>(list.rows.parts.size())}, .depth = display::Depth::Every};
    }

    auto candidate(std::vector<input::Hold> held) const -> std::unique_ptr<CRhinoObject> {
        std::unique_ptr<ON_Object> copied{this->Duplicate()};
        if (copied == nullptr || !copied->IsKindOf(&identity_.get())) {
            return nullptr;
        }
        const ON_UUID source = this->ModelObjectId();
        static_cast<DefinedObject&>(*copied).pending_drop_ = PendingDrop{.source = source, .held = std::move(held)};
        return std::unique_ptr<CRhinoObject>{static_cast<DefinedObject*>(copied.release())};
    }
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
        auto made = std::make_unique<DefinedWidget>(binding, widgets.widget(), widgets.geometry());
        DefinedWidget* const widget = made.get();
        const ON_UUID id = RhCreateWidget(document, made.release());
        if (CRhinoObject::FromId(document.RuntimeSerialNumber(), id) != widget) {
            made.reset(widget);
            return std::unexpected{Refusal::Declined};
        }
        if (widget->IsDeleted()) {
            return std::unexpected{Refusal::Declined};
        }
        widget->Select(false);
        return id;
    }

    auto OnWidgetDeleted() -> void override { deleted_ = true; }

    // --- [ASSOCIATION]

    auto IsAssociatedWithObject(const CRhinoObject& object) const -> bool override { return std::ranges::contains(binding()->associated, object.ModelObjectId()); }

    auto MovesWithAssociatedObjects() const -> bool override { return binding()->follows; }

    // --- [TRANSFORMS]

    auto VetoTransformObject(CRhinoDoc&, bool deletes, bool, bool) const -> bool override { return !deletes; }

    auto ApplyTransformation(const ON_Xform& xform) -> void override {
        if (const std::optional<grips::ListAccess> shown = access(); shown && binding()->hosted) {
            input::notify(*shown->list, event_of(RasmRhinoDisplayEventKindTransformed, *binding(), xform));
        }
    }

    auto GetXformTrans(ON_Xform& frame) const -> bool override {
        frame = ON_Xform::IdentityTransformation;
        return true;
    }

    auto GumballHack(const CRhinoDoc&, CRhinoGumball& gumball, bool) const -> bool override {
        const std::optional<grips::ListAccess> shown = access();
        const RasmRhinoRange frame = shown ? shown->list->rows.frame : RasmRhinoRange{.first = 0U, .count = 0U};
        if (frame.count != display::plane_components) {
            return false;
        }
        const std::span<const display::Value> values = std::span{shown->list->values}.subspan(frame.first, frame.count);
        const auto at = [values](std::size_t first) { return ON_3dVector{values[first].current, values[first + 1U].current, values[first + 2U].current}; };
        const ON_Plane plane{ON_3dPoint{at(0U)}, at(3U), at(6U)};
        std::array<ON_3dPoint, 8> corners{};
        if (!plane.IsValid() || !display::bounds_of(*shown->list, std::nullopt, display::Clock::now()).GetCorners(corners.data())) {
            return false;
        }
        const ON_BoundingBox local = std::ranges::fold_left(corners, ON_BoundingBox::EmptyBoundingBox, [&plane](ON_BoundingBox box, const ON_3dPoint& corner) {
            const ON_3dVector offset = corner - plane.origin;
            static_cast<void>(box.Set(ON_3dPoint{offset * plane.xaxis, offset * plane.yaxis, offset * plane.zaxis}, true));
            return box;
        });
        return gumball.SetFromBoundingBox(plane, local);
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
        post([binding = binding(), kind = std::exchange(deleted_, false) ? RasmRhinoDisplayEventKindRemoved : RasmRhinoDisplayEventKindDetached] { notify_end(binding, kind); });
    }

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

    // --- [DOCUMENT]

    static auto insert(CRhinoDoc& document, const std::shared_ptr<ObjectBinding>& binding, const State& widgets) -> std::expected<ON_UUID, Refusal> {
        auto made = std::make_unique<DefinedPhantomObject>(binding, widgets.phantom(), document.DefaultObjectAttributes());
        if (!document.AddObject(made.get())) {
            return std::unexpected{Refusal::Declined};
        }
        return made.release()->ModelObjectId();
    }

    auto AddToDocNotification() -> void override {
        CRhinoPhantomObject::AddToDocNotification();
        complete_drop(display::Clock::now());
    }

    auto DeleteFromDocNotification() -> void override {
        CRhinoPhantomObject::DeleteFromDocNotification();
        post([binding = binding()] { notify_end(binding, RasmRhinoDisplayEventKindRemoved); });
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
        const std::shared_ptr<State> state = state_.lock();
        const std::optional<PendingEdit> pending = state == nullptr ? std::nullopt : state->take();
        const std::optional<grips::ListAccess> shown = pending.and_then([](const PendingEdit& held) { return grips::access_of(held.binding->display, held.binding->list); });
        const CRhinoDoc* const document = context.Document();
        return pending && shown && document != nullptr && pending->part < shown->list->rows.parts.size() ? edit_values(*document, *shown, pending->part, display::Clock::now())
                                                                                                         : CRhinoCommand::nothing;
    }

private:
    ON_UUID id_;
    ON_wString name_;
    std::weak_ptr<State> state_;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_command(const ON_UUID& product, std::weak_ptr<State> state) -> std::optional<ON_wString> {
    const CRhinoPlugInRecord* const record = CRhinoPlugIn::GetLoadedPlugIn(product);
    const CRhinoPlugIn* const plugin = record == nullptr ? nullptr : record->PlugIn();
    if (plugin == nullptr) {
        return std::nullopt;
    }
    const std::wstring_view named{plugin->PlugInName()};
    ON_wString name = ON_wString{(named | std::views::filter([](wchar_t letter) { return std::iswalnum(static_cast<wint_t>(letter)) != 0; }) | std::ranges::to<std::wstring>()).c_str()} + L"EditValue";
    auto made = std::make_unique<EditCommand>(*plugin, uuid_of(product, "CRhinoCommand"), std::move(name), std::move(state));
    return RhinoApp().RegisterCommand(made.get()) != 0 ? std::optional{ON_wString{made.release()->EnglishCommandName()}} : std::nullopt;
}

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
    command_ = command_.or_else([this] { return register_command(product_, weak_from_this()); });
    if (!command_) {
        return {};
    }
    pending_edit_ = PendingEdit{.binding = std::move(binding), .part = part};
    return ON_wString{L"_-"} + *command_;
}

auto State::intern(const ON_wString& name) -> const ON_wString& {
    const auto found = std::ranges::find(names_, name);
    return found != names_.end() ? *found : names_.emplace_back(name);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_widgets_object_add(RasmRhinoSession* session, RasmRhinoHandle list, const RasmRhinoObjectHost* object_host, RasmRhinoHandle* host) noexcept {
    return status_of(attach(*session, list, *object_host, DefinedWidget::insert), *host);
}

extern "C" RasmRhinoStatus rasm_rhino_widgets_phantom_object_add(RasmRhinoSession* session, RasmRhinoHandle list, const RasmRhinoObjectHost* object_host, RasmRhinoHandle* host) noexcept {
    return status_of(attach(*session, list, *object_host, DefinedPhantomObject::insert), *host);
}

}
