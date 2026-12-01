#include <CoreFoundation/CFRunLoop.h>

#include <algorithm>
#include <array>
#include <bit>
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

#include "rhino/display/drawing.h"
#include "rhino/display/drawing.hpp"
#include "rhino/display/state.hpp"
#include "rhino/grips/state.hpp"
#include "rhino/input/parameters.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/session.hpp"
#include "rhino/runtime/status.hpp"
#include "rhino/widgets/state.hpp"
#include "rhino/widgets/widgets.h"

namespace rasm::rhino::widgets {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto network_order(ON_UUID id) noexcept -> ON_UUID {
    if constexpr (std::endian::native == std::endian::little) {
        id.Data1 = std::byteswap(id.Data1);
        id.Data2 = std::byteswap(id.Data2);
        id.Data3 = std::byteswap(id.Data3);
    }
    return id;
}

auto identity_of(const ON_UUID& product, std::string_view name) -> ON_UUID {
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
    const ON_UUID id = identity_of(product, name);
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

class EditCommand final : public CRhinoCommand {
public:
    EditCommand(const CRhinoPlugIn& plugin, const ON_UUID& id, ON_wString name, std::weak_ptr<State> state)
        : CRhinoCommand{false, true, &plugin, false}, id_{id}, name_{std::move(name)}, state_{std::move(state)} {}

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

auto register_command(const ON_UUID& product, std::weak_ptr<State> state) -> std::optional<ON_wString> {
    const CRhinoPlugInRecord* const record = CRhinoPlugIn::GetLoadedPlugIn(product);
    const CRhinoPlugIn* const plugin = record == nullptr ? nullptr : record->PlugIn();
    if (plugin == nullptr) {
        return std::nullopt;
    }
    const std::wstring_view named{plugin->PlugInName()};
    ON_wString name = ON_wString{(named | std::views::filter([](wchar_t letter) { return std::iswalnum(static_cast<wint_t>(letter)) != 0; }) | std::ranges::to<std::wstring>()).c_str()} + L"EditValue";
    auto made = std::make_unique<EditCommand>(*plugin, identity_of(product, "CRhinoCommand"), std::move(name), std::move(state));
    return RhinoApp().RegisterCommand(made.get()) != 0 ? std::optional{ON_wString{made.release()->EnglishCommandName()}} : std::nullopt;
}

auto object_binding_of(const RasmRhinoSession& session, RasmRhinoHandle list, const RasmRhinoObjectHost& object_host, const CRhinoDoc& document, std::span<const RasmRhinoUuid> associated)
    -> std::shared_ptr<ObjectBinding> {
    return std::make_shared<ObjectBinding>(ObjectBinding{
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
}

auto object_host_of(std::shared_ptr<ObjectBinding> binding, const ON_UUID& object) -> std::unique_ptr<display::Host> {
    binding->object = object;
    return std::make_unique<ObjectHost>(std::move(binding));
}

auto insert_widget(CRhinoDoc& document, const std::shared_ptr<ObjectBinding>& binding, const State& widgets) -> std::expected<ON_UUID, Refusal> {
    auto made = std::make_unique<DefinedWidget>(binding, widgets.widget(), widgets.geometry());
    DefinedWidget* const widget = made.get();
    const ON_UUID id = RhCreateWidget(document, made.release());
    const CRhinoObject* const found = CRhinoObject::FromId(document.RuntimeSerialNumber(), id);
    if (found != widget) {
        made.reset(widget);
        return std::unexpected{Refusal::Declined};
    }
    if (widget->IsDeleted()) {
        return std::unexpected{Refusal::Declined};
    }
    widget->Select(false);
    return id;
}

}

// --- [SERVICES] ------------------------------------------------------------------------

// --- [STATE]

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

// --- [RESIDENT]

ObjectHost::~ObjectHost() {
    binding_->hosted = false;
    CRhinoDoc* const document = CRhinoDoc::FromRuntimeSerialNumber(binding_->document);
    if (const CRhinoObject* const object = document == nullptr ? nullptr : CRhinoObject::FromId(binding_->document, binding_->object); object != nullptr) {
        document->DeleteObject(CRhinoObjRef{object}, true, true);
    }
}

auto ObjectHost::shows(const CRhinoViewport& viewport) const -> bool {
    const CRhinoObject* const object = viewport.DocumentRuntimeSerialNumber() == binding_->document ? CRhinoObject::FromId(binding_->document, binding_->object) : nullptr;
    return object != nullptr && object->IsVisible() && object->IsActiveInViewport(viewport);
}

// --- [OBJECTS]

template <std::derived_from<CRhinoObject> Base>
auto DefinedObject<Base>::EnableGrips(bool enabled) -> void {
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

template <std::derived_from<CRhinoObject> Base>
auto DefinedObject<Base>::candidate(std::vector<input::Hold> held) const -> std::unique_ptr<CRhinoObject> {
    std::unique_ptr<ON_Object> copied{this->Duplicate()};
    if (copied == nullptr || !copied->IsKindOf(&identity_.get())) {
        return nullptr;
    }
    const ON_UUID source = this->ModelObjectId();
    static_cast<DefinedObject&>(*copied).pending_drop_ = PendingDrop{.source = source, .held = std::move(held)};
    return std::unique_ptr<CRhinoObject>{static_cast<DefinedObject*>(copied.release())};
}

template <std::derived_from<CRhinoObject> Base>
auto DefinedObject<Base>::complete_drop(display::Clock::time_point now) -> void {
    std::optional<PendingDrop> landed = std::exchange(pending_drop_, std::nullopt);
    const std::optional<grips::ListAccess> shown = this->access();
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

template class DefinedObject<CRhinoWidget>;
template class DefinedObject<CRhinoPhantomObject>;

// --- [WIDGETS]

auto DefinedWidget::ApplyTransformation(const ON_Xform& xform) -> void {
    if (const std::optional<grips::ListAccess> shown = this->access(); shown && binding()->hosted) {
        input::notify(*shown->list, event_of(RasmRhinoDisplayEventKindTransformed, *binding(), xform));
    }
}

auto DefinedWidget::AddToDocNotification() -> void {
    CRhinoWidget::AddToDocNotification();
    complete_drop(display::Clock::now());
    post([document = DocumentRuntimeSerialNumber(), id = ModelObjectId()] {
        if (const CRhinoObject* const object = CRhinoObject::FromId(document, id); object != nullptr && object->GripsOn() == 0) {
            const_cast<CRhinoObject&>(*object).EnableGrips(true);
        }
    });
}

auto DefinedWidget::GumballHack(const CRhinoDoc&, CRhinoGumball& gumball, bool) const -> bool {
    const std::optional<grips::ListAccess> shown = this->access();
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

auto DefinedWidget::DeleteFromDocNotification() -> void {
    CRhinoWidget::DeleteFromDocNotification();
    post([binding = binding(), kind = std::exchange(deleted_, false) ? RasmRhinoDisplayEventKindRemoved : RasmRhinoDisplayEventKindDetached] { notify_end(binding, kind); });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto attach(RasmRhinoSession& session, RasmRhinoHandle list, const RasmRhinoObjectHost& object_host, Insert& insert) -> std::expected<RasmRhinoHandle, Refusal> {
    const std::shared_ptr<display::State>& display = session.display;
    return display->lists.find(list).and_then([&](const std::shared_ptr<display::List>&) {
        return build_from(
            [&](CRhinoDoc& document, std::span<const RasmRhinoUuid> associated) {
                return display->hosts.add([&](RasmRhinoHandle) {
                    const std::shared_ptr<ObjectBinding> binding = object_binding_of(session, list, object_host, document, associated);
                    return insert(document, binding, *session.widgets).transform(std::bind_front(object_host_of, binding));
                });
            },
            document_of(object_host.document),
            elements_of(object_host.associated, object_host.associated_count));
    });
}

auto post(std::function<void()> work) -> void {
    const auto main = CFRunLoopGetMain();
    const auto held = std::make_shared<const std::function<void()>>(std::move(work));
    CFRunLoopPerformBlock(main, kCFRunLoopCommonModes, ^{
        (*held)();
    });
    CFRunLoopWakeUp(main);
}

auto notify_end(const std::shared_ptr<ObjectBinding>& binding, RasmRhinoDisplayEventKind kind) -> void {
    if (const std::optional<grips::ListAccess> shown = grips::access_of(binding->display, binding->list); shown && binding->hosted) {
        input::notify(*shown->list, event_of(kind, *binding, ON_Xform::IdentityTransformation));
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus
rasm_rhino_widgets_object_add(RasmRhinoSession* _Nonnull session, RasmRhinoHandle list, const RasmRhinoObjectHost* _Nonnull object_host, RasmRhinoHandle* _Nonnull host) noexcept {
    return status_of(attach(*session, list, *object_host, insert_widget), *host);
}

}
