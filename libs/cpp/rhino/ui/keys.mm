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
#import <Foundation/NSValue.h>
#import <objc/runtime.h>

#include <cstdint>
#include <expected>
#include <optional>
#include <ranges>
#include <vector>

#include "rhino/display/lists.h"
#include "rhino/display/lists.hpp"
#include "rhino/display/state.hpp"
#include "rhino/input/drags.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/status.hpp"
#include "rhino/ui/interactions.hpp"

namespace rasm::rhino::ui {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr char command_key{};
constexpr char command_class_key{};

// --- [OPERATIONS] ----------------------------------------------------------------------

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

auto choices_of(const display::List& list [[clang::lifetimebound]], std::uint32_t component) {
    return display::indices_of(list.rows.parts) | std::views::filter([&list, component](std::uint32_t part) {
               const rasm_rhino_input& input = list.rows.parts[part].input;
               return input.kind == rasm_rhino_input_kind_choose && input.component == component;
           });
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto key_of(NSEvent* _Nonnull event) -> std::expected<Key, Refusal> {
    NSResponder* const commands = event.type == NSEventTypeKeyDown ? [command_class() new] : nil;
    if (commands == nil) {
        return std::unexpected{Refusal::invalid};
    }
    [commands interpretKeyEvents:@[ event ]];
    SEL command = nullptr;
    [static_cast<NSValue*>(objc_getAssociatedObject(commands, &command_key)) getValue:static_cast<void*>(&command) size:sizeof(SEL)];
    return Correspondence{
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
        .decode(command);
}

auto scroll_phase_of(NSEvent* _Nullable event) -> Scroll_phase {
    if (event == nil || event.phase == NSEventPhaseNone) {
        return Scroll_phase::unphased;
    }
    if ((event.phase & NSEventPhaseCancelled) != 0U) {
        return Scroll_phase::cancelled;
    }
    if ((event.phase & NSEventPhaseEnded) != 0U) {
        return Scroll_phase::ended;
    }
    if ((event.phase & (NSEventPhaseBegan | NSEventPhaseMayBegin)) != 0U) {
        return Scroll_phase::began;
    }
    return Scroll_phase::changed;
}

auto key_action_of(const display::List& list, std::uint32_t part, Key keyed, std::uint32_t modifiers) -> std::optional<Key_action> {
    if (part >= list.rows.parts.size()) {
        return std::nullopt;
    }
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
            return next_of(choices_of(list, row.input.component) | std::ranges::to<std::vector>(), part, keyed == Key::increase)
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
