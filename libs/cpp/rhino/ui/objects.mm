#import <AppKit/NSAccessibility.h>
#import <AppKit/NSApplication.h>
#import <AppKit/NSCursor.h>
#import <AppKit/NSEvent.h>
#import <AppKit/NSResponder.h>
#import <AppKit/NSWindow.h>
#import <Foundation/NSAttributedString.h>
#import <Foundation/NSCharacterSet.h>
#import <Foundation/NSString.h>
#import <Foundation/NSUUID.h>
#import <Foundation/NSValue.h>
#include <magic_enum/magic_enum_flags.hpp>
#import <objc/runtime.h>

#include <algorithm>
#include <array>
#include <bit>
#include <chrono>
#include <cmath>
#include <cstddef>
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

namespace rasm::rhino::ui {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Stage : std::uint8_t {
    idle,
    commanded,
    held,
};

enum class Key : std::uint8_t {
    cancel,
    press,
    forward,
    backward,
    increase,
    decrease,
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr char command_key{};
constexpr char command_class_key{};

// --- [MODELS] --------------------------------------------------------------------------

struct Key_binding {
    SEL command;
    Key key;
};

struct Key_commit {
    std::uint32_t part;
    std::uint32_t component;
    double value;
    bool focuses;
};

using Key_action = std::variant<std::monostate, Key_commit, Raising>;

struct Location {
    Part part;
    display::Hit hit;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LISTS]

auto owns(const display::Rows& rows, const Target& target, std::uint32_t part) -> bool {
    return target.cell ? display::contains(target.parts, part) : rows.parts[part].frame_kind != rasm_rhino_frame_kind_screen && !rows.facts[part].in_cell;
}

auto selection_of(const Target& target, std::optional<ON_4iRect> port) -> display::Selection { return {.port = target.cell ? port : std::nullopt, .parts = target.parts}; }

auto stops_of(const Overlay& overlay, std::span<const Target> targets) -> std::vector<Part> {
    return targets
           | std::views::transform([&overlay](const Target& target) {
                 const std::shared_ptr<display::List> list = overlay.list_of(target.list);
                 return display::indices_of(list == nullptr ? rasm_rhino_range{.first = 0U, .count = 0U} : target.parts)
                        | std::views::filter([list, &target](std::uint32_t part) {
                              const rasm_rhino_part& row = list->rows.parts[part];
                              return owns(list->rows, target, part) && row.input.kind != rasm_rhino_input_kind_passive && !magic_enum::enum_flags_test(row.flags, rasm_rhino_part_flags_disabled)
                                     && (row.input.kind != rasm_rhino_input_kind_choose || display::equal(list->values[row.input.component].current, row.input.choice)
                                         || std::ranges::none_of(display::indices_of(list->rows.parts), [&](std::uint32_t other) {
                                                const rasm_rhino_input& input = list->rows.parts[other].input;
                                                return input.kind == rasm_rhino_input_kind_choose && input.component == row.input.component
                                                       && (other < part || display::equal(list->values[input.component].current, input.choice));
                                            }));
                          })
                        | std::views::transform([&target](std::uint32_t part) { return Part{.list = target.list, .part = part}; });
             })
           | std::views::join
           | std::ranges::to<std::vector>();
}

auto next_stop(std::span<const Part> stops, std::optional<Part> focused, bool forward) -> std::optional<Part> {
    const auto at = std::ranges::find(stops, focused);
    const std::ptrdiff_t next = at == stops.end() ? (forward ? 0 : std::ssize(stops) - 1) : std::distance(stops.begin(), at) + (forward ? 1 : -1);
    return next >= 0 && next < std::ssize(stops) ? std::optional{stops[static_cast<std::size_t>(next)]} : std::nullopt;
}

auto sibling_of(const display::List& list, std::uint32_t part, double steps) -> std::optional<std::uint32_t> {
    const std::uint32_t component = list.rows.parts[part].input.component;
    const std::vector<std::uint32_t> siblings = display::indices_of(list.rows.parts)
                                                | std::views::filter([&](std::uint32_t other) {
                                                      const rasm_rhino_input& input = list.rows.parts[other].input;
                                                      return input.kind == rasm_rhino_input_kind_choose && input.component == component;
                                                  })
                                                | std::ranges::to<std::vector>();
    const std::ptrdiff_t next = std::distance(siblings.begin(), std::ranges::find(siblings, part)) + static_cast<std::ptrdiff_t>(steps);
    return next >= 0 && next < std::ssize(siblings) ? std::optional{siblings[static_cast<std::size_t>(next)]} : std::nullopt;
}

auto update_interaction(display::List& list, display::Clock::time_point now, auto change) -> void {
    display::Interaction next = list.interaction;
    std::invoke(change, next);
    if (next != list.interaction) {
        display::enter(list, next, now);
        display::redraw(list);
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

auto cursor_of(rasm_rhino_input_kind kind, bool held) -> NSCursor* {
    switch (kind) {
    case rasm_rhino_input_kind_passive:
        return nil;
    case rasm_rhino_input_kind_press:
    case rasm_rhino_input_kind_choose:
        return NSCursor.pointingHandCursor;
    case rasm_rhino_input_kind_hold:
        return held ? NSCursor.closedHandCursor : NSCursor.openHandCursor;
    case rasm_rhino_input_kind_enclose:
        return NSCursor.crosshairCursor;
    case rasm_rhino_input_kind_carry:
        return NSCursor.dragCopyCursor;
    }
    unreachable_enumerator();
}

// --- [KEYS]

auto remember_command(NSResponder* responder, SEL command) -> void {
    objc_setAssociatedObject(responder, &command_key, [NSValue value:static_cast<const void*>(&command) withObjCType:static_cast<const char*>(@encode(SEL))], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

auto command_class() -> Class {
    const Class base = NSResponder.class;
    if (const Class existing = objc_getAssociatedObject(base, &command_class_key); existing != Nil) {
        return existing;
    }
    NSString* const name = [@"RasmRhinoKeyCommand_" stringByAppendingString:[NSUUID UUID].UUIDString];
    const char* const name_bytes = name.UTF8String;
    const SEL interpret = @selector(doCommandBySelector:);
    const SEL insert = @selector(insertText:);
    Protocol* const bindings = @protocol(NSStandardKeyBindingResponding);
    const char* const command_types = protocol_getMethodDescription(bindings, interpret, NO, YES).types;
    const char* const text_types = protocol_getMethodDescription(bindings, insert, NO, YES).types;
    if (name_bytes == nullptr || command_types == nullptr || text_types == nullptr) {
        return Nil;
    }
    const Class subclass = objc_allocateClassPair(base, name_bytes, 0);
    if (subclass == Nil) {
        return Nil;
    }
    const IMP capture = imp_implementationWithBlock(^(NSResponder* target, SEL command) {
        remember_command(target, command);
    });
    const IMP capture_text = imp_implementationWithBlock(^(NSResponder* target, id text) {
        NSString* const string = [static_cast<NSObject*>(text) isKindOfClass:NSAttributedString.class] ? static_cast<NSAttributedString*>(text).string : static_cast<NSString*>(text);
        if (string.length == 1U && [NSCharacterSet.whitespaceCharacterSet characterIsMember:[string characterAtIndex:0]]) {
            remember_command(target, @selector(performClick:));
        }
    });
    if (!class_addMethod(subclass, interpret, capture, command_types) || !class_addMethod(subclass, insert, capture_text, text_types)) {
        objc_disposeClassPair(subclass);
        imp_removeBlock(capture);
        imp_removeBlock(capture_text);
        return Nil;
    }
    objc_registerClassPair(subclass);
    objc_setAssociatedObject(base, &command_class_key, subclass, OBJC_ASSOCIATION_ASSIGN);
    return subclass;
}

auto key_of(NSEvent* event) -> std::optional<Key> {
    if (event.type != NSEventTypeKeyDown) {
        return std::nullopt;
    }
    NSResponder* const commands = [command_class() new];
    if (commands == nil) {
        return std::nullopt;
    }
    [commands interpretKeyEvents:@[ event ]];
    SEL command = nullptr;
    [static_cast<NSValue*>(objc_getAssociatedObject(commands, &command_key)) getValue:static_cast<void*>(&command) size:sizeof(SEL)];
    const std::array bindings{
        Key_binding{.command = @selector(cancelOperation:), .key = Key::cancel},
        Key_binding{.command = @selector(performClick:), .key = Key::press},
        Key_binding{.command = @selector(insertNewline:), .key = Key::press},
        Key_binding{.command = @selector(insertLineBreak:), .key = Key::press},
        Key_binding{.command = @selector(insertTab:), .key = Key::forward},
        Key_binding{.command = @selector(insertBacktab:), .key = Key::backward},
        Key_binding{.command = @selector(moveRight:), .key = Key::increase},
        Key_binding{.command = @selector(moveUp:), .key = Key::increase},
        Key_binding{.command = @selector(moveRightAndModifySelection:), .key = Key::increase},
        Key_binding{.command = @selector(moveUpAndModifySelection:), .key = Key::increase},
        Key_binding{.command = @selector(moveLeft:), .key = Key::decrease},
        Key_binding{.command = @selector(moveDown:), .key = Key::decrease},
        Key_binding{.command = @selector(moveLeftAndModifySelection:), .key = Key::decrease},
        Key_binding{.command = @selector(moveDownAndModifySelection:), .key = Key::decrease},
    };
    const auto bound = std::ranges::find(bindings, command, &Key_binding::command);
    return bound == bindings.end() ? std::nullopt : std::optional{bound->key};
}

auto key_action_of(const display::List& list, std::uint32_t part, Key keyed, std::uint32_t modifiers) -> std::optional<Key_action> {
    const rasm_rhino_part& row = list.rows.parts[part];
    const bool choosing = row.input.kind == rasm_rhino_input_kind_choose;
    const double steps = keyed == Key::increase ? 1.0 : -1.0;
    switch (keyed) {
    case Key::cancel:
    case Key::forward:
    case Key::backward:
        return std::nullopt;
    case Key::press:
        return row.input.kind == rasm_rhino_input_kind_press ? std::optional<Key_action>{Raising{.text = {}, .edit = row.input.edit}}
               : choosing                                    ? std::optional<Key_action>{Key_commit{.part = part, .component = row.input.component, .value = row.input.choice, .focuses = false}}
                                                             : std::nullopt;
    case Key::increase:
    case Key::decrease:
        if (choosing) {
            return sibling_of(list, part, steps)
                .transform([&list](std::uint32_t chosen) -> Key_action {
                    const rasm_rhino_input& input = list.rows.parts[chosen].input;
                    return Key_commit{.part = chosen, .component = input.component, .value = input.choice, .focuses = true};
                })
                .value_or(std::monostate{});
        }
        return row.step.count == 0U ? std::nullopt
                                    : std::optional<Key_action>{Key_commit{
                                          .part = part,
                                          .component = row.step.first,
                                          .value = input::step_value(list, row.step.first, list.values[row.step.first].current, steps * input::gear_of(modifiers)),
                                          .focuses = false,
                                      }};
    }
    unreachable_enumerator();
}

// --- [GESTURES]

auto stage_of(const Gesture& gesture) -> Stage {
    return gesture.visit(Overloaded{
        [](const std::monostate&) { return Stage::idle; },
        [](const Waiting&) { return Stage::commanded; },
        [](const Running&) { return Stage::commanded; },
        [](const auto&) { return Stage::held; },
    });
}

template <typename Case>
auto extract(Gesture& gesture) -> std::optional<Case> {
    return std::exchange(gesture, std::monostate{})
        .visit(Overloaded{
            [](Case held) { return std::optional{std::move(held)}; },
            [&gesture](auto other) {
                gesture = std::move(other);
                return std::optional<Case>{};
            },
        });
}

auto revert(const Overlay& overlay, Gesture gesture, display::Clock::time_point now) -> void {
    const auto released = [&overlay, now](rasm_rhino_handle handle, input::Hold held) {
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

auto commit_steps(Overlay& overlay, Stepping stepping, display::Clock::time_point now) -> void {
    run(overlay, stepping.mouse, Waiting{.list = stepping.list, .action = Committing{.held = std::move(stepping.held)}}, now);
}

auto vacate(Overlay& overlay, display::Clock::time_point now) -> bool {
    if (std::optional<Stepping> stepping = extract<Stepping>(overlay.gesture)) {
        commit_steps(overlay, *std::move(stepping), now);
    } else if (stage_of(overlay.gesture) != Stage::commanded) {
        revert(overlay, std::exchange(overlay.gesture, std::monostate{}), now);
    }
    return stage_of(overlay.gesture) != Stage::commanded;
}

auto commit_pending(const std::weak_ptr<Overlay>& weak, input::Now& clock) -> void {
    const std::shared_ptr<Overlay> overlay = weak.lock();
    if (std::optional<Stepping> stepping = overlay == nullptr ? std::nullopt : extract<Stepping>(overlay->gesture)) {
        commit_steps(*overlay, *std::move(stepping), clock());
    }
}

auto escape(Overlay& overlay, const display::List& focused, const CRhinoMouseEventArgs& mouse, display::Clock::time_point now) -> bool {
    if (stage_of(overlay.gesture) == Stage::held) {
        revert(overlay, std::exchange(overlay.gesture, std::monostate{}), now);
        return true;
    }
    const bool dismissed = dismiss(overlay, mouse, now);
    if (dismissed) {
        display::redraw(focused);
    }
    return dismissed;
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

// --- [BINDINGS]

auto binding_of(const rasm_rhino_overlay& overlay) -> std::expected<Binding, Refusal> {
    const auto viewport = std::bit_cast<ON_UUID>(overlay.viewport);
    return build_from(
        [&overlay](double delay, unsigned int document, unsigned int bound) {
            return Binding{
                .commit_delay = std::chrono::duration<double>{delay},
                .owner = std::bit_cast<ON_UUID>(overlay.owner),
                .document = document,
                .viewport = bound,
            };
        },
        positive(overlay.commit_delay),
        overlay.document == CRhinoDoc::NullRuntimeSerialNumber ? std::expected<unsigned int, Refusal>{CRhinoDoc::NullRuntimeSerialNumber}
                                                               : document_of(overlay.document).and_then([](const CRhinoDoc& document) -> std::expected<unsigned int, Refusal> {
                                                                     return require(!document.IsHeadless(), Refusal::unsupported).transform([&document] { return document.RuntimeSerialNumber(); });
                                                                 }),
        ON_UuidIsNil(viewport) ? std::expected<unsigned int, Refusal>{0U}
                               : present(CRhinoViewport::FromViewportId(viewport), Refusal::missing).transform([](const CRhinoViewport& found) { return found.RuntimeSerialNumber(); }));
}

}

// --- [SERVICES] ------------------------------------------------------------------------

// --- [OBJECTS]

template <typename Base>
Defined_user_interface_object<Base>::Defined_user_interface_object(std::weak_ptr<Overlay> overlay) noexcept
    : overlay_{std::move(overlay)} {}

template <typename Base>
auto Defined_user_interface_object<Base>::overlay() const -> std::shared_ptr<Overlay> {
    return overlay_.lock();
}

template <typename Base>
auto Defined_user_interface_object<Base>::Draw(CRhinoDisplayPipeline& pipeline) -> void {
    Base::Draw(pipeline);
    const display::Clock::time_point now = display::Clock::now();
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    const std::shared_ptr<display::State> state = overlay == nullptr ? nullptr : overlay->display.lock();
    if (state != nullptr) {
        const std::optional<ON_4iRect> port = port_of(pipeline);
        for (const Target& target : targets()) {
            if (const auto found = state->lists.find(target.list)) {
                display::draw(*found->get(), *state, pipeline, selection_of(target, port), now);
            }
        }
    }
}

template <typename Base>
auto Defined_user_interface_object<Base>::locate(const CRhinoMouseEventArgs& mouse) const -> std::optional<Part> {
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
                                      display::Selection selection = selection_of(target, port);
                                      selection.responsive = true;
                                      const std::optional<display::Hit> hit = list == nullptr ? std::nullopt : display::pick(*list, *viewport, pixel, selection);
                                      return hit && (!best || std::tie(hit->distance, hit->depth) < std::tie(best->hit.distance, best->hit.depth))
                                                 ? std::optional{Location{.part = {.list = target.list, .part = hit->part}, .hit = *hit}}
                                                 : best;
                                  })
        .transform([](const Location& located) { return located.part; });
}

template <typename Base>
auto Defined_user_interface_object<Base>::IsMouseOver(const CRhinoMouseEventArgs& mouse) -> bool {
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    return overlay != nullptr && stage_of(overlay->gesture) != Stage::commanded && (Base::IsMouseOver(mouse) || locate(mouse).has_value());
}

template <typename Base>
auto Defined_user_interface_object<Base>::CameraDepth(const ON_Plane& camera) const -> double {
    const display::Clock::time_point now = display::Clock::now();
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    return std::ranges::fold_left(
        targets() | std::views::filter([&overlay](const Target& target) { return overlay != nullptr && !target.cell; }), Base::CameraDepth(camera), [&](double nearest, const Target& target) {
            const std::shared_ptr<display::List> list = overlay->list_of(target.list);
            double closest = ON_UNSET_VALUE;
            double farthest = ON_UNSET_VALUE;
            const bool measured = list != nullptr && camera.GetDistanceToBoundingBox(display::bounds_of(*list, std::nullopt, now), &closest, &farthest);
            return measured && (!ON_IsValid(nearest) || closest < nearest) ? closest : nearest;
        });
}

template <typename Base>
auto Defined_user_interface_object<Base>::hover(std::optional<Part> hit, display::Clock::time_point now) -> void {
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    const std::uint32_t held = input::modifiers();
    for (const Target& target : overlay == nullptr ? std::vector<Target>{} : targets()) {
        if (const std::shared_ptr<display::List> list = overlay->list_of(target.list)) {
            const std::optional<std::uint32_t> prior = list->interaction.hovered;
            const bool owned = prior.transform([&](std::uint32_t part) { return owns(list->rows, target, part); }).value_or(false);
            const std::optional<std::uint32_t> hovered = hit && hit->list == target.list ? std::optional{hit->part} : owned ? std::nullopt : prior;
            update_interaction(*list, now, [&](display::Interaction& next) {
                next.hovered = hovered;
                next.modifiers = held;
            });
        }
    }
    if (std::exchange(hovered_, hit) != hit) {
        const std::shared_ptr<display::List> list = overlay == nullptr || !hit ? nullptr : overlay->list_of(hit->list);
        const rasm_rhino_part* const part = list == nullptr ? nullptr : &list->rows.parts[hit->part];
        this->SetCursor(part == nullptr ? nil : cursor_of(part->input.kind, false));
        this->SetTooltip(part == nullptr || part->tooltip.count == 0U ? L"" : display::text_of(list->rows, part->tooltip).Array());
    }
}

template <typename Base>
auto Defined_user_interface_object<Base>::OnMouseEnter(const CRhinoMouseEventArgs& mouse) -> void {
    const Protected_region region;
    hover(locate(mouse), display::Clock::now());
    Base::OnMouseEnter(mouse);
}

template <typename Base>
auto Defined_user_interface_object<Base>::OnMouseLeave(const CRhinoMouseEventArgs& mouse) -> void {
    const Protected_region region;
    Base::OnMouseLeave(mouse);
    hover(std::nullopt, display::Clock::now());
}

template <typename Base>
auto Defined_user_interface_object<Base>::take(CRhinoDoc& document, Part part, CRhinoUserInterfaceObject::FocusReason reason, display::Clock::time_point now) -> void {
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    if (overlay == nullptr) {
        return;
    }
    for (const rasm_rhino_handle handle : overlay->lists) {
        if (const std::shared_ptr<display::List> list = overlay->list_of(handle)) {
            update_interaction(*list, now, [&](display::Interaction& next) {
                next.focused = handle == part.list && reason != CRhinoUserInterfaceObject::FocusReason::Pointer ? std::optional{part.part} : std::nullopt;
            });
        }
    }
    overlay->focus = Focus{.part = part, .reason = reason};
    if (!this->HasKeyboardFocus()) {
        this->SetKeyboardFocus(&document, reason);
    }
    if (const std::shared_ptr<display::List> list = reason == CRhinoUserInterfaceObject::FocusReason::Pointer ? nullptr : overlay->list_of(part.list)) {
        const display::Reader reader{*list, display::viewless(*list, now), part.part};
        announce(readout_text_of(reader, reader.row().readout, document));
    }
}

template <typename Base>
auto Defined_user_interface_object<Base>::enter(CRhinoDoc& document, bool forward, display::Clock::time_point now) -> bool {
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    const std::optional<Part> entry = overlay == nullptr ? std::nullopt : next_stop(stops_of(*overlay, targets()), std::nullopt, forward);
    if (entry) {
        take(document, *entry, CRhinoUserInterfaceObject::FocusReason::Navigation, now);
    }
    return entry.has_value();
}

template <typename Base>
auto Defined_user_interface_object<Base>::OnMouseDown(const CRhinoMouseEventArgs& mouse) -> void {
    Base::OnMouseDown(mouse);
    const Protected_region region;
    const display::Clock::time_point now = display::Clock::now();
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    CRhinoDoc* const document = mouse.Document();
    const CRhinoViewport* const viewport = mouse.Viewport();
    if (overlay == nullptr || !vacate(*overlay, now)) {
        return;
    }
    const std::optional<Part> hit = locate(mouse);
    const std::shared_ptr<display::List> list = hit ? overlay->list_of(hit->list) : nullptr;
    if (list == nullptr || document == nullptr || viewport == nullptr) {
        return;
    }
    const rasm_rhino_part& part = list->rows.parts[hit->part];
    take(*document, *hit, CRhinoUserInterfaceObject::FocusReason::Pointer, now);
    const auto dragged = [&] { run(*overlay, mouse, Waiting{.list = hit->list, .action = Dragging{.part = hit->part}}, now); };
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
    case rasm_rhino_input_kind_passive:
        return;
    case rasm_rhino_input_kind_press:
    case rasm_rhino_input_kind_choose:
        overlay->gesture = Pressing{.part = *hit};
        update_interaction(*list, now, [&](display::Interaction& next) { next.pressed = display::Press{.part = hit->part, .faulted = false}; });
        this->SetMouseCapture(document);
        return;
    case rasm_rhino_input_kind_hold:
        if (document->InGet() == nullptr) {
            dragged();
        } else if (std::expected<input::Hold, Refusal> solving = input::press(list, hit->part, *viewport, input::pointer_of(mouse, mouse.MousePosition3d(), now), document->RuntimeSerialNumber())) {
            auto solver = std::make_unique<CRhinoGripUserInterfaceObject>(mouse.MousePosition3d());
            if (solving->drag) {
                input::apply(solving->drag->settings, *solver);
            }
            overlay->gesture = Solving{.list = hit->list, .held = std::move(*solving), .solver = std::move(solver)};
            this->SetCursor(cursor_of(part.input.kind, true));
            this->SetMouseCapture(document);
        }
        return;
    case rasm_rhino_input_kind_enclose:
    case rasm_rhino_input_kind_carry:
        dragged();
        return;
    }
}

template <typename Base>
auto Defined_user_interface_object<Base>::OnMouseMove(const CRhinoMouseEventArgs& mouse) -> void {
    Base::OnMouseMove(mouse);
    const Protected_region region;
    const display::Clock::time_point now = display::Clock::now();
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    const CRhinoViewport* const viewport = mouse.Viewport();
    if (overlay == nullptr || viewport == nullptr) {
        return;
    }
    const bool solved = overlay->gesture.visit(Overloaded{
        [&](Solving& solving) {
            if (const std::shared_ptr<display::List> list = overlay->list_of(solving.list)) {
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
auto Defined_user_interface_object<Base>::OnMouseUp(const CRhinoMouseEventArgs& mouse) -> void {
    Base::OnMouseUp(mouse);
    const Protected_region region;
    const display::Clock::time_point now = display::Clock::now();
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    const CRhinoDoc* const document = mouse.Document();
    if (overlay == nullptr || document == nullptr) {
        return;
    }
    if (std::optional<Solving> solving = extract<Solving>(overlay->gesture)) {
        const std::shared_ptr<display::List> list = overlay->list_of(solving->list);
        CRhinoGet* const get = document->InGet();
        if (list != nullptr && input::drop(*list, std::move(solving->held), now) && get != nullptr) {
            get->SetImmediateTimeout();
        }
    } else if (const std::optional<Pressing> pressing = extract<Pressing>(overlay->gesture)) {
        const std::shared_ptr<display::List> list = overlay->list_of(pressing->part.list);
        const std::optional<rasm_rhino_input> input = list != nullptr && locate(mouse) == pressing->part ? std::optional{list->rows.parts[pressing->part.part].input} : std::nullopt;
        if (input && input->kind == rasm_rhino_input_kind_choose) {
            commit(*overlay, mouse, pressing->part.list, pressing->part.part, input->component, input->choice, now);
        }
        if (stage_of(overlay->gesture) != Stage::commanded) {
            revert(*overlay, *pressing, now);
        }
        if (input && input->kind == rasm_rhino_input_kind_press) {
            raise(*overlay, mouse, pressing->part.list, input->edit, {}, now);
        }
    }
}

template <typename Base>
auto Defined_user_interface_object<Base>::OnMouseDoubleClick(const CRhinoMouseEventArgs& mouse) -> void {
    Base::OnMouseDoubleClick(mouse);
    const Protected_region region;
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    CRhinoDoc* const document = mouse.Document();
    const std::optional<Part> hit = locate(mouse);
    const std::shared_ptr<display::List> list = overlay == nullptr || !hit ? nullptr : overlay->list_of(hit->list);
    if (list != nullptr && document != nullptr && list->rows.parts[hit->part].input.kind == rasm_rhino_input_kind_hold) {
        enter_value(overlay, *document, *hit, display::Clock::now());
    }
}

template <typename Base>
auto Defined_user_interface_object<Base>::step(const CRhinoMouseEventArgs& mouse, double delta, bool precise, display::Clock::time_point now) -> void {
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    const CRhinoDoc* const document = mouse.Document();
    const CRhinoViewport* const viewport = mouse.Viewport();
    NSEvent* const event = NSApp.currentEvent;
    const auto stepped = [&overlay] -> std::shared_ptr<display::List> {
        const std::shared_ptr<display::List> shown = overlay->focus ? overlay->list_of(overlay->focus->part.list) : nullptr;
        return shown != nullptr && shown->rows.parts[overlay->focus->part.part].step.count != 0U ? shown : nullptr;
    };
    if (overlay == nullptr || document == nullptr || viewport == nullptr || event.momentumPhase != NSEventPhaseNone || stepped() == nullptr) {
        return;
    }
    const bool began = (event.phase & (NSEventPhaseBegan | NSEventPhaseMayBegin)) != 0U;
    const bool continued = !began
                           && overlay->gesture.visit(Overloaded{
                               [&overlay](const Stepping& stepping) { return stepping.list == overlay->focus->part.list && stepping.held.part() == overlay->focus->part.part; },
                               [](const auto&) { return false; },
                           });
    const std::shared_ptr<display::List> list = continued || vacate(*overlay, now) ? stepped() : nullptr;
    if (list == nullptr) {
        return;
    }
    const Part target = overlay->focus->part;
    const std::uint32_t component = list->rows.parts[target.part].step.first;
    if (!continued) {
        std::expected<input::Hold, Refusal> held = input::press(list, target.part, *viewport, input::pointer_of(mouse, mouse.MousePosition3d(), now), document->RuntimeSerialNumber());
        if (!held) {
            return;
        }
        overlay->gesture = Stepping{.list = target.list, .held = std::move(*held), .mouse = mouse};
    }
    const CRhinoDisplayPipeline* const pipeline = mouse.Pipeline();
    const double steps = precise ? display::span_of(*list, *viewport, pipeline == nullptr ? std::nullopt : this->port_of(*pipeline), target.part)
                                       .transform([&](double span) { return delta / span * input::increments_across(*list, component); })
                                       .value_or(0.0)
                                 : delta;
    std::optional<Stepping> stepping = extract<Stepping>(overlay->gesture);
    if (!stepping) {
        return;
    }
    if ((event.phase & NSEventPhaseCancelled) != 0U) {
        input::cancel(*list, std::move(stepping->held), now);
        return;
    }
    stepping->steps += steps;
    const double whole = std::trunc(stepping->steps);
    stepping->steps -= whole;
    if (whole != 0.0) {
        input::move(*list, stepping->held, component, input::step_value(*list, component, list->values[component].current, whole), now);
        display::redraw(*list);
    }
    if ((event.phase & NSEventPhaseEnded) != 0U) {
        commit_steps(*overlay, *std::move(stepping), now);
        return;
    }
    if (event.phase == NSEventPhaseNone) {
        stepping->commit.arm(overlay->binding.commit_delay, [weak = overlay->weak_from_this()] { commit_pending(weak, display::Clock::now); });
    }
    overlay->gesture = *std::move(stepping);
}

template <typename Base>
auto Defined_user_interface_object<Base>::OnMouseWheel(const CRhinoMouseEventArgs& mouse, int delta) -> void {
    Base::OnMouseWheel(mouse, delta);
    const Protected_region region;
    step(mouse, std::clamp(delta, -1, 1), false, display::Clock::now());
}

template <typename Base>
auto Defined_user_interface_object<Base>::OnTrackpadScroll(const CRhinoMouseEventArgs& mouse, float horizontal, float vertical) -> void {
    Base::OnTrackpadScroll(mouse, horizontal, vertical);
    const Protected_region region;
    NSEvent* const event = NSApp.currentEvent;
    const bool wheel = event.type == NSEventTypeScrollWheel;
    const bool precise = wheel && event.hasPreciseScrollingDeltas;
    step(mouse, precise ? event.scrollingDeltaY : wheel ? event.deltaY : static_cast<double>(vertical), precise, display::Clock::now());
}

template <typename Base>
auto Defined_user_interface_object<Base>::OnRunCommand(const CRhinoCommandContext& context, const CRhinoMouseEventArgs& mouse) -> CRhinoCommand::result {
    const Protected_region region;
    const display::Clock::time_point now = display::Clock::now();
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    const std::shared_ptr<display::State> state = overlay == nullptr ? nullptr : overlay->display.lock();
    CRhinoDoc* const document = context.Document();
    std::optional<Waiting> waiting = state == nullptr || document == nullptr ? std::nullopt : extract<Waiting>(overlay->gesture);
    if (!waiting) {
        return Base::OnRunCommand(context, mouse);
    }
    const std::shared_ptr<display::List> list = overlay->list_of(waiting->list);
    if (list == nullptr) {
        return CRhinoCommand::nothing;
    }
    overlay->gesture = Running{.list = waiting->list};
    const CRhinoCommand::result result = std::move(waiting->action)
                                             .visit(Overloaded{
                                                 [&](const Dragging& dragging) { return input::drag(*state, list, dragging.part, *document, mouse, display::Clock::now); },
                                                 [&](Committing committing) {
                                                     const std::optional<ON_wString> readout = committing.held.part().transform([&](std::uint32_t part) {
                                                         const display::Reader reader{*list, display::viewless(*list, now), part};
                                                         return readout_text_of(reader, reader.row().readout, *document);
                                                     });
                                                     const CRhinoCommand::result dropped = input::result_of(input::drop(*list, std::move(committing.held), now));
                                                     if (readout && dropped == CRhinoCommand::success) {
                                                         announce(*readout);
                                                     }
                                                     return dropped;
                                                 },
                                                 [&](const Raising& raising) {
                                                     const std::vector<std::uint16_t> text = utf16_of(raising.text);
                                                     return input::result_of(input::raise(*list, {.text = text, .edit = raising.edit, .kind = rasm_rhino_display_event_kind_ran}));
                                                 },
                                             });
    if (stage_of(overlay->gesture) == Stage::commanded) {
        overlay->gesture = std::monostate{};
    }
    return result;
}

template <typename Base>
auto Defined_user_interface_object<Base>::OnKeyDown(unsigned int key, unsigned int flags) -> bool {
    if (Base::OnKeyDown(key, flags)) {
        return true;
    }
    const Protected_region region;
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
    const std::optional<Key> keyed = key_of(NSApp.currentEvent);
    const auto named = std::ranges::find_if(list->rows.keys, [key, held](const rasm_rhino_key_edit& row) { return row.key == key && row.modifiers == held; });
    if (named != list->rows.keys.end()) {
        raise(*overlay, mouse, focus->part.list, named->edit, {}, now);
        return true;
    }
    if (keyed == Key::cancel) {
        const bool escaped = escape(*overlay, *list, mouse, now);
        if (!escaped) {
            this->ReleaseKeyboardFocus(document);
        }
        return escaped;
    }
    if (const bool forward = keyed == Key::forward; forward || keyed == Key::backward) {
        if (const std::optional<Part> next = next_stop(stops_of(*overlay, targets()), focus->part, forward)) {
            take(*document, *next, CRhinoUserInterfaceObject::FocusReason::Navigation, now);
        } else if (!this->MoveKeyboardFocusToSibling(forward, document) && !enter_panels(*overlay, *document, forward, now)) {
            this->ReleaseKeyboardFocus(document);
        }
        return true;
    }
    const auto action_of = [&overlay, &keyed, held] {
        const std::shared_ptr<display::List> shown = overlay->focus ? overlay->list_of(overlay->focus->part.list) : nullptr;
        return shown == nullptr ? std::nullopt : keyed.and_then([&](Key pressed) { return key_action_of(*shown, overlay->focus->part.part, pressed, held); });
    };
    if (!action_of()) {
        return false;
    }
    if (const std::optional<Key_action> action = vacate(*overlay, now) ? action_of() : std::nullopt) {
        const rasm_rhino_handle target = overlay->focus->part.list;
        action->visit(Overloaded{
            [](std::monostate) {},
            [&](const Key_commit& change) {
                if (change.focuses) {
                    take(*document, Part{.list = target, .part = change.part}, CRhinoUserInterfaceObject::FocusReason::Navigation, now);
                }
                commit(*overlay, mouse, target, change.part, change.component, change.value, now);
            },
            [&](const Raising& raising) { raise(*overlay, mouse, target, raising.edit, raising.text, now); },
        });
    }
    return true;
}

template <typename Base>
auto Defined_user_interface_object<Base>::OnKeyboardFocusChanged(bool focused) -> void {
    Base::OnKeyboardFocusChanged(focused);
    const Protected_region region;
    const display::Clock::time_point now = display::Clock::now();
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    CRhinoDoc* const document = CRhinoDoc::FromRuntimeSerialNumber(this->DocumentRuntimeSerialNumber());
    this->SetReceivesTrackpadScrollEvents(focused);
    this->SetReceivesMouseWheelEvents(focused);
    if (overlay == nullptr || document == nullptr) {
        return;
    }
    const std::vector<Target> held = targets();
    const std::optional<Part> inside = overlay->focus.and_then([&](const Focus& focus) {
        const bool owned = std::ranges::any_of(held, [&](const Target& target) {
            const std::shared_ptr<display::List> list = overlay->list_of(target.list);
            return list != nullptr && target.list == focus.part.list && owns(list->rows, target, focus.part.part);
        });
        return owned ? std::optional{focus.part} : std::nullopt;
    });
    const std::optional<Part> entry = focused && !inside ? next_stop(stops_of(*overlay, held), std::nullopt, (input::modifiers() & NSEventModifierFlagShift) == 0U) : std::nullopt;
    if (entry) {
        take(*document, *entry, CRhinoUserInterfaceObject::KeyboardFocusReason(), now);
    } else if (!focused && inside) {
        overlay->focus.reset();
        if (const std::shared_ptr<display::List> list = overlay->list_of(inside->list)) {
            update_interaction(*list, now, [](display::Interaction& next) { next.focused.reset(); });
        }
    }
}

template <typename Base>
auto Defined_user_interface_object<Base>::AcceptsKeyboardFocus() const -> bool {
    const std::shared_ptr<Overlay> overlay = overlay_.lock();
    return Base::AcceptsKeyboardFocus() || (overlay != nullptr && !stops_of(*overlay, targets()).empty());
}

template class Defined_user_interface_object<CRhinoUserInterfaceObject>;

template class Defined_user_interface_object<CRhinoUserInterfaceLabel>;

namespace {

class Canvas final : public Defined_user_interface_object<CRhinoUserInterfaceObject> {
public:
    using Defined_user_interface_object::Defined_user_interface_object;

    auto IsMouseOver(const CRhinoMouseEventArgs& mouse) -> bool override {
        const std::shared_ptr<Overlay> overlay = this->overlay();
        return overlay != nullptr && !claims(*overlay, mouse) && Defined_user_interface_object::IsMouseOver(mouse);
    }

    auto targets() const -> std::vector<Target> override {
        const std::shared_ptr<Overlay> overlay = this->overlay();
        return overlay == nullptr ? std::vector<Target>{}
                                  : overlay->lists | std::views::transform([&overlay](rasm_rhino_handle handle) {
                                        const std::shared_ptr<display::List> list = overlay->list_of(handle);
                                        return Target{.list = handle, .parts = {.first = 0U, .count = list == nullptr ? 0U : static_cast<std::uint32_t>(list->rows.parts.size())}, .cell = false};
                                    }) | std::ranges::to<std::vector>();
    }

    auto port_of(const CRhinoDisplayPipeline&) const -> std::optional<ON_4iRect> override { return std::nullopt; }
};

}

// --- [OVERLAYS]

Overlay::Overlay(std::weak_ptr<display::State> state, const Binding& bound) noexcept
    : display{std::move(state)}, binding{bound} {}

Overlay::~Overlay() {
    for (CRhinoUserInterfaceObject* const object : std::initializer_list<CRhinoUserInterfaceObject*>{canvas.get(), typed.get()}) {
        if (object != nullptr) {
            retire(*object);
        }
    }
}

auto Overlay::attach(rasm_rhino_handle list) -> std::expected<void, Refusal> {
    if (canvas == nullptr) {
        canvas = std::make_shared<Canvas>(weak_from_this());
        if (!adopt(binding, canvas)) {
            canvas.reset();
            return std::unexpected{Refusal::declined};
        }
    }
    lists.push_back(list);
    layout(*this);
    return {};
}

auto Overlay::detach(rasm_rhino_handle list, display::Clock::time_point now) -> void {
    const bool concerned = gesture.visit(Overloaded{
        [list](const auto& held)
            requires requires { held.list; }
        { return held.list == list; },
        [list](const Pressing& pressing) { return pressing.part.list == list; },
        [](std::monostate) { return false; },
    });
    if (concerned && stage_of(gesture) != Stage::commanded) {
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

auto Overlay::list_of(rasm_rhino_handle list) const -> std::shared_ptr<display::List> {
    const std::shared_ptr<display::State> state = display.lock();
    return state == nullptr ? nullptr : state->lists.find(list).transform([](const std::shared_ptr<display::List>& found) { return found; }).value_or(nullptr);
}

// --- [HOSTS]

Attachment::Attachment(rasm_rhino_handle list, std::shared_ptr<Overlay> overlay, input::Now& clock)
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
                    const std::shared_ptr<Overlay> shown = weak.lock();
                    if (const CRhinoView* const view = RhinoApp().ActiveView(); shown != nullptr && view != nullptr) {
                        run(*shown, mouse_at(view->ActiveViewport()), Waiting{.list = list, .action = Committing{.held = std::move(held)}}, clock());
                    } else if (const std::shared_ptr<display::List> found = shown == nullptr ? nullptr : shown->list_of(list)) {
                        input::cancel(*found, std::move(held), clock());
                    }
                },
                clock} {}

Attachment::~Attachment() { overlay_->detach(list(), clock_()); }

auto Attachment::shows(const CRhinoViewport& viewport) const -> bool { return overlay_->shows(viewport); }

auto Attachment::extends(const CRhinoViewport&) const -> bool { return false; }

auto Attachment::redefined() -> void {
    const std::shared_ptr<display::List> shown = overlay_->list_of(list());
    overlay_->focus = overlay_->focus.and_then(
        [&](const Focus& focus) { return focus.part.list != list() || (shown != nullptr && focus.part.part < shown->rows.parts.size()) ? std::optional{focus} : std::nullopt; });
    layout(*overlay_);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OBJECTS]

auto adopt(const Binding& binding, const std::shared_ptr<CRhinoUserInterfaceObject>& object) -> bool {
    object->BindToViewport(binding.viewport);
    CRhinoDoc* const document = CRhinoDoc::FromRuntimeSerialNumber(binding.document);
    return document != nullptr ? document->AddUserInterfaceObject(object, binding.owner) : binding.document == CRhinoDoc::NullRuntimeSerialNumber && object->RegisterForAllDocuments();
}

auto retire(CRhinoUserInterfaceObject& object) -> void {
    if (CRhinoDoc* const document = CRhinoDoc::FromRuntimeSerialNumber(object.DocumentRuntimeSerialNumber()); document != nullptr) {
        document->RemoveUserInterfaceObject(object.RuntimeSerialNumber());
    } else {
        object.UnregisterFromAllDocuments();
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
    overlay.canvas->RunCommand(mouse);
}

auto commit(Overlay& overlay, const CRhinoMouseEventArgs& mouse, rasm_rhino_handle list, std::optional<std::uint32_t> part, std::uint32_t component, double value, display::Clock::time_point now)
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

auto raise(Overlay& overlay, const CRhinoMouseEventArgs& mouse, rasm_rhino_handle list, std::uint32_t edit, ON_wString text, display::Clock::time_point now) -> void {
    run(overlay, mouse, Waiting{.list = list, .action = Raising{.text = std::move(text), .edit = edit}}, now);
}

auto announce(const ON_wString& text) -> void {
    NSWindow* const window = NSApp.mainWindow;
    NSString* const spoken =
        text.IsEmpty() ? nil : [[NSString alloc] initWithBytes:text.Array() length:static_cast<NSUInteger>(text.Length()) * sizeof(wchar_t) encoding:NSUTF32LittleEndianStringEncoding];
    if (window != nil && spoken != nil) {
        NSAccessibilityPostNotificationWithUserInfo(
            window,
            NSAccessibilityAnnouncementRequestedNotification,
            @{NSAccessibilityAnnouncementKey : spoken,
              NSAccessibilityPriorityKey : @(NSAccessibilityPriorityHigh)});
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_ui_object_add(rasm_rhino_session* session, rasm_rhino_handle list, const rasm_rhino_overlay* overlay, rasm_rhino_handle* host) noexcept {
    const display::Clock::time_point now = display::Clock::now();
    const std::shared_ptr<display::State>& state = session->display;
    std::vector<std::weak_ptr<Overlay>>& overlays = session->ui->overlays;
    const auto added = state->lists.find(list).and_then([overlay](const std::shared_ptr<display::List>&) { return binding_of(*overlay); }).and_then([&](const Binding& binding) {
        std::erase_if(overlays, [](const std::weak_ptr<Overlay>& held) { return held.expired(); });
        const auto found = std::ranges::find_if(overlays, [&binding](const std::weak_ptr<Overlay>& held) {
            const std::shared_ptr<Overlay> other = held.lock();
            return !ON_UuidIsNil(other->binding.owner) && ON_UuidCompare(other->binding.owner, binding.owner) == 0 && other->binding.document == binding.document
                   && other->binding.viewport == binding.viewport && other->binding.commit_delay == binding.commit_delay;
        });
        const std::shared_ptr<Overlay> shared = found != overlays.end() ? found->lock() : overlays.emplace_back(std::make_shared<Overlay>(state, binding)).lock();
        return shared->attach(list).and_then([&] {
            return display::add_host(*state, [&](rasm_rhino_handle) { return std::expected<std::unique_ptr<display::Host>, Refusal>{std::make_unique<Attachment>(list, shared, display::Clock::now)}; })
                .or_else([&](Refusal refusal) {
                    shared->detach(list, now);
                    return std::expected<rasm_rhino_handle, Refusal>{std::unexpected{refusal}};
                });
        });
    });
    return status_of(added, *host);
}

extern "C" rasm_rhino_status rasm_rhino_ui_object_focus(rasm_rhino_session* session, uint32_t document) noexcept {
    const Protected_region region;
    const display::Clock::time_point now = display::Clock::now();
    return status_of(document_of(document).and_then([session, now](CRhinoDoc& found) -> std::expected<void, Refusal> {
        const CRhinoView* const view = found.ActiveView();
        if (view == nullptr) {
            return std::unexpected{Refusal::missing};
        }
        const CRhinoViewport& viewport = view->ActiveViewport();
        ON_Xform screen;
        const std::optional<ON_2iPoint> middle = viewport.VP().GetXform(ON::world_cs, ON::screen_cs, screen) ? center_of(viewport) : std::nullopt;
        if (!middle) {
            return std::unexpected{Refusal::missing};
        }
        const ON_2dPoint center{static_cast<double>(middle->x), static_cast<double>(middle->y)};
        const auto distance = [&](const std::shared_ptr<Overlay>& overlay) {
            return std::ranges::fold_left(overlay->lists, ON_UNSET_POSITIVE_VALUE, [&](double nearest, rasm_rhino_handle handle) {
                const auto list = session->display->lists.find(handle);
                ON_BoundingBox box = list ? display::bounds_of(*list->get(), viewport, now) : ON_BoundingBox::EmptyBoundingBox;
                const bool placed = box.IsValid() && box.Transform(screen);
                return placed ? std::min(nearest, ON_2dPoint{box.Center()}.DistanceTo(center)) : nearest;
            });
        };
        auto candidates = session->ui->overlays
                          | std::views::transform([](const std::weak_ptr<Overlay>& held) { return held.lock(); })
                          | std::views::filter([&viewport](const std::shared_ptr<Overlay>& overlay) { return overlay != nullptr && overlay->shows(viewport); });
        const auto nearest = std::ranges::min_element(candidates, std::ranges::less{}, distance);
        return require(nearest != candidates.end(), Refusal::missing).and_then([&] -> std::expected<void, Refusal> {
            return require((*nearest)->canvas->enter(found, true, now) || enter_panels(**nearest, found, true, now), Refusal::declined);
        });
    }));
}

}
