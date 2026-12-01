#import <AppKit/NSAccessibility.h>
#import <AppKit/NSApplication.h>
#import <AppKit/NSCursor.h>
#import <AppKit/NSEvent.h>
#import <AppKit/NSResponder.h>
#import <AppKit/NSWindow.h>
#import <Foundation/NSAttributedString.h>
#import <Foundation/NSCharacterSet.h>
#import <Foundation/NSString.h>
#include <dispatch/dispatch.h>
#include <objc/runtime.h>

#include <algorithm>
#include <array>
#include <bit>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <expected>
#include <functional>
#include <initializer_list>
#include <iterator>
#include <memory>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/display/drawing.h"
#include "rhino/display/drawing.hpp"
#include "rhino/display/state.hpp"
#include "rhino/input/parameters.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/retirement.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/session.hpp"
#include "rhino/runtime/status.hpp"
#include "rhino/ui/state.hpp"
#include "rhino/ui/ui.h"

// --- [TYPES] ---------------------------------------------------------------------------

@interface RasmRhinoKeyCommand : NSResponder
@property (nonatomic, readonly) SEL command;
@property (nonatomic, readonly) BOOL spaced;
@end

namespace rasm::rhino::ui {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::chrono::milliseconds quiet{250};

// --- [MODELS] --------------------------------------------------------------------------

struct Keyed {
    int tab;
    double steps;
    bool cancel;
    bool press;
};

struct Located {
    Part part;
    display::Hit hit;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LISTS]

auto owns(const display::Rows& rows, const Target& target, std::uint32_t part) -> bool {
    return target.cell ? display::contains(target.parts, part)
                       : rows.parts[part].frame_kind != RasmRhinoFrameKindScreen && std::ranges::none_of(rows.cells, [part](const RasmRhinoCell& cell) { return display::contains(cell.parts, part); });
}

auto selection_of(const Target& target, std::optional<ON_4iRect> port) -> display::Selection {
    return {.port = target.cell ? port : std::nullopt, .inputs = std::nullopt, .parts = target.parts, .depth = display::Depth::Every};
}

auto actionable(const display::List& list, std::uint32_t part) -> bool {
    const RasmRhinoPart& row = list.rows.parts[part];
    const bool chosen =
        row.input.kind != RasmRhinoInputKindChoose || display::equal(list.values[row.input.component].current, row.input.choice)
        || std::ranges::none_of(display::indices_of(RasmRhinoRange{.first = 0U, .count = static_cast<std::uint32_t>(list.rows.parts.size())}), [&](std::uint32_t other) {
               const RasmRhinoInput& input = list.rows.parts[other].input;
               return input.kind == RasmRhinoInputKindChoose && input.component == row.input.component && (other < part || display::equal(list.values[input.component].current, input.choice));
           });
    return row.input.kind != RasmRhinoInputKindPassive && !has_flag(row.flags, RasmRhinoPartFlagBitsDisabled) && chosen;
}

auto stops_of(const Overlay& overlay, std::span<const Target> targets) -> std::vector<Part> {
    std::vector<Part> stops;
    for (const Target& target : targets) {
        if (const std::shared_ptr<display::List> list = overlay.list_of(target.list)) {
            stops.append_range(display::indices_of(target.parts) | std::views::filter([&](std::uint32_t part) { return owns(list->rows, target, part) && actionable(*list, part); })
                               | std::views::transform([&target](std::uint32_t part) { return Part{.list = target.list, .part = part}; }));
        }
    }
    return stops;
}

auto same(const Part& left, const Part& right) noexcept -> bool { return rhino::same(left.list, right.list) && left.part == right.part; }

auto relist(display::List& list, auto change) -> void {
    display::Interaction next = list.interaction;
    std::invoke(change, next);
    const auto pressed = [](const display::Press& press) { return press.part; };
    if (next.hovered != list.interaction.hovered || next.focused != list.interaction.focused || next.modifiers != list.interaction.modifiers
        || next.pressed.transform(pressed) != list.interaction.pressed.transform(pressed)) {
        display::enter(list, next, display::Clock::now());
        display::redraw(list);
    }
}

// --- [POINTERS]

auto pointer_of(const CRhinoMouseEventArgs& mouse, const ON_3dPoint& point) -> input::Pointer {
    return {
        .point = point,
        .ray = mouse.MouseFrustumLine(),
        .pixel = ON_2dPoint{mouse.MousePositionDP()},
        .snap = std::nullopt,
        .typed = std::nullopt,
        .pressure = std::nullopt,
        .modifiers = modifiers(),
    };
}

auto cursor_of(RasmRhinoInputKind kind, bool held) -> NSCursor* {
    switch (kind) {
    case RasmRhinoInputKindPassive:
        return nil;
    case RasmRhinoInputKindPress:
    case RasmRhinoInputKindChoose:
        return NSCursor.pointingHandCursor;
    case RasmRhinoInputKindHold:
        return held ? NSCursor.closedHandCursor : NSCursor.openHandCursor;
    case RasmRhinoInputKindEnclose:
        return NSCursor.crosshairCursor;
    case RasmRhinoInputKindCarry:
        return NSCursor.dragCopyCursor;
    }
    __builtin_verbose_trap("rasm-rhino", "an input kind past its cases reached the cursor table");
}

// --- [KEYS]

auto keyed_of(NSEvent* event) -> Keyed {
    if (event == nil || event.type != NSEventTypeKeyDown) {
        return {.tab = 0, .steps = 0.0, .cancel = false, .press = false};
    }
    RasmRhinoKeyCommand* const commands = [RasmRhinoKeyCommand new];
    [commands interpretKeyEvents:@[ event ]];
    const SEL command = commands.command;
    const auto any = [command](std::initializer_list<SEL> selectors) { return std::ranges::any_of(selectors, [command](SEL selector) { return sel_isEqual(command, selector); }); };
    return {
        .tab = any({ @selector(insertTab:) })       ? 1
               : any({ @selector(insertBacktab:) }) ? -1
                                                    : 0,
        .steps = any({ @selector(moveRight:), @selector(moveUp:), @selector(moveRightAndModifySelection:), @selector(moveUpAndModifySelection:) })     ? 1.0
                 : any({ @selector(moveLeft:), @selector(moveDown:), @selector(moveLeftAndModifySelection:), @selector(moveDownAndModifySelection:) }) ? -1.0
                                                                                                                                                       : 0.0,
        .cancel = any({ @selector(cancelOperation:) }),
        .press = commands.spaced || any({ @selector(insertNewline:), @selector(insertLineBreak:) }),
    };
}

auto gear_of(std::uint32_t held) -> double {
    const CRhinoAppModelAidSettings& aids = RhinoApp().AppSettings().ModelAidSettings();
    return (held & NSEventModifierFlagShift) != 0U     ? aids.m_shift_nudge_key_step / aids.m_nudge_key_step
           : (held & NSEventModifierFlagCommand) != 0U ? aids.m_ctrl_nudge_key_step / aids.m_nudge_key_step
                                                       : 1.0;
}

// --- [TEXT]

auto utf16_of(const ON_wString& text) -> std::vector<std::uint16_t> {
    unsigned int status = 0U;
    const auto convert = [&text, &status](std::span<std::uint16_t> into) {
        return ON_ConvertWideCharToUTF16(0, text.Array(), text.Length(), into.data(), static_cast<int>(into.size()), &status, 0xFFFFFFFFU, ON_UnicodeCodePoint::ON_ReplacementCharacter, nullptr);
    };
    std::vector<std::uint16_t> converted(static_cast<std::size_t>(std::max(text.IsEmpty() ? 0 : convert({}), 0)));
    if (!converted.empty()) {
        static_cast<void>(convert(converted));
    }
    return converted;
}

auto string_of(const ON_wString& text) -> NSString* _Nullable {
    return [[NSString alloc] initWithBytes:text.Array() length:static_cast<NSUInteger>(text.Length()) * sizeof(wchar_t) encoding:NSUTF32LittleEndianStringEncoding];
}

// --- [COMMANDS]

auto result_of(RasmRhinoStatus status) -> CRhinoCommand::result {
    return status == RasmRhinoStatusDone ? CRhinoCommand::success : status == RasmRhinoStatusDeclined ? CRhinoCommand::cancel : CRhinoCommand::failure;
}

auto perform(display::State& state, const std::shared_ptr<display::List>& list, CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, Action action) -> CRhinoCommand::result {
    return std::move(action).visit(Overloaded{
        [&](const Dragging& dragging) { return input::drag(state, list, dragging.part, document, mouse); },
        [&](Committing committing) {
            const std::optional<std::uint32_t> part = committing.held.part;
            std::array dropped{std::move(committing.held)};
            const CRhinoCommand::result result = result_of(input::drop(*list, dropped, std::nullopt));
            if (part && result == CRhinoCommand::success) {
                announce(display::reading_of(*list, display::viewless(*list, display::Clock::now()), *part, list->rows.parts[*part].readout, document));
            }
            return result;
        },
        [&](const Raising& raising) {
            const std::vector<std::uint16_t> text = utf16_of(raising.text);
            return result_of(input::raise(*list,
                                          {.values = nullptr,
                                           .text = text.empty() ? nullptr : text.data(),
                                           .replacement = nullptr,
                                           .value_count = 0U,
                                           .text_count = text.size(),
                                           .xform = {},
                                           .point = {},
                                           .object = {},
                                           .edit = raising.edit,
                                           .kind = RasmRhinoDisplayEventKindRan}));
        },
    });
}

// --- [BINDINGS]

auto binding_of(const RasmRhinoOverlay& face) -> std::expected<Binding, Refusal> {
    const ON_UUID viewport = std::bit_cast<ON_UUID>(face.viewport);
    return build_from([&face](unsigned int document, unsigned int bound) { return Binding{.owner = std::bit_cast<ON_UUID>(face.owner), .document = document, .viewport = bound}; },
                      face.document == CRhinoDoc::NullRuntimeSerialNumber
                          ? std::expected<unsigned int, Refusal>{CRhinoDoc::NullRuntimeSerialNumber}
                          : document_of(face.document).and_then([](const CRhinoDoc& document) -> std::expected<unsigned int, Refusal> {
                                return require(!document.IsHeadless(), Refusal::Unsupported).transform([&document] { return document.RuntimeSerialNumber(); });
                            }),
                      ON_UuidIsNil(viewport) ? std::expected<unsigned int, Refusal>{0U}
                                             : present(CRhinoViewport::FromViewportId(viewport), Refusal::Missing).transform([](const CRhinoViewport& found) { return found.RuntimeSerialNumber(); }));
}

auto shared(const Binding& left, const Binding& right) -> bool {
    return !ON_UuidIsNil(left.owner) && ON_UuidCompare(left.owner, right.owner) == 0 && left.document == right.document && left.viewport == right.viewport;
}

auto overlay_of(State& state, const std::shared_ptr<display::State>& display, const Binding& binding) -> std::shared_ptr<Overlay> {
    std::erase_if(state.overlays, [](const std::weak_ptr<Overlay>& held) { return held.expired(); });
    const auto found = std::ranges::find_if(state.overlays, [&binding](const std::weak_ptr<Overlay>& held) { return shared(held.lock()->binding, binding); });
    return found != state.overlays.end() ? found->lock() : state.overlays.emplace_back(std::make_shared<Overlay>(display, binding)).lock();
}

}

// --- [SERVICES] ------------------------------------------------------------------------

// --- [OBJECTS]

template <typename Base>
DefinedUserInterfaceObject<Base>::DefinedUserInterfaceObject(std::weak_ptr<Overlay> overlay) noexcept
    : overlay_{std::move(overlay)} {}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::Draw(CRhinoDisplayPipeline& pipeline) -> void {
    Base::Draw(pipeline);
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    const std::shared_ptr<display::State> state = overlay == nullptr ? nullptr : overlay->display.lock();
    if (state != nullptr) {
        const std::optional<ON_4iRect> port = port_of(pipeline);
        for (const Target& target : targets()) {
            if (const std::shared_ptr<display::List> list = overlay->list_of(target.list)) {
                display::draw(*list, *state, pipeline, selection_of(target, port));
            }
        }
    }
}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::locate(const CRhinoMouseEventArgs& mouse) const -> std::optional<Part> {
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    const CRhinoDisplayPipeline* const pipeline = mouse.Pipeline();
    const CRhinoViewport* const viewport = mouse.Viewport();
    if (overlay == nullptr || pipeline == nullptr || viewport == nullptr) {
        return std::nullopt;
    }
    const ON_2dPoint pixel{mouse.MousePositionDP()};
    const std::optional<ON_4iRect> port = port_of(*pipeline);
    return std::ranges::fold_left(targets(),
                                  std::optional<Located>{},
                                  [&](std::optional<Located> best, const Target& target) {
                                      const std::shared_ptr<display::List> list = overlay->list_of(target.list);
                                      const std::optional<display::Hit> hit = list == nullptr ? std::nullopt : display::pick(*list, *viewport, pixel, selection_of(target, port));
                                      return hit && (!best || std::tie(hit->distance, hit->depth) < std::tie(best->hit.distance, best->hit.depth))
                                                 ? std::optional{Located{.part = {.list = target.list, .part = hit->part}, .hit = *hit}}
                                                 : best;
                                  })
        .transform([](const Located& located) { return located.part; });
}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::IsMouseOver(const CRhinoMouseEventArgs& mouse) -> bool {
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    return overlay != nullptr && !std::holds_alternative<Waiting>(overlay->gesture) && !std::holds_alternative<Running>(overlay->gesture) && (Base::IsMouseOver(mouse) || locate(mouse).has_value());
}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::CameraDepth(const ON_Plane& camera) const -> double {
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    return std::ranges::fold_left(targets() | std::views::filter([](const Target& target) { return !target.cell; }), Base::CameraDepth(camera), [&](double nearest, const Target& target) {
        const std::shared_ptr<display::List> list = overlay == nullptr ? nullptr : overlay->list_of(target.list);
        double closest = ON_UNSET_VALUE;
        double farthest = ON_UNSET_VALUE;
        const bool measured = list != nullptr && camera.GetDistanceToBoundingBox(display::bounds_of(*list, std::nullopt), &closest, &farthest);
        return measured && (!ON_IsValid(nearest) || closest < nearest) ? closest : nearest;
    });
}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::hover(std::optional<Part> hit) -> bool {
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    const std::uint32_t held = modifiers();
    for (const Target& target : overlay == nullptr ? std::vector<Target>{} : targets()) {
        if (const std::shared_ptr<display::List> list = overlay->list_of(target.list)) {
            relist(*list, [&](display::Interaction& next) {
                const bool owned = next.hovered.transform([&](std::uint32_t part) { return owns(list->rows, target, part); }).value_or(false);
                next.hovered = hit && rhino::same(hit->list, target.list) ? std::optional{hit->part} : owned ? std::nullopt : next.hovered;
                next.modifiers = held;
            });
        }
    }
    const bool moved = hit.has_value() != hovered_.has_value() || (hit && !same(*hit, *hovered_));
    hovered_ = hit;
    const std::shared_ptr<display::List> list = overlay == nullptr || !hit ? nullptr : overlay->list_of(hit->list);
    const RasmRhinoPart* const part = list == nullptr ? nullptr : &list->rows.parts[hit->part];
    if (moved) {
        this->SetCursor(part == nullptr ? nil : cursor_of(part->input.kind, false));
        this->SetTooltip(part == nullptr || part->tooltip.count == 0U ? L"" : display::text_of(list->rows, part->tooltip).Array());
    }
    return moved;
}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::OnMouseEnter(const CRhinoMouseEventArgs& mouse) -> void {
    const ProtectedRegion region;
    static_cast<void>(hover(locate(mouse)));
    Base::OnMouseEnter(mouse);
}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::OnMouseLeave(const CRhinoMouseEventArgs& mouse) -> void {
    const ProtectedRegion region;
    Base::OnMouseLeave(mouse);
    static_cast<void>(hover(std::nullopt));
}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::take(CRhinoDoc& document, Part part, FocusReason reason) -> void {
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    if (overlay == nullptr) {
        return;
    }
    for (const RasmRhinoHandle handle : overlay->lists) {
        if (const std::shared_ptr<display::List> list = overlay->list_of(handle)) {
            relist(*list, [&](display::Interaction& next) { next.focused = rhino::same(handle, part.list) && reason != FocusReason::Pointer ? std::optional{part.part} : std::nullopt; });
        }
    }
    overlay->focus = Focus{.part = part, .reason = reason};
    if (!this->HasKeyboardFocus()) {
        this->SetKeyboardFocus(&document, reason);
    }
    if (const std::shared_ptr<display::List> list = reason == FocusReason::Pointer ? nullptr : overlay->list_of(part.list)) {
        announce(display::reading_of(*list, display::viewless(*list, display::Clock::now()), part.part, list->rows.parts[part.part].readout, document));
    }
}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::enter(CRhinoDoc& document, bool forward, FocusReason reason) -> bool {
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    const std::vector<Part> stops = overlay == nullptr ? std::vector<Part>{} : stops_of(*overlay, targets());
    if (!stops.empty()) {
        take(document, forward ? stops.front() : stops.back(), reason);
    }
    return !stops.empty();
}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::OnMouseDown(const CRhinoMouseEventArgs& mouse) -> void {
    Base::OnMouseDown(mouse);
    const ProtectedRegion region;
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    CRhinoDoc* const document = mouse.Document();
    CRhinoViewport* const viewport = mouse.Viewport();
    const std::optional<Part> hit = locate(mouse);
    const std::shared_ptr<display::List> list = overlay == nullptr || !hit ? nullptr : overlay->list_of(hit->list);
    if (list == nullptr || document == nullptr || viewport == nullptr) {
        return;
    }
    const RasmRhinoPart& part = list->rows.parts[hit->part];
    const std::uint32_t held = modifiers();
    take(*document, *hit, FocusReason::Pointer);
    const auto pressed = [&] { return input::press(list, hit->part, *viewport, pointer_of(mouse, mouse.MousePosition3d()), document->RuntimeSerialNumber()); };
    if (mouse.MouseButton() == CRhinoMouseCallback::right_mouse_button) {
        if (part.secondary.count != 0U) {
            raise(*overlay, mouse, hit->list, part.secondary.first, {});
        }
        return;
    }
    if ((held & NSEventModifierFlagCommand) != 0U && part.step.count != 0U) {
        if (const std::optional<double> rest = input::rest_of(*list, part.step.first)) {
            commit(*overlay, mouse, hit->list, pressed(), part.step.first, *rest);
        }
        return;
    }
    switch (part.input.kind) {
    case RasmRhinoInputKindPassive:
        return;
    case RasmRhinoInputKindPress:
    case RasmRhinoInputKindChoose:
        overlay->gesture = Pressing{.part = *hit};
        relist(*list, [&](display::Interaction& next) { next.pressed = display::Press{.part = hit->part, .faulted = false}; });
        this->SetMouseCapture(document);
        return;
    case RasmRhinoInputKindHold:
        if (document->InGet() != nullptr) {
            std::expected<input::Held, Refusal> solving = pressed();
            if (solving) {
                auto solver = std::make_unique<CRhinoGripUserInterfaceObject>(mouse.MousePosition3d());
                input::apply(solving->settings, *solver);
                overlay->gesture = Solving{.list = hit->list, .held = std::move(*solving), .solver = std::move(solver)};
                this->SetCursor(cursor_of(part.input.kind, true));
                this->SetMouseCapture(document);
            }
            return;
        }
        [[fallthrough]];
    case RasmRhinoInputKindEnclose:
    case RasmRhinoInputKindCarry:
        run(*overlay, mouse, Waiting{.list = hit->list, .action = Dragging{.part = hit->part}});
        return;
    }
}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::OnMouseMove(const CRhinoMouseEventArgs& mouse) -> void {
    Base::OnMouseMove(mouse);
    const ProtectedRegion region;
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    CRhinoViewport* const viewport = mouse.Viewport();
    if (overlay == nullptr || viewport == nullptr) {
        return;
    }
    if (Solving* const solving = std::get_if<Solving>(&overlay->gesture)) {
        if (const std::shared_ptr<display::List> list = overlay->list_of(solving->list)) {
            static_cast<void>(input::move(*list, solving->held, *viewport, pointer_of(mouse, solving->solver->ComputeDragPoint(mouse))));
            display::redraw(*list);
        }
        return;
    }
    if (hover(locate(mouse))) {
        Base::OnMouseLeave(mouse);
        Base::OnMouseEnter(mouse);
    }
}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::OnMouseUp(const CRhinoMouseEventArgs& mouse) -> void {
    Base::OnMouseUp(mouse);
    const ProtectedRegion region;
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    CRhinoDoc* const document = mouse.Document();
    CRhinoViewport* const viewport = mouse.Viewport();
    if (overlay == nullptr || document == nullptr || viewport == nullptr) {
        return;
    }
    Gesture gesture = std::exchange(overlay->gesture, std::monostate{});
    std::move(gesture).visit(Overloaded{
        [&](Solving solving) {
            if (const std::shared_ptr<display::List> list = overlay->list_of(solving.list)) {
                std::array dropped{std::move(solving.held)};
                static_cast<void>(input::drop(*list, dropped, std::nullopt));
            }
            if (CRhinoGet* const get = document->InGet(); get != nullptr) {
                get->SetImmediateTimeout();
            }
        },
        [&](const Pressing& pressing) {
            const std::shared_ptr<display::List> list = overlay->list_of(pressing.part.list);
            const std::optional<Part> hit = locate(mouse);
            if (list == nullptr) {
                return;
            }
            relist(*list, [](display::Interaction& next) { next.pressed.reset(); });
            const RasmRhinoInput& input = list->rows.parts[pressing.part.part].input;
            if (hit && same(*hit, pressing.part) && input.kind == RasmRhinoInputKindPress) {
                raise(*overlay, mouse, pressing.part.list, input.edit, {});
            } else if (hit && same(*hit, pressing.part)) {
                commit(*overlay,
                       mouse,
                       pressing.part.list,
                       input::press(list, pressing.part.part, *viewport, pointer_of(mouse, mouse.MousePosition3d()), document->RuntimeSerialNumber()),
                       input.component,
                       input.choice);
            }
        },
        [&](auto other) { overlay->gesture = std::move(other); },
    });
}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::OnMouseDoubleClick(const CRhinoMouseEventArgs& mouse) -> void {
    Base::OnMouseDoubleClick(mouse);
    const ProtectedRegion region;
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    CRhinoDoc* const document = mouse.Document();
    CRhinoViewport* const viewport = mouse.Viewport();
    const std::optional<Part> hit = locate(mouse);
    const std::shared_ptr<display::List> list = overlay == nullptr || !hit ? nullptr : overlay->list_of(hit->list);
    if (list == nullptr || document == nullptr || viewport == nullptr) {
        return;
    }
    const RasmRhinoPart& part = list->rows.parts[hit->part];
    if (part.input.kind == RasmRhinoInputKindHold && part.step.count != 0U) {
        const RasmRhinoComponent& component = list->rows.components[part.step.first];
        display::Evaluation& evaluation = display::viewless(*list, display::Clock::now());
        if (overlay->typed != nullptr) {
            retire(*overlay->typed);
        }
        overlay->typed =
            typed_entry_of(overlay, *hit, evaluation.placements[hit->part].origin, display::format(*list, list->rows.formats[component.format], list->values[part.step.first].current, *document));
        if (adopt(overlay->binding, overlay->typed)) {
            overlay->typed->TakeKeyboardFocus(document);
        }
    }
}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::step(const CRhinoMouseEventArgs& mouse, double delta, bool precise) -> void {
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    CRhinoDoc* const document = mouse.Document();
    CRhinoViewport* const viewport = mouse.Viewport();
    const std::optional<Focus> focus = overlay == nullptr ? std::nullopt : overlay->focus;
    const std::shared_ptr<display::List> list = focus ? overlay->list_of(focus->part.list) : nullptr;
    NSEvent* const event = NSApp.currentEvent;
    if (list == nullptr || document == nullptr || viewport == nullptr || list->rows.parts[focus->part.part].step.count == 0U || event.momentumPhase != NSEventPhaseNone) {
        return;
    }
    const std::uint32_t component = list->rows.parts[focus->part.part].step.first;
    if ((event.phase & (NSEventPhaseBegan | NSEventPhaseMayBegin)) != 0U || !std::holds_alternative<Stepping>(overlay->gesture)) {
        std::expected<input::Held, Refusal> held = input::press(list, focus->part.part, *viewport, pointer_of(mouse, mouse.MousePosition3d()), document->RuntimeSerialNumber());
        if (!held) {
            return;
        }
        overlay->gesture = Stepping{.list = focus->part.list, .held = std::move(*held), .mouse = mouse, .component = component, .steps = 0.0, .at = display::Clock::now()};
    }
    Stepping& stepping = std::get<Stepping>(overlay->gesture);
    if ((event.phase & NSEventPhaseCancelled) != 0U) {
        input::cancel(*list, std::move(stepping.held));
        overlay->gesture = std::monostate{};
        return;
    }
    const CRhinoDisplayPipeline* const pipeline = mouse.Pipeline();
    stepping.steps += precise ? display::span_of(*list, *viewport, pipeline == nullptr ? std::nullopt : this->port_of(*pipeline), focus->part.part)
                                    .transform([&](double span) { return delta / span * input::increments_across(*list, component); })
                                    .value_or(0.0)
                              : delta;
    stepping.at = display::Clock::now();
    const double whole = std::trunc(stepping.steps);
    stepping.steps -= whole;
    if (whole != 0.0) {
        static_cast<void>(input::move(*list, stepping.held, component, input::stepped(*list, component, list->values[component].current, whole)));
        display::redraw(*list);
    }
    if ((event.phase & NSEventPhaseEnded) != 0U) {
        Stepping ended = std::get<Stepping>(std::exchange(overlay->gesture, std::monostate{}));
        run(*overlay, ended.mouse, Waiting{.list = ended.list, .action = Committing{.held = std::move(ended.held)}});
    } else if (event.phase == NSEventPhaseNone) {
        const std::weak_ptr<Overlay> weak = overlay_;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, std::chrono::nanoseconds{quiet}.count()), dispatch_get_main_queue(), ^{
            const std::shared_ptr<Overlay> held = weak.lock();
            Stepping* const waiting = held == nullptr ? nullptr : std::get_if<Stepping>(&held->gesture);
            if (waiting != nullptr && display::Clock::now() - waiting->at >= quiet) {
                Stepping ended = std::get<Stepping>(std::exchange(held->gesture, std::monostate{}));
                run(*held, ended.mouse, Waiting{.list = ended.list, .action = Committing{.held = std::move(ended.held)}});
            }
        });
    }
}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::OnMouseWheel(const CRhinoMouseEventArgs& mouse, int delta) -> void {
    Base::OnMouseWheel(mouse, delta);
    const ProtectedRegion region;
    step(mouse, static_cast<double>(delta > 0) - static_cast<double>(delta < 0), false);
}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::OnTrackpadScroll(const CRhinoMouseEventArgs& mouse, float horizontal, float vertical) -> void {
    Base::OnTrackpadScroll(mouse, horizontal, vertical);
    const ProtectedRegion region;
    NSEvent* const event = NSApp.currentEvent;
    const bool wheel = event.type == NSEventTypeScrollWheel;
    const bool precise = wheel && event.hasPreciseScrollingDeltas;
    step(mouse, precise ? static_cast<double>(event.scrollingDeltaY) : wheel ? static_cast<double>(event.deltaY) : static_cast<double>(vertical), precise);
}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::OnRunCommand(const CRhinoCommandContext& context, const CRhinoMouseEventArgs& mouse) -> CRhinoCommand::result {
    const ProtectedRegion region;
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    const std::shared_ptr<display::State> state = overlay == nullptr ? nullptr : overlay->display.lock();
    CRhinoDoc* const document = context.Document();
    if (state == nullptr || document == nullptr || !std::holds_alternative<Waiting>(overlay->gesture)) {
        return Base::OnRunCommand(context, mouse);
    }
    Waiting waiting = std::get<Waiting>(std::exchange(overlay->gesture, std::monostate{}));
    overlay->gesture = Running{.list = waiting.list};
    const std::shared_ptr<display::List> list = overlay->list_of(waiting.list);
    const CRhinoCommand::result result = list == nullptr ? CRhinoCommand::nothing : perform(*state, list, *document, mouse, std::move(waiting.action));
    if (std::holds_alternative<Running>(overlay->gesture)) {
        overlay->gesture = std::monostate{};
    }
    return result;
}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::OnKeyDown(unsigned int key, unsigned int flags) -> bool {
    if (Base::OnKeyDown(key, flags)) {
        return true;
    }
    const ProtectedRegion region;
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    CRhinoDoc* const document = CRhinoDoc::FromRuntimeSerialNumber(this->DocumentRuntimeSerialNumber());
    const std::optional<Focus> focus = overlay == nullptr ? std::nullopt : overlay->focus;
    const std::shared_ptr<display::List> list = focus ? overlay->list_of(focus->part.list) : nullptr;
    CRhinoView* const view = RhinoApp().ActiveView();
    if (list == nullptr || document == nullptr || view == nullptr) {
        return false;
    }
    const CRhinoMouseEventArgs mouse = mouse_at(view->ActiveViewport());
    const std::uint32_t held = modifiers();
    const Keyed keyed = keyed_of(NSApp.currentEvent);
    const RasmRhinoPart& part = list->rows.parts[focus->part.part];
    const auto named = std::ranges::find_if(list->rows.keys, [key, held](const RasmRhinoKeyEdit& row) { return row.key == key && row.modifiers == held; });
    const auto pressed = [&] { return input::press(list, focus->part.part, view->ActiveViewport(), pointer_of(mouse, mouse.MousePosition3d()), document->RuntimeSerialNumber()); };
    if (named != list->rows.keys.end()) {
        raise(*overlay, mouse, focus->part.list, named->edit, {});
        return true;
    }
    if (keyed.cancel) {
        Gesture gesture = std::exchange(overlay->gesture, std::monostate{});
        const bool canceled = std::move(gesture).visit(Overloaded{
            [&](Solving solving) { return input::cancel(*list, std::move(solving.held)), true; },
            [&](Stepping stepping) { return input::cancel(*list, std::move(stepping.held)), true; },
            [](auto) { return false; },
        });
        if (canceled || dismiss(*overlay, mouse)) {
            display::redraw(*list);
            return true;
        }
        this->ReleaseKeyboardFocus(document);
        return false;
    }
    if (keyed.tab != 0) {
        const std::vector<Part> stops = stops_of(*overlay, targets());
        const auto at = std::ranges::find_if(stops, [&focus](const Part& stop) { return same(stop, focus->part); });
        const std::ptrdiff_t next = at == stops.end() ? (keyed.tab > 0 ? 0 : std::ssize(stops) - 1) : std::distance(stops.begin(), at) + keyed.tab;
        if (next >= 0 && next < std::ssize(stops)) {
            take(*document, stops[static_cast<std::size_t>(next)], FocusReason::Navigation);
        } else if (!this->MoveKeyboardFocusToSibling(keyed.tab > 0, document) && !enter_panels(*overlay, *document, keyed.tab > 0)) {
            this->ReleaseKeyboardFocus(document);
        }
        return true;
    }
    if (keyed.steps != 0.0 && part.input.kind == RasmRhinoInputKindChoose) {
        const std::vector<std::uint32_t> siblings = display::indices_of(RasmRhinoRange{.first = 0U, .count = static_cast<std::uint32_t>(list->rows.parts.size())})
                                                    | std::views::filter([&](std::uint32_t other) {
                                                          const RasmRhinoInput& input = list->rows.parts[other].input;
                                                          return input.kind == RasmRhinoInputKindChoose && input.component == part.input.component;
                                                      })
                                                    | std::ranges::to<std::vector>();
        const std::ptrdiff_t next = std::distance(siblings.begin(), std::ranges::find(siblings, focus->part.part)) + static_cast<std::ptrdiff_t>(keyed.steps);
        if (next >= 0 && next < std::ssize(siblings)) {
            const std::uint32_t chosen = siblings[static_cast<std::size_t>(next)];
            commit(*overlay, mouse, focus->part.list, pressed(), part.input.component, list->rows.parts[chosen].input.choice);
            take(*document, Part{.list = focus->part.list, .part = chosen}, FocusReason::Navigation);
        }
        return true;
    }
    if (keyed.steps != 0.0 && part.step.count != 0U) {
        const std::uint32_t component = part.step.first;
        commit(*overlay, mouse, focus->part.list, pressed(), component, input::stepped(*list, component, list->values[component].current, keyed.steps * gear_of(held)));
        return true;
    }
    if (keyed.press && part.input.kind == RasmRhinoInputKindPress) {
        raise(*overlay, mouse, focus->part.list, part.input.edit, {});
        return true;
    }
    if (keyed.press && part.input.kind == RasmRhinoInputKindChoose) {
        commit(*overlay, mouse, focus->part.list, pressed(), part.input.component, part.input.choice);
        return true;
    }
    return false;
}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::OnKeyboardFocusChanged(bool focused) -> void {
    Base::OnKeyboardFocusChanged(focused);
    const ProtectedRegion region;
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    CRhinoDoc* const document = CRhinoDoc::FromRuntimeSerialNumber(this->DocumentRuntimeSerialNumber());
    this->SetReceivesTrackpadScrollEvents(focused);
    this->SetReceivesMouseWheelEvents(focused);
    if (overlay == nullptr || document == nullptr) {
        return;
    }
    const std::vector<Target> held = targets();
    const bool inside = overlay->focus && std::ranges::any_of(held, [&](const Target& target) {
                            const std::shared_ptr<display::List> list = overlay->list_of(target.list);
                            return list != nullptr && rhino::same(target.list, overlay->focus->part.list) && owns(list->rows, target, overlay->focus->part.part);
                        });
    if (focused && !inside) {
        static_cast<void>(enter(*document, (modifiers() & NSEventModifierFlagShift) == 0U, CRhinoUserInterfaceObject::KeyboardFocusReason()));
    } else if (!focused && inside) {
        overlay->focus.reset();
        for (const Target& target : held) {
            if (const std::shared_ptr<display::List> list = overlay->list_of(target.list)) {
                relist(*list, [](display::Interaction& next) { next.focused.reset(); });
            }
        }
    }
}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::AcceptsKeyboardFocus() const -> bool {
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    return Base::AcceptsKeyboardFocus() || (overlay != nullptr && !stops_of(*overlay, targets()).empty());
}

template class DefinedUserInterfaceObject<CRhinoUserInterfaceObject>;

template class DefinedUserInterfaceObject<CRhinoUserInterfaceLabel>;

class Surface final : public DefinedUserInterfaceObject<CRhinoUserInterfaceObject> {
public:
    using DefinedUserInterfaceObject::DefinedUserInterfaceObject;

    auto IsMouseOver(const CRhinoMouseEventArgs& mouse) -> bool override {
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        return overlay != nullptr && !claims(*overlay, mouse) && DefinedUserInterfaceObject::IsMouseOver(mouse);
    }

    auto targets() const -> std::vector<Target> override {
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        return overlay == nullptr ? std::vector<Target>{}
                                  : overlay->lists | std::views::transform([&overlay](RasmRhinoHandle handle) {
                                        const std::shared_ptr<display::List> list = overlay->list_of(handle);
                                        return Target{.list = handle, .parts = {.first = 0U, .count = list == nullptr ? 0U : static_cast<std::uint32_t>(list->rows.parts.size())}, .cell = false};
                                    }) | std::ranges::to<std::vector>();
    }

    auto port_of(const CRhinoDisplayPipeline&) const -> std::optional<ON_4iRect> override { return std::nullopt; }
};

// --- [OVERLAYS]

Overlay::Overlay(std::weak_ptr<display::State> state, const Binding& bound) noexcept
    : display{std::move(state)}, binding{bound} {}

Overlay::~Overlay() {
    for (const std::shared_ptr<CRhinoUserInterfaceObject>& object : {std::shared_ptr<CRhinoUserInterfaceObject>{surface}, std::shared_ptr<CRhinoUserInterfaceObject>{typed}}) {
        if (object != nullptr) {
            retire(*object);
        }
    }
}

auto Overlay::attach(RasmRhinoHandle list) -> std::expected<void, Refusal> {
    if (surface == nullptr) {
        surface = std::make_shared<Surface>(weak_from_this());
        if (!adopt(binding, surface)) {
            surface.reset();
            return std::unexpected{Refusal::Declined};
        }
    }
    lists.push_back(list);
    layout(*this);
    return {};
}

auto Overlay::detach(RasmRhinoHandle list) -> void {
    const std::shared_ptr<display::List> held = list_of(list);
    Gesture prior = std::exchange(gesture, std::monostate{});
    std::move(prior).visit(Overloaded{
        [&](Solving solving) {
            if (held != nullptr && rhino::same(solving.list, list)) {
                input::cancel(*held, std::move(solving.held));
            }
        },
        [&](Stepping stepping) {
            if (held != nullptr && rhino::same(stepping.list, list)) {
                input::cancel(*held, std::move(stepping.held));
            }
        },
        [&](auto other) { gesture = std::move(other); },
    });
    if (focus && rhino::same(focus->part.list, list)) {
        focus.reset();
    }
    std::erase_if(lists, [list](RasmRhinoHandle attached) { return rhino::same(attached, list); });
    layout(*this);
}

auto Overlay::shows(const CRhinoViewport& viewport) const -> bool {
    return (binding.document == CRhinoDoc::NullRuntimeSerialNumber || binding.document == viewport.DocumentRuntimeSerialNumber())
           && (binding.viewport == 0U || binding.viewport == viewport.RuntimeSerialNumber());
}

auto Overlay::list_of(RasmRhinoHandle list) const -> std::shared_ptr<display::List> {
    const std::shared_ptr<display::State> state = display.lock();
    return state == nullptr ? nullptr : state->lists.find(list).transform([](const std::shared_ptr<display::List>& found) { return found; }).value_or(nullptr);
}

// --- [HOSTS]

Attachment::Attachment(RasmRhinoHandle list, std::shared_ptr<Overlay> overlay) noexcept
    : Host{list}, overlay_{std::move(overlay)} {}

Attachment::~Attachment() { overlay_->detach(list()); }

auto Attachment::shows(const CRhinoViewport& viewport) const -> bool { return overlay_->shows(viewport); }

auto Attachment::extends(const CRhinoViewport&) const -> bool { return false; }

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OBJECTS]

auto adopt(const Binding& binding, const std::shared_ptr<CRhinoUserInterfaceObject>& object) -> bool {
    if (binding.viewport != 0U) {
        object->BindToViewport(binding.viewport);
    }
    CRhinoDoc* const document = binding.document == CRhinoDoc::NullRuntimeSerialNumber ? nullptr : CRhinoDoc::FromRuntimeSerialNumber(binding.document);
    return document != nullptr ? document->AddUserInterfaceObject(object, binding.owner) : binding.document == CRhinoDoc::NullRuntimeSerialNumber && object->RegisterForAllDocuments();
}

auto retire(CRhinoUserInterfaceObject& object) -> void {
    if (CRhinoDoc* const document = CRhinoDoc::FromRuntimeSerialNumber(object.DocumentRuntimeSerialNumber()); document != nullptr) {
        static_cast<void>(document->RemoveUserInterfaceObject(object.RuntimeSerialNumber()));
    } else {
        static_cast<void>(object.UnregisterFromAllDocuments());
    }
}

// --- [GESTURES]

auto modifiers() -> std::uint32_t { return static_cast<std::uint32_t>(NSApp.currentEvent.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask); }

auto mouse_at(CRhinoViewport& viewport) -> CRhinoMouseEventArgs {
    int left = 0;
    int right = 0;
    int bottom = 0;
    int top = 0;
    static_cast<void>(viewport.VP().GetScreenPort(&left, &right, &bottom, &top));
    return {std::midpoint(left, right), std::midpoint(top, bottom), CRhinoMouseCallback::no_mouse_button, &viewport};
}

auto run(Overlay& overlay, const CRhinoMouseEventArgs& mouse, Waiting waiting) -> void {
    overlay.gesture = std::move(waiting);
    if (overlay.surface != nullptr) {
        overlay.surface->RunCommand(mouse);
    }
}

auto commit(Overlay& overlay, const CRhinoMouseEventArgs& mouse, RasmRhinoHandle list, std::expected<input::Held, Refusal> held, std::uint32_t component, double value) -> void {
    const std::shared_ptr<display::List> found = overlay.list_of(list);
    if (found != nullptr && held) {
        if (input::move(*found, *held, component, value)) {
            run(overlay, mouse, Waiting{.list = list, .action = Committing{.held = std::move(*held)}});
        } else {
            input::cancel(*found, std::move(*held));
        }
    }
}

auto raise(Overlay& overlay, const CRhinoMouseEventArgs& mouse, RasmRhinoHandle list, std::uint32_t edit, ON_wString text) -> void {
    run(overlay, mouse, Waiting{.list = list, .action = Raising{.text = std::move(text), .edit = edit}});
}

auto announce(const ON_wString& text) -> void {
    NSWindow* const window = NSApp.mainWindow;
    NSString* const spoken = text.IsEmpty() ? nil : string_of(text);
    if (window != nil && spoken != nil) {
        NSAccessibilityPostNotificationWithUserInfo(
            window,
            NSAccessibilityAnnouncementRequestedNotification,
            @{NSAccessibilityAnnouncementKey : spoken,
              NSAccessibilityPriorityKey : @(NSAccessibilityPriorityHigh)});
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_ui_object_add(RasmRhinoSession* _Nonnull session, RasmRhinoHandle list, const RasmRhinoOverlay* _Nonnull overlay, RasmRhinoHandle* _Nonnull host) noexcept {
    const std::shared_ptr<display::State>& state = session->display;
    const auto added = state->lists.find(list).and_then([overlay](const std::shared_ptr<display::List>&) { return binding_of(*overlay); }).and_then([&](const Binding& binding) {
        const std::shared_ptr<Overlay> shared = overlay_of(*session->ui, state, binding);
        return shared->attach(list).and_then([&] {
            return state->hosts.add([&](RasmRhinoHandle) { return std::expected<std::unique_ptr<display::Host>, Refusal>{std::make_unique<Attachment>(list, shared)}; }).or_else([&](Refusal refusal) {
                shared->detach(list);
                return std::expected<RasmRhinoHandle, Refusal>{std::unexpected{refusal}};
            });
        });
    });
    return status_of(added, *host);
}

extern "C" RasmRhinoStatus rasm_rhino_ui_object_focus(RasmRhinoSession* _Nonnull session, uint32_t document) noexcept {
    const ProtectedRegion region;
    return status_of(document_of(document).and_then([session](CRhinoDoc& found) -> std::expected<void, Refusal> {
        CRhinoView* const view = found.ActiveView();
        if (view == nullptr) {
            return std::unexpected{Refusal::Missing};
        }
        const CRhinoViewport& viewport = view->ActiveViewport();
        ON_Xform screen;
        int left = 0;
        int right = 0;
        int bottom = 0;
        int top = 0;
        const bool projected = viewport.VP().GetXform(ON::world_cs, ON::screen_cs, screen) && viewport.VP().GetScreenPort(&left, &right, &bottom, &top);
        const ON_2dPoint center{std::midpoint(static_cast<double>(left), static_cast<double>(right)), std::midpoint(static_cast<double>(top), static_cast<double>(bottom))};
        const auto distance = [&](const std::shared_ptr<Overlay>& overlay) {
            return std::ranges::fold_left(overlay->lists, ON_UNSET_POSITIVE_VALUE, [&](double nearest, RasmRhinoHandle handle) {
                const std::shared_ptr<display::List> list = overlay->list_of(handle);
                ON_BoundingBox box = list == nullptr ? ON_BoundingBox::EmptyBoundingBox : display::bounds_of(*list, viewport);
                const bool placed = box.IsValid() && box.Transform(screen);
                return placed ? std::min(nearest, ON_2dPoint{box.Center()}.DistanceTo(center)) : nearest;
            });
        };
        const auto candidates = session->ui->overlays | std::views::transform([](const std::weak_ptr<Overlay>& held) { return held.lock(); })
                                | std::views::filter([&](const std::shared_ptr<Overlay>& overlay) { return overlay != nullptr && overlay->surface != nullptr && overlay->shows(viewport); })
                                | std::ranges::to<std::vector>();
        const auto nearest = std::ranges::min_element(candidates, std::ranges::less{}, distance);
        return require(projected && nearest != candidates.end(), Refusal::Missing).and_then([&]() -> std::expected<void, Refusal> {
            return require((*nearest)->surface->enter(found, true, FocusReason::Navigation) || enter_panels(**nearest, found, true), Refusal::Declined);
        });
    }));
}

}

// --- [SERVICES] ------------------------------------------------------------------------

@implementation RasmRhinoKeyCommand {
    SEL _command;
    BOOL _spaced;
}

- (SEL)command {
    return _command;
}

- (BOOL)spaced {
    return _spaced;
}

- (void)doCommandBySelector:(SEL)selector {
    _command = selector;
}

- (void)insertText:(id)text {
    NSString* const string = [text isKindOfClass:NSAttributedString.class] ? static_cast<NSAttributedString*>(text).string : static_cast<NSString*>(text);
    _spaced = string.length == 1U && [NSCharacterSet.whitespaceCharacterSet characterIsMember:[string characterAtIndex:0]];
}

@end
