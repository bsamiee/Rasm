#include <CoreFoundation/CFRunLoop.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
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
#include "rhino/grips/grips.hpp"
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

auto class_of(const ON_UUID& product, const ON_ClassId& base) -> const ON_ClassId& {
    const std::string_view name{base.ClassName()};
    const auto space = std::bit_cast<std::array<std::byte, sizeof(ON_UUID)>>(network_order(product));
    ON_SHA1 digest;
    digest.AccumulateBytes(space.data(), space.size());
    digest.AccumulateBytes(name.data(), name.size());
    const ON_SHA1_Hash hash = digest.Hash();
    const ON_UUID id = network_order(std::bit_cast<ON_UUID>([&hash] {
        std::array<std::uint8_t, sizeof(ON_UUID)> bytes{};
        std::ranges::copy(std::span{hash.m_digest}.first<sizeof(ON_UUID)>(), bytes.begin());
        bytes[6] = static_cast<std::uint8_t>((bytes[6] & 0x0FU) | 0x50U);
        bytes[8] = static_cast<std::uint8_t>((bytes[8] & 0x3FU) | 0x80U);
        return bytes;
    }()));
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
    : widget_{class_of(product, ON_CLASS_RTTI(CRhinoWidget))}, geometry_{class_of(product, ON_CLASS_RTTI(CRhinoWidgetGeometry))}, phantom_{class_of(product, ON_CLASS_RTTI(CRhinoPhantomObject))} {}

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
    const bool replaces = this->ModelObjectId() == landed->source;
    if (replaces) {
        static_cast<void>(input::drop(*shown->list, landed->held, std::nullopt));
    } else {
        for (input::Held& held : landed->held) {
            input::cancel(*shown->list, std::move(held));
        }
    }
    if (!replaces) {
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

auto DefinedWidget::DeleteFromDocNotification() -> void {
    CRhinoWidget::DeleteFromDocNotification();
    post([residence = residence(), deleted = std::exchange(deleted_, false)] { deleted ? raise_removal(residence) : recreate(residence); });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto attach(RasmRhinoSession& session, RasmRhinoHandle list, const RasmRhinoResident& resident, Insert insert) -> std::expected<RasmRhinoHandle, Refusal> {
    const std::shared_ptr<display::State>& display = session.display;
    return display->lists.find(list).and_then([&](const std::shared_ptr<display::List>&) {
        return build_from(
                   [&](CRhinoDoc& document, std::span<const RasmRhinoUuid> associated) {
                       return display->hosts.add([&](RasmRhinoHandle) {
                           const auto residence = std::make_shared<Residence>(Residence{
                               .display = display,
                               .widgets = session.widgets,
                               .list = list,
                               .associated = associated | std::views::transform([](const RasmRhinoUuid& id) { return std::bit_cast<ON_UUID>(id); }) | std::ranges::to<std::vector>(),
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
                   elements_of(resident.associated, resident.associated_count))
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
