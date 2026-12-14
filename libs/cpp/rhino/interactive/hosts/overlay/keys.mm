#import <AppKit/NSAccessibility.h>
#import <AppKit/NSApplication.h>
#import <AppKit/NSEvent.h>
#import <AppKit/NSText.h>
#import <AppKit/NSTextView.h>
#import <AppKit/NSView.h>
#import <AppKit/NSWindow.h>
#import <Foundation/NSString.h>

#include <algorithm>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <utility>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/main_thread.hpp"
#include "rhino/core/status.hpp"
#include "rhino/interactive/gestures/drags.hpp"
#include "rhino/interactive/hosts/overlay/interactions.hpp"
#include "rhino/interactive/hosts/overlay/overlay.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/model.hpp"

namespace rasm::rhino::ui {

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

constexpr unsigned int escape = 0x1BU;

constexpr auto chord_modifiers = NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagCommand;

auto binding_key(unsigned int key) -> unsigned int {
    return key >= 'A' && key <= 'Z'                               ? key + ('a' - 'A')
           : key == NSEnterCharacter || key == NSNewlineCharacter ? NSCarriageReturnCharacter
           : key == NSBackspaceCharacter                          ? NSDeleteCharacter
           : key == NSBackTabCharacter                            ? NSTabCharacter
                                                                  : key;
}

auto single_character(NSString* _Nullable text) -> std::optional<unsigned int> { return text.length == 1U ? std::optional<unsigned int>{[text characterAtIndex:0]} : std::nullopt; }

auto is_named_key(unsigned int key) -> bool {
    return key == escape || key == NSTabCharacter || key == NSCarriageReturnCharacter || key == NSDeleteCharacter || (key >= NSUpArrowFunctionKey && key <= NSModeSwitchFunctionKey);
}

auto key_of(unsigned int key, unsigned int flags) -> std::expected<Key, Refusal> {
    constexpr auto adjustments = Correspondence{
        Row{.encoded = static_cast<unsigned int>(NSUpArrowFunctionKey), .decoded = 1.0},
        Row{.encoded = static_cast<unsigned int>(NSRightArrowFunctionKey), .decoded = 1.0},
        Row{.encoded = static_cast<unsigned int>(NSDownArrowFunctionKey), .decoded = -1.0},
        Row{.encoded = static_cast<unsigned int>(NSLeftArrowFunctionKey), .decoded = -1.0},
    };
    const auto adjust = [&] { return adjustments.decode(key).transform([flags](double steps) { return Key{Adjust{.steps = steps * input::gear_of(flags)}}; }); };
    return (flags & NSEventModifierFlagCommand) != 0U       ? std::unexpected{Refusal::declined}
           : key == NSTabCharacter                          ? std::expected<Key, Refusal>{Traverse{(flags & NSEventModifierFlagShift) != 0U ? Direction::backward : Direction::forward}}
           : key == escape                                  ? std::expected<Key, Refusal>{Cancel{}}
           : key == NSCarriageReturnCharacter || key == ' ' ? std::expected<Key, Refusal>{Activate{}}
                                                            : adjust();
}

}

auto key_stroke_of(Key_delivery delivery, unsigned int received, unsigned int flags, NSEvent* _Nullable event) -> std::optional<Key_stroke> {
    constexpr auto modifiers_mask = chord_modifiers | NSEventModifierFlagShift;
    const bool native = event.type == NSEventTypeKeyDown;
    const auto native_character = native ? single_character(event.characters) : std::nullopt;
    const bool key_down = delivery == Key_delivery::key_down;
    const bool from_event = native && (key_down || native_character.transform(binding_key) == binding_key(received));
    const unsigned int character = key_down ? native_character.value_or(received) : received;
    const bool backtab = character == NSBackTabCharacter || (from_event && native_character == NSBackTabCharacter);
    const auto modifiers = static_cast<std::uint32_t>((from_event ? event.modifierFlags : flags) & modifiers_mask) | (backtab ? static_cast<std::uint32_t>(NSEventModifierFlagShift) : 0U);
    const auto unmodified = from_event && modifiers != 0U ? single_character([event charactersByApplyingModifiers:0]).transform(binding_key) : std::nullopt;
    const bool control_alias = (modifiers & NSEventModifierFlagControl) != 0U && (character < ' ' || character == NSDeleteCharacter) && unmodified && !is_named_key(*unmodified);
    const bool translated_chord = key_down && !native_character && unmodified && (modifiers & chord_modifiers) != 0U;
    const unsigned int key = control_alias || translated_chord ? *unmodified : binding_key(character);
    const bool navigation = is_named_key(unmodified.value_or(key)) || key == ' ';
    const bool delivered = !key_down || navigation || native_character || translated_chord;
    return delivered ? std::optional{Key_stroke{
                           .event = from_event ? event : nil,
                           .key = key,
                           .unmodified = unmodified != key ? unmodified : std::nullopt,
                           .modifiers = modifiers,
                           .navigation = navigation ? key_of(key, modifiers) : std::unexpected{Refusal::declined},
                       }}
                     : std::nullopt;
}

auto Key_stroke::edit_in(const scene::Rows& rows) const -> std::optional<std::uint32_t> {
    const auto binding = [&](unsigned int character) {
        const auto found = std::ranges::find_if(rows.keys, [&](const rasm_rhino_key_edit& row) { return row.key == character && row.modifiers == modifiers; });
        return found == rows.keys.end() ? std::nullopt : std::optional{found->edit};
    };
    return binding(key).or_else([&] { return unmodified.and_then(binding); });
}

namespace {

// Rhino handles bare keys and Shift, so shortcuts consume bound chords in the focused viewport alone
auto shortcut(Overlay& overlay, NSEvent* event) -> bool {
    const Protected_region region;
    const auto list = overlay.focus ? overlay.list_of(overlay.focus->part.list) : nullptr;
    const auto mouse = list && !list->rows->keys.empty() ? mouse_at(overlay, overlay.focus_document) : std::nullopt;
    const auto* const port = mouse ? mouse->Viewport() : nullptr;
    const auto* const view = port == nullptr ? nullptr : port->ParentView();
    NSView* const viewport = view == nullptr ? nil : view->OSXView();
    NSWindow* const window = event.window;
    NSResponder* const responder = window.firstResponder;
    NSView* const focused = [responder isKindOfClass:NSView.class] ? static_cast<NSView*>(responder) : nil;
    const bool editing_text = [focused isKindOfClass:NSTextView.class] && static_cast<NSTextView*>(focused).isEditable;
    const bool routed = viewport != nil && viewport.window == window && window.isKeyWindow && !editing_text && (focused == viewport || [focused isDescendantOf:viewport]);
    const auto edit = routed ? key_stroke_of(Key_delivery::key_down, 0U, 0U, event).and_then([&](const Key_stroke& stroke) { return stroke.edit_in(*list->rows); }) : std::nullopt;
    std::ranges::for_each(edit, [&](std::uint32_t bound) {
        overlay.consumed_key = event;
        overlay.last_at = std::max(overlay.last_at, scene::Clock::after(overlay.boot_epoch, event.timestamp));
        raise(overlay, *mouse, overlay.focus->part.list, bound, {}, overlay.last_at);
    });
    return edit.has_value();
}

}

Shortcuts::Shortcuts(std::weak_ptr<Overlay> overlay)
    : monitor_{[NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown
                                                     handler:^NSEvent* _Nullable(NSEvent* event) {
                                                         const auto shown = (event.modifierFlags & chord_modifiers) == 0U ? nullptr : overlay.lock();
                                                         return shown && contain(false, [&] { return shortcut(*shown, event); }) ? nil : event;
                                                     }]} {}

Shortcuts::~Shortcuts() {
    std::ranges::for_each(monitor_ == nil ? std::nullopt : std::optional{monitor_}, [](id opened) { [NSEvent removeMonitor:opened]; });
}

// Momentum events coast after the gesture and move nothing
auto scroll_phase_of(NSEvent* _Nullable event) -> std::optional<Scroll_phase> {
    const bool wheel = event != nil && event.type == NSEventTypeScrollWheel;
    const NSEventPhase phase = wheel ? event.phase : NSEventPhaseNone;
    const bool coasting = wheel && event.momentumPhase != NSEventPhaseNone;
    return coasting                                                     ? std::nullopt
           : phase == NSEventPhaseNone                                  ? std::optional{Scroll_phase::unphased}
           : (phase & NSEventPhaseCancelled) != 0U                      ? std::optional{Scroll_phase::cancelled}
           : (phase & NSEventPhaseEnded) != 0U                          ? std::optional{Scroll_phase::ended}
           : (phase & (NSEventPhaseBegan | NSEventPhaseMayBegin)) != 0U ? std::optional{Scroll_phase::began}
                                                                        : std::optional{Scroll_phase::changed};
}

auto key_action_of(const scene::List& list, const Target&, std::uint32_t part, Activate) -> std::optional<Key_action> {
    const rasm_rhino_input& input = list.rows->parts[part].input;
    return input.kind == rasm_rhino_input_kind_press    ? std::optional<Key_action>{Key_raise{input.edit}}
           : input.kind == rasm_rhino_input_kind_choose ? std::optional<Key_action>{Key_commit{.part = part, .component = input.component, .value = input.choice}}
                                                        : std::nullopt;
}

auto key_action_of(const scene::List& list, const Target& target, std::uint32_t part, Adjust keyed) -> std::optional<Key_action> {
    const rasm_rhino_part& row = list.rows->parts[part];
    const auto cycle = [&] {
        return next_of(choices_of(list, target, row.input.component), part, keyed.steps > 0.0 ? Direction::forward : Direction::backward)
            .transform([&list](std::uint32_t chosen) -> Key_action {
                const rasm_rhino_input& input = list.rows->parts[chosen].input;
                return Key_commit{.part = chosen, .component = input.component, .value = input.choice};
            })
            .value_or(std::monostate{});
    };
    const auto step = [&] -> Key_action {
        const std::uint32_t component = row.step.first;
        return Key_commit{.part = part, .component = component, .value = input::step_value(list, component, list.values[component].current, keyed.steps)};
    };
    return row.input.kind == rasm_rhino_input_kind_choose ? std::optional{cycle()} : row.step.count != 0U ? std::optional{step()} : std::nullopt;
}

auto announce(const ON_wString& text) -> void {
    NSWindow* const window = NSApp.mainWindow;
    NSString* const spoken = window == nil ? nil : (__bridge_transfer NSString*)text.ToAppleCFString();
    std::ranges::for_each(spoken == nil ? std::nullopt : std::optional{spoken}, [window](NSString* announced) {
        NSAccessibilityPostNotificationWithUserInfo(
            window,
            NSAccessibilityAnnouncementRequestedNotification,
            @{NSAccessibilityAnnouncementKey : announced,
                NSAccessibilityPriorityKey : @(NSAccessibilityPriorityHigh)});
    });
}

}
