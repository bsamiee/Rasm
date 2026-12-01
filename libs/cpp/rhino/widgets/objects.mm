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
        __builtin_verbose_trap("rasm-rhino", "an SDK class name and a product id made an ON_ClassId name past 79 characters");
    }
    return *std::make_unique<ON_ClassId>(class_name.c_str(), name.data(), nullptr, ON_UuidToString(id, id_text)).release();
}

auto event_of(RasmRhinoDisplayEventKind kind, const Residence& residence, const ON_Xform& xform) -> RasmRhinoDisplayEvent {
    return {
        .values = nullptr,
        .text = nullptr,
        .replacement = nullptr,
        .value_count = 0U,
        .text_count = 0U,
        .xform = std::bit_cast<RasmRhinoXform>(xform),
        .point = std::bit_cast<RasmRhinoPoint>(ON_3dPoint::Origin),
        .object = {.document = residence.document, .id = std::bit_cast<RasmRhinoUuid>(residence.object)},
        .edit = 0U,
        .kind = kind,
    };
}

auto frame_of(RasmRhinoRange frame, std::size_t components) -> std::expected<std::optional<std::uint32_t>, Refusal> {
    return frame.count == 0U                                     ? std::expected<std::optional<std::uint32_t>, Refusal>{std::nullopt}
           : frame.count != frame_components                     ? std::unexpected{Refusal::Invalid}
           : components < std::size_t{frame.first} + frame.count ? std::unexpected{Refusal::Outside}
                                                                 : std::expected<std::optional<std::uint32_t>, Refusal>{frame.first};
}

auto entry_of(const CRhinoDoc& document, const grips::Shown& shown, std::uint32_t index) -> CRhinoCommand::result {
    display::List& list = *shown.list;
    const RasmRhinoPart& part = list.rows.parts[index];
    const std::optional<const CRhinoDoc&> held_document{document};
    CRhinoView* const view = document.ActiveView();
    std::expected<input::Held, Refusal> pressed = part.input.kind != RasmRhinoInputKindHold ? input::press(shown.list, std::span{&part.input.component, 1U}, document.RuntimeSerialNumber())
                                                  : view == nullptr
                                                      ? std::expected<input::Held, Refusal>{std::unexpected{Refusal::Missing}}
                                                      : input::press(shown.list,
                                                                     index,
                                                                     view->ActiveViewport(),
                                                                     grips::pointer_of(view->ActiveViewport(), display::viewless(list, display::Clock::now()).placements[index].origin, nullptr),
                                                                     document.RuntimeSerialNumber());
    if (!pressed) {
        return CRhinoCommand::failure;
    }
    input::Held held = std::move(*pressed);
    const RasmRhinoRange named = part.tooltip.count != 0U ? part.tooltip : list.rows.singular;
    const ON_wString prompt = named.count != 0U ? display::text_of(list.rows, named) : ON_wString{};
    for (const std::uint32_t component : held.components) {
        const RasmRhinoFormat& format = list.rows.formats[list.rows.components[component].format];
        ON_wString text = display::format(list, format, list.values[component].current, held_document);
        const CRhinoCommand::result got = RhinoGetString(static_cast<const wchar_t*>(prompt), FALSE, text);
        const std::expected<double, input::Unparsed> parsed = got == CRhinoCommand::success ? input::parse(list, format, text, held_document) : std::unexpected{input::Unparsed::Invalid};
        if (!parsed || !input::move(list, held, component, input::typed(format, *parsed))) {
            input::cancel(list, std::move(held));
            return got == CRhinoCommand::success ? CRhinoCommand::failure : got;
        }
    }
    return input::drop(list, std::span{&held, 1U}, std::nullopt) == RasmRhinoStatusDone ? CRhinoCommand::success : CRhinoCommand::failure;
}

class Entry final : public CRhinoCommand {
public:
    Entry(const CRhinoPlugIn& plugin, const ON_UUID& id, ON_wString name)
        : CRhinoCommand{false, true, &plugin, false}, id_{id}, name_{std::move(name)} {}

    auto CommandUUID() -> UUID override { return id_; }

    auto EnglishCommandName() -> const wchar_t* override { return static_cast<const wchar_t*>(name_); }

    auto RunCommand(const CRhinoCommandContext& context) -> CRhinoCommand::result override {
        const std::optional<Pending> pending = state ? state->take() : std::nullopt;
        const std::optional<grips::Shown> shown = pending.and_then([](const Pending& held) { return grips::shown_of(held.residence->display, held.residence->list); });
        const CRhinoDoc* const document = context.Document();
        return pending && shown && document != nullptr && pending->part < shown->list->rows.parts.size() ? entry_of(*document, *shown, pending->part) : CRhinoCommand::nothing;
    }

    std::optional<State&> state;

private:
    ON_UUID id_;
    ON_wString name_;
};

auto entry_for(const ON_UUID& product) -> std::optional<Entry&> {
    const ON_UUID id = identity_of(product, "CRhinoCommand");
    if (CRhinoCommand* const found = RhinoApp().FindCommand(id); found != nullptr) {
        return static_cast<Entry&>(*found);
    }
    const CRhinoPlugInRecord* const record = CRhinoPlugIn::GetLoadedPlugIn(product);
    const CRhinoPlugIn* const plugin = record == nullptr ? nullptr : record->PlugIn();
    if (plugin == nullptr) {
        return std::nullopt;
    }
    const std::wstring_view named{plugin->PlugInName()};
    ON_wString name = ON_wString{(named | std::views::filter([](wchar_t letter) { return std::iswalnum(static_cast<wint_t>(letter)) != 0; }) | std::ranges::to<std::wstring>()).c_str()} + L"EditValue";
    auto made = std::make_unique<Entry>(*plugin, id, std::move(name));
    return RhinoApp().RegisterCommand(made.get()) ? std::optional<Entry&>{*made.release()} : std::nullopt;
}

auto insert_widget(CRhinoDoc& document, const std::shared_ptr<Residence>& residence, const State& widgets) -> std::expected<ON_UUID, Refusal> {
    auto made = std::make_unique<DefinedWidget>(residence, widgets.widget(), widgets.geometry());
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

auto recreate(const std::shared_ptr<Residence>& residence) -> void {
    const std::optional<grips::Shown> shown = grips::shown_of(residence->display, residence->list);
    const std::shared_ptr<State> widgets = residence->widgets.lock();
    CRhinoDoc* const document = CRhinoDoc::FromRuntimeSerialNumber(residence->document);
    if (residence->hosted && shown && widgets != nullptr && document != nullptr && CRhinoObject::FromId(residence->document, residence->object) == nullptr) {
        static_cast<void>(insert_widget(*document, residence, *widgets).transform([&residence](const ON_UUID& id) { residence->object = id; }));
    }
}

}

// --- [SERVICES] ------------------------------------------------------------------------

// --- [STATE]

State::State(const ON_UUID& product)
    : product_{product},
      widget_{class_of(product, ON_CLASS_RTTI(CRhinoWidget))},
      geometry_{class_of(product, ON_CLASS_RTTI(CRhinoWidgetGeometry))},
      phantom_{class_of(product, ON_CLASS_RTTI(CRhinoPhantomObject))} {}

State::~State() {
    if (const std::optional<Entry&> entry = entry_for(product_); entry && entry->state && &*entry->state == this) {
        entry->state.reset();
    }
}

auto State::edit(std::shared_ptr<Residence> residence, std::uint32_t part) -> ON_wString {
    const std::optional<Entry&> entry = entry_for(product_);
    if (!entry) {
        return {};
    }
    entry->state.emplace(*this);
    pending_ = Pending{.residence = std::move(residence), .part = part};
    return ON_wString{L"_-"} + entry->EnglishCommandName();
}

auto State::intern(const ON_wString& name) -> const wchar_t* {
    const auto found = std::ranges::find(names_, name);
    return static_cast<const wchar_t*>(found != names_.end() ? *found : names_.emplace_back(name));
}

// --- [RESIDENT]

Resident::~Resident() {
    residence_->hosted = false;
    CRhinoDoc* const document = CRhinoDoc::FromRuntimeSerialNumber(residence_->document);
    if (const CRhinoObject* const object = document == nullptr ? nullptr : CRhinoObject::FromId(residence_->document, residence_->object); object != nullptr) {
        document->DeleteObject(CRhinoObjRef{object}, true, true);
    }
}

auto Resident::shows(const CRhinoViewport& viewport) const -> bool {
    const CRhinoObject* const object = viewport.DocumentRuntimeSerialNumber() == residence_->document ? CRhinoObject::FromId(residence_->document, residence_->object) : nullptr;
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
        residence_->display, residence_->list, residence_->grips, [this](const CRhinoObject&, display::List& list, std::vector<input::Held> held) { return candidate(list, std::move(held)); });
    if (this->EnableCustomGrips(made.get())) {
        static_cast<void>(made.release());
    }
}

template <std::derived_from<CRhinoObject> Base>
auto DefinedObject<Base>::candidate(display::List&, std::vector<input::Held> held) const -> CRhinoObject* {
    std::unique_ptr<ON_Object> copied{this->Duplicate()};
    if (copied == nullptr || !copied->IsKindOf(&identity_.get())) {
        return nullptr;
    }
    static_cast<DefinedObject&>(*copied).dropped_ = Dropped{.source = this->ModelObjectId(), .held = std::move(held)};
    return static_cast<DefinedObject*>(copied.release());
}

template <std::derived_from<CRhinoObject> Base>
auto DefinedObject<Base>::AddToDocNotification() -> void {
    Base::AddToDocNotification();
    std::optional<Dropped> landed = std::exchange(dropped_, std::nullopt);
    const std::optional<grips::Shown> shown = this->shown();
    if (!landed || !shown) {
        return;
    }
    if (this->ModelObjectId() == landed->source) {
        static_cast<void>(input::drop(*shown->list, landed->held, std::nullopt));
    } else {
        for (input::Held& held : landed->held) {
            input::cancel(*shown->list, std::move(held));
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
    if (const std::optional<grips::Shown> shown = this->shown(); shown && residence()->hosted) {
        static_cast<void>(input::raise(*shown->list, event_of(RasmRhinoDisplayEventKindTransformed, *residence(), xform)));
    }
}

auto DefinedWidget::AddToDocNotification() -> void {
    DefinedObject::AddToDocNotification();
    post([document = DocumentRuntimeSerialNumber(), id = ModelObjectId()] {
        if (CRhinoObject* const object = grips::writable_of(document, id); object != nullptr && object->GripsOn() == 0) {
            object->EnableGrips(true);
        }
    });
}

auto DefinedWidget::GumballHack(const CRhinoDoc&, CRhinoGumball& gumball, bool) const -> bool {
    const std::optional<grips::Shown> shown = this->shown();
    const std::optional<std::uint32_t> frame = residence()->frame;
    if (!shown || !frame || shown->list->values.size() < *frame + frame_components) {
        return false;
    }
    const std::span<const display::Value> values = std::span{shown->list->values}.subspan(*frame, frame_components);
    const auto at = [values](std::size_t first) { return ON_3dVector{values[first].current, values[first + 1U].current, values[first + 2U].current}; };
    const ON_Plane plane{ON_3dPoint{at(0U)}, at(3U), at(6U)};
    std::array<ON_3dPoint, 8> corners{};
    if (!plane.IsValid() || !display::bounds_of(*shown->list, std::nullopt).GetCorners(corners.data())) {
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
    post([residence = residence(), deleted = std::exchange(deleted_, false)] { deleted ? raise_removal(residence) : recreate(residence); });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto attach(RasmRhinoSession& session, RasmRhinoHandle list, const RasmRhinoResident& resident, Insert insert) -> std::expected<RasmRhinoHandle, Refusal> {
    const std::shared_ptr<display::State>& display = session.display;
    return display->lists.find(list).and_then([&](const std::shared_ptr<display::List>& found) {
        return build_from(
                   [&](CRhinoDoc& document, std::span<const RasmRhinoUuid> associated, std::optional<std::uint32_t> frame) {
                       return display->hosts.add([&](RasmRhinoHandle) {
                           const auto residence = std::make_shared<Residence>(Residence{
                               .display = display,
                               .widgets = session.widgets,
                               .list = list,
                               .associated = associated | std::views::transform([](const RasmRhinoUuid& id) { return std::bit_cast<ON_UUID>(id); }) | std::ranges::to<std::vector>(),
                               .frame = frame,
                               .grips = session.grips->id(),
                               .object = ON_nil_uuid,
                               .document = document.RuntimeSerialNumber(),
                               .follows = resident.follows != 0U,
                               .hosted = true,
                           });
                           return insert(document, residence, *session.widgets).transform([&residence](const ON_UUID& id) -> std::unique_ptr<display::Host> {
                               residence->object = id;
                               return std::make_unique<Resident>(residence);
                           });
                       });
                   },
                   document_of(resident.document),
                   elements_of(resident.associated, resident.associated_count),
                   frame_of(resident.frame, found->rows.components.size()))
            .and_then([](std::expected<RasmRhinoHandle, Refusal> added) { return added; });
    });
}

auto post(std::function<void()> work) -> void {
    const CFRunLoopRef main = CFRunLoopGetMain();
    CFRunLoopPerformBlock(main, kCFRunLoopCommonModes, ^{
        work();
    });
    CFRunLoopWakeUp(main);
}

auto raise_removal(const std::shared_ptr<Residence>& residence) -> void {
    if (const std::optional<grips::Shown> shown = grips::shown_of(residence->display, residence->list); shown && residence->hosted) {
        static_cast<void>(input::raise(*shown->list, event_of(RasmRhinoDisplayEventKindRemoved, *residence, ON_Xform::IdentityTransformation)));
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus
rasm_rhino_widgets_object_add(RasmRhinoSession* _Nonnull session, RasmRhinoHandle list, const RasmRhinoResident* _Nonnull resident, RasmRhinoHandle* _Nonnull host) noexcept {
    return status_of(attach(*session, list, *resident, insert_widget), *host);
}

}
