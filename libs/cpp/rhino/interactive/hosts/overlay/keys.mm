#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#import <AppKit/NSAccessibility.h>
#import <AppKit/NSApplication.h>
#import <AppKit/NSEvent.h>
#import <AppKit/NSResponder.h>
#import <AppKit/NSWindow.h>
#import <Foundation/NSAttributedString.h>
#import <Foundation/NSCharacterSet.h>
#import <Foundation/NSString.h>
#import <Foundation/NSUUID.h>
#include <boost/scope/scope_exit.hpp>
#import <objc/runtime.h>

#include <atomic>
#include <cstdint>
#include <expected>
#include <memory>
#include <mutex>
#include <optional>
#include <utility>

#include "rhino/core/decoding.hpp"
#include "rhino/core/status.hpp"
#include "rhino/interactive/gestures/drags.hpp"
#include "rhino/interactive/hosts/overlay/interactions.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/model.hpp"

namespace rasm::rhino::ui {

namespace {

// --- [SERVICES] ------------------------------------------------------------------------

class Command_capture {
public:
    static auto read(NSEvent* _Nonnull event) -> std::optional<SEL> {
        NSResponder* const commands = event.type == NSEventTypeKeyDown ? responder() : nil;
        if (commands == nil) {
            return std::nullopt;
        }
        SEL _Nullable command = nullptr;
        SEL _Nullable* const previous = std::exchange(captured_command, &command);
        const boost::scope::scope_exit restored{[previous] noexcept { captured_command = previous; }};
        [commands interpretKeyEvents:@[ event ]];
        return command == nullptr ? std::nullopt : std::optional{command};
    }

private:
    static auto register_command_class() -> Class {
        const Class base = NSResponder.class;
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
        const IMP capture = imp_implementationWithBlock(^(NSResponder*, SEL command) {
            if (captured_command != nullptr) {
                *captured_command = command;
            }
        });
        auto remove_capture = boost::scope::make_scope_exit([capture] noexcept { return imp_removeBlock(capture); });
        const IMP capture_text = imp_implementationWithBlock(^(NSResponder*, id text) {
            NSString* const string = [static_cast<NSObject*>(text) isKindOfClass:NSAttributedString.class] ? static_cast<NSAttributedString*>(text).string : static_cast<NSString*>(text);
            if (captured_command != nullptr && string.length == 1U && [NSCharacterSet.whitespaceCharacterSet characterIsMember:[string characterAtIndex:0]]) {
                *captured_command = @selector(performClick:);
            }
        });
        auto remove_text = boost::scope::make_scope_exit([capture_text] noexcept { return imp_removeBlock(capture_text); });
        const bool installed = class_addMethod(subclass, interpret, capture, command_types) && class_addMethod(subclass, insert, capture_text, text_types);
        if (!installed) {
            objc_disposeClassPair(subclass);
            return Nil;
        }
        objc_registerClassPair(subclass);
        remove_capture.set_active(false);
        remove_text.set_active(false);
        return subclass;
    }

    struct Responder {
        NSResponder* instance;
    };

    static auto responder() -> NSResponder* _Nullable {
        std::call_once(responder_ready, [] {
            if (const Class cls = register_command_class(); cls != Nil) {
                if (NSResponder* const created = [cls new]; created != nil) {
                    responder_instance.store(std::make_unique<Responder>(created).release(), std::memory_order_release);
                }
            }
        });
        const Responder* const held = responder_instance.load(std::memory_order_acquire);
        return held == nullptr ? nil : held->instance;
    }

    static inline constinit thread_local SEL _Nullable* _Nullable captured_command{nullptr};
    static inline constinit std::once_flag responder_ready{};
    static inline constinit std::atomic<const Responder* _Nullable> responder_instance{nullptr};
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto key_of(NSEvent* _Nonnull event) -> std::expected<Key, Refusal> {
    const auto command = Command_capture::read(event);
    return command ? Correspondence{
        Row{.encoded = @selector(cancelOperation:), .decoded = Key::cancel},
        Row{.encoded = @selector(performClick:), .decoded = Key::press},
        Row{.encoded = @selector(insertNewline:), .decoded = Key::press},
        Row{.encoded = @selector(insertLineBreak:), .decoded = Key::press},
        Row{.encoded = @selector(insertTab:), .decoded = Key::forward},
        Row{.encoded = @selector(insertBacktab:), .decoded = Key::backward},
        Row{.encoded = @selector(moveRight:), .decoded = Key::increase},
        Row{.encoded = @selector(moveUp:), .decoded = Key::increase},
        Row{.encoded = @selector(moveRightAndModifySelection:), .decoded = Key::increase},
        Row{.encoded = @selector(moveUpAndModifySelection:), .decoded = Key::increase},
        Row{.encoded = @selector(moveLeft:), .decoded = Key::decrease},
        Row{.encoded = @selector(moveDown:), .decoded = Key::decrease},
        Row{.encoded = @selector(moveLeftAndModifySelection:), .decoded = Key::decrease},
        Row{.encoded = @selector(moveDownAndModifySelection:), .decoded = Key::decrease},
    }
        .decode(*command) : std::unexpected{Refusal::invalid};
}

auto scroll_phase_of(NSEvent* _Nullable event) -> Scroll_phase {
    const NSEventPhase phase = event == nil ? NSEventPhaseNone : event.phase;
    return phase == NSEventPhaseNone                                     ? Scroll_phase::unphased
           : (phase & NSEventPhaseCancelled) != 0U                       ? Scroll_phase::cancelled
           : (phase & NSEventPhaseEnded) != 0U                           ? Scroll_phase::ended
           : (phase & (NSEventPhaseBegan | NSEventPhaseMayBegin)) != 0U  ? Scroll_phase::began
                                                                         : Scroll_phase::changed;
}

auto key_action_of(const scene::List& list, std::uint32_t part, Key keyed, std::uint32_t modifiers) -> std::optional<Key_action> {
    if (part >= list.rows->parts.size()) {
        return std::nullopt;
    }
    const rasm_rhino_part& row = list.rows->parts[part];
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
            return next_of(choices_of(list, row.input.component), part, keyed == Key::increase)
                .transform([&list](std::uint32_t chosen) -> Key_action {
                    const rasm_rhino_input& input = list.rows->parts[chosen].input;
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

auto announce(const ON_wString& text) -> void {
    NSWindow* const window = NSApp.mainWindow;
    NSString* const spoken = (__bridge_transfer NSString*)text.ToAppleCFString();
    if (window != nil && spoken != nil) {
        NSAccessibilityPostNotificationWithUserInfo(
            window,
            NSAccessibilityAnnouncementRequestedNotification,
            @{NSAccessibilityAnnouncementKey : spoken,
              NSAccessibilityPriorityKey : @(NSAccessibilityPriorityHigh)});
    }
}

}
