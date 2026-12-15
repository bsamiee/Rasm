#include "rhino/interactive/hosts/interactions.hpp"

#import <AppKit/NSAccessibility.h>
#import <AppKit/NSApplication.h>
#import <AppKit/NSCursor.h>
#import <AppKit/NSEvent.h>
#import <AppKit/NSWindow.h>
#import <Foundation/NSString.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/interactive/gestures/pointers.hpp"
#include "rhino/interactive/gestures/solvers.hpp"
#include "rhino/interactive/gestures/transforms.hpp"
#include "rhino/interactive/hosts/dispatch.hpp"
#include "rhino/interactive/hosts/overlay.hpp"
#include "rhino/interactive/lists/motions.h"
#include "rhino/interactive/lists/parts.h"
#include "rhino/interactive/lists/pools.h"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/formats.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/records.h"
#include "rhino/values/retirement.hpp"

namespace rhino::interactive::hosts {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

struct Cursor {
    rasm_rhino_input_kind kind;
    NSCursor* (*shape)();
};

constexpr std::array cursors{
    Cursor{.kind = rasm_rhino_input_kind_passive, .shape = [] -> NSCursor* { return nil; }},
    Cursor{.kind = rasm_rhino_input_kind_press, .shape = [] { return NSCursor.pointingHandCursor; }},
    Cursor{.kind = rasm_rhino_input_kind_choose, .shape = [] { return NSCursor.pointingHandCursor; }},
    Cursor{.kind = rasm_rhino_input_kind_hold, .shape = [] { return NSCursor.openHandCursor; }},
    Cursor{.kind = rasm_rhino_input_kind_enclose, .shape = [] { return NSCursor.crosshairCursor; }},
    Cursor{.kind = rasm_rhino_input_kind_carry, .shape = [] { return NSCursor.dragCopyCursor; }}
};

static_assert(scene::indexed(cursors, &Cursor::kind));

auto readout_of(const std::shared_ptr<scene::List>& list, std::uint32_t part, const CRhinoDoc& document, scene::Clock::time_point now) -> std::optional<ON_wString> {
    return row_of(list, &scene::Rows::parts, part).transform([&](const Held_row<rasm_rhino_part>& held) {
        const scene::Reader reader{*held.list, scene::viewless(*held.list, now), part};
        return scene::readout_text_of(reader, held.row.get().readout, document);
    });
}

// --- [GESTURES]

template <typename Case>
auto held_as(Gesture& gesture [[clang::lifetimebound]]) -> std::optional<Case&> {
    return gesture.visit<std::optional<Case&>>(values::Overloaded{[](Case& held) { return std::optional<Case&>{held}; }, [](auto&) { return std::nullopt; }});
}

template <typename Case>
auto extract(Gesture& gesture, Gesture next = {}) -> std::optional<Case> {
    return held_as<Case>(gesture).transform([&](Case& held) {
        const boost::scope::scope_exit replaced{[&] noexcept { gesture = std::move(next); }};
        return std::move(held);
    });
}

auto release(const Overlay& overlay, const Pressing& pressing, scene::Clock::time_point now) -> void {
    overlay.with_list(pressing.part.list, [now](scene::List& shown) { gestures::interact(shown, now, [](scene::Interaction& next) { next.pressed.reset(); }); });
}

auto commit_steps(Overlay& overlay, Stepping stepping, scene::Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    return run(overlay, stepping.mouse, Committing{.held = std::move(stepping.held)}, now);
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LISTS]

auto owns(const scene::Rows& rows, const Target& target, std::uint32_t part) -> bool { return part < rows.parts.size() && scene::contains(target.parts, part); }

auto selection_of(const Target& target) -> scene::Selection { return {.parts = target.parts}; }

auto stops_of(const Overlay& overlay, std::span<const Target> targets) -> std::vector<Part> {
    return targets
           | std::views::transform([&overlay](const Target& target) {
                 const std::shared_ptr<scene::List> list = overlay.list_of(target.list);
                 return scene::indices_of(list == nullptr ? rasm_rhino_range{} : target.parts) | std::views::filter([list, &target](std::uint32_t part) {
                     const auto stops = [&] {
                         const auto& parts = list->rows->parts;
                         const rasm_rhino_input& input = parts[part].input;
                         const auto shown_choice = [&] {
                             auto choices = choices_of(*list, target, input.component);
                             const auto chosen = std::ranges::find_if(choices, [&](std::uint32_t choice) { return scene::equal(list->values[input.component].current, parts[choice].input.choice); });
                             return part == *(chosen == choices.end() ? choices.begin() : chosen);
                         };
                         return input.kind != rasm_rhino_input_kind_choose || shown_choice();
                     };
                     return eligible(*list, target, part) && stops();
                 }) | std::views::transform([&target](std::uint32_t part) { return Part{.list = target.list, .part = part}; });
             })
           | std::views::join
           | std::ranges::to<std::vector>();
}

// --- [KEYS]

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

auto key_of(unsigned int key, unsigned int flags) -> std::expected<Key, values::Rhino_error> {
    constexpr auto adjustments = values::Correspondence{
        values::Row{.encoded = static_cast<unsigned int>(NSUpArrowFunctionKey), .decoded = 1.0},
        values::Row{.encoded = static_cast<unsigned int>(NSRightArrowFunctionKey), .decoded = 1.0},
        values::Row{.encoded = static_cast<unsigned int>(NSDownArrowFunctionKey), .decoded = -1.0},
        values::Row{.encoded = static_cast<unsigned int>(NSLeftArrowFunctionKey), .decoded = -1.0}
    };
    const auto adjust = [&] { return adjustments.decode(key).transform([flags](double steps) { return Key{Adjust{.steps = steps * gestures::gear_of(flags)}}; }); };
    return (flags & NSEventModifierFlagCommand) != 0U       ? std::unexpected{values::Rhino_error::declined}
           : key == NSTabCharacter                          ? std::expected<Key, values::Rhino_error>{Traverse{(flags & NSEventModifierFlagShift) != 0U ? Direction::backward : Direction::forward}}
           : key == escape                                  ? std::expected<Key, values::Rhino_error>{Cancel{}}
           : key == NSCarriageReturnCharacter || key == ' ' ? std::expected<Key, values::Rhino_error>{Activate{}}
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
                           .navigation = navigation ? key_of(key, modifiers) : std::unexpected{values::Rhino_error::declined}
                       }}
                     : std::nullopt;
}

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
    return values::visit_enumerator(input.kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rasm_rhino_input_kind_press>) { return std::expected<std::optional<Key_action>, values::Rhino_error>{Key_raise{input.edit}}; },
            [&](magic_enum::enum_constant<rasm_rhino_input_kind_choose>) {
                return std::expected<std::optional<Key_action>, values::Rhino_error>{Key_commit{.part = part, .component = input.component, .value = input.choice}};
            },
            [](values::One_of<magic_enum::enum_constant<rasm_rhino_input_kind_passive>,
                magic_enum::enum_constant<rasm_rhino_input_kind_hold>,
                magic_enum::enum_constant<rasm_rhino_input_kind_enclose>,
                magic_enum::enum_constant<rasm_rhino_input_kind_carry>> auto) { return std::expected<std::optional<Key_action>, values::Rhino_error>{}; }
        })
        .value_or(std::nullopt);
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
        return Key_commit{.part = part, .component = component, .value = gestures::step_value(list, component, list.values[component].current, keyed.steps)};
    };
    return row.input.kind == rasm_rhino_input_kind_choose ? std::optional{cycle()} : row.step.count != 0U ? std::optional{step()} : std::nullopt;
}

auto announce(const ON_wString& text) -> void {
    const auto announced_in = [] -> std::optional<NSWindow*> {
        NSWindow* const window = NSApp.mainWindow;
        return window == nil ? std::nullopt : std::optional{window};
    };
    std::ranges::for_each(announced_in(), [&text](NSWindow* window) {
        NSString* const spoken = (__bridge_transfer NSString*)text.ToAppleCFString();
        NSAccessibilityPostNotificationWithUserInfo(
            window,
            NSAccessibilityAnnouncementRequestedNotification,
            @{NSAccessibilityAnnouncementKey : spoken == nil ? @"" : spoken,
                NSAccessibilityPriorityKey : @(NSAccessibilityPriorityHigh)});
    });
}

// --- [GESTURES]

auto stage_of(const Gesture& gesture) -> Stage {
    return gesture.visit(values::Overloaded{
        [](std::monostate) { return Stage::idle; },
        [](const values::One_of<Waiting, Running> auto&) { return Stage::commanded; },
        [](const values::One_of<Pressing, Solving, Stepping> auto&) { return Stage::held; }
    });
}

auto abandon(const Overlay& overlay, Gesture& gesture, scene::Clock::time_point now) -> void {
    std::exchange(gesture, Gesture{})
        .visit(values::Overloaded{[&](const Pressing& pressing) { release(overlay, pressing, now); }, [](const values::One_of<std::monostate, Waiting, Running, Solving, Stepping> auto&) {}});
}

auto vacate(Overlay& overlay, scene::Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    return (stage_of(overlay.gesture) == Stage::commanded ? Gesture{} : std::exchange(overlay.gesture, Gesture{}))
        .visit<std::expected<void, values::Rhino_error>>(values::Overloaded{
            [&](Stepping stepping) { return commit_steps(overlay, std::move(stepping), now); },
            [&](const Pressing& pressing) {
                release(overlay, pressing, now);
                return std::expected<void, values::Rhino_error>{};
            },
            [](const values::One_of<std::monostate, Waiting, Running, Solving> auto&) { return std::expected<void, values::Rhino_error>{}; }
        })
        .and_then([&overlay] { return values::require(stage_of(overlay.gesture) != Stage::commanded, values::Rhino_error::declined); });
}

auto center_of(const CRhinoViewport& viewport) -> std::optional<ON_2iPoint> {
    ON_4iRect port{};
    return viewport.VP().GetScreenPort(&port.left, &port.right, &port.bottom, &port.top) ? std::optional{port.CenterPoint()} : std::nullopt;
}

auto viewport_for(const Overlay& overlay, unsigned int document) -> std::optional<CRhinoViewport&> {
    const auto shown = [&](CRhinoViewport& viewport) {
        return values::borrowed((document == 0U || viewport.DocumentRuntimeSerialNumber() == document) && overlay.shows(viewport) ? &viewport : nullptr);
    };
    return overlay.pointer.and_then([](const Pointer_position& last) { return values::borrowed(CRhinoViewport::FromRuntimeSerialNumber(last.viewport)); }).and_then(shown).or_else([&] {
        return values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(document == 0U ? overlay.binding.document : document))
            .and_then([](const CRhinoDoc& doc) { return values::borrowed(doc.ActiveView()); })
            .and_then([&shown](CRhinoView& view) { return shown(view.ActiveViewport()); });
    });
}

auto mouse_at(const Overlay& overlay, unsigned int document) -> std::optional<CRhinoMouseEventArgs> {
    return viewport_for(overlay, document).transform([&](CRhinoViewport& viewport) {
        const bool same_viewport = overlay.pointer && overlay.pointer->viewport == viewport.RuntimeSerialNumber();
        const ON_2iPoint at = same_viewport ? ON_2iPoint{ON_Round(static_cast<double>(overlay.pointer->device.x)), ON_Round(static_cast<double>(overlay.pointer->device.y))}
                                            : center_of(viewport).value_or(ON_2iPoint::Origin);
        return CRhinoMouseEventArgs{at.x, at.y, CRhinoMouseCallback::no_mouse_button, &viewport};
    });
}

auto run(Overlay& overlay, const CRhinoMouseEventArgs& mouse, Waiting waiting, scene::Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    return vacate(overlay, now).transform([&] {
        overlay.gesture = std::move(waiting);
        overlay.canvas->RunCommand(mouse);
    });
}

auto commit(Overlay& overlay, const CRhinoMouseEventArgs& mouse, rasm_rhino_handle list, std::optional<std::uint32_t> part, std::uint32_t component, double value, scene::Clock::time_point now)
    -> std::expected<void, values::Rhino_error> {
    const std::shared_ptr<scene::List> found = overlay.list_of(list);
    const CRhinoViewport* const viewport = mouse.Viewport();
    const CRhinoDoc* const document = mouse.Document();
    const auto defined = found ? found->defined : 0U;
    return values::require(found && viewport != nullptr && document != nullptr, values::Rhino_error::declined)
        .and_then([&] { return vacate(overlay, now); })
        .and_then([&] { return values::require(found->current(defined), values::Rhino_error::declined); })
        .and_then([&] {
            return part ? gestures::press(found, *part, *viewport, gestures::pointer_of(mouse, mouse.MousePosition3d(), now), document->RuntimeSerialNumber())
                        : gestures::press(found, std::array{component}, document->RuntimeSerialNumber());
        })
        .and_then([&](gestures::Hold held) { return gestures::apply_move(*held, component, value, now).and_then([&] { return run(overlay, mouse, Committing{.held = std::move(held)}, now); }); })
        .or_else([&](values::Rhino_error refusal) -> std::expected<void, values::Rhino_error> {
            std::ranges::for_each(values::borrowed<const scene::List>(found.get()), [](const scene::List& refused) { scene::redraw(refused); });
            return std::unexpected{refusal};
        });
}

auto raise(Overlay& overlay, const CRhinoMouseEventArgs& mouse, rasm_rhino_handle list, std::uint32_t edit, scene::Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    const auto source = overlay.list_of(list);
    return values::require(source && !source->pending, values::Rhino_error::declined).and_then([&] {
        return run(overlay, mouse, Raising{.edits = {Raised{.defined = source->defined, .list = list, .edit = edit}}}, now);
    });
}

auto locate_in(const Overlay& overlay, const CRhinoMouseEventArgs& mouse, std::span<const Target> targets) -> std::optional<Part> {
    struct Located : scene::Hit {
        rasm_rhino_handle list;
    };

    return values::borrowed(mouse.Viewport()).and_then([&](const CRhinoViewport& viewport) {
        const ON_2dPoint pixel{mouse.MousePositionDP()};
        return scene::nearest_of(targets, [&](const Target& target) {
            const std::shared_ptr<scene::List> list = overlay.list_of(target.list);
            return values::borrowed(list.get())
                .and_then([&](scene::List& picked) { return scene::pick(picked, viewport, pixel, {.parts = target.parts, .responsive = true}); })
                .transform([&target](const scene::Hit& hit) { return Located{hit, target.list}; });
        }).transform([](const Located& located) { return Part{.list = located.list, .part = located.part}; });
    });
}

auto hover_in(const Overlay& overlay, Focusable& self, std::optional<Part>& hovered, std::span<const Target> targets, std::optional<Part> hit, scene::Clock::time_point now) -> std::optional<Hover> {
    const std::uint32_t held = gestures::modifiers();
    std::ranges::for_each(targets, [&](const Target& target) {
        overlay.with_list(target.list, [&](scene::List& shown) {
            gestures::interact(shown, now, [&](scene::Interaction& next) {
                next.hovered = hit && hit->list == target.list ? std::optional{hit->part} : next.hovered && owns(*shown.rows, target, *next.hovered) ? std::nullopt : next.hovered;
                next.modifiers = held;
            });
        });
    });
    const auto look = [&] {
        const auto found = hit.and_then([&overlay](Part part) { return overlay.part_of(part); });
        const rasm_rhino_part part = found ? found->row.get() : rasm_rhino_part{};
        return Hover{.cursor = cursors[std::to_underlying(part.input.kind)].shape(), .tooltip = part.tooltip.count != 0U ? scene::text_of(*found->rows, part.tooltip) : ON_wString::EmptyString};
    };
    const auto changed = std::exchange(hovered, hit) == hit ? std::nullopt : std::optional{look()};
    std::ranges::for_each(changed, [&self](const Hover& hover) {
        self.object().SetCursor(hover.cursor);
        self.object().SetTooltip(hover.tooltip.Array());
    });
    return changed;
}

auto take_focus(Overlay& overlay, Focusable& self, CRhinoDoc& document, Part part, CRhinoUserInterfaceObject::FocusReason reason, scene::Clock::time_point now) -> void {
    const bool navigated = reason != CRhinoUserInterfaceObject::FocusReason::Pointer;
    overlay.focus_document = document.RuntimeSerialNumber();
    std::ranges::for_each(overlay.lists, [&](const std::shared_ptr<scene::List>& shown) {
        gestures::interact(*shown, now, [&](scene::Interaction& next) { next.focused = navigated && shown->handle == part.list ? std::optional{part.part} : std::nullopt; });
    });
    overlay.focus = Focus{.part = part};
    const auto unfocused = [&self] { return values::borrowed(self.object().HasKeyboardFocus() ? nullptr : &self); };
    std::ranges::for_each(unfocused(), [&](Focusable& entered) { entered.take_keyboard_focus(document, reason); });
    const auto spoken = [&] { return navigated ? readout_of(overlay.list_of(part.list), part.part, document, now) : std::nullopt; };
    std::ranges::for_each(spoken(), announce);
}

auto handle_mouse_down(Overlay& overlay, Focusable& self, CRhinoDoc& document, const CRhinoViewport& viewport, const CRhinoMouseEventArgs& mouse, std::optional<Part> hit, scene::Clock::time_point now)
    -> void {
    const auto act = [&](Part target, const Held_row<rasm_rhino_part>& held) {
        scene::List& list = *held.list;
        const rasm_rhino_part& part = held.row;
        const bool secondary = mouse.MouseButton() == CRhinoMouseCallback::right_mouse_button;
        const bool resets = !secondary && part.step.count != 0U && (gestures::modifiers() & NSEventModifierFlagCommand) != 0U;
        const auto reset = [&] {
            return gestures::rest_of(list, part.step.first)
                .transform([&](double rest) { return commit(overlay, mouse, target.list, target.part, part.step.first, rest, now); })
                .value_or(std::expected<void, values::Rhino_error>{});
        };
        const auto press = [&] -> std::expected<void, values::Rhino_error> {
            overlay.gesture = Pressing{.part = target, .defined = list.defined};
            gestures::interact(list, now, [&](scene::Interaction& next) { next.pressed = scene::Press{.part = target.part, .faulted = false}; });
            self.capture_mouse(document);
            return {};
        };
        const auto solve = [&] {
            return gestures::press(held.list, target.part, viewport, gestures::pointer_of(mouse, mouse.MousePosition3d(), now), document.RuntimeSerialNumber()).and_then([&](gestures::Hold solving) {
                auto solver = std::make_unique<gestures::Resolver>(solving->drag->settings, document.RuntimeSerialNumber());
                return solver->configured().transform([&] {
                    overlay.gesture = Solving{.held = std::move(solving), .solver = std::move(solver)};
                    self.object().SetCursor(NSCursor.closedHandCursor);
                    self.capture_mouse(document);
                });
            });
        };
        const auto drag = [&] { return run(overlay, mouse, Dragging{.defined = list.defined, .list = target.list, .part = target.part}, now); };
        const auto begin = [&] {
            return values::visit_enumerator(part.input.kind,
                values::Overloaded{
                    [](magic_enum::enum_constant<rasm_rhino_input_kind_passive>) { return std::expected<void, values::Rhino_error>{}; },
                    [&](values::One_of<magic_enum::enum_constant<rasm_rhino_input_kind_press>, magic_enum::enum_constant<rasm_rhino_input_kind_choose>> auto) { return press(); },
                    [&](magic_enum::enum_constant<rasm_rhino_input_kind_hold>) { return document.InGet() != nullptr ? solve() : drag(); },
                    [&](values::One_of<magic_enum::enum_constant<rasm_rhino_input_kind_enclose>, magic_enum::enum_constant<rasm_rhino_input_kind_carry>> auto) { return drag(); }
                });
        };
        const auto raise_secondary = [&] { return part.secondary.count == 0U ? std::expected<void, values::Rhino_error>{} : raise(overlay, mouse, target.list, part.secondary.first, now); };
        return secondary ? raise_secondary() : resets ? reset() : begin();
    };
    const auto target = [&] { return vacate(overlay, now).transform([&hit] { return hit; }).value_or(std::nullopt); };
    std::ranges::for_each(target(), [&](Part part) {
        std::ranges::for_each(overlay.part_of(part), [&](const Held_row<rasm_rhino_part>& held) {
            take_focus(overlay, self, document, part, CRhinoUserInterfaceObject::FocusReason::Pointer, now);
            const bool unchanged = overlay.list_of(part.list) == held.list && held.list->rows == held.rows && !held.list->pending;
            return values::require(unchanged, values::Rhino_error::declined).and_then([&] { return act(part, held); });
        });
    });
}

namespace {

auto solve(Solving& solving, const CRhinoMouseEventArgs& mouse, scene::Clock::time_point now) -> std::expected<ON_Xform, values::Rhino_error> {
    return solving.solver->at(mouse, now).and_then([&](const gestures::Pointer& pointer) {
        return values::present(mouse.Viewport(), values::Rhino_error::missing).and_then([&](const CRhinoViewport& viewport) { return gestures::apply_move(*solving.held, viewport, pointer); });
    });
}

}

auto handle_mouse_move(
    Overlay& overlay, Focusable& self, std::optional<Part>& hovered, std::span<const Target> targets, const CRhinoMouseEventArgs& mouse, std::optional<Part> hit, scene::Clock::time_point now)
    -> std::optional<Hover> {
    return overlay.gesture.visit<std::optional<Hover>>(values::Overloaded{
        [&](Solving& solving) {
            return solve(solving, mouse, now)
                .transform([&](const ON_Xform& xform) {
                    solving.moved = true;
                    solving.solver->preview(xform);
                    scene::redraw(*solving.held->list);
                    return std::optional<Hover>{};
                })
                .value_or(std::nullopt);
        },
        [&](const values::One_of<std::monostate, Waiting, Running, Pressing, Stepping> auto&) { return hover_in(overlay, self, hovered, targets, hit, now); }
    });
}

auto handle_mouse_up(Overlay& overlay, const CRhinoMouseEventArgs& mouse, std::span<const Target> targets, scene::Clock::time_point now) -> void {
    auto solved = extract<Solving>(overlay.gesture);
    const auto pressed = extract<Pressing>(overlay.gesture);
    std::ranges::for_each(solved, [&](Solving& solving) {
        const auto settled = solving.moved ? solve(solving, mouse, now).transform([](const ON_Xform&) {}) : std::expected<void, values::Rhino_error>{};
        return settled.and_then([&] {
            solving.solver.reset();
            return gestures::drop(std::move(solving.held), now);
        });
    });
    std::ranges::for_each(pressed, [&](const Pressing& held) {
        release(overlay, held, now);
        const auto list = overlay.list_of(held.part.list);
        const bool released = list && list->current(held.defined) && locate_in(overlay, mouse, targets) == held.part && list->current(held.defined);
        const rasm_rhino_input input = released ? list->rows->parts[held.part.part].input : rasm_rhino_input{};
        return values::visit_enumerator(input.kind,
            values::Overloaded{
                [&](magic_enum::enum_constant<rasm_rhino_input_kind_press>) {
                    return run(overlay, mouse, Raising{.edits = {Raised{.defined = held.defined, .list = held.part.list, .edit = input.edit}}}, now);
                },
                [&](magic_enum::enum_constant<rasm_rhino_input_kind_choose>) { return commit(overlay, mouse, held.part.list, held.part.part, input.component, input.choice, now); },
                [](values::One_of<magic_enum::enum_constant<rasm_rhino_input_kind_passive>,
                    magic_enum::enum_constant<rasm_rhino_input_kind_hold>,
                    magic_enum::enum_constant<rasm_rhino_input_kind_enclose>,
                    magic_enum::enum_constant<rasm_rhino_input_kind_carry>> auto) { return std::expected<void, values::Rhino_error>{}; }
            });
    });
}

auto handle_double_click(Overlay& overlay, const CRhinoMouseEventArgs& mouse, Part hit, scene::Clock::time_point now) -> bool {
    const auto held = overlay.part_of(hit);
    return held && held->row.get().input.kind == rasm_rhino_input_kind_hold && !held->list->pending
           && run(overlay, mouse, Dragging{.defined = held->list->defined, .list = hit.list, .part = hit.part}, now).has_value();
}

auto step_scroll(Overlay& overlay, const CRhinoMouseEventArgs& mouse, std::optional<Part> pointed, const Scroll& scroll, scene::Clock::time_point now) -> void {
    const CRhinoDoc* const document = mouse.Document();
    const CRhinoViewport* const viewport = mouse.Viewport();
    const bool cancelled = scroll.phase == Scroll_phase::cancelled;
    const bool ended = scroll.phase == Scroll_phase::ended;
    const auto chosen = pointed.or_else([&] { return overlay.focus.transform([](const Focus& focus) { return focus.part; }); });
    const auto shown = document != nullptr && viewport != nullptr && !cancelled ? chosen.and_then([&](Part part) { return overlay.part_of(part); }) : std::nullopt;
    const auto finish = [&](Stepping& held) { return commit_steps(overlay, std::move(held), now); };
    const auto stepping = [&overlay] { return held_as<Stepping>(overlay.gesture); };
    const auto advance = [&](const std::shared_ptr<scene::List>& list, Part target, std::uint32_t component) {
        const auto resume = [&](Stepping& current) {
            const bool continues = scroll.phase != Scroll_phase::began && current.held->list == list && current.held->part() == target.part && current.mouse.Viewport() == viewport;
            return values::borrowed(continues ? &current : nullptr);
        };
        const auto begin = [&] {
            std::ranges::for_each(extract<Stepping>(overlay.gesture), finish);
            const bool begun = values::require(!ended, values::Rhino_error::declined)
                                   .and_then([&] { return vacate(overlay, now); })
                                   .and_then([&] { return gestures::press(list, target.part, *viewport, gestures::pointer_of(mouse, mouse.MousePosition3d(), now), document->RuntimeSerialNumber()); })
                                   .transform([&](gestures::Hold pressed) { overlay.gesture = Stepping{.held = std::move(pressed), .mouse = mouse}; })
                                   .has_value();
            return begun ? stepping() : std::nullopt;
        };
        std::ranges::for_each(stepping().and_then(resume).or_else(begin), [&](Stepping& current) {
            const auto increments = [&](double span) { return scroll.distance / span * gestures::increments_across(*list, component); };
            const double travelled = current.steps + (scroll.precise ? scene::span_of(*list, *viewport, target.part).transform(increments).value_or(0.0) : scroll.distance);
            const double whole = std::trunc(travelled);
            const bool stepped = std::fabs(whole) > 0.0;
            current.steps = travelled - whole;
            const auto moved = stepped ? gestures::apply_move(*current.held, component, gestures::step_value(*list, component, list->values[component].current, whole), now)
                                       : std::expected<void, values::Rhino_error>{};
            auto over = !moved || ended || (stepped && scroll.phase == Scroll_phase::unphased) ? extract<Stepping>(overlay.gesture) : std::nullopt;
            return moved.transform([&] {
                scene::redraw(*list);
                std::ranges::for_each(over, finish);
            });
        });
    };
    const auto stop = [&] {
        const auto over = [&] { return cancelled || ended ? extract<Stepping>(overlay.gesture) : std::nullopt; };
        std::ranges::for_each(over(), [&](Stepping& held) { return ended ? finish(held) : std::expected<void, values::Rhino_error>{}; });
    };
    shown && shown->row.get().step.count != 0U ? advance(shown->list, *chosen, shown->row.get().step.first) : stop();
}

auto handle_run_command(Overlay& overlay, scene::Scene& display, CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, scene::Clock::time_point now) -> std::optional<CRhinoCommand::result> {
    return extract<Waiting>(overlay.gesture, Running{}).transform([&](Waiting waiting) {
        const auto finish = boost::scope::make_scope_exit([&overlay] noexcept { overlay.gesture = std::monostate{}; });
        const auto sounded = [&](CRhinoCommand::result held, const Raised& raised) {
            const auto list = overlay.list_of(raised.list);
            const CRhinoCommand::result made =
                list && list->current(raised.defined) ? gestures::result_of(gestures::raise(*list, {.edit = raised.edit, .kind = rasm_rhino_display_event_kind_ran})) : CRhinoCommand::nothing;
            return made == CRhinoCommand::nothing || held == CRhinoCommand::failure ? held : made;
        };
        return std::move(waiting).visit<CRhinoCommand::result>(values::Overloaded{
            [&](const Dragging& dragging) {
                const auto list = overlay.list_of(dragging.list);
                return list && list->current(dragging.defined) ? gestures::drag(display, list, dragging.part, document, mouse, now) : CRhinoCommand::nothing;
            },
            [&](Committing committing) {
                const auto readout = committing.held->part().and_then([&](std::uint32_t part) { return readout_of(committing.held->list, part, document, now); });
                return gestures::result_of(gestures::drop(std::move(committing.held), now).transform([&readout] { std::ranges::for_each(readout, announce); }));
            },
            [&](const Raising& raising) { return std::ranges::fold_left(raising.edits, CRhinoCommand::nothing, sounded); }
        });
    });
}

auto handle_key(Overlay& overlay, Focusable& self, CRhinoDoc& document, std::span<const Target> targets, const CRhinoMouseEventArgs& mouse, const Key_stroke& stroke, scene::Clock::time_point now)
    -> bool {
    const auto focus = overlay.focus.transform([](const Focus& held) { return held.part; });
    const auto list = focus ? overlay.list_of(focus->list) : nullptr;
    const auto navigate = [&](Part part) { take_focus(overlay, self, document, part, CRhinoUserInterfaceObject::FocusReason::Navigation, now); };
    const auto released = [&] {
        self.release_keyboard_focus(document);
        return false;
    };
    const values::Overloaded perform{
        [](std::monostate) { return true; },
        [&](const Key_commit& change) {
            const Part part{.list = focus->list, .part = change.part};
            const auto elsewhere = [&] { return part == *focus ? std::nullopt : std::optional{part}; };
            std::ranges::for_each(elsewhere(), navigate);
            return commit(overlay, mouse, part.list, part.part, change.component, change.value, now).has_value();
        },
        [&](Key_raise raised) { return raise(overlay, mouse, focus->list, raised.edit, now).has_value(); }
    };
    const values::Overloaded keyed{
        [&](Cancel) {
            const auto reverted = [&] {
                abandon(overlay, overlay.gesture, now);
                return true;
            };
            return stage_of(overlay.gesture) == Stage::held ? reverted() : released();
        },
        [&](Traverse traverse) {
            const auto next = next_of(stops_of(overlay, targets), focus, traverse.direction);
            std::ranges::for_each(next, navigate);
            return next || self.object().MoveKeyboardFocusToSibling(traverse.direction == Direction::forward, &document) || !released();
        },
        [&](values::One_of<Activate, Adjust> auto change) {
            const std::uint32_t part = focus->part;
            const auto owner = std::ranges::find_if(targets, [&](const Target& target) { return target.list == focus->list && eligible(*list, target, part); });
            const auto action = owner == targets.end() || list->pending ? std::nullopt : key_action_of(*list, *owner, part, change);
            const auto defined = list->defined;
            return action && (!vacate(overlay, now) || !list->current(defined) || action->visit(perform));
        }
    };
    return list && stroke.navigation && stroke.navigation->visit(keyed);
}

// --- [FOCUS]

auto focus(State& state, std::uint32_t document, scene::Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    const values::Protected_region region;

    struct Candidate {
        std::shared_ptr<Overlay> overlay;
        double distance;
    };

    const auto candidates = [&](const CRhinoViewport& viewport, ON_2iPoint middle, const ON_Xform& screen) {
        const ON_2dPoint center{static_cast<double>(middle.x), static_cast<double>(middle.y)};
        const auto distance = [&](const Overlay& overlay) {
            return std::ranges::fold_left(overlay.lists, ON_UNSET_POSITIVE_VALUE, [&](double nearest, const std::shared_ptr<scene::List>& list) {
                ON_BoundingBox box = scene::bounds_of(*list, viewport, now);
                return box.IsValid() && box.Transform(screen) ? std::min(nearest, ON_2dPoint{box.Center()}.DistanceTo(center)) : nearest;
            });
        };
        auto shown = state.overlays->overlays
                     | std::views::transform(&std::weak_ptr<Overlay>::lock)
                     | std::views::filter([&viewport](const std::shared_ptr<Overlay>& held) { return held != nullptr && held->shows(viewport); })
                     | std::views::transform([&](const std::shared_ptr<Overlay>& held) { return Candidate{.overlay = held, .distance = distance(*held)}; })
                     | std::ranges::to<std::vector>();
        std::ranges::stable_sort(shown, {}, &Candidate::distance);
        return shown;
    };
    return values::document_of(document).and_then([&](CRhinoDoc& target) {
        return values::present(target.ActiveView(), values::Rhino_error::missing).and_then([&](const CRhinoView& view) {
            const CRhinoViewport& viewport = view.ActiveViewport();
            ON_Xform screen;
            const auto middle = viewport.VP().GetXform(ON::world_cs, ON::screen_cs, screen) ? center_of(viewport) : std::nullopt;
            const auto nearest = middle ? candidates(viewport, *middle, screen) : std::vector<Candidate>{};
            return values::require(!nearest.empty(), values::Rhino_error::missing).and_then([&] {
                return values::require(
                    std::ranges::any_of(nearest, [&](const Candidate& held) { return held.overlay->canvas->enter(target, Direction::forward, now); }), values::Rhino_error::declined);
            });
        });
    });
}

}
