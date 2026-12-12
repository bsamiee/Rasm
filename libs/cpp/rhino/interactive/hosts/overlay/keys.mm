#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#import <AppKit/NSAccessibility.h>
#import <AppKit/NSApplication.h>
#import <AppKit/NSEvent.h>
#import <AppKit/NSText.h>
#import <AppKit/NSWindow.h>
#import <Foundation/NSString.h>

#include <cstdint>
#include <expected>
#include <optional>

#include "rhino/core/decoding.hpp"
#include "rhino/core/status.hpp"
#include "rhino/interactive/gestures/drags.hpp"
#include "rhino/interactive/hosts/overlay/interactions.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/model.hpp"

namespace rasm::rhino::ui {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto key_of(unsigned int key, unsigned int flags) -> std::expected<Key, Refusal> {
    constexpr auto commands = Correspondence{
        Row{.encoded = 0x1BU, .decoded = Key::cancel},
        Row{.encoded = static_cast<unsigned int>(NSCarriageReturnCharacter), .decoded = Key::press},
        Row{.encoded = static_cast<unsigned int>(' '), .decoded = Key::press},
        Row{.encoded = static_cast<unsigned int>(NSUpArrowFunctionKey), .decoded = Key::increase},
        Row{.encoded = static_cast<unsigned int>(NSRightArrowFunctionKey), .decoded = Key::increase},
        Row{.encoded = static_cast<unsigned int>(NSDownArrowFunctionKey), .decoded = Key::decrease},
        Row{.encoded = static_cast<unsigned int>(NSLeftArrowFunctionKey), .decoded = Key::decrease},
    };
    const unsigned int normalized = binding_key(key);
    return (flags & NSEventModifierFlagCommand) != 0U ? std::unexpected{Refusal::declined}
           : normalized == NSTabCharacter             ? std::expected<Key, Refusal>{key == NSBackTabCharacter || (flags & NSEventModifierFlagShift) != 0U ? Key::backward : Key::forward}
                                                      : commands.decode(normalized);
}

auto binding_key(unsigned int key) -> unsigned int {
    return key >= 'A' && key <= 'Z'                               ? key + ('a' - 'A')
           : key == NSEnterCharacter || key == NSNewlineCharacter ? NSCarriageReturnCharacter
           : key == NSBackspaceCharacter                          ? NSDeleteCharacter
           : key == NSBackTabCharacter                            ? NSTabCharacter
                                                                  : key;
}

auto binding_flags(unsigned int flags) -> unsigned int { return flags & (NSEventModifierFlagShift | NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagCommand); }

auto scroll_phase_of(NSEvent* _Nullable event) -> Scroll_phase {
    const NSEventPhase phase = event == nil || event.type != NSEventTypeScrollWheel ? NSEventPhaseNone : event.phase;
    return phase == NSEventPhaseNone                                    ? Scroll_phase::unphased
           : (phase & NSEventPhaseCancelled) != 0U                      ? Scroll_phase::cancelled
           : (phase & NSEventPhaseEnded) != 0U                          ? Scroll_phase::ended
           : (phase & (NSEventPhaseBegan | NSEventPhaseMayBegin)) != 0U ? Scroll_phase::began
                                                                        : Scroll_phase::changed;
}

auto key_action_of(const scene::List& list, std::uint32_t part, Key keyed, std::uint32_t modifiers) -> std::optional<Key_action> {
    const auto& rows = list.rows->parts;
    return borrowed(part < rows.size() ? &rows[part] : nullptr).and_then([&](const rasm_rhino_part& row) -> std::optional<Key_action> {
        const bool choosing = row.input.kind == rasm_rhino_input_kind_choose;
        const bool increases = keyed == Key::increase;
        const auto cycle = [&] {
            return next_of(choices_of(list, row.input.component), part, increases).transform([&list](std::uint32_t chosen) -> Key_action {
                const rasm_rhino_input& input = list.rows->parts[chosen].input;
                return Key_commit{.part = chosen, .component = input.component, .value = input.choice, .focuses = true};
            });
        };
        const auto step = [&] {
            return row.step.count == 0U ? std::nullopt
                                        : std::optional<Key_action>{Key_commit{
                                              .part = part,
                                              .component = row.step.first,
                                              .value = input::step_value(list, row.step.first, list.values[row.step.first].current, (increases ? 1.0 : -1.0) * input::gear_of(modifiers)),
                                              .focuses = false,
                                          }};
        };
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
            return choosing ? cycle().or_else([] { return std::optional<Key_action>{std::monostate{}}; }) : step();
        }
        unreachable_enumerator();
    });
}

auto announce(const ON_wString& text) -> void {
    NSWindow* const window = NSApp.mainWindow;
    NSString* const spoken = window == nil ? nil : (__bridge_transfer NSString*)text.ToAppleCFString();
    if (spoken != nil) {
        NSAccessibilityPostNotificationWithUserInfo(
            window,
            NSAccessibilityAnnouncementRequestedNotification,
            @{NSAccessibilityAnnouncementKey : spoken,
                NSAccessibilityPriorityKey : @(NSAccessibilityPriorityHigh)});
    }
}

}
