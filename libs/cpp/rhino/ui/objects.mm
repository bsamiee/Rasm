#import <AppKit/NSAccessibility.h>
#import <AppKit/NSApplication.h>
#import <AppKit/NSCursor.h>
#import <AppKit/NSEvent.h>
#import <AppKit/NSResponder.h>
#import <AppKit/NSWindow.h>
#import <Foundation/NSAttributedString.h>
#import <Foundation/NSCharacterSet.h>
#import <Foundation/NSString.h>

#include <algorithm>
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
#include <string_view>
#include <tuple>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/display/lists.h"
#include "rhino/display/lists.hpp"
#include "rhino/display/state.hpp"
#include "rhino/input/drags.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/main_thread.hpp"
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

// --- [MODELS] --------------------------------------------------------------------------

struct KeyPress {
    int tab;
    double steps;
    bool cancel;
    bool press;
};

struct Location {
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
        || std::ranges::none_of(std::views::indices(static_cast<std::uint32_t>(list.rows.parts.size())), [&](std::uint32_t other) {
               const RasmRhinoInput& input = list.rows.parts[other].input;
               return input.kind == RasmRhinoInputKindChoose && input.component == row.input.component && (other < part || display::equal(list.values[input.component].current, input.choice));
           });
    return row.input.kind != RasmRhinoInputKindPassive && !has_flag(row.flags, RasmRhinoPartFlagBitsDisabled) && chosen;
}

auto stops_of(const Overlay& overlay, std::span<const Target> targets) -> std::vector<Part> {
    return targets | std::views::transform([&overlay](const Target& target) {
               const std::shared_ptr<display::List> list = overlay.list_of(target.list);
               return display::indices_of(list == nullptr ? RasmRhinoRange{.first = 0U, .count = 0U} : target.parts)
                      | std::views::filter([list, &target](std::uint32_t part) { return owns(list->rows, target, part) && actionable(*list, part); })
                      | std::views::transform([&target](std::uint32_t part) { return Part{.list = target.list, .part = part}; });
           })
           | std::views::join | std::ranges::to<std::vector>();
}

auto entry_of(std::span<const Part> stops, bool forward) -> std::optional<Part> { return stops.empty() ? std::nullopt : std::optional{forward ? stops.front() : stops.back()}; }

auto next_stop(std::span<const Part> stops, const Part& focused, int tab) -> std::optional<Part> {
    const auto at = std::ranges::find(stops, focused);
    const std::ptrdiff_t next = at == stops.end() ? (tab > 0 ? 0 : std::ssize(stops) - 1) : std::distance(stops.begin(), at) + tab;
    return next >= 0 && next < std::ssize(stops) ? std::optional{stops[static_cast<std::size_t>(next)]} : std::nullopt;
}

auto sibling_of(const display::List& list, std::uint32_t part, double steps) -> std::optional<std::uint32_t> {
    const std::uint32_t component = list.rows.parts[part].input.component;
    const std::vector<std::uint32_t> siblings = std::views::indices(static_cast<std::uint32_t>(list.rows.parts.size())) | std::views::filter([&](std::uint32_t other) {
                                                    const RasmRhinoInput& input = list.rows.parts[other].input;
                                                    return input.kind == RasmRhinoInputKindChoose && input.component == component;
                                                })
                                                | std::ranges::to<std::vector>();
    const std::ptrdiff_t next = std::distance(siblings.begin(), std::ranges::find(siblings, part)) + static_cast<std::ptrdiff_t>(steps);
    return next >= 0 && next < std::ssize(siblings) ? std::optional{siblings[static_cast<std::size_t>(next)]} : std::nullopt;
}

auto update_interaction(display::List& list, display::Clock::time_point now, auto change) -> void {
    display::Interaction next = list.interaction;
    std::invoke(change, next);
    const auto pressed = [](const display::Press& press) { return press.part; };
    if (next.hovered != list.interaction.hovered || next.focused != list.interaction.focused || next.modifiers != list.interaction.modifiers
        || next.pressed.transform(pressed) != list.interaction.pressed.transform(pressed)) {
        display::enter(list, next, now);
        display::redraw(list);
    }
}

auto mark_hover(const Overlay& overlay, std::span<const Target> targets, std::optional<Part> hit, std::uint32_t held, display::Clock::time_point now) -> void {
    for (const Target& target : targets) {
        if (const std::shared_ptr<display::List> list = overlay.list_of(target.list)) {
            const std::optional<std::uint32_t> prior = list->interaction.hovered;
            const bool owned = prior.transform([&](std::uint32_t part) { return owns(list->rows, target, part); }).value_or(false);
            const std::optional<std::uint32_t> hovered = hit && hit->list == target.list ? std::optional{hit->part} : owned ? std::nullopt : prior;
            update_interaction(*list, now, [&](display::Interaction& next) {
                next.hovered = hovered;
                next.modifiers = held;
            });
        }
    }
}

auto blur(const Overlay& overlay, std::span<const Target> targets, display::Clock::time_point now) -> void {
    for (const Target& target : targets) {
        if (const std::shared_ptr<display::List> list = overlay.list_of(target.list)) {
            update_interaction(*list, now, [](display::Interaction& next) { next.focused.reset(); });
        }
    }
}

// --- [POINTERS]

auto center_of(const CRhinoViewport& viewport) -> std::optional<ON_2iPoint> {
    int left = 0;
    int right = 0;
    int bottom = 0;
    int top = 0;
    return viewport.VP().GetScreenPort(&left, &right, &bottom, &top) ? std::optional{ON_2iPoint{std::midpoint(left, right), std::midpoint(top, bottom)}} : std::nullopt;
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
    unreachable_enumerator();
}

// --- [KEYS]

auto key_press_of(NSEvent* event) -> KeyPress {
    if (event == nil || event.type != NSEventTypeKeyDown) {
        return {.tab = 0, .steps = 0.0, .cancel = false, .press = false};
    }
    RasmRhinoKeyCommand* const commands = [RasmRhinoKeyCommand new];
    [commands interpretKeyEvents:@[ event ]];
    const SEL command = commands.command;
    const auto any = [command](std::initializer_list<SEL> selectors) { return std::ranges::contains(selectors, command); };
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

// --- [TEXT]

auto string_of(const ON_wString& text) -> NSString* _Nullable {
    return [[NSString alloc] initWithBytes:text.Array() length:static_cast<NSUInteger>(text.Length()) * sizeof(wchar_t) encoding:NSUTF32LittleEndianStringEncoding];
}

// --- [COMMANDS]

auto result_of(RasmRhinoStatus status) -> CRhinoCommand::result {
    return status == RasmRhinoStatusDone ? CRhinoCommand::success : status == RasmRhinoStatusDeclined ? CRhinoCommand::cancel : CRhinoCommand::failure;
}

auto perform(display::State& state, const std::shared_ptr<display::List>& list, CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, Action action, input::Now& clock) -> CRhinoCommand::result {
    return std::move(action).visit(Overloaded{
        [&](const Dragging& dragging) { return input::drag(state, list, dragging.part, document, mouse, clock); },
        [&](Committing committing) {
            const std::optional<std::uint32_t> part = committing.held.part;
            const CRhinoCommand::result result = result_of(input::drop(*list, std::span{&committing.held, 1U}, std::nullopt, clock()));
            if (part && result == CRhinoCommand::success) {
                announce(display::readout_text_of(*list, display::viewless(*list, clock()), *part, list->rows.parts[*part].readout, document));
            }
            return result;
        },
        [&](const Raising& raising) {
            const std::vector<std::uint16_t> text = utf16_of(raising.text);
            RasmRhinoDisplayEvent event = input::event_of(RasmRhinoDisplayEventKindRan, RasmRhinoObject{}, ON_3dPoint::Origin, raising.edit);
            event.text = text.empty() ? nullptr : text.data();
            event.text_count = text.size();
            return result_of(input::raise(*list, event));
        },
    });
}

// --- [GESTURES]

auto is_commanding(const Gesture& gesture) -> bool {
    return gesture.visit(Overloaded{
        [](const Waiting&) { return true; },
        [](const Running&) { return true; },
        [](const auto&) { return false; },
    });
}

auto holds(const Gesture& gesture) -> bool {
    return gesture.visit(Overloaded{
        [](const Pressing&) { return true; },
        [](const Solving&) { return true; },
        [](const Stepping&) { return true; },
        [](const auto&) { return false; },
    });
}

auto revert(const Overlay& overlay, Gesture gesture, display::Clock::time_point now) -> void {
    const auto released = [&overlay, now](RasmRhinoHandle handle, input::Hold held) {
        if (const std::shared_ptr<display::List> list = overlay.list_of(handle)) {
            input::cancel(*list, std::move(held), now);
            display::redraw(*list);
        }
    };
    std::move(gesture).visit(Overloaded{
        [&](auto holding)
            requires requires { holding.held; }
        { released(holding.list, std::move(holding.held)); },
        [&](Waiting waiting) {
            std::move(waiting.action)
                .visit(Overloaded{
                    [&](Committing committing) { released(waiting.list, std::move(committing.held)); },
                    [](const auto&) {},
                });
        },
        [&](const Pressing& pressing) {
            if (const std::shared_ptr<display::List> list = overlay.list_of(pressing.part.list)) {
                update_interaction(*list, now, [](display::Interaction& next) { next.pressed.reset(); });
            }
        },
        [](auto) {},
    });
}

auto abandon(Overlay& overlay, display::Clock::time_point now) -> bool {
    const bool held = holds(overlay.gesture);
    if (held) {
        revert(overlay, std::exchange(overlay.gesture, std::monostate{}), now);
    }
    return held;
}

auto commit_steps(Overlay& overlay, Stepping stepping, display::Clock::time_point now) -> void {
    run(overlay, stepping.mouse, Waiting{.list = stepping.list, .action = Committing{.held = std::move(stepping.held)}}, now);
}

auto vacate(Overlay& overlay, display::Clock::time_point now) -> bool {
    if (!is_commanding(overlay.gesture)) {
        std::exchange(overlay.gesture, std::monostate{})
            .visit(Overloaded{
                [&](Stepping stepping) { commit_steps(overlay, std::move(stepping), now); },
                [&](auto other) { revert(overlay, std::move(other), now); },
            });
    }
    return !is_commanding(overlay.gesture);
}

auto commit_pending(const std::weak_ptr<Overlay>& weak, input::Now& clock) -> void {
    if (const std::shared_ptr<Overlay> overlay = weak.lock()) {
        std::exchange(overlay->gesture, std::monostate{})
            .visit(Overloaded{
                [&](Stepping stepping) { commit_steps(*overlay, std::move(stepping), clock()); },
                [&overlay](auto other) { overlay->gesture = std::move(other); },
            });
    }
}

auto escape(Overlay& overlay, const display::List& focused, const CRhinoMouseEventArgs& mouse, display::Clock::time_point now) -> bool {
    const bool abandoned = abandon(overlay, now);
    const bool dismissing = !abandoned && dismisses(overlay);
    if (dismissing) {
        dismiss(overlay, mouse, now);
        display::redraw(focused);
    }
    return abandoned || dismissing;
}

auto advance(Overlay& overlay, display::List& list, std::uint32_t component, NSEventPhase phase, double steps, display::Clock::time_point now) -> void {
    std::exchange(overlay.gesture, std::monostate{})
        .visit(Overloaded{
            [&](Stepping stepping) {
                if ((phase & NSEventPhaseCancelled) != 0U) {
                    input::cancel(list, std::move(stepping.held), now);
                    return;
                }
                stepping.steps += steps;
                const double whole = std::trunc(stepping.steps);
                stepping.steps -= whole;
                if (whole != 0.0) {
                    input::move(list, stepping.held, component, input::step_value(list, component, list.values[component].current, whole), now);
                    display::redraw(list);
                }
                if ((phase & NSEventPhaseEnded) != 0U) {
                    commit_steps(overlay, std::move(stepping), now);
                    return;
                }
                if (phase == NSEventPhaseNone) {
                    stepping.commit.arm(overlay.binding.commit_delay, [weak = overlay.weak_from_this()] { commit_pending(weak, display::Clock::now); });
                }
                overlay.gesture = std::move(stepping);
            },
            [&overlay](auto other) { overlay.gesture = std::move(other); },
        });
}

auto enter_value(const std::shared_ptr<Overlay>& overlay, CRhinoDoc& document, Part part, display::Clock::time_point now) -> void {
    const std::shared_ptr<display::List> list = overlay->list_of(part.list);
    if (list == nullptr || list->rows.parts[part.part].step.count == 0U) {
        return;
    }
    const std::uint32_t component = list->rows.parts[part.part].step.first;
    if (overlay->typed != nullptr) {
        retire(*overlay->typed);
    }
    overlay->typed = typed_entry_of(overlay,
                                    part,
                                    display::viewless(*list, now).placements[part.part].origin,
                                    display::format(*list, list->rows.formats[list->rows.components[component].format], list->values[component].current, document));
    if (adopt(overlay->binding, overlay->typed)) {
        overlay->typed->TakeKeyboardFocus(&document);
    }
}

auto conclude(Overlay& overlay, RasmRhinoHandle list, input::Hold held, display::Clock::time_point now) -> void {
    if (const CRhinoView* const view = RhinoApp().ActiveView(); view != nullptr) {
        run(overlay, mouse_at(view->ActiveViewport()), Waiting{.list = list, .action = Committing{.held = std::move(held)}}, now);
    } else if (const std::shared_ptr<display::List> found = overlay.list_of(list)) {
        input::cancel(*found, std::move(held), now);
    }
}

// --- [BINDINGS]

auto binding_of(const RasmRhinoOverlay& overlay) -> std::expected<Binding, Refusal> {
    const auto viewport = std::bit_cast<ON_UUID>(overlay.viewport);
    return build_from(
        [&overlay](double delay, unsigned int document, unsigned int bound) {
            return Binding{
                .commit_delay = std::chrono::round<display::Clock::duration>(std::chrono::duration<double>{delay}),
                .owner = std::bit_cast<ON_UUID>(overlay.owner),
                .document = document,
                .viewport = bound,
            };
        },
        positive(overlay.commit_delay),
        overlay.document == CRhinoDoc::NullRuntimeSerialNumber ? std::expected<unsigned int, Refusal>{CRhinoDoc::NullRuntimeSerialNumber}
                                                               : document_of(overlay.document).and_then([](const CRhinoDoc& document) -> std::expected<unsigned int, Refusal> {
                                                                     return require(!document.IsHeadless(), Refusal::Unsupported).transform([&document] { return document.RuntimeSerialNumber(); });
                                                                 }),
        ON_UuidIsNil(viewport) ? std::expected<unsigned int, Refusal>{0U}
                               : present(CRhinoViewport::FromViewportId(viewport), Refusal::Missing).transform([](const CRhinoViewport& found) { return found.RuntimeSerialNumber(); }));
}

auto same_binding(const Binding& left, const Binding& right) -> bool {
    return !ON_UuidIsNil(left.owner) && ON_UuidCompare(left.owner, right.owner) == 0 && left.document == right.document && left.viewport == right.viewport && left.commit_delay == right.commit_delay;
}

auto overlay_of(State& state, const std::shared_ptr<display::State>& display, const Binding& binding) -> std::shared_ptr<Overlay> {
    std::erase_if(state.overlays, [](const std::weak_ptr<Overlay>& held) { return held.expired(); });
    const auto found = std::ranges::find_if(state.overlays, [&binding](const std::weak_ptr<Overlay>& held) { return same_binding(held.lock()->binding, binding); });
    return found != state.overlays.end() ? found->lock() : state.overlays.emplace_back(std::make_shared<Overlay>(display, binding)).lock();
}

}

// --- [SERVICES] ------------------------------------------------------------------------

// --- [OBJECTS]

template <typename Base>
DefinedUserInterfaceObject<Base>::DefinedUserInterfaceObject(std::weak_ptr<Overlay> overlay) noexcept
    : overlay_{std::move(overlay)} {}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::overlay() const -> std::shared_ptr<Overlay> {
    return overlay_.lock();
}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::Draw(CRhinoDisplayPipeline& pipeline) -> void {
    Base::Draw(pipeline);
    const display::Clock::time_point now = display::Clock::now();
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    const std::shared_ptr<display::State> state = overlay == nullptr ? nullptr : overlay->display.lock();
    if (state != nullptr) {
        const std::optional<ON_4iRect> port = port_of(pipeline);
        for (const Target& target : targets()) {
            if (const std::shared_ptr<display::List> list = overlay->list_of(target.list)) {
                display::draw(*list, *state, pipeline, selection_of(target, port), now);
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
                                  std::optional<Location>{},
                                  [&](std::optional<Location> best, const Target& target) {
                                      const std::shared_ptr<display::List> list = overlay->list_of(target.list);
                                      const std::optional<display::Hit> hit = list == nullptr ? std::nullopt : display::pick(*list, *viewport, pixel, selection_of(target, port));
                                      return hit && (!best || std::tie(hit->distance, hit->depth) < std::tie(best->hit.distance, best->hit.depth))
                                                 ? std::optional{Location{.part = {.list = target.list, .part = hit->part}, .hit = *hit}}
                                                 : best;
                                  })
        .transform([](const Location& located) { return located.part; });
}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::IsMouseOver(const CRhinoMouseEventArgs& mouse) -> bool {
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    return overlay != nullptr && !is_commanding(overlay->gesture) && (Base::IsMouseOver(mouse) || locate(mouse).has_value());
}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::CameraDepth(const ON_Plane& camera) const -> double {
    const display::Clock::time_point now = display::Clock::now();
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    return std::ranges::fold_left(targets() | std::views::filter([](const Target& target) { return !target.cell; }), Base::CameraDepth(camera), [&](double nearest, const Target& target) {
        const std::shared_ptr<display::List> list = overlay == nullptr ? nullptr : overlay->list_of(target.list);
        double closest = ON_UNSET_VALUE;
        double farthest = ON_UNSET_VALUE;
        const bool measured = list != nullptr && camera.GetDistanceToBoundingBox(display::bounds_of(*list, std::nullopt, now), &closest, &farthest);
        return measured && (!ON_IsValid(nearest) || closest < nearest) ? closest : nearest;
    });
}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::hover(std::optional<Part> hit, display::Clock::time_point now) -> void {
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    if (overlay != nullptr) {
        mark_hover(*overlay, targets(), hit, input::modifiers(), now);
    }
    const bool moved = hovered_ != hit;
    hovered_ = hit;
    const std::shared_ptr<display::List> list = overlay == nullptr || !hit ? nullptr : overlay->list_of(hit->list);
    const RasmRhinoPart* const part = list == nullptr ? nullptr : &list->rows.parts[hit->part];
    if (moved) {
        this->SetCursor(part == nullptr ? nil : cursor_of(part->input.kind, false));
        this->SetTooltip(part == nullptr || part->tooltip.count == 0U ? L"" : display::text_of(list->rows, part->tooltip).Array());
    }
}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::OnMouseEnter(const CRhinoMouseEventArgs& mouse) -> void {
    const ProtectedRegion region;
    hover(locate(mouse), display::Clock::now());
    Base::OnMouseEnter(mouse);
}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::OnMouseLeave(const CRhinoMouseEventArgs& mouse) -> void {
    const ProtectedRegion region;
    Base::OnMouseLeave(mouse);
    hover(std::nullopt, display::Clock::now());
}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::take(CRhinoDoc& document, Part part, FocusReason reason, display::Clock::time_point now) -> void {
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    if (overlay == nullptr) {
        return;
    }
    for (const RasmRhinoHandle handle : overlay->lists) {
        if (const std::shared_ptr<display::List> list = overlay->list_of(handle)) {
            update_interaction(*list, now, [&](display::Interaction& next) { next.focused = handle == part.list && reason != FocusReason::Pointer ? std::optional{part.part} : std::nullopt; });
        }
    }
    overlay->focus = Focus{.part = part, .reason = reason};
    if (!this->HasKeyboardFocus()) {
        this->SetKeyboardFocus(&document, reason);
    }
    if (const std::shared_ptr<display::List> list = reason == FocusReason::Pointer ? nullptr : overlay->list_of(part.list)) {
        announce(display::readout_text_of(*list, display::viewless(*list, now), part.part, list->rows.parts[part.part].readout, document));
    }
}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::enter(CRhinoDoc& document, bool forward, FocusReason reason, display::Clock::time_point now) -> bool {
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    const std::optional<Part> entry = overlay == nullptr ? std::nullopt : entry_of(stops_of(*overlay, targets()), forward);
    if (entry) {
        take(document, *entry, reason, now);
    }
    return entry.has_value();
}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::OnMouseDown(const CRhinoMouseEventArgs& mouse) -> void {
    Base::OnMouseDown(mouse);
    const ProtectedRegion region;
    const display::Clock::time_point now = display::Clock::now();
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    CRhinoDoc* const document = mouse.Document();
    const CRhinoViewport* const viewport = mouse.Viewport();
    const std::optional<Part> hit = locate(mouse);
    const std::shared_ptr<display::List> list = overlay == nullptr || !hit ? nullptr : overlay->list_of(hit->list);
    if (list == nullptr || document == nullptr || viewport == nullptr) {
        return;
    }
    const RasmRhinoPart& part = list->rows.parts[hit->part];
    take(*document, *hit, FocusReason::Pointer, now);
    const auto dragged = [&] { run(*overlay, mouse, Waiting{.list = hit->list, .action = Dragging{.part = hit->part}}, now); };
    if (!vacate(*overlay, now)) {
        return;
    }
    if (mouse.MouseButton() == CRhinoMouseCallback::right_mouse_button) {
        if (part.secondary.count != 0U) {
            raise(*overlay, mouse, hit->list, part.secondary.first, {}, now);
        }
        return;
    }
    if ((input::modifiers() & NSEventModifierFlagCommand) != 0U && part.step.count != 0U) {
        if (const std::optional<double> rest = input::rest_of(*list, part.step.first)) {
            commit(*overlay, mouse, hit->list, hit->part, part.step.first, *rest, now);
        }
        return;
    }
    switch (part.input.kind) {
    case RasmRhinoInputKindPassive:
        return;
    case RasmRhinoInputKindPress:
    case RasmRhinoInputKindChoose:
        overlay->gesture = Pressing{.part = *hit};
        update_interaction(*list, now, [&](display::Interaction& next) { next.pressed = display::Press{.part = hit->part, .faulted = false}; });
        this->SetMouseCapture(document);
        return;
    case RasmRhinoInputKindHold:
        if (document->InGet() == nullptr) {
            dragged();
        } else if (std::expected<input::Hold, Refusal> solving = input::press(list, hit->part, *viewport, input::pointer_of(mouse, mouse.MousePosition3d(), now), document->RuntimeSerialNumber())) {
            auto solver = std::make_unique<CRhinoGripUserInterfaceObject>(mouse.MousePosition3d());
            input::apply(solving->settings, *solver);
            overlay->gesture = Solving{.list = hit->list, .held = std::move(*solving), .solver = std::move(solver)};
            this->SetCursor(cursor_of(part.input.kind, true));
            this->SetMouseCapture(document);
        }
        return;
    case RasmRhinoInputKindEnclose:
    case RasmRhinoInputKindCarry:
        dragged();
        return;
    }
}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::OnMouseMove(const CRhinoMouseEventArgs& mouse) -> void {
    Base::OnMouseMove(mouse);
    const ProtectedRegion region;
    const display::Clock::time_point now = display::Clock::now();
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    const CRhinoViewport* const viewport = mouse.Viewport();
    if (overlay == nullptr || viewport == nullptr) {
        return;
    }
    const bool solved = overlay->gesture.visit(Overloaded{
        [&](Solving& solving) {
            const std::shared_ptr<display::List> list = overlay->list_of(solving.list);
            if (list != nullptr) {
                input::move(*list, solving.held, *viewport, input::pointer_of(mouse, solving.solver->ComputeDragPoint(mouse), now));
                display::redraw(*list);
            }
            return true;
        },
        [](const auto&) { return false; },
    });
    if (solved) {
        return;
    }
    const std::optional<Part> hit = locate(mouse);
    const bool moved = hovered_ != hit;
    hover(hit, now);
    if (moved) {
        Base::OnMouseLeave(mouse);
        Base::OnMouseEnter(mouse);
    }
}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::OnMouseUp(const CRhinoMouseEventArgs& mouse) -> void {
    Base::OnMouseUp(mouse);
    const ProtectedRegion region;
    const display::Clock::time_point now = display::Clock::now();
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    const CRhinoDoc* const document = mouse.Document();
    if (overlay == nullptr || document == nullptr) {
        return;
    }
    std::exchange(overlay->gesture, std::monostate{})
        .visit(Overloaded{
            [&](Solving solving) {
                if (const std::shared_ptr<display::List> list = overlay->list_of(solving.list)) {
                    input::drop(*list, std::span{&solving.held, 1U}, now);
                }
                if (CRhinoGet* const get = document->InGet(); get != nullptr) {
                    get->SetImmediateTimeout();
                }
            },
            [&](const Pressing& pressing) {
                const std::shared_ptr<display::List> list = overlay->list_of(pressing.part.list);
                const std::optional<Part> hit = locate(mouse);
                revert(*overlay, pressing, now);
                if (list == nullptr || hit != pressing.part) {
                    return;
                }
                const RasmRhinoInput& input = list->rows.parts[pressing.part.part].input;
                if (input.kind == RasmRhinoInputKindPress) {
                    raise(*overlay, mouse, pressing.part.list, input.edit, {}, now);
                } else {
                    commit(*overlay, mouse, pressing.part.list, pressing.part.part, input.component, input.choice, now);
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
    const std::optional<Part> hit = locate(mouse);
    const std::shared_ptr<display::List> list = overlay == nullptr || !hit ? nullptr : overlay->list_of(hit->list);
    if (list != nullptr && document != nullptr && list->rows.parts[hit->part].input.kind == RasmRhinoInputKindHold) {
        enter_value(overlay, *document, *hit, display::Clock::now());
    }
}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::step(const CRhinoMouseEventArgs& mouse, double delta, bool precise, display::Clock::time_point now) -> void {
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    const CRhinoDoc* const document = mouse.Document();
    const CRhinoViewport* const viewport = mouse.Viewport();
    const std::optional<Focus> focus = overlay == nullptr ? std::nullopt : overlay->focus;
    const std::shared_ptr<display::List> list = focus ? overlay->list_of(focus->part.list) : nullptr;
    NSEvent* const event = NSApp.currentEvent;
    if (list == nullptr || document == nullptr || viewport == nullptr || list->rows.parts[focus->part.part].step.count == 0U || event.momentumPhase != NSEventPhaseNone) {
        return;
    }
    const std::uint32_t component = list->rows.parts[focus->part.part].step.first;
    const bool began = (event.phase & (NSEventPhaseBegan | NSEventPhaseMayBegin)) != 0U;
    const bool continued = !began
                           && overlay->gesture.visit(Overloaded{
                               [&](const Stepping& stepping) { return stepping.list == focus->part.list && stepping.component == component; },
                               [](const auto&) { return false; },
                           });
    if (!continued) {
        if (!vacate(*overlay, now)) {
            return;
        }
        std::expected<input::Hold, Refusal> held = input::press(list, focus->part.part, *viewport, input::pointer_of(mouse, mouse.MousePosition3d(), now), document->RuntimeSerialNumber());
        if (!held) {
            return;
        }
        overlay->gesture = Stepping{.list = focus->part.list, .held = std::move(*held), .mouse = mouse, .component = component};
    }
    const CRhinoDisplayPipeline* const pipeline = mouse.Pipeline();
    const double steps = precise ? display::span_of(*list, *viewport, pipeline == nullptr ? std::nullopt : this->port_of(*pipeline), focus->part.part)
                                       .transform([&](double span) { return delta / span * input::increments_across(*list, component); })
                                       .value_or(0.0)
                                 : delta;
    advance(*overlay, *list, component, event.phase, steps, now);
}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::OnMouseWheel(const CRhinoMouseEventArgs& mouse, int delta) -> void {
    Base::OnMouseWheel(mouse, delta);
    const ProtectedRegion region;
    step(mouse, static_cast<double>(delta > 0) - static_cast<double>(delta < 0), false, display::Clock::now());
}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::OnTrackpadScroll(const CRhinoMouseEventArgs& mouse, float horizontal, float vertical) -> void {
    Base::OnTrackpadScroll(mouse, horizontal, vertical);
    const ProtectedRegion region;
    NSEvent* const event = NSApp.currentEvent;
    const bool wheel = event.type == NSEventTypeScrollWheel;
    const bool precise = wheel && event.hasPreciseScrollingDeltas;
    step(mouse, precise ? static_cast<double>(event.scrollingDeltaY) : wheel ? static_cast<double>(event.deltaY) : static_cast<double>(vertical), precise, display::Clock::now());
}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::OnRunCommand(const CRhinoCommandContext& context, const CRhinoMouseEventArgs& mouse) -> CRhinoCommand::result {
    const ProtectedRegion region;
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    const std::shared_ptr<display::State> state = overlay == nullptr ? nullptr : overlay->display.lock();
    CRhinoDoc* const document = context.Document();
    if (state == nullptr || document == nullptr) {
        return Base::OnRunCommand(context, mouse);
    }
    Gesture gesture = std::exchange(overlay->gesture, std::monostate{});
    return std::move(gesture).visit(Overloaded{
        [&](Waiting waiting) {
            overlay->gesture = Running{.list = waiting.list};
            const std::shared_ptr<display::List> list = overlay->list_of(waiting.list);
            const CRhinoCommand::result result = list == nullptr ? CRhinoCommand::nothing : perform(*state, list, *document, mouse, std::move(waiting.action), display::Clock::now);
            Gesture ran = std::exchange(overlay->gesture, std::monostate{});
            std::move(ran).visit(Overloaded{
                [](const Running&) {},
                [&overlay](auto other) { overlay->gesture = std::move(other); },
            });
            return result;
        },
        [&](auto other) {
            overlay->gesture = std::move(other);
            return Base::OnRunCommand(context, mouse);
        },
    });
}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::OnKeyDown(unsigned int key, unsigned int flags) -> bool {
    if (Base::OnKeyDown(key, flags)) {
        return true;
    }
    const ProtectedRegion region;
    const display::Clock::time_point now = display::Clock::now();
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    CRhinoDoc* const document = CRhinoDoc::FromRuntimeSerialNumber(this->DocumentRuntimeSerialNumber());
    const std::optional<Focus> focus = overlay == nullptr ? std::nullopt : overlay->focus;
    const std::shared_ptr<display::List> list = focus ? overlay->list_of(focus->part.list) : nullptr;
    const CRhinoView* const view = RhinoApp().ActiveView();
    if (list == nullptr || document == nullptr || view == nullptr) {
        return false;
    }
    const CRhinoMouseEventArgs mouse = mouse_at(view->ActiveViewport());
    const std::uint32_t held = input::modifiers();
    const KeyPress keyed = key_press_of(NSApp.currentEvent);
    const RasmRhinoPart& part = list->rows.parts[focus->part.part];
    const auto named = std::ranges::find_if(list->rows.keys, [key, held](const RasmRhinoKeyEdit& row) { return row.key == key && row.modifiers == held; });
    if (named != list->rows.keys.end()) {
        raise(*overlay, mouse, focus->part.list, named->edit, {}, now);
        return true;
    }
    if (keyed.cancel) {
        const bool escaped = escape(*overlay, *list, mouse, now);
        if (!escaped) {
            this->ReleaseKeyboardFocus(document);
        }
        return escaped;
    }
    if (keyed.tab != 0) {
        if (const std::optional<Part> next = next_stop(stops_of(*overlay, targets()), focus->part, keyed.tab)) {
            take(*document, *next, FocusReason::Navigation, now);
        } else if (!this->MoveKeyboardFocusToSibling(keyed.tab > 0, document) && !enter_panels(*overlay, *document, keyed.tab > 0, now)) {
            this->ReleaseKeyboardFocus(document);
        }
        return true;
    }
    if (keyed.steps != 0.0 && part.input.kind == RasmRhinoInputKindChoose) {
        if (const std::optional<std::uint32_t> chosen = sibling_of(*list, focus->part.part, keyed.steps)) {
            commit(*overlay, mouse, focus->part.list, focus->part.part, part.input.component, list->rows.parts[*chosen].input.choice, now);
            take(*document, Part{.list = focus->part.list, .part = *chosen}, FocusReason::Navigation, now);
        }
        return true;
    }
    if (keyed.steps != 0.0 && part.step.count != 0U) {
        const std::uint32_t component = part.step.first;
        commit(*overlay, mouse, focus->part.list, focus->part.part, component, input::step_value(*list, component, list->values[component].current, keyed.steps * input::gear_of(held)), now);
        return true;
    }
    if (keyed.press && part.input.kind == RasmRhinoInputKindPress) {
        raise(*overlay, mouse, focus->part.list, part.input.edit, {}, now);
        return true;
    }
    if (keyed.press && part.input.kind == RasmRhinoInputKindChoose) {
        commit(*overlay, mouse, focus->part.list, focus->part.part, part.input.component, part.input.choice, now);
        return true;
    }
    return false;
}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::OnKeyboardFocusChanged(bool focused) -> void {
    Base::OnKeyboardFocusChanged(focused);
    const ProtectedRegion region;
    const display::Clock::time_point now = display::Clock::now();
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
                            return list != nullptr && target.list == overlay->focus->part.list && owns(list->rows, target, overlay->focus->part.part);
                        });
    const std::optional<Part> entry = focused && !inside ? entry_of(stops_of(*overlay, held), (input::modifiers() & NSEventModifierFlagShift) == 0U) : std::nullopt;
    if (entry) {
        take(*document, *entry, CRhinoUserInterfaceObject::KeyboardFocusReason(), now);
    } else if (!focused && inside) {
        overlay->focus.reset();
        blur(*overlay, held, now);
    }
}

template <typename Base>
auto DefinedUserInterfaceObject<Base>::AcceptsKeyboardFocus() const -> bool {
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    return Base::AcceptsKeyboardFocus() || (overlay != nullptr && !stops_of(*overlay, targets()).empty());
}

template class DefinedUserInterfaceObject<CRhinoUserInterfaceObject>;

template class DefinedUserInterfaceObject<CRhinoUserInterfaceLabel>;

class Canvas final : public DefinedUserInterfaceObject<CRhinoUserInterfaceObject> {
public:
    using DefinedUserInterfaceObject::DefinedUserInterfaceObject;

    auto IsMouseOver(const CRhinoMouseEventArgs& mouse) -> bool override {
        const std::shared_ptr<Overlay> overlay = this->overlay();
        return overlay != nullptr && !claims(*overlay, mouse) && DefinedUserInterfaceObject::IsMouseOver(mouse);
    }

    auto targets() const -> std::vector<Target> override {
        const std::shared_ptr<Overlay> overlay = this->overlay();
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
    for (const std::shared_ptr<CRhinoUserInterfaceObject>& object : {std::shared_ptr<CRhinoUserInterfaceObject>{canvas}, std::shared_ptr<CRhinoUserInterfaceObject>{typed}}) {
        if (object != nullptr) {
            retire(*object);
        }
    }
}

auto Overlay::attach(RasmRhinoHandle list) -> std::expected<void, Refusal> {
    if (canvas == nullptr) {
        canvas = std::make_shared<Canvas>(weak_from_this());
        if (!adopt(binding, canvas)) {
            canvas.reset();
            return std::unexpected{Refusal::Declined};
        }
    }
    lists.push_back(list);
    layout(*this);
    return {};
}

auto Overlay::detach(RasmRhinoHandle list, display::Clock::time_point now) -> void {
    const bool concerned = gesture.visit(Overloaded{
        [list](const auto& held)
            requires requires { held.list; }
        { return held.list == list; },
        [list](const Pressing& pressing) { return pressing.part.list == list; },
        [](std::monostate) { return false; },
    });
    if (concerned && !is_commanding(gesture)) {
        revert(*this, std::exchange(gesture, std::monostate{}), now);
    }
    if (focus && focus->part.list == list) {
        focus.reset();
    }
    std::erase(lists, list);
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

Attachment::Attachment(RasmRhinoHandle list, std::shared_ptr<Overlay> overlay, input::Now& clock)
    : Host{list},
      overlay_{std::move(overlay)},
      clock_{clock},
      gestures_{overlay_->list_of(list),
                overlay_->binding.document,
                [weak = std::weak_ptr{overlay_}, list, &clock](std::uint32_t part, CRhinoDoc& document) {
                    if (const std::shared_ptr<Overlay> held = weak.lock()) {
                        enter_value(held, document, Part{.list = list, .part = part}, clock());
                    }
                },
                [weak = std::weak_ptr{overlay_}, list, &clock](input::Hold held) {
                    if (const std::shared_ptr<Overlay> shown = weak.lock()) {
                        conclude(*shown, list, std::move(held), clock());
                    }
                },
                clock} {}

Attachment::~Attachment() { overlay_->detach(list(), clock_()); }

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

auto mouse_at(CRhinoViewport& viewport) -> CRhinoMouseEventArgs {
    const ON_2iPoint center = center_of(viewport).value_or(ON_2iPoint::Origin);
    return {center.x, center.y, CRhinoMouseCallback::no_mouse_button, &viewport};
}

auto run(Overlay& overlay, const CRhinoMouseEventArgs& mouse, Waiting waiting, display::Clock::time_point now) -> void {
    if (!vacate(overlay, now)) {
        revert(overlay, std::move(waiting), now);
        return;
    }
    overlay.gesture = std::move(waiting);
    if (overlay.canvas != nullptr) {
        overlay.canvas->RunCommand(mouse);
    }
}

auto commit(Overlay& overlay, const CRhinoMouseEventArgs& mouse, RasmRhinoHandle list, std::optional<std::uint32_t> part, std::uint32_t component, double value, display::Clock::time_point now)
    -> void {
    const std::shared_ptr<display::List> found = overlay.list_of(list);
    const CRhinoViewport* const viewport = mouse.Viewport();
    const CRhinoDoc* const document = mouse.Document();
    if (found == nullptr || viewport == nullptr || document == nullptr || !vacate(overlay, now)) {
        return;
    }
    std::expected<input::Hold, Refusal> held = part ? input::press(found, *part, *viewport, input::pointer_of(mouse, mouse.MousePosition3d(), now), document->RuntimeSerialNumber())
                                                    : input::press(found, std::span{&component, 1U}, document->RuntimeSerialNumber());
    if (held && input::apply_move(*found, *held, component, value, now)) {
        run(overlay, mouse, Waiting{.list = list, .action = Committing{.held = *std::move(held)}}, now);
    } else if (held) {
        input::cancel(*found, *std::move(held), now);
    }
}

auto raise(Overlay& overlay, const CRhinoMouseEventArgs& mouse, RasmRhinoHandle list, std::uint32_t edit, ON_wString text, display::Clock::time_point now) -> void {
    run(overlay, mouse, Waiting{.list = list, .action = Raising{.text = std::move(text), .edit = edit}}, now);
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

extern "C" RasmRhinoStatus rasm_rhino_ui_object_add(RasmRhinoSession* session, RasmRhinoHandle list, const RasmRhinoOverlay* overlay, RasmRhinoHandle* host) noexcept {
    const display::Clock::time_point now = display::Clock::now();
    const std::shared_ptr<display::State>& state = session->display;
    const auto added = state->lists.find(list).and_then([overlay](const std::shared_ptr<display::List>&) { return binding_of(*overlay); }).and_then([&](const Binding& binding) {
        const std::shared_ptr<Overlay> shared = overlay_of(*session->ui, state, binding);
        return shared->attach(list).and_then([&] {
            return state->hosts.add([&](RasmRhinoHandle) { return std::expected<std::unique_ptr<display::Host>, Refusal>{std::make_unique<Attachment>(list, shared, display::Clock::now)}; })
                .or_else([&](Refusal refusal) {
                    shared->detach(list, now);
                    return std::expected<RasmRhinoHandle, Refusal>{std::unexpected{refusal}};
                });
        });
    });
    return status_of(added, *host);
}

extern "C" RasmRhinoStatus rasm_rhino_ui_object_focus(RasmRhinoSession* session, uint32_t document) noexcept {
    const ProtectedRegion region;
    const display::Clock::time_point now = display::Clock::now();
    return status_of(document_of(document).and_then([session, now](CRhinoDoc& found) -> std::expected<void, Refusal> {
        const CRhinoView* const view = found.ActiveView();
        if (view == nullptr) {
            return std::unexpected{Refusal::Missing};
        }
        const CRhinoViewport& viewport = view->ActiveViewport();
        ON_Xform screen;
        const std::optional<ON_2iPoint> middle = viewport.VP().GetXform(ON::world_cs, ON::screen_cs, screen) ? center_of(viewport) : std::nullopt;
        if (!middle) {
            return std::unexpected{Refusal::Missing};
        }
        const ON_2dPoint center{static_cast<double>(middle->x), static_cast<double>(middle->y)};
        const auto distance = [&](const std::shared_ptr<Overlay>& overlay) {
            return std::ranges::fold_left(overlay->lists, ON_UNSET_POSITIVE_VALUE, [&](double nearest, RasmRhinoHandle handle) {
                const std::shared_ptr<display::List> list = overlay->list_of(handle);
                ON_BoundingBox box = list == nullptr ? ON_BoundingBox::EmptyBoundingBox : display::bounds_of(*list, viewport, now);
                const bool placed = box.IsValid() && box.Transform(screen);
                return placed ? std::min(nearest, ON_2dPoint{box.Center()}.DistanceTo(center)) : nearest;
            });
        };
        const auto candidates = session->ui->overlays | std::views::transform([](const std::weak_ptr<Overlay>& held) { return held.lock(); })
                                | std::views::filter([&](const std::shared_ptr<Overlay>& overlay) { return overlay != nullptr && overlay->canvas != nullptr && overlay->shows(viewport); })
                                | std::ranges::to<std::vector>();
        const auto nearest = std::ranges::min_element(candidates, std::ranges::less{}, distance);
        return require(nearest != candidates.end(), Refusal::Missing).and_then([&] -> std::expected<void, Refusal> {
            return require((*nearest)->canvas->enter(found, true, FocusReason::Navigation, now) || enter_panels(**nearest, found, true, now), Refusal::Declined);
        });
    }));
}

}

// --- [SERVICES] ------------------------------------------------------------------------

@implementation RasmRhinoKeyCommand

@synthesize command;
@synthesize spaced;

- (void)doCommandBySelector:(SEL)selector {
    command = selector;
}

- (void)insertText:(id)text {
    NSString* const string = [text isKindOfClass:NSAttributedString.class] ? static_cast<NSAttributedString*>(text).string : static_cast<NSString*>(text);
    spaced = string.length == 1U && [NSCharacterSet.whitespaceCharacterSet characterIsMember:[string characterAtIndex:0]];
}

@end
