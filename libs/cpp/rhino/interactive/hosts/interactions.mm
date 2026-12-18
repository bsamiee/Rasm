#include "rhino/interactive/hosts/interactions.hpp"

#import <AppKit/NSAccessibility.h>
#import <AppKit/NSApplication.h>
#import <AppKit/NSCursor.h>
#import <AppKit/NSEvent.h>
#import <AppKit/NSWindow.h>
#import <Foundation/NSString.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <numbers>
#include <optional>
#include <ranges>
#include <tuple>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/interactive/gestures/solvers.hpp"
#include "rhino/interactive/gestures/transforms.hpp"
#include "rhino/interactive/hosts/attachments.hpp"
#include "rhino/interactive/hosts/overlay.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/formats.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/callbacks.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"

namespace rhino::interactive::hosts {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto skip = [] static noexcept {};

struct Cursor {
    rhino_input_kind kind;
    NSCursor* (*shape)(const ON_2dVector& along);
};

auto sliding(const ON_2dVector& along) -> NSCursor* {
    constexpr std::array positions{NSCursorFrameResizePositionRight, NSCursorFrameResizePositionTopRight, NSCursorFrameResizePositionTop, NSCursorFrameResizePositionTopLeft};
    const double turn = std::atan2(-along.y, along.x) / std::numbers::pi;
    const auto nearest = static_cast<std::size_t>(std::lround((turn - std::floor(turn)) * static_cast<double>(positions.size()))) % positions.size();
    return along.IsZero() ? NSCursor.openHandCursor : [NSCursor frameResizeCursorFromPosition:positions[nearest] inDirections:NSCursorFrameResizeDirectionsAll];
}

constexpr std::array cursors{
    Cursor{.kind = rhino_input_kind_passive, .shape = [](const ON_2dVector&) -> NSCursor* { return nil; }},
    Cursor{.kind = rhino_input_kind_press, .shape = [](const ON_2dVector&) { return NSCursor.pointingHandCursor; }},
    Cursor{.kind = rhino_input_kind_choose, .shape = [](const ON_2dVector&) { return NSCursor.pointingHandCursor; }},
    Cursor{.kind = rhino_input_kind_hold, .shape = sliding},
    Cursor{.kind = rhino_input_kind_enclose, .shape = [](const ON_2dVector&) { return NSCursor.crosshairCursor; }},
    Cursor{.kind = rhino_input_kind_carry, .shape = [](const ON_2dVector&) { return NSCursor.dragCopyCursor; }}
};

static_assert(scene::indexed(cursors, &Cursor::kind));

auto readout_of(const std::shared_ptr<scene::List>& list, std::uint32_t part, const CRhinoDoc& document, scene::Clock::time_point now) -> std::optional<ON_wString> {
    return row_of(list, &scene::Rows::parts, part).transform([&](const Held_row<rhino_part>& held) {
        const scene::Reader reader{*held.list, scene::viewless(*held.list, now), part};
        return std::ranges::fold_left(
            readout_words_of(reader, held.row.get().readout, 0U, document) | std::views::transform(&scene::Word::text), ON_wString{}, [](ON_wString text, const ON_wString& word) {
                text += word;
                return text;
            });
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
    overlay.with_list(pressing.part.list, [&](scene::List& shown) {
        gestures::interact(shown, now, [&](scene::Interaction& next) {
            next.pressed = next.pressed.and_then([&](scene::Press held) { return held.part == pressing.part.part ? std::nullopt : std::optional{held}; });
        });
    });
}

auto commit_steps(Overlay& overlay, Stepping stepping, scene::Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    const auto dismiss = [&] -> std::expected<void, values::Rhino_error> {
        gestures::dismiss(std::move(stepping.held), now);
        return {};
    };
    return stepping.moved ? commit(overlay, std::move(stepping.held), now) : dismiss();
}

auto dismissal_of(const Overlay& overlay, const ON_UUID& viewport) -> std::optional<Raised> {
    const auto is_dismissal = [&](const rhino_part& part) {
        return scene::belongs_to(part, viewport) && part.input.kind == rhino_input_kind_passive && part.click.count != 0U && magic_enum::enum_flags_test(part.flags, rhino_part_flags_menu);
    };
    return std::ranges::fold_left(overlay.lists(), std::optional<Raised>{}, [&](std::optional<Raised> held, const std::shared_ptr<scene::List>& shown) {
        return held.or_else([&] {
            const auto& parts = shown->rows->parts;
            const auto back = shown->pending ? parts.end() : std::ranges::find_if(parts, is_dismissal);
            return back == parts.end() ? std::optional<Raised>{} : std::optional{Raised{.defined = shown->defined, .list = shown->handle, .edit = back->click.first}};
        });
    });
}

// --- [KEYS]

constexpr auto chord_modifiers = NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagCommand;

auto single_character(NSString* _Nullable text) -> std::optional<unsigned int> { return text.length == 1U ? std::optional<unsigned int>{[text characterAtIndex:0]} : std::nullopt; }

auto is_named_key(unsigned int key) -> bool {
    return key == VK_ESCAPE || key == NSTabCharacter || key == NSBackTabCharacter || key == NSCarriageReturnCharacter || key == NSEnterCharacter || key == NSNewlineCharacter
           || key == NSDeleteCharacter || (key >= NSUpArrowFunctionKey && key <= NSModeSwitchFunctionKey);
}

auto key_of(unsigned int key, unsigned int flags) -> std::expected<Key, values::Rhino_error> {
    constexpr auto adjustments = values::Correspondence{
        values::Row{.encoded = static_cast<unsigned int>(NSUpArrowFunctionKey), .decoded = 1.0},
        values::Row{.encoded = static_cast<unsigned int>(NSRightArrowFunctionKey), .decoded = 1.0},
        values::Row{.encoded = static_cast<unsigned int>(NSDownArrowFunctionKey), .decoded = -1.0},
        values::Row{.encoded = static_cast<unsigned int>(NSLeftArrowFunctionKey), .decoded = -1.0}
    };
    const auto adjust = [&] {
        return adjustments.decode(key).transform([flags, key](double steps) {
            return Key{Adjust{.steps = steps * gestures::gear_of(flags), .direction = key == NSLeftArrowFunctionKey || key == NSUpArrowFunctionKey ? Direction::backward : Direction::forward}};
        });
    };
    const bool tab = key == NSTabCharacter || key == NSBackTabCharacter;
    const bool activates = key == NSCarriageReturnCharacter || key == NSEnterCharacter || key == NSNewlineCharacter || key == ' ';
    return (flags & NSEventModifierFlagCommand) != 0U ? std::unexpected{values::Rhino_error::declined}
           : tab                                      ? std::expected<Key, values::Rhino_error>{Traverse{(flags & NSEventModifierFlagShift) != 0U ? Direction::backward : Direction::forward}}
           : key == VK_ESCAPE                         ? std::expected<Key, values::Rhino_error>{Cancel{}}
           : activates                                ? std::expected<Key, values::Rhino_error>{Activate{.space = key == ' '}}
                                                      : adjust();
}

auto solve(Solving& solving, const CRhinoMouseEventArgs& mouse, const Pointer_position& pointer, scene::Clock::time_point now) -> std::expected<ON_Xform, values::Rhino_error> {
    const auto scrub = [&](ON_2dVector along) {
        gestures::Holding& held = *solving.held;
        const auto& drag = *held.drag;
        return gestures::scrub(*held.list, drag.part, held.list->values[drag.primary].initial, ON_2dPoint{pointer.at} - ON_2dPoint{solving.down.at}, along)
            .and_then([&](double value) { return gestures::apply_move(held, drag.primary, value, now); })
            .transform([&] { return scene::viewless(*held.list, now).placements[drag.part].frame.sized * drag.inverse; });
    };
    const auto resolve = [&](const CRhinoViewport& viewport) {
        const auto reproject = [&](const ON_3dPoint& grabbed) {
            ON_Xform screen;
            const ON_3dPoint anchored = solving.held->drag->start;
            return viewport.VP().GetXform(ON::world_cs, ON::screen_cs, screen) ? ON_2dPoint{screen * anchored} - ON_2dPoint{screen * grabbed} : ON_2dVector::ZeroVector;
        };
        const ON_2dVector offset = solving.down.viewport == pointer.viewport ? solving.offset : solving.grabbed.transform(reproject).value_or(ON_2dVector::ZeroVector);
        return solving.solver->at(mouse, offset, now).and_then([&](const gestures::Pointer& resolved) { return gestures::apply_move(*solving.held, viewport, resolved); });
    };
    return solving.axis ? values::require(solving.down.viewport == pointer.viewport, values::Rhino_error::declined).and_then([&] { return scrub(*solving.axis); })
                        : values::present(mouse.Viewport(), values::Rhino_error::missing).and_then(resolve);
}

auto dragged_from(const Pointer_position& down, const Pointer_position& pointer) -> bool {
    const double slop = RhinoApp().AppSettings().MouseSettings().m_mouse_move_grip_tol;
    return (ON_2dPoint{pointer.at} - ON_2dPoint{down.at}).Length() > slop;
}

auto is_primary(const CRhinoMouseEventArgs& mouse) -> bool {
    const auto button = mouse.MouseButton();
    return button == CRhinoMouseCallback::left_mouse_button || button == CRhinoMouseCallback::no_mouse_button;
}

auto focus_view(scene::List& list, const ON_UUID& viewport, scene::Clock::time_point now) -> std::optional<scene::Evaluation&> {
    const auto shown = [&] { return values::borrowed(CRhinoViewport::FromViewportId(viewport)).and_then([&](const CRhinoViewport& view) { return scene::shown_in(list, view, now); }); };
    return list.pending ? std::nullopt : ON_UuidIsNil(viewport) ? std::optional<scene::Evaluation&>{scene::viewless(list, now)} : shown();
}

auto takes_focus(const scene::List& list, scene::Evaluation& view, std::uint32_t part) -> bool { return eligible(list, part) && scene::is_selected(scene::Reader{list, view, part}, {}); }

auto choices_of(const scene::List& list, scene::Evaluation& view, std::uint32_t component) {
    return scene::indices_of(list.rows->parts) | std::views::filter([&list, &view, component](std::uint32_t part) {
        const rhino_input& input = list.rows->parts[part].input;
        return input.kind == rhino_input_kind_choose && input.component == component && takes_focus(list, view, part);
    });
}

auto click(Overlay& overlay, Part part, std::optional<CRhinoDoc&> document, scene::Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    const auto enter = [&] {
        return values::require(document.transform([&](CRhinoDoc& shown) { return enter_value(overlay, shown, part, std::nullopt, now); }).value_or(false), values::Rhino_error::declined);
    };
    const auto answer = [&](const Held_row<rhino_part>& held) {
        const rhino_range stated = held.row.get().click;
        return stated.count != 0U ? gestures::raise(*held.list, {.edit = stated.first, .kind = rhino_display_event_kind_ran}) : enter();
    };
    return overlay.part_of(part).transform(answer).value_or(std::unexpected{values::Rhino_error::declined});
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LISTS]

auto active_viewport(const CRhinoDoc& document) -> ON_UUID {
    return values::borrowed(document.ActiveView()).transform([](const CRhinoView& view) { return view.ActiveViewport().ViewportId(); }).value_or(ON_nil_uuid);
}

auto stops_of(const Overlay& overlay, const ON_UUID& viewport) -> std::vector<Part> {
    const auto stops = [&viewport, now = overlay.last_at](const std::shared_ptr<scene::List>& list) {
        const auto view = focus_view(*list, viewport, now);
        const auto offered = [&list, view](std::uint32_t part) {
            const auto& parts = list->rows->parts;
            const rhino_input& input = parts[part].input;
            const auto selected = [&] {
                auto choices = choices_of(*list, *view, input.component);
                const auto chosen = std::ranges::find_if(choices, [&](std::uint32_t choice) { return scene::equal(list->values[input.component].current, parts[choice].input.choice); });
                return part == *(chosen == choices.end() ? choices.begin() : chosen);
            };
            return view && takes_focus(*list, *view, part) && (input.kind != rhino_input_kind_choose || selected());
        };
        return scene::indices_of(list->rows->parts) | std::views::filter(offered) | std::views::transform([&list](std::uint32_t part) { return Part{.list = list->handle, .part = part}; });
    };
    return overlay.lists() | std::views::transform(stops) | std::views::join | std::ranges::to<std::vector>();
}

// --- [KEYS]

auto key_stroke_of(Key_delivery delivery, unsigned int received, unsigned int flags, NSEvent* _Nullable event) -> Key_stroke {
    const bool native = event != nil && event.type == NSEventTypeKeyDown;
    const auto native_character = native ? single_character(event.characters) : std::nullopt;
    const bool key_down = delivery == Key_delivery::key_down;
    const bool backtab = received == NSBackTabCharacter || native_character == NSBackTabCharacter;
    const bool from_event = native && (key_down || native_character == received || backtab);
    const unsigned int character = key_down ? native_character.value_or(received) : received;
    const auto modifiers =
        static_cast<std::uint32_t>((from_event ? event.modifierFlags : flags) & (chord_modifiers | NSEventModifierFlagShift)) | (backtab ? static_cast<std::uint32_t>(NSEventModifierFlagShift) : 0U);
    const auto unmodified = from_event && modifiers != 0U ? single_character([event charactersByApplyingModifiers:0]) : std::nullopt;
    const bool control_alias = (modifiers & NSEventModifierFlagControl) != 0U && (character < ' ' || character == NSDeleteCharacter) && unmodified && !is_named_key(*unmodified);
    const unsigned int key = control_alias ? *unmodified : character;
    const bool navigation = is_named_key(unmodified.value_or(key)) || key == ' ';
    return {.event = from_event ? event : nil, .modifiers = modifiers, .navigation = navigation ? key_of(key, modifiers) : std::unexpected{values::Rhino_error::declined}};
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

namespace {

auto key_action_of(const scene::List& list, std::uint32_t part, Activate) -> std::optional<Key_action> {
    const rhino_input& input = list.rows->parts[part].input;
    switch (input.kind) {
    case rhino_input_kind_press:
        return Raised{.defined = list.defined, .list = list.handle, .edit = input.edit};
    case rhino_input_kind_choose:
        return Key_commit{.part = part, .component = input.component, .value = input.choice};
    case rhino_input_kind_passive:
    case rhino_input_kind_hold:
    case rhino_input_kind_enclose:
    case rhino_input_kind_carry:
        return std::nullopt;
    }
    __builtin_verbose_trap("hosts", "input kind outside rhino_input_kind");
}

auto key_action_of(const scene::List& list, scene::Evaluation& view, std::uint32_t part, Adjust keyed) -> std::optional<Key_action> {
    const rhino_part& row = list.rows->parts[part];
    const auto cycle = [&] {
        return next_of(choices_of(list, view, row.input.component), part, keyed.steps > 0.0 ? Direction::forward : Direction::backward)
            .transform([&list](std::uint32_t chosen) -> Key_action {
                const rhino_input& input = list.rows->parts[chosen].input;
                return Key_commit{.part = chosen, .component = input.component, .value = input.choice};
            })
            .value_or(std::monostate{});
    };
    const auto step = [&] -> Key_action {
        const std::uint32_t component = row.step.first;
        return Key_commit{.part = part, .component = component, .value = gestures::step_value(list, component, list.values[component].current, keyed.steps)};
    };
    return row.input.kind == rhino_input_kind_choose ? std::optional{cycle()} : row.step.count != 0U ? std::optional{step()} : std::nullopt;
}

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

auto held_of(const Gesture& gesture) -> std::optional<Part> {
    const auto of = [](const gestures::Hold& held) { return held ? held->part().transform([&held](std::uint32_t part) { return Part{.list = held->list->handle, .part = part}; }) : std::nullopt; };
    return gesture.visit(values::Overloaded{
        [](const Pressing& pressing) { return std::optional{pressing.part}; },
        [&of](const values::One_of<Solving, Stepping> auto& active) { return of(active.held); },
        [](const values::One_of<std::monostate, Waiting, Running> auto&) { return std::optional<Part>{}; }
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
    const auto pointed = [&] {
        return overlay.pointer.and_then([](const Pointer_position& last) { return values::borrowed(CRhinoViewport::FromRuntimeSerialNumber(last.viewport)); }).and_then(shown);
    };
    const auto active = [&] {
        const unsigned int serial = document == 0U ? overlay.binding.document : document;
        return values::borrowed(serial == 0U ? RhinoApp().ActiveDoc() : CRhinoDoc::FromRuntimeSerialNumber(serial))
            .and_then([](const CRhinoDoc& doc) { return values::borrowed(doc.ActiveView()); })
            .and_then([&shown](CRhinoView& view) { return shown(view.ActiveViewport()); });
    };
    return overlay.navigated() || overlay.entry ? active().or_else(pointed) : pointed().or_else(active);
}

auto mouse_at(const Overlay& overlay, unsigned int document) -> std::optional<CRhinoMouseEventArgs> {
    return viewport_for(overlay, document).transform([&](CRhinoViewport& viewport) {
        const bool same_viewport = overlay.pointer && overlay.pointer->viewport == viewport.RuntimeSerialNumber();
        const ON_2iPoint at = same_viewport ? ON_2iPoint{ON_Round(static_cast<double>(overlay.pointer->device.x)), ON_Round(static_cast<double>(overlay.pointer->device.y))}
                                            : center_of(viewport).value_or(ON_2iPoint::Origin);
        return CRhinoMouseEventArgs{at.x, at.y, CRhinoMouseCallback::no_mouse_button, &viewport};
    });
}

auto run(Overlay& overlay, const CRhinoMouseEventArgs& mouse, Dragging waiting, scene::Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    return vacate(overlay, now).transform([&] {
        overlay.gesture = Waiting{waiting};
        overlay.canvas->RunCommand(mouse);
    });
}

auto commit(Overlay& overlay, gestures::Hold held, scene::Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    return vacate(overlay, now).and_then([&] {
        const auto document = values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(held->document));
        const auto text = document.and_then([&](const CRhinoDoc& doc) { return held->part().and_then([&](std::uint32_t part) { return readout_of(held->list, part, doc, now); }); });
        return gestures::drop(std::move(held), now).transform([&] { std::ranges::for_each(text, announce); });
    });
}

auto commit(Overlay& overlay, const CRhinoMouseEventArgs& mouse, rhino_handle list, std::optional<std::uint32_t> part, std::uint32_t component, double value, scene::Clock::time_point now)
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
        .and_then([&](gestures::Hold held) { return gestures::apply_move(*held, component, value, now).and_then([&] { return commit(overlay, std::move(held), now); }); })
        .or_else([&](values::Rhino_error refusal) -> std::expected<void, values::Rhino_error> {
            std::ranges::for_each(values::borrowed<const scene::List>(found.get()), [](const scene::List& refused) { scene::redraw(refused); });
            return std::unexpected{refusal};
        });
}

auto raise(Overlay& overlay, const Raised& raised, scene::Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    return vacate(overlay, now).and_then([&] {
        const auto source = overlay.list_of(raised.list);
        return values::require(source && source->current(raised.defined), values::Rhino_error::declined).and_then([&] {
            return gestures::raise(*source, {.point = raised.point, .edit = raised.edit, .kind = rhino_display_event_kind_ran});
        });
    });
}

auto waits(const Overlay& overlay, const scene::List& list, const CRhinoViewport& viewport) -> bool {
    const bool asked = magic_enum::enum_flags_test(list.rows->presence, rhino_presence_flags_waits) && stage_of(overlay.gesture) == Stage::idle;
    return asked
           && values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(viewport.DocumentRuntimeSerialNumber()))
                  .transform([](const CRhinoDoc& document) { return document.InGet() != nullptr; })
                  .value_or(false);
}

auto locate_in(const Overlay& overlay, const CRhinoViewport& viewport, ON_2dPoint pixel, scene::Clock::time_point now) -> std::optional<Pointer_hit> {
    struct Located : scene::Hit {
        rhino_handle list;
        std::uint64_t defined;
    };

    return scene::nearest_of(overlay.lists(), [&](const std::shared_ptr<scene::List>& list) {
        const auto picked = waits(overlay, *list, viewport) ? std::nullopt : scene::pick(*list, viewport, pixel, {.responsive = true}, now);
        return picked.transform([&list](const scene::Hit& hit) { return Located{hit, list->handle, list->defined}; });
    }).transform([](const Located& located) { return Pointer_hit{.target = {.list = located.list, .part = located.part}, .defined = located.defined, .station = located.selection_point}; });
}

auto approach(const Overlay& overlay, const Pointer_position& pointer, scene::Clock::time_point now) -> void {
    const ON_2dPoint at{pointer.device};
    std::ranges::for_each(overlay.lists(), [&](const std::shared_ptr<scene::List>& list) {
        const bool near = list->evaluation(pointer.viewport).transform([&](scene::Evaluation& evaluation) { return scene::approached(*list, evaluation, at); }).value_or(false);
        gestures::interact(*list, now, [&](scene::Interaction& next) { next.pointer = near ? std::optional{at} : std::nullopt; });
    });
}

auto hover_in(Overlay& overlay, Hover_state& hovered, std::optional<Pointer_hit> hit, scene::Clock::time_point now) -> std::optional<Hover> {
    const std::uint32_t held = gestures::modifiers();
    const auto active_serial = overlay.pointer.transform(&Pointer_position::viewport).value_or(0U);
    const auto former = hovered.target;
    std::ranges::for_each(overlay.lists(), [&](const std::shared_ptr<scene::List>& list) {
        const auto part = hit && hit->target.list == list->handle && hit->defined == list->defined ? std::optional{hit->target.part} : std::nullopt;
        const bool readopted = part && former && former->part == hit->target && former->defined != hit->defined && list->interaction.hovered == part
                               && magic_enum::enum_flags_test(list->rows->presence, rhino_presence_flags_observe);
        const auto station = part.and_then([&](std::uint32_t index) {
            const auto motions = scene::drag_slice(*list->rows, index, list->rows->motions, &rhino_drag::motions);
            return std::ranges::contains(motions, rhino_motion_kind_outward, &rhino_motion::kind) ? std::optional{hit->station} : std::nullopt;
        });
        gestures::interact(*list, now, [&](scene::Interaction& next) {
            const bool owns = next.hover_viewport == active_serial || (former && former->part.list == list->handle && former->viewport == next.hover_viewport);
            const bool enters = part || owns || !next.hovered;
            next = scene::Interaction{
                .pointer = enters && !overlay.pointer ? std::nullopt : next.pointer,
                .station = station.or_else([&next] { return next.station; }),
                .modifiers = enters ? held : next.modifiers,
                .hovered = enters ? part : next.hovered,
                .hover_viewport = enters ? part ? active_serial : 0U : next.hover_viewport,
                .focused = next.focused,
                .pressed = next.pressed
            };
        });
        const auto readopt = [&] { gestures::notify(*list, {.kind = rhino_display_event_kind_hovered}); };
        readopted ? readopt() : skip();
    });
    const auto found = hit.and_then([&overlay](const Pointer_hit& at) {
        return overlay.part_of(at.target).and_then(
            [&](Held_row<rhino_part> row) -> std::optional<Held_row<rhino_part>> { return row.list->defined == at.defined ? std::optional{std::move(row)} : std::nullopt; });
    });
    const auto target = found.transform(
        [&](const Held_row<rhino_part>& row) { return Hover_target{.part = hit->target, .defined = hit->defined, .viewport = active_serial, .adjustable = row.row.get().step.count != 0U}; });
    const auto previous = std::exchange(hovered.target, target);
    const auto look = [&] {
        const rhino_part part = found ? found->row.get() : rhino_part{};
        const auto along = found.and_then([&](const Held_row<rhino_part>& row) {
            return row.list->evaluation(active_serial).transform([&](scene::Evaluation& evaluation) { return scene::pull_of(scene::Reader{*row.list, evaluation, hit->target.part}); });
        });
        return Hover{
            .cursor = cursors[std::to_underlying(part.input.kind)].shape(along.value_or(ON_2dVector::ZeroVector)),
            .tooltip = part.tooltip.count != 0U ? scene::text_of(*found->rows, part.tooltip) : ON_wString::EmptyString
        };
    };
    const auto focus_of = [](const Hover_target& selected) static { return std::tuple{selected.part, selected.viewport, selected.adjustable}; };
    const auto typed_at = [&](CRhinoDoc& document) {
        const std::shared_ptr<const Overlays> shown = overlay.siblings.lock();
        const bool resting = document.InCommand() == 0 && document.InGet() == nullptr && stage_of(overlay.gesture) == Stage::idle && (shown == nullptr || !shown->typing());
        const bool steps = target && target->adjustable;
        const bool in_menu = dismissal_of(overlay, active_viewport(document)).has_value();
        const auto take = [&] { take_focus(overlay, document, target->part, CRhinoUserInterfaceObject::FocusReason::Pointer, now); };
        const auto give_back = [&] { std::ranges::for_each(values::borrowed(overlay.canvas.get()), [&](Canvas& canvas) { canvas.release_keyboard_focus(document); }); };
        resting && !overlay.navigated() ? (steps ? take() : in_menu ? skip() : give_back()) : skip();
    };
    const auto changed_focus = previous.transform(focus_of) != target.transform(focus_of) ? target.or_else([&] { return previous; }) : std::nullopt;
    const auto document =
        changed_focus.and_then([](const Hover_target& selected) { return values::borrowed(CRhinoViewport::FromRuntimeSerialNumber(selected.viewport)); }).and_then([](const CRhinoViewport& viewport) {
            return values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(viewport.DocumentRuntimeSerialNumber()));
        });
    std::ranges::for_each(document, typed_at);
    const auto changed = previous != target ? std::optional{look()} : std::nullopt;
    return changed.and_then([&hovered](Hover next) { return std::exchange(hovered.appearance, next) == next ? std::nullopt : std::optional{std::move(next)}; });
}

auto take_focus(Overlay& overlay, CRhinoDoc& document, Part part, CRhinoUserInterfaceObject::FocusReason reason, scene::Clock::time_point now) -> void {
    const bool navigated = reason != CRhinoUserInterfaceObject::FocusReason::Pointer;
    overlay.focus_document = document.RuntimeSerialNumber();
    std::ranges::for_each(overlay.lists(), [&](const std::shared_ptr<scene::List>& shown) {
        gestures::interact(*shown, now, [&](scene::Interaction& next) { next.focused = navigated && shown->handle == part.list ? std::optional{part.part} : std::nullopt; });
    });
    overlay.focus = part;
    std::ranges::for_each(values::borrowed(overlay.canvas.get()), [&](Canvas& canvas) {
        const auto focus_canvas = [&] { canvas.take_keyboard_focus(document, reason); };
        canvas.HasKeyboardFocus() ? skip() : focus_canvas();
    });
    const auto speak = [&] { std::ranges::for_each(readout_of(overlay.list_of(part.list), part.part, document, now), announce); };
    navigated ? speak() : skip();
}

auto handle_mouse_down(Overlay& overlay,
    CRhinoDoc& document,
    const CRhinoViewport& viewport,
    const CRhinoMouseEventArgs& mouse,
    const Pointer_position& pointer,
    std::optional<Pointer_hit> hit,
    scene::Clock::time_point now) -> void {
    const bool secondary = mouse.MouseButton() == CRhinoMouseCallback::right_mouse_button;
    const bool acceptable = [&] {
        switch (mouse.MouseButton()) {
        case CRhinoMouseCallback::left_mouse_button:
            return true;
        case CRhinoMouseCallback::right_mouse_button:
            return hit.and_then([&overlay](const Pointer_hit& at) { return overlay.part_of(at.target); })
                .transform([](const Held_row<rhino_part>& held) { return held.row.get().secondary.count != 0U; })
                .value_or(false);
        case CRhinoMouseCallback::no_mouse_button:
        case CRhinoMouseCallback::middle_mouse_button:
        case CRhinoMouseCallback::x_mouse_button:
            return false;
        }
        return false;
    }();
    const auto act = [&](Part target, const Held_row<rhino_part>& held) {
        scene::List& list = *held.list;
        const rhino_part& part = held.row;
        const bool resets = !secondary && part.step.count != 0U && (gestures::modifiers() & NSEventModifierFlagCommand) != 0U;
        const auto reset = [&] {
            return gestures::rest_of(list, part.step.first)
                .transform([&](double rest) { return commit(overlay, mouse, target.list, target.part, part.step.first, rest, now); })
                .value_or(std::expected<void, values::Rhino_error>{});
        };
        const auto press = [&] -> std::expected<void, values::Rhino_error> {
            overlay.gesture = Pressing{.part = target, .defined = list.defined, .viewport = pointer.viewport, .down = gestures::pointer_of(mouse, mouse.MousePosition3d(), now)};
            gestures::interact(list, now, [&](scene::Interaction& next) { next.pressed = scene::Press{.part = target.part, .faulted = false}; });
            std::ranges::for_each(values::borrowed(overlay.canvas.get()), [&](Canvas& canvas) { canvas.capture_mouse(document); });
            return {};
        };
        const auto axis = scene::drag_of(*list.rows, target.part).and_then([&](const rhino_drag& drag) -> std::optional<ON_2dVector> {
            return magic_enum::enum_flags_test(drag.flags, rhino_drag_flags_scrub) ? list.evaluation(viewport.RuntimeSerialNumber()).transform([&](scene::Evaluation& evaluation) {
                const ON_2dVector projected = scene::pull_of(scene::Reader{list, evaluation, target.part});
                return projected.IsTiny() ? ON_2dVector::XAxis : projected;
            })
                                                                                   : std::nullopt;
        });
        const auto solve = [&] {
            return gestures::press(held.list, target.part, viewport, gestures::pointer_of(mouse, mouse.MousePosition3d(), now), document.RuntimeSerialNumber()).and_then([&](gestures::Hold solving) {
                auto solver = std::make_unique<gestures::Resolver>(solving->drag->settings, document.RuntimeSerialNumber());
                return solver->configured().transform([&] {
                    overlay.gesture = Solving{.held = std::move(solving), .solver = std::move(solver), .defined = list.defined, .axis = axis, .down = pointer};
                    std::ranges::for_each(values::borrowed(overlay.canvas.get()), [&](Canvas& canvas) {
                        canvas.SetCursor(NSCursor.closedHandCursor);
                        canvas.capture_mouse(document);
                    });
                });
            });
        };
        const auto drag = [&] { return run(overlay, mouse, Dragging{.defined = list.defined, .list = target.list, .part = target.part}, now); };
        const auto away = [&] {
            return list.evaluation(viewport.RuntimeSerialNumber())
                .transform([&](scene::Evaluation& evaluation) { return scene::faces_eye(scene::Reader{list, evaluation, target.part}); })
                .value_or(false);
        };
        const auto enter = [&] { return values::require(enter_value(overlay, document, target, std::nullopt, now), values::Rhino_error::declined); };
        const auto begin = [&] {
            switch (part.input.kind) {
            case rhino_input_kind_passive:
                return std::expected<void, values::Rhino_error>{};
            case rhino_input_kind_press:
            case rhino_input_kind_choose:
                return press();
            case rhino_input_kind_hold:
                return magic_enum::enum_flags_test(part.flags, rhino_part_flags_transverse) ? press() : axis ? solve() : away() ? enter() : document.InGet() != nullptr ? solve() : drag();
            case rhino_input_kind_enclose:
            case rhino_input_kind_carry:
                return drag();
            }
            __builtin_verbose_trap("hosts", "input kind outside rhino_input_kind");
        };
        const auto raise_secondary = [&] {
            return part.secondary.count == 0U ? std::expected<void, values::Rhino_error>{} : raise(overlay, {.defined = list.defined, .list = target.list, .edit = part.secondary.first}, now);
        };
        const auto primary = [&] {
            auto fields = overlay.fields(target);
            const ON_3dPoint at{ON_2dPoint{pointer.at}};
            const auto field = std::ranges::find_if(fields, [&](const Indexed_field& value) { return value.field.box.IsPointIn(at); });
            return field == fields.end() ? begin() : values::require(enter_value(overlay, document, target, std::nullopt, now, *field), values::Rhino_error::declined);
        };
        return secondary ? raise_secondary() : resets ? reset() : primary();
    };
    const auto target = [&] { return acceptable ? vacate(overlay, now).transform([&hit] { return hit; }).value_or(std::nullopt) : std::nullopt; };
    std::ranges::for_each(target(), [&](const Pointer_hit& picked) {
        const Part part = picked.target;
        std::ranges::for_each(overlay.part_of(part), [&](const Held_row<rhino_part>& held) {
            return values::require(held.list->current(picked.defined), values::Rhino_error::declined).and_then([&] {
                take_focus(overlay, document, part, CRhinoUserInterfaceObject::FocusReason::Pointer, now);
                const bool unchanged = overlay.list_of(part.list) == held.list && held.list->current(picked.defined);
                return values::require(unchanged, values::Rhino_error::declined).and_then([&] { return act(part, held); });
            });
        });
    });
}

auto handle_mouse_move(Overlay& overlay, Hover_state& hovered, const CRhinoMouseEventArgs& mouse, const Pointer_position& pointer, std::optional<Pointer_hit> hit, scene::Clock::time_point now)
    -> std::optional<Hover> {
    const bool outside = overlay.gesture.visit(values::Overloaded{
        [&](const Pressing& held) { return held.viewport != pointer.viewport; }, [](const values::One_of<std::monostate, Waiting, Running, Solving, Stepping> auto&) { return false; }
    });
    outside ? abandon(overlay, overlay.gesture, now) : skip();
    const auto directed = [&](const Pressing& held) -> std::optional<Solving> {
        const auto list = overlay.list_of(held.part.list);
        const auto* viewport = mouse.Viewport();
        const auto frame = viewport && mouse.Document() && list && held.viewport == pointer.viewport && held.current(*list) ? list->evaluation(pointer.viewport) : std::nullopt;
        const ON_2dVector travel = ON_2dPoint{pointer.device} - held.down.screen;
        const bool transverse = frame && magic_enum::enum_flags_test(list->rows->parts[held.part.part].flags, rhino_part_flags_transverse);
        const double threshold = frame.transform([](const scene::Evaluation& view) { return RhinoApp().AppSettings().MouseSettings().m_mouse_move_grip_tol * view.dpi; }).value_or(0.0);
        const auto begin = [&] -> std::optional<Solving> {
            const rhino_part& row = list->rows->parts[held.part.part];
            const ON_Xform model = frame->screen * frame->placements[held.part.part].frame.sized;
            const ON_2dPoint origin{model * ON_3dPoint::Origin};
            const auto projection = [&](const ON_3dVector& axis) { return travel * (ON_2dPoint{model * (ON_3dPoint::Origin + axis)} - origin).UnitVector(); };
            const double along = projection(ON_3dVector::YAxis);
            const std::uint32_t target = std::fabs(along) > std::fabs(projection(ON_3dVector::XAxis)) ? (along < 0.0 ? row.negative_y : row.positive_y) : held.part.part;
            const ON_3dPoint anchor = frame->placements[target].frame.origin;
            const auto start = target == held.part.part ? std::expected<gestures::Pointer, values::Rhino_error>{held.down} : gestures::pointer_at(*viewport, anchor, std::nullopt, now);
            auto chosen = start.and_then([&](const gestures::Pointer& place) {
                return gestures::press(list, target, *viewport, place, mouse.Document()->RuntimeSerialNumber()).and_then([&](gestures::Hold drag) {
                    auto solver = std::make_unique<gestures::Resolver>(drag->drag->settings, drag->document);
                    return solver->configured().transform([&] {
                        return Solving{
                            .held = std::move(drag),
                            .solver = std::move(solver),
                            .defined = held.defined,
                            .offset = place.screen - held.down.screen,
                            .grabbed = target == held.part.part ? std::nullopt : std::optional{held.down.point},
                            .down = pointer,
                            .moved = true
                        };
                    });
                });
            });
            return chosen ? std::optional{std::move(*chosen)} : std::nullopt;
        };
        return transverse && travel.Length() > threshold ? begin() : std::nullopt;
    };
    std::ranges::for_each(held_as<Pressing>(overlay.gesture).and_then(directed), [&](Solving& held) { overlay.gesture = std::move(held); });
    return overlay.gesture.visit<std::optional<Hover>>(values::Overloaded{
        [&](Solving& solving) {
            const bool moves = solving.moved || solving.down.viewport != pointer.viewport || dragged_from(solving.down, pointer);
            solving.moved = moves;
            return (moves ? solve(solving, mouse, pointer, now) : std::expected<ON_Xform, values::Rhino_error>{std::unexpected{values::Rhino_error::declined}})
                .transform([&](const ON_Xform& xform) {
                    solving.sampled = true;
                    solving.solver->preview(xform);
                    scene::redraw(*solving.held->list);
                    return std::optional<Hover>{};
                })
                .value_or(std::nullopt);
        },
        [&](const values::One_of<std::monostate, Waiting, Running, Pressing, Stepping> auto&) { return hover_in(overlay, hovered, hit, now); }
    });
}

auto handle_mouse_up(Overlay& overlay, const CRhinoMouseEventArgs& mouse, const Pointer_position& pointer, std::optional<Pointer_hit> hit, scene::Clock::time_point now) -> void {
    const bool primary = is_primary(mouse);
    auto solved = primary ? extract<Solving>(overlay.gesture) : std::nullopt;
    const auto pressed = primary ? extract<Pressing>(overlay.gesture) : std::nullopt;
    std::ranges::for_each(solved, [&](Solving& solving) {
        const auto keep = [&] {
            const bool resolved = solve(solving, mouse, pointer, now).has_value();
            return values::require(resolved || solving.sampled, values::Rhino_error::declined).and_then([&] {
                solving.solver.reset();
                return commit(overlay, std::move(solving.held), now);
            });
        };
        const auto release_in_place = [&] {
            const auto list = solving.held->list;
            const Part part{.list = list->handle, .part = solving.held->drag->part};
            solving.solver.reset();
            gestures::dismiss(std::move(solving.held), now);
            const bool still_hit = hit && hit->target == part && hit->defined == solving.defined && list->current(solving.defined);
            return values::require(still_hit, values::Rhino_error::declined).and_then([&] { return click(overlay, part, values::borrowed(mouse.Document()), now); });
        };
        return solving.moved || solving.down.viewport != pointer.viewport || dragged_from(solving.down, pointer) ? keep() : release_in_place();
    });
    std::ranges::for_each(pressed, [&](const Pressing& held) {
        const auto list = overlay.list_of(held.part.list);
        const bool armed = list && held.current(*list);
        release(overlay, held, now);
        const bool released = armed && list->current(held.defined) && pointer.viewport == held.viewport && hit && hit->target == held.part && hit->defined == held.defined;
        const rhino_input input = released ? list->rows->parts[held.part.part].input : rhino_input{};
        const auto perform = [&] {
            switch (input.kind) {
            case rhino_input_kind_press: {
                const auto primitives = list->rows->parts[held.part.part].primitives;
                const auto image = primitives.count == 1U ? scene::as<rhino_image>(list->rows->primitives[primitives.first]) : std::nullopt;
                const auto point = image.and_then([&](const rhino_image& shown) {
                    return list->evaluation(pointer.viewport).transform([&](scene::Evaluation& frame) {
                        const scene::Reader reader{*list, frame, held.part.part};
                        const ON_Xform transform = ON_Xform::DiagonalTransformation(frame.dpi, frame.dpi, 1.0) * frame.screen * reader.placement().frame.sized;
                        const auto box = scene::image_box_of(reader, shown, transform);
                        return ON_3dPoint{
                            ON_Interval{box.m_min.x, box.m_max.x}.NormalizedParameterAt(double{pointer.device.x}),
                            ON_Interval{box.m_min.y, box.m_max.y}.NormalizedParameterAt(double{pointer.device.y}),
                            0.0
                        };
                    });
                });
                const ON_3dPoint station = image ? point.value_or(ON_3dPoint::Origin) : hit->station;
                return raise(overlay, {.defined = held.defined, .list = held.part.list, .edit = input.edit, .point = station}, now);
            }
            case rhino_input_kind_choose:
                return commit(overlay, mouse, held.part.list, held.part.part, input.component, input.choice, now);
            case rhino_input_kind_hold:
                return click(overlay, held.part, values::borrowed(mouse.Document()), now);
            case rhino_input_kind_passive:
            case rhino_input_kind_enclose:
            case rhino_input_kind_carry:
                return std::expected<void, values::Rhino_error>{};
            }
            __builtin_verbose_trap("hosts", "input kind outside rhino_input_kind");
        };
        return perform();
    });
}

auto handle_double_click(Overlay& overlay, const CRhinoMouseEventArgs& mouse, Part hit, scene::Clock::time_point now) -> bool {
    return is_primary(mouse) && values::borrowed(mouse.Document()).transform([&](CRhinoDoc& document) { return enter_value(overlay, document, hit, std::nullopt, now); }).value_or(false);
}

auto step_scroll(Overlay& overlay, const CRhinoMouseEventArgs& mouse, std::optional<Part> pointed, const Scroll& scroll, scene::Clock::time_point now) -> void {
    const CRhinoDoc* const document = mouse.Document();
    const CRhinoViewport* const viewport = mouse.Viewport();
    const bool cancelled = scroll.phase == Scroll_phase::cancelled;
    const bool ended = scroll.phase == Scroll_phase::ended;
    const auto finish = [&] -> std::expected<void, values::Rhino_error> {
        auto previous = extract<Stepping>(overlay.gesture);
        return previous ? commit_steps(overlay, std::move(*previous), now) : std::expected<void, values::Rhino_error>{};
    };
    const auto stepping = [&overlay] { return held_as<Stepping>(overlay.gesture); };
    const unsigned int serial = viewport != nullptr ? viewport->RuntimeSerialNumber() : 0U;
    const bool across = stepping().transform([&](const Stepping& held) { return held.viewport != serial; }).value_or(false);
    const auto cancel = [&] {
        auto previous = extract<Stepping>(overlay.gesture);
        previous.reset();
    };
    const auto same =
        scroll.phase == Scroll_phase::changed || ended
            ? stepping().and_then([](const Stepping& held) { return held.held->part().transform([&](std::uint32_t part) { return Part{.list = held.held->list->handle, .part = part}; }); })
            : std::nullopt;
    const auto chosen = same.or_else([&] { return pointed; });
    const auto shown = document != nullptr && viewport != nullptr ? chosen.and_then([&](Part part) {
        return overlay.part_of(part).and_then([&](Held_row<rhino_part> held) -> std::optional<Held_row<rhino_part>> {
            return eligible(*held.list, part.part) && scene::belongs_to(held.row, viewport->ViewportId()) ? std::optional{std::move(held)} : std::nullopt;
        });
    })
                                                                  : std::nullopt;
    const auto advance = [&](const std::shared_ptr<scene::List>& list, Part target, std::uint32_t component) -> std::expected<void, values::Rhino_error> {
        const auto definition = list->defined;
        const auto resume = [&](Stepping& current) {
            const bool continues = scroll.phase != Scroll_phase::began && current.held->list == list && current.held->part() == target.part;
            return values::borrowed(continues ? &current : nullptr);
        };
        const auto begin = [&] {
            return finish()
                .and_then([&] { return vacate(overlay, now); })
                .and_then([&] { return values::require(list->current(definition), values::Rhino_error::declined); })
                .and_then([&] { return gestures::press(list, target.part, *viewport, gestures::pointer_of(mouse, mouse.MousePosition3d(), now), document->RuntimeSerialNumber()); })
                .transform([&](gestures::Hold pressed) { overlay.gesture = Stepping{.held = std::move(pressed), .viewport = serial}; });
        };
        const auto move = [&](Stepping& current) {
            const auto increments = [&](double span) { return scroll.distance / span * gestures::increments_across(*list, component); };
            const double travelled = current.steps + (scroll.precise ? scene::span_of(*list, *viewport, target.part).transform(increments).value_or(0.0) : scroll.distance);
            const double whole = std::trunc(travelled);
            const bool stepped = std::fabs(whole) > 0.0;
            current.steps = travelled - whole;
            const auto moved = stepped ? gestures::apply_move(*current.held, component, gestures::step_value(*list, component, list->values[component].current, whole), now)
                                       : std::expected<void, values::Rhino_error>{};
            current.moved = current.moved || (stepped && moved.has_value());
            return moved
                .or_else([&](values::Rhino_error refusal) -> std::expected<void, values::Rhino_error> {
                    cancel();
                    return std::unexpected{refusal};
                })
                .and_then([&] {
                    stepped ? scene::redraw(*list) : skip();
                    return ended || (stepped && scroll.phase == Scroll_phase::unphased) ? finish() : std::expected<void, values::Rhino_error>{};
                });
        };
        const auto resumed = stepping().and_then(resume);
        return resumed ? move(*resumed) : ended ? finish() : begin().and_then([&] { return move(*stepping()); });
    };
    const auto stop = [&] { return ended ? finish() : std::expected<void, values::Rhino_error>{}; };
    const auto settle = [&] {
        const auto moved = shown && shown->row.get().scroll.count != 0U ? advance(shown->list, *chosen, shown->row.get().scroll.first) : stop();
        const auto redraw = [&] { scene::redraw(*shown->list); };
        !moved&& shown ? redraw() : skip();
    };
    cancelled || across ? cancel() : settle();
}

auto handle_run_command(Overlay& overlay, scene::Scene& display, CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, scene::Clock::time_point now) -> std::optional<CRhinoCommand::result> {
    return extract<Waiting>(overlay.gesture, Running{}).transform([&](Waiting waiting) {
        const auto finish = boost::scope::make_scope_exit([&overlay] noexcept { overlay.gesture = std::monostate{}; });
        const auto& dragging = waiting.drag;
        const auto list = overlay.list_of(dragging.list);
        const auto dragged = list && list->current(dragging.defined) ? gestures::drag(display, list, dragging.part, document, mouse, now) : std::optional{CRhinoCommand::nothing};
        return dragged ? *dragged : gestures::result_of(click(overlay, Part{.list = dragging.list, .part = dragging.part}, document, now));
    });
}

auto handle_key(Overlay& overlay, CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, const Key_stroke& stroke, scene::Clock::time_point now) -> bool {
    const ON_UUID viewport = values::borrowed(mouse.Viewport()).transform([](const CRhinoViewport& event_view) { return event_view.ViewportId(); }).value_or(ON_nil_uuid);
    const auto menu_item = [&](Part part) {
        return overlay.part_of(part).transform([](const Held_row<rhino_part>& row) { return magic_enum::enum_flags_test(row.row.get().flags, rhino_part_flags_menu); }).value_or(false);
    };
    const auto stops = stroke.navigation ? stops_of(overlay, viewport) : std::vector<Part>{};
    const auto menu = stops | std::views::filter(menu_item) | std::ranges::to<std::vector>();
    const bool activate =
        stroke.navigation
            .transform([](const Key& key) { return key.visit(values::Overloaded{[](Activate) { return true; }, [](const values::One_of<Cancel, Traverse, Adjust> auto&) { return false; }}); })
            .value_or(false);
    const auto pointed = [&] {
        const auto hovered = std::ranges::find_if(menu, [&](Part part) { return overlay.list_of(part.list)->interaction.hovered == part.part; });
        return hovered == menu.end() ? std::nullopt : std::optional{*hovered};
    };
    const auto focus = menu.empty() || (overlay.focus && std::ranges::contains(menu, *overlay.focus)) ? overlay.focus : activate ? pointed() : std::nullopt;
    const auto list = focus ? overlay.list_of(focus->list) : nullptr;
    const auto shown = [&] {
        return focus_view(*list, viewport, now).and_then([&](scene::Evaluation& view) { return takes_focus(*list, view, focus->part) ? std::optional<scene::Evaluation&>{view} : std::nullopt; });
    };
    const auto navigate = [&](Part part) { take_focus(overlay, document, part, CRhinoUserInterfaceObject::FocusReason::Navigation, now); };
    const auto released = [&] {
        overlay.canvas->release_keyboard_focus(document);
        return false;
    };
    const values::Overloaded perform{
        [](std::monostate) { return true; },
        [&](const Key_commit& change) {
            const Part part{.list = focus->list, .part = change.part};
            part == *focus ? skip() : navigate(part);
            return commit(overlay, mouse, part.list, part.part, change.component, change.value, now).has_value();
        },
        [&](const Raised& raised) { return raise(overlay, raised, now).has_value(); }
    };
    const values::Overloaded keyed{
        [&](Cancel) {
            const auto reverted = [&] {
                abandon(overlay, overlay.gesture, now);
                return true;
            };
            const auto close = [&] {
                return dismissal_of(overlay, viewport)
                           .or_else([&] { return dismissal_of(overlay, active_viewport(document)); })
                           .transform([&](const Raised& closed) { return raise(overlay, closed, now).has_value(); })
                           .value_or(false)
                       || released();
            };
            return stage_of(overlay.gesture) == Stage::held ? reverted() : close();
        },
        [&](Traverse traverse) {
            const auto next = next_of(std::views::all(stops), focus, traverse.direction);
            std::ranges::for_each(next, navigate);
            return next || overlay.canvas->MoveKeyboardFocusToSibling(traverse.direction == Direction::forward, &document) || !released();
        },
        [&](Activate change) {
            const std::uint32_t part = focus->part;
            const auto act = [&] {
                const rhino_part& row = list->rows->parts[part];
                return row.input.kind == rhino_input_kind_hold ? (change.space ? click(overlay, *focus, document, now).has_value() : enter_value(overlay, document, *focus, std::nullopt, now))
                                                               : key_action_of(*list, part, change).transform([&](const Key_action& action) { return action.visit(perform); }).value_or(false);
            };
            return (!menu.empty() || overlay.navigated()) && shown() && act();
        },
        [&](Adjust change) {
            const std::uint32_t part = focus->part;
            const auto action = shown().and_then([&](scene::Evaluation& view) { return key_action_of(*list, view, part, change); });
            const auto defined = list->defined;
            return action && (!vacate(overlay, now) || !list->current(defined) || action->visit(perform));
        }
    };
    const auto choose = [&](const Key& key) {
        const auto turn = [&](Direction direction) {
            const auto entries = std::views::all(menu);
            const auto next = next_of(entries, focus, direction).or_else([&] { return next_of(entries, std::nullopt, direction); });
            std::ranges::for_each(next, navigate);
            return next.has_value();
        };
        return key.visit(values::Overloaded{
            [&](Traverse traversal) { return menu.empty() ? keyed(traversal) : turn(traversal.direction); },
            [&](Adjust arrow) { return menu.empty() ? list != nullptr && keyed(arrow) : turn(arrow.direction); },
            [&](Activate press) { return list != nullptr && keyed(press); },
            [&](Cancel cancel) { return keyed(cancel); }
        });
    };
    return overlay.canvas != nullptr && stroke.navigation && choose(*stroke.navigation);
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
            return std::ranges::fold_left(overlay.lists(), ON_UNSET_POSITIVE_VALUE, [&](double nearest, const std::shared_ptr<scene::List>& list) {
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
