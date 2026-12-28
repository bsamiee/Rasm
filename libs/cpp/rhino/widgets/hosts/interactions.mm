#include "interactions.hpp"

#import <AppKit/NSAccessibility.h>
#import <AppKit/NSApplication.h>
#import <AppKit/NSCursor.h>
#import <AppKit/NSEvent.h>
#import <AppKit/NSWindow.h>
#import <Foundation/NSString.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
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

#include "attachments.hpp"
#include "overlay.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/callbacks.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/identities.h"
#include "rhino/values/identities.hpp"
#include "rhino/viewport/captures.hpp"
#include "rhino/viewport/displays.hpp"
#include "rhino/viewport/views.hpp"
#include "rhino/widgets/drawing/evaluations.hpp"
#include "rhino/widgets/drawing/formats.hpp"
#include "rhino/widgets/drawing/model.hpp"
#include "rhino/widgets/drawing/projections.hpp"
#include "rhino/widgets/interaction/solvers.hpp"
#include "rhino/widgets/interaction/transforms.hpp"
#include "rhino/widgets/lists.h"

namespace rhino::widgets::hosts {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto chord_modifiers = NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagCommand;

// --- [TYPES] ---------------------------------------------------------------------------

struct Change {
    Held_part target;
    std::uint32_t component;
    double value;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PARTS]

auto eligible(const drawing::List& list, std::uint32_t part) -> bool {
    return part < list.rows->parts.size() && list.rows->parts[part].input.kind != rhino_input_kind_passive && !drawing::is_disabled(list, part)
           && !magic_enum::enum_flags_test(list.rows->presence, rhino_presence_flags_hidden) && !list.marked[part].hidden;
}

auto dismissal_of(const Overlay& overlay, const ON_UUID& viewport) -> std::optional<Held_part> {
    const auto is_dismissal = [&](const rhino_part& part) { return drawing::menu_backdrop(part) && drawing::belongs_to(part, viewport); };
    auto dismissals = overlay.lists() | std::views::transform([&](const std::shared_ptr<drawing::List>& shown) {
        const auto& parts = shown->rows->parts;
        const auto back = std::ranges::find_last_if(parts, is_dismissal);
        return back.empty() ? std::nullopt : Held_part::at(shown, static_cast<std::uint32_t>(back.begin() - parts.begin()));
    }) | std::views::join;
    const auto first = dismissals.begin();
    return first == dismissals.end() ? std::nullopt : std::optional{*first};
}

auto focus_view(drawing::List& list, std::optional<const CRhinoViewport&> viewport) -> std::optional<drawing::Evaluation&> {
    return viewport.and_then([&](const CRhinoViewport& view) {
        const auto current = drawing::screen_pipeline_of(view).and_then(drawing::view_of);
        return list.evaluation(view.RuntimeSerialNumber()).and_then([&](drawing::Evaluation& evaluation) {
            const bool exact = current && evaluation.published && evaluation.published->defined == list.defined && evaluation.view.matches(*current);
            return values::borrowed(exact ? &evaluation : nullptr);
        });
    });
}

auto takes_focus(const drawing::List& list, drawing::Evaluation& view, std::uint32_t part) -> bool { return eligible(list, part) && drawing::is_selected(drawing::Reader{list, view, part}, {}); }

auto choices_of(const drawing::List& list, drawing::Evaluation& view, std::uint32_t component) {
    return drawing::indices_of(list.rows->parts) | std::views::filter([&list, &view, component](std::uint32_t part) {
        const rhino_input& input = list.rows->parts[part].input;
        return input.kind == rhino_input_kind_choose && input.component == component && takes_focus(list, view, part);
    });
}

auto stops_in(const Overlay& overlay, std::optional<const CRhinoViewport&> viewport, const std::optional<Held_part>& menu, std::optional<drawing::Clock::time_point> offline = {})
    -> std::vector<Part> {
    const auto stops = [viewport, offline, &menu](std::shared_ptr<drawing::List> list) {
        const auto view = focus_view(*list, viewport).or_else([&] { return offline.transform([&](auto now) -> drawing::Evaluation& { return drawing::viewless(*list, now); }); });
        const auto offered = [list, view, &menu](std::uint32_t part) {
            const auto& parts = list->rows->parts;
            const rhino_input& input = parts[part].input;
            const auto selected = [&] {
                auto choices = choices_of(*list, *view, input.component);
                const auto chosen = std::ranges::find_if(choices, [&](std::uint32_t choice) { return drawing::equal(list->values[input.component].current, parts[choice].input.choice); });
                return part == *(chosen == choices.end() ? choices.begin() : chosen);
            };
            const bool in_menu = !menu || (list == menu->list && part > menu->index && magic_enum::enum_flags_test(parts[part].flags, rhino_part_flags_menu));
            return view && in_menu && takes_focus(*list, *view, part) && (input.kind != rhino_input_kind_choose || selected());
        };
        return drawing::indices_of(list->rows->parts) | std::views::filter(offered) | std::views::transform([handle = list->handle](std::uint32_t part) { return Part{.list = handle, .part = part}; });
    };
    return overlay.lists() | std::views::transform(stops) | std::views::join | std::ranges::to<std::vector>();
}

}

auto stops_of(const Overlay& overlay, const CRhinoViewport& viewport) -> std::vector<Part> {
    return overlay.shows(viewport) ? stops_in(overlay, viewport, dismissal_of(overlay, viewport.ViewportId())) : std::vector<Part>{};
}

auto stops_of(const Overlay& overlay, const ON_UUID& id) -> std::vector<Part> {
    return ON_UuidIsNil(id) ? stops_in(overlay, {}, {}, overlay.last_at)
                            : viewport::resolve_viewport(overlay.binding.document, std::bit_cast<rhino_uuid>(id))
                                  .transform([&](const CRhinoViewport& port) { return stops_of(overlay, port); })
                                  .value_or(std::vector<Part>{});
}

// --- [INPUT]

namespace {

auto single_character(NSString* _Nullable text) -> std::optional<unsigned int> { return text.length == 1U ? std::optional<unsigned int>{[text characterAtIndex:0]} : std::nullopt; }

auto is_named_key(unsigned int key) -> bool {
    return key == VK_ESCAPE || key == NSTabCharacter || key == NSBackTabCharacter || key == NSCarriageReturnCharacter || key == NSEnterCharacter || key == NSNewlineCharacter
           || key == NSDeleteCharacter || (key >= NSUpArrowFunctionKey && key <= NSModeSwitchFunctionKey);
}

auto key_of(unsigned int key, unsigned int flags, Key_delivery delivery) -> std::optional<Key> {
    const bool tab = key == NSTabCharacter || key == NSBackTabCharacter;
    const bool enter = key == NSCarriageReturnCharacter || key == NSEnterCharacter || key == NSNewlineCharacter;
    const bool vertical = key == NSUpArrowFunctionKey || key == NSDownArrowFunctionKey;
    const bool horizontal = key == NSLeftArrowFunctionKey || key == NSRightArrowFunctionKey;
    const auto adjustment = [&] {
        const double gear = interaction::gear_of(flags);
        return Key{Adjust{
            .steps = key == NSUpArrowFunctionKey || key == NSRightArrowFunctionKey ? gear : -gear,
            .direction = key == NSUpArrowFunctionKey || key == NSLeftArrowFunctionKey ? Direction::backward : Direction::forward
        }};
    };
    return tab                                                             ? std::optional<Key>{(flags & NSEventModifierFlagShift) != 0U ? Direction::backward : Direction::forward}
           : enter                                                         ? std::optional<Key>{Activation::edit}
           : key == ' '                                                    ? std::optional<Key>{Activation::invoke}
           : key == VK_ESCAPE                                              ? std::optional<Key>{Cancel{}}
           : vertical || (horizontal && delivery != Key_delivery::editing) ? std::optional{adjustment()}
                                                                           : std::nullopt;
}

}

auto key_stroke_of(Key_delivery delivery, unsigned int received, unsigned int flags, NSEvent* _Nullable event) -> Key_stroke {
    const bool native = event != nil && event.type == NSEventTypeKeyDown;
    const auto native_character = native ? single_character(event.characters) : std::nullopt;
    const bool key_down = delivery != Key_delivery::character;
    const bool backtab = received == NSBackTabCharacter || native_character == NSBackTabCharacter;
    const bool from_event = native && (key_down || native_character == received || backtab);
    const unsigned int character = key_down ? native_character.value_or(received) : received;
    const auto modifiers =
        static_cast<std::uint32_t>((from_event ? event.modifierFlags : flags) & (chord_modifiers | NSEventModifierFlagShift)) | (backtab ? static_cast<std::uint32_t>(NSEventModifierFlagShift) : 0U);
    const auto unmodified = from_event && modifiers != 0U ? single_character([event charactersByApplyingModifiers:0]) : std::nullopt;
    const bool control_alias = (modifiers & NSEventModifierFlagControl) != 0U && (character < ' ' || character == NSDeleteCharacter) && unmodified && !is_named_key(*unmodified);
    const unsigned int key = control_alias ? *unmodified : character;
    const bool navigation = delivery == Key_delivery::editing || ((modifiers & NSEventModifierFlagCommand) == 0U && (is_named_key(unmodified.value_or(key)) || key == ' '));
    const bool typed = !key_down && received != 0U && (modifiers & chord_modifiers) == 0U;
    return {
        .event = from_event ? event : nil, .typed = typed ? std::optional{static_cast<wchar_t>(received)} : std::nullopt, .navigation = navigation ? key_of(key, modifiers, delivery) : std::nullopt
    };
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

// --- [POINTERS]

namespace {

auto sliding(const ON_2dVector& along) -> NSCursor* _Nullable {
    constexpr std::array positions{NSCursorFrameResizePositionRight, NSCursorFrameResizePositionTopRight, NSCursorFrameResizePositionTop, NSCursorFrameResizePositionTopLeft};
    const double turn = std::atan2(-along.y, along.x) / std::numbers::pi;
    const auto nearest = static_cast<std::size_t>(std::lround((turn - std::floor(turn)) * static_cast<double>(positions.size()))) % positions.size();
    return along.IsZero() ? NSCursor.openHandCursor : [NSCursor frameResizeCursorFromPosition:positions[nearest] inDirections:NSCursorFrameResizeDirectionsAll];
}

auto center_of(const CRhinoViewport& viewport) -> std::optional<ON_2iPoint> {
    ON_4iRect port{};
    return viewport.VP().GetScreenPort(&port.left, &port.right, &port.bottom, &port.top) ? std::optional{port.CenterPoint()} : std::nullopt;
}

}

auto viewport_for(const Overlay& overlay, unsigned int document) -> std::optional<CRhinoViewport&> {
    const auto shown = [&](CRhinoViewport& view) { return values::borrowed(covers(document, view) && overlay.shows(view) ? &view : nullptr); };
    const auto at = [&](unsigned int serial) { return viewport::viewport_of(serial).and_then(shown); };
    const auto authority = overlay.gesture.authority();
    const auto editor = values::borrowed(overlay.entry.get()).transform(&CRhinoUserInterfaceObject::IsBoundToViewport).value_or(0U);
    const unsigned int captured = authority ? authority->contact.origin.viewport_serial : 0U;
    const auto focused = overlay.focus ? overlay.focus_viewport : 0U;
    const unsigned int fixed = editor != 0U ? editor : captured != 0U ? captured : focused != 0U ? focused : overlay.binding.viewport;
    const auto pointed = [&] { return overlay.pointer.transform(&Pointer_position::viewport).and_then(at); };
    const auto active = [&] {
        const auto serial = document == CRhinoDoc::NullRuntimeSerialNumber ? overlay.binding.document : document;
        return values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(serial == CRhinoDoc::NullRuntimeSerialNumber ? CRhinoDoc::ModelessUserInterfaceDocSerialNumber() : serial))
            .and_then([](const CRhinoDoc& doc) { return values::borrowed(doc.ActiveView()); })
            .and_then([&shown](CRhinoView& view) { return shown(view.ActiveViewport()); });
    };
    return fixed != 0U ? at(fixed) : pointed().or_else(active);
}

auto mouse_at(const Overlay& overlay, unsigned int document) -> std::optional<CRhinoMouseEventArgs> {
    return viewport_for(overlay, document).transform([&](CRhinoViewport& viewport) {
        const bool same_viewport = overlay.pointer && overlay.pointer->viewport == viewport.RuntimeSerialNumber();
        const ON_2iPoint at = same_viewport ? ON_2iPoint{ON_Round(static_cast<double>(overlay.pointer->device.x)), ON_Round(static_cast<double>(overlay.pointer->device.y))}
                                            : center_of(viewport).value_or(ON_2iPoint::Origin);
        return CRhinoMouseEventArgs{at.x, at.y, CRhinoMouseCallback::no_mouse_button, &viewport};
    });
}

auto locate_in(const Overlay& overlay, const CRhinoViewport& viewport, ON_2dPoint pixel, drawing::Clock::time_point now) -> std::optional<Pointer_hit> {
    struct Located : drawing::Hit {
        Part_reference target;
    };

    const auto live = [&](const std::shared_ptr<drawing::List>& list) { return magic_enum::enum_flags_test(drawing::presentation(*list, viewport).flags, rhino_display_presentation_flags_live); };
    return drawing::nearest_of(overlay.lists() | std::views::filter(live), [&](const std::shared_ptr<drawing::List>& list) {
        const auto definition = list->defined;
        const auto picked = waits(overlay, *list, viewport) ? std::nullopt : drawing::pick_published(*list, viewport, pixel, {.responsive = true}, now);
        return picked.and_then([&](drawing::Hit hit) {
            const Part_reference target{.at = {.list = list->handle, .part = hit.part}, .defined = definition, .id = hit.identity};
            return target.index_in(*list).transform([&](std::uint32_t part) {
                hit.part = part;
                return Located{hit, {.at = {.list = list->handle, .part = part}, .defined = list->defined, .id = hit.identity}};
            });
        });
    }).transform([](const Located& located) {
        const auto world = located.source || located.surface || !located.selection_point.IsValid() ? located.contact_world : std::optional{located.selection_point};
        return Pointer_hit{.target = located.target, .station = located.selection_point, .surface = located.surface, .source = located.source, .world = world, .aperture = located.aperture};
    });
}

auto approach(const Overlay& overlay, const Pointer_position& pointer, drawing::Clock::time_point now) -> void {
    const drawing::Interaction::Pointer held{.viewport = pointer.viewport, .at = ON_2dPoint{pointer.device}};
    const auto active = viewport::viewport_of(pointer.viewport);
    std::ranges::for_each(overlay.lists(), [&](const std::shared_ptr<drawing::List>& list) {
        const auto near = [&] {
            return active.and_then([&](const CRhinoViewport& view) { return drawing::shown_in(*list, view, now); })
                .transform([&](drawing::Evaluation& evaluation) { return drawing::approached(*list, evaluation, held.at); })
                .value_or(false);
        };
        const auto& interaction = list->interaction;
        const bool pointing = interaction.hovered && !interaction.held() && list->rows->parts[*interaction.hovered].readout.count != 0U;
        const bool crossed = interaction.pointer && interaction.pointer->viewport != pointer.viewport;
        const bool changed = interaction.pointer != held && (list->rows->tracks_pointer || pointing || (!list->rows->nearby.empty() && (crossed || near())));
        list->interaction.pointer = held;
        const auto refresh = changed ? values::borrowed(list.get()) : std::nullopt;
        std::ranges::for_each(refresh, [](drawing::List& shown) static {
            ++shown.revision;
            drawing::redraw(shown);
        });
    });
}

namespace {

auto hover_over(Overlay& overlay, Hover_state& hovered, const std::optional<Pointer_hit>& hit, drawing::Clock::time_point now) -> std::optional<Hover> {
    const std::uint32_t held = interaction::modifiers();
    const auto active_serial = overlay.pointer.transform(&Pointer_position::viewport).value_or(0U);
    const auto former = hovered.target;
    std::ranges::for_each(overlay.lists(), [&](const std::shared_ptr<drawing::List>& list) {
        const auto part = hit && hit->part().list == list->handle ? hit->target.index_in(*list) : std::nullopt;
        const auto resumed = part.and_then([&](std::uint32_t index) {
            const bool readopted = former && former->target.at.list == list->handle && former->target.defined != list->defined && former->target.index_in(*list) == index
                                   && list->interaction.hovered == index && magic_enum::enum_flags_test(list->rows->presence, rhino_presence_flags_observe);
            return readopted ? std::optional{interaction::Event::in(rhino_display_event_kind_hovered, values::borrowed<const CRhinoViewport>(CRhinoViewport::FromRuntimeSerialNumber(active_serial)))}
                             : std::nullopt;
        });
        const auto station = part.and_then([&](std::uint32_t index) {
            const auto motions = drawing::drag_motions(*list->rows, index);
            return std::ranges::contains(motions, rhino_motion_kind_outward, &rhino_motion::kind) ? std::optional{hit->station} : std::nullopt;
        });
        interaction::interact(*list, now, [&](drawing::Interaction& next) {
            const bool owns = next.hover_viewport == active_serial || (former && former->target.at.list == list->handle && former->viewport == next.hover_viewport);
            const bool enters = part || owns || !next.hovered;
            next = drawing::Interaction{
                .pointer = enters && !overlay.pointer ? std::nullopt : next.pointer,
                .station = station.or_else([&next] { return next.station; }),
                .modifiers = enters ? held : next.modifiers,
                .hovered = enters ? part : next.hovered,
                .hover_viewport = enters ? part ? active_serial : 0U : next.hover_viewport,
                .focused = next.focused,
                .focus_viewport = next.focus_viewport,
                .pressed = next.pressed
            };
        });
        std::ranges::for_each(resumed, [&](const interaction::Event& event) { interaction::notify(*list, event); });
    });
    const auto found = hit.and_then([&overlay](const Pointer_hit& at) { return overlay.part_of(at.target); });
    const auto target = found.transform([&](const Held_part& row) { return Hover_target{.target = row.reference(), .viewport = active_serial, .adjustable = row.row().step.count != 0U}; });
    const auto previous = std::exchange(hovered.target, target);
    const auto look = [&](const Held_part& row) {
        const rhino_part& part = row.row();
        const auto pull = [&] {
            const auto axis = row.list->evaluation(active_serial).transform([&](drawing::Evaluation& evaluation) { return drawing::pull_of(drawing::Reader{*row.list, evaluation, row.index}); });
            return sliding(axis.value_or(ON_2dVector::ZeroVector));
        };
        const auto cursor = [&](rhino_input_kind kind) -> NSCursor* {
            switch (kind) {
            case rhino_input_kind_press:
            case rhino_input_kind_choose:
                return NSCursor.pointingHandCursor;
            case rhino_input_kind_hold:
                return pull();
            case rhino_input_kind_enclose:
                return NSCursor.crosshairCursor;
            case rhino_input_kind_carry:
                return NSCursor.dragCopyCursor;
            case rhino_input_kind_passive:
                return nil;
            }
            __builtin_verbose_trap("hosts", "input kind outside rhino_input_kind");
        };
        return Hover{.cursor = cursor(part.input.kind), .tooltip = part.tooltip.count != 0U ? drawing::text_of(*row.rows, part.tooltip) : ON_wString::EmptyString};
    };
    const auto focus_of = [&](const Hover_target& selected) { return std::tuple{overlay.part_of(selected.target).transform(&Held_part::part), selected.viewport, selected.adjustable}; };
    const auto typed_at = [&](CRhinoDoc& document, const ON_UUID& viewport) {
        const std::shared_ptr<const Overlays> shown = overlay.siblings.lock();
        const bool resting = document.InCommand() == 0 && document.InGet() == nullptr && stage_of(overlay.gesture) == Stage::idle && (shown == nullptr || !shown->typing()) && !overlay.navigated();
        const auto taken = resting && target && target->adjustable ? target : std::nullopt;
        const auto given_back = resting && !taken && !dismissal_of(overlay, viewport) ? values::borrowed(overlay.canvas.get()) : std::nullopt;
        std::ranges::for_each(taken, [&](const Hover_target& stepped) { take_focus(overlay, document, stepped.target.at, CRhinoUserInterfaceObject::FocusReason::Pointer, now, stepped.viewport); });
        std::ranges::for_each(given_back, [&document](Canvas& canvas) { canvas.release_keyboard_focus(document); });
    };
    const auto changed_focus = previous.transform(focus_of) != target.transform(focus_of) ? target.or_else([&] { return previous; }) : std::nullopt;
    const auto viewport = changed_focus.and_then([](const Hover_target& selected) { return viewport::viewport_of(selected.viewport); });
    std::ranges::for_each(viewport, [&](const CRhinoViewport& view) {
        const auto document = values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(view.DocumentRuntimeSerialNumber()));
        std::ranges::for_each(document, [&](CRhinoDoc& owning) { typed_at(owning, view.ViewportId()); });
    });
    const auto changed = previous != target ? std::optional{found.transform(look).value_or(Hover{})} : std::nullopt;
    return changed.and_then([&hovered](Hover next) { return std::exchange(hovered.appearance, next) == next ? std::nullopt : std::optional{std::move(next)}; });
}

}

auto hover_in(Overlay& overlay, Hover_state& hovered, std::optional<Pointer_hit> hit, drawing::Clock::time_point now) -> std::optional<Hover> {
    return overlay.navigated() || overlay.entry ? std::nullopt : hover_over(overlay, hovered, hit, now);
}

// --- [GESTURES]

namespace {

auto readout_of(const std::shared_ptr<drawing::List>& list, std::uint32_t part, const CRhinoDoc& document, unsigned int viewport, drawing::Clock::time_point now) -> std::optional<ON_wString> {
    return Held_part::at(list, part).transform([&](const Held_part& held) {
        const drawing::Reader reader{*held.list, drawing::viewless(*held.list, now), part};
        return std::ranges::fold_left(
            readout_words_of(reader, held.row().readout, 0U, document, drawing::format_space(viewport)) | std::views::transform(&drawing::Word::text), ON_wString{}, std::plus{});
    });
}

auto announce(const std::optional<ON_wString>& text) -> void {
    NSWindow* const main = NSApp.mainWindow;
    const auto spoken = main == nil ? std::nullopt : text.transform([](const ON_wString& message) { return (__bridge_transfer NSString*)message.ToAppleCFString(); });
    std::ranges::for_each(spoken | std::views::filter([](NSString* message) { return message.length != 0U; }), [main](NSString* message) {
        NSAccessibilityPostNotificationWithUserInfo(
            main,
            NSAccessibilityAnnouncementRequestedNotification,
            @{NSAccessibilityAnnouncementKey : message,
                NSAccessibilityPriorityKey : @(NSAccessibilityPriorityHigh)});
    });
}

auto pointer_at(const CRhinoViewport& viewport, const interaction::Pointer& pointer, std::optional<const Pointer_hit&> hit = {}) -> rhino_display_pointer {
    const auto image = hit.and_then(&Pointer_hit::source);
    auto observed = pointer;
    std::ranges::for_each(hit, [&](const Pointer_hit& picked) { observed.point = picked.world.value_or(image ? ON_3dPoint::UnsetPoint : pointer.point); });
    return interaction::pointer_contact(viewport, observed, pointer.device, pointer.dpi, image);
}

auto release(const Pressing& pressing, drawing::Clock::time_point now) -> void {
    std::ranges::for_each(pressing.current(), [&](std::uint32_t) { interaction::interact(*pressing.list, now, [](drawing::Interaction& next) { next.pressed.reset(); }); });
}

auto canceled(const drawing::List& list, const interaction::Authority& authority) -> void {
    interaction::notify(list,
        interaction::Event{
            .object = {.document = authority.document, .id = {}},
            .kind = rhino_display_event_kind_canceled,
            .viewport = std::bit_cast<ON_UUID>(authority.contact.sampled.viewport),
            .contact = authority.contact
        });
}

auto cancel(const std::shared_ptr<interaction::Authority>& authority, drawing::Clock::time_point now) -> void {
    const auto list = authority && authority->finish() ? authority->list.lock() : nullptr;
    std::ranges::for_each(values::borrowed(list.get()), [&](drawing::List& held) {
        canceled(held, *authority);
        drawing::settle(held, now);
    });
}

auto entry_for(const Overlay& overlay, const std::shared_ptr<interaction::Authority>& authority) -> std::optional<std::shared_ptr<Entry>> {
    return overlay.entry && overlay.entry->authority() == authority ? std::optional{overlay.entry} : std::nullopt;
}

auto commit_steps(const Overlay& overlay, Stepping stepping, drawing::Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    auto& edit = *stepping.state;
    auto held = std::move(edit.held);
    return edit.moved ? commit(overlay, std::move(held), now) : std::expected<void, values::Rhino_error>{};
}

auto admits(const Overlay& overlay, const Pointer_drag& drag, const CRhinoViewport& view) -> bool {
    const auto& active = *drag.held;
    const auto same_view = drag.down.viewport == view.RuntimeSerialNumber();
    const auto original = viewport::viewport_of(drag.down.viewport);
    const auto portable = drag.grabbed && !active.drag->pull && active.drag->settings.sets(rhino_drag_flags_portable);
    const auto retains_aperture = [&](const rhino_part& current) {
        return drag.aperture
            .transform([&](const drawing::Aperture_map& map) {
                const auto& captured = *active.drag->base.snapshot.rows;
                const auto& rows = *active.list->rows;
                const auto marker =
                    drawing::contains(captured.parts[active.drag->part].primitives, map.primitive) ? drawing::as<drawing::Aperture_marker>(captured.primitives[map.primitive]) : std::nullopt;
                const auto matches = [&](const drawing::Primitive& primitive) {
                    const auto candidate = drawing::as<drawing::Aperture_marker>(primitive);
                    return candidate && candidate->identity == marker->identity;
                };
                return marker && (&captured == &rows || (marker->identity != 0U && std::ranges::count_if(drawing::slice(rows.primitives, current.primitives), matches) == 1));
            })
            .value_or(true);
    };
    return active.authority->active() && active.document == view.DocumentRuntimeSerialNumber() && overlay.shows(view) && overlay.list_of(active.list->handle) == active.list
           && magic_enum::enum_flags_test(drawing::presentation(*active.list, view).flags, rhino_display_presentation_flags_live) && original && overlay.shows(*original)
           && (same_view || (portable && !drag.aperture))
           && active.part()
                  .transform([&](std::uint32_t part) {
                      const auto& row = active.list->rows->parts[part];
                      return eligible(*active.list, part) && row.input.kind == rhino_input_kind_hold && drawing::belongs_to(row, view.ViewportId()) && drawing::belongs_to(row, original->ViewportId())
                             && retains_aperture(row);
                  })
                  .value_or(false);
}

auto solve(Pointer_drag& solving, const CRhinoViewport& viewport, const CRhinoMouseEventArgs& mouse, const Pointer_position& position, drawing::Clock::time_point now, std::invocable auto owns)
    -> std::expected<ON_Xform, values::Rhino_error> {
    interaction::Holding& held = *solving.held;
    const auto& drag = *held.drag;
    return values::require(!solving.sampling && owns(), values::Rhino_error::declined).and_then([&] {
        solving.sampling = true;
        const auto done = boost::scope::make_scope_exit([&solving] noexcept { solving.sampling = false; });
        const auto observed = interaction::pointer_of(mouse, mouse.MousePosition3d(), now);
        auto observation = pointer_at(viewport, observed);
        const auto& origin = held.authority->contact.origin;
        const auto local = [&](const rhino_display_pointer& reading) -> std::optional<ON_2dPoint> {
            return (reading.flags & rhino_display_pointer_flags_device) != 0U ? std::optional{ON_2dPoint{reading.device.x, reading.device.y}} : std::nullopt;
        };
        const bool scaled = (origin.flags & rhino_display_pointer_flags_dpi) != 0U && (observation.flags & rhino_display_pointer_flags_dpi) != 0U;
        const double scale = scaled ? origin.dpi / observation.dpi : 1.0;
        const auto captured = local(observation).transform([&](ON_2dPoint device) { return ON_2dPoint{device.x * scale, device.y * scale}; });
        const auto scrub = [&](interaction::Pointer pointer) {
            const auto delta = captured.and_then([&](ON_2dPoint device) { return local(origin).transform([&](ON_2dPoint initial) { return device - initial; }); });
            pointer.screen = delta.transform([&](ON_2dVector movement) { return drag.screen + movement; }).value_or(observed.screen);
            return pointer;
        };
        const auto source = solving.aperture && position.viewport == solving.down.viewport ? captured.and_then([&](ON_2dPoint pixel) { return solving.aperture->at(pixel); }) : std::nullopt;
        std::ranges::for_each(source, [&](ON_2dPoint uv) {
            observation.source = {.x = uv.x, .y = uv.y};
            observation.flags = static_cast<rhino_display_pointer_flags>(observation.flags | rhino_display_pointer_flags_source);
        });
        const auto remap = [&](const ON_3dPoint& grabbed) -> std::optional<ON_2dVector> {
            ON_Xform screen;
            const auto projected = [&](const ON_Xform& transform) -> std::optional<ON_2dVector> {
                const auto anchor = drawing::screen_point(transform, drag.start);
                const auto contact = drawing::screen_point(transform, grabbed);
                return anchor && contact ? std::optional{*anchor - *contact} : std::nullopt;
            };
            return viewport.VP().GetXform(ON::world_cs, ON::screen_cs, screen) ? projected(screen) : std::nullopt;
        };
        const auto offset = position.viewport == solving.down.viewport ? std::optional{solving.offset} : solving.grabbed.and_then(remap);
        const auto read = drag.pull ? std::expected<interaction::Pointer, values::Rhino_error>{scrub(observed)}
                                    : values::present(offset, values::Rhino_error::missing).and_then([&](const ON_2dVector& shifted) { return solving.solver->at(mouse, shifted, now); });
        return read.and_then([&](const interaction::Pointer& sample) -> std::expected<ON_Xform, values::Rhino_error> {
            const auto previous = solving.accepted;
            const bool same = previous && previous->viewport == position.viewport && previous->pointer.same_input(sample);
            const auto apply = [&] -> std::expected<ON_Xform, values::Rhino_error> {
                held.observation = interaction::Pointer_observation{.at = now, .pointer = observation};
                const auto restore_observation = boost::scope::make_scope_exit([&held] noexcept { held.observation.reset(); });
                return interaction::apply_move(held, viewport, sample).and_then([&](const ON_Xform& transform) {
                    return values::require(owns(), values::Rhino_error::declined).transform([&] {
                        solving.accepted = Accepted_pointer{.pointer = sample, .transform = transform, .viewport = position.viewport};
                        return transform;
                    });
                });
            };
            return values::require(owns(), values::Rhino_error::declined).and_then([&] { return same ? std::expected<ON_Xform, values::Rhino_error>{previous->transform} : apply(); });
        });
    });
}

auto start_solving(const std::shared_ptr<drawing::List>& list,
    std::uint32_t part,
    const CRhinoViewport& viewport,
    const interaction::Pointer& at,
    const Pointer_position& down,
    const std::shared_ptr<interaction::Authority>& authority) -> std::expected<Solving, values::Rhino_error> {
    return interaction::press(list, part, at, viewport.DocumentRuntimeSerialNumber(), viewport, authority).and_then([&](interaction::Hold held) {
        auto solver = std::make_unique<interaction::Resolver>(held->drag->settings, held->document);
        return solver->configured().transform([&] { return Solving{std::make_shared<Pointer_drag>(Pointer_drag{.held = std::move(held), .solver = std::move(solver), .down = down})}; });
    });
}

auto choice_of(Held_part target) -> Change {
    const rhino_input input = target.row().input;
    return {.target = std::move(target), .component = input.component, .value = input.choice};
}

auto vacate(Overlay& overlay, drawing::Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    const auto edit = overlay.gesture.held<Stepping>();
    auto steps = edit && !edit->state->sampling ? overlay.gesture.take<Stepping>() : std::nullopt;
    abandon(overlay, now, stage_of(overlay.gesture) == Stage::held);
    return steps ? commit_steps(overlay, std::move(*steps), now) : values::require(stage_of(overlay.gesture) != Stage::commanded, values::Rhino_error::declined);
}

auto retains(const Overlay& overlay, const Held_part& held) -> bool { return held.list->current(held.defined) && overlay.list_of(held.list->handle) == held.list; }

auto press_value(const Held_part& target,
    std::uint32_t component,
    const CRhinoViewport& view,
    const interaction::Pointer& pointer,
    rhino_display_pointer origin,
    const std::shared_ptr<interaction::Authority>& capture = {}) -> std::expected<interaction::Hold, values::Rhino_error> {
    const auto document = view.DocumentRuntimeSerialNumber();
    const auto authority = capture ? capture : interaction::acquire(target.list, target.index, document, pointer.at, origin);
    auto press = drawing::drag_of(*target.rows, target.index) ? interaction::press(target.list, target.index, pointer, document, view, authority)
                                                              : interaction::press(target.list, std::array{component}, document, pointer.at, target.index, authority);
    return std::move(press).transform([&](interaction::Hold held) {
        held->viewport = view.ViewportId();
        return held;
    });
}

auto apply_change(
    Overlay& overlay, const CRhinoMouseEventArgs& mouse, const Change& change, drawing::Clock::time_point now, bool from_pointer = false, const std::shared_ptr<interaction::Authority>& capture = {})
    -> std::expected<void, values::Rhino_error> {
    const Held_part& target = change.target;
    const auto begin = [&](const CRhinoViewport& view) {
        const auto serial = view.RuntimeSerialNumber();
        const auto pointer = interaction::pointer_of(mouse, mouse.MousePosition3d(), now);
        return vacate(overlay, now).and_then([&] { return values::present(viewport::viewport_of(serial), values::Rhino_error::declined); }).and_then([&](const CRhinoViewport& current) {
            return values::require(retains(overlay, target) && overlay.shows(current), values::Rhino_error::declined).and_then([&] {
                return press_value(target, change.component, current, pointer, from_pointer ? pointer_at(current, pointer) : interaction::pointer_contact(current), capture);
            });
        });
    };
    return values::present(mouse.Viewport(), values::Rhino_error::declined)
        .and_then(begin)
        .and_then([&](interaction::Hold held) {
            held->authority->announce();
            return values::require(held->authority->active(), values::Rhino_error::declined)
                .and_then([&] { return interaction::apply_move(*held, change.component, change.value, now); })
                .and_then([&] { return commit(overlay, std::move(held), now); });
        })
        .or_else([&](values::Rhino_error refusal) -> std::expected<void, values::Rhino_error> {
            drawing::redraw(*target.list);
            return std::unexpected{refusal};
        });
}

auto run(Overlay& overlay,
    const Held_part& held,
    std::optional<const CRhinoViewport&> view,
    std::uint32_t edit,
    ON_3dPoint point,
    drawing::Clock::time_point now,
    std::optional<rhino_display_contact> contact = {}) -> std::expected<void, values::Rhino_error> {
    auto event = interaction::Event::in(rhino_display_event_kind_ran, view, point, edit, held.index);
    event.contact = contact.or_else([&] {
        return view.transform([&](const CRhinoViewport& current) {
            const auto observation = interaction::pointer_contact(current);
            return rhino_display_contact{
                .hold = 0U,
                .initiating_part = held.row().id,
                .editing_part = held.row().id,
                .captured_definition = held.defined,
                .definition = held.defined,
                .origin = observation,
                .sampled = observation,
                .part = held.index,
                .reserved = 0U
            };
        });
    });
    const auto origin = view.transform(serial_of);
    const auto still_shown = [&](const CRhinoViewport& current) { return overlay.shows(current) && drawing::belongs_to(held.row(), event.viewport); };
    const auto ready = contact && contact->hold != 0U ? values::require(stage_of(overlay.gesture) == Stage::idle, values::Rhino_error::declined) : vacate(overlay, now);
    return ready.and_then([&] {
        const bool scoped = origin.and_then([](unsigned int serial) { return viewport::viewport_of(serial); }).transform(still_shown).value_or(!origin);
        return values::require(scoped && retains(overlay, held), values::Rhino_error::declined).and_then([&] { return interaction::raise(*held.list, event); });
    });
}

auto enter_at(Overlay& overlay, Part target, const CRhinoMouseEventArgs& mouse, drawing::Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    const auto port = values::borrowed(mouse.Viewport()).transform(serial_of).value_or(0U);
    return values::present(mouse.Document(), values::Rhino_error::declined).and_then([&](CRhinoDoc& document) {
        return enter_value(overlay, document, target, std::nullopt, now, std::nullopt, port);
    });
}

auto click(Overlay& overlay, const CRhinoMouseEventArgs& mouse, const Held_part& held, Activation action, drawing::Clock::time_point now, std::optional<rhino_display_contact> contact = {})
    -> std::expected<void, values::Rhino_error> {
    const rhino_range stated = held.row().click;
    const auto at =
        contact && magic_enum::enum_flags_test(contact->sampled.flags, rhino_display_pointer_flags_source) ? ON_3dPoint{contact->sampled.source.x, contact->sampled.source.y, 0.0} : ON_3dPoint::Origin;
    return action == Activation::invoke && stated.count != 0U ? run(overlay, held, values::borrowed<const CRhinoViewport>(mouse.Viewport()), stated.first, at, now, contact)
                                                              : enter_at(overlay, held.part(), mouse, now);
}

auto activate(Overlay& overlay,
    const CRhinoMouseEventArgs& mouse,
    const Held_part& target,
    Activation action,
    ON_3dPoint point,
    drawing::Clock::time_point now,
    std::optional<rhino_display_contact> contact = {},
    const std::shared_ptr<interaction::Authority>& capture = {}) -> std::expected<void, values::Rhino_error> {
    switch (target.row().input.kind) {
    case rhino_input_kind_press:
        return run(overlay, target, values::borrowed<const CRhinoViewport>(mouse.Viewport()), target.row().input.edit, point, now, contact);
    case rhino_input_kind_choose:
        return apply_change(overlay, mouse, choice_of(target), now, contact.has_value(), capture);
    case rhino_input_kind_hold:
        return click(overlay, mouse, target, action, now, contact);
    case rhino_input_kind_passive:
    case rhino_input_kind_enclose:
    case rhino_input_kind_carry:
        return std::unexpected{values::Rhino_error::declined};
    }
    __builtin_verbose_trap("hosts", "input kind outside rhino_input_kind");
}

}

auto Pointer_drag::moving(const Pointer_position& pointer) const -> bool {
    return moved || down.viewport != pointer.viewport || (ON_2dPoint{pointer.at} - ON_2dPoint{down.at}).Length() > RhinoApp().AppSettings().MouseSettings().m_mouse_move_grip_tol;
}

auto stage_of(const Gesture& gesture) -> Stage {
    return gesture.visit(values::Overloaded{
        [](std::monostate) { return Stage::idle; },
        [](const values::One_of<Waiting, Running> auto&) { return Stage::commanded; },
        [](const values::One_of<Pressing, Solving, Stepping> auto&) { return Stage::held; }
    });
}

auto held_of(const Gesture& gesture) -> std::optional<Part> {
    const auto of = [](const interaction::Hold& held) { return held ? held->part().transform([&held](std::uint32_t part) { return Part{.list = held->list->handle, .part = part}; }) : std::nullopt; };
    return gesture.visit(values::Overloaded{
        [](const Waiting& active) { return std::optional{active.target.part()}; },
        [](const Pressing& active) {
            return active.authority && active.authority->active() ? active.current().transform([&](std::uint32_t index) { return Part{.list = active.list->handle, .part = index}; }) : std::nullopt;
        },
        [&of](const Solving& active) { return of(active.state->held); },
        [&of](const Stepping& active) { return of(active.state->held); },
        [](const values::One_of<std::monostate, Running> auto&) { return std::optional<Part>{}; }
    });
}

auto Gesture::authority() const -> std::shared_ptr<interaction::Authority> {
    return visit(values::Overloaded{
        [](std::monostate) { return std::shared_ptr<interaction::Authority>{}; },
        [](const values::One_of<Waiting, Running, Pressing> auto& held) { return held.authority; },
        [](const values::One_of<Solving, Stepping> auto& held) { return held.state->held ? held.state->held->authority : nullptr; }
    });
}

auto waits(const Overlay& overlay, const drawing::List& list, const CRhinoViewport& viewport) -> bool {
    const bool asked = magic_enum::enum_flags_test(list.rows->presence, rhino_presence_flags_waits) && stage_of(overlay.gesture) == Stage::idle;
    return asked
           && values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(viewport.DocumentRuntimeSerialNumber()))
                  .transform([](const CRhinoDoc& document) { return document.InGet() != nullptr; })
                  .value_or(false);
}

auto commit(const Overlay& overlay, interaction::Hold held, drawing::Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    return values::require(stage_of(overlay.gesture) == Stage::idle && held->authority->active(), values::Rhino_error::declined).and_then([&] {
        const auto document = values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(held->document));
        const auto viewport = interaction::contact_of(*held).transform([](const rhino_display_contact& contact) { return contact.sampled.viewport_serial; }).value_or(0U);
        const auto text = document.and_then([&](const CRhinoDoc& doc) { return held->part().and_then([&](std::uint32_t part) { return readout_of(held->list, part, doc, viewport, now); }); });
        return interaction::drop(std::move(held), now).transform([&] { announce(text); });
    });
}

auto abandon(Overlay& overlay, drawing::Clock::time_point now, bool interrupted) -> void {
    auto ended = interrupted ? std::exchange(overlay.gesture, Gesture{}) : Gesture{};
    const auto authority = ended.authority();
    std::ranges::for_each(values::borrowed(authority.get()), [&](interaction::Authority& captured) {
        captured.at = now;
        captured.revoke();
    });
    ended.visit(values::Overloaded{
        [&](const Waiting& waiting) { cancel(waiting.authority, now); },
        [&](const Pressing& pressed) {
            release(pressed, now);
            cancel(pressed.authority, now);
        },
        [](const values::One_of<std::monostate, Running, Solving, Stepping> auto&) {}
    });
}

auto interrupt(const Overlays& overlays, const std::shared_ptr<drawing::List>& list, std::uint64_t hold, drawing::Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    return values::present(interaction::authority_for(list, hold), values::Rhino_error::missing).transform([&](const std::shared_ptr<interaction::Authority>& authority) {
        const auto snapshot = overlays.overlays | std::views::transform(&std::weak_ptr<Overlay>::lock) | std::views::filter([](const std::shared_ptr<Overlay>& current) static {
            return current != nullptr;
        }) | std::ranges::to<std::vector>();
        authority->at = now;
        authority->revoke();
        std::ranges::for_each(snapshot, [&](const std::shared_ptr<Overlay>& overlay) {
            overlay->interrupt_scroll(list->handle, hold);
            std::ranges::for_each(entry_for(*overlay, authority), [&](const std::shared_ptr<Entry>& entry) { entry->close(*overlay, now); });
            abandon(*overlay, now, overlay->gesture.authority() == authority);
        });
    });
}

auto take_focus(Overlay& overlay, CRhinoDoc& document, Part part, CRhinoUserInterfaceObject::FocusReason reason, drawing::Clock::time_point now, unsigned int viewport) -> void {
    const bool navigated = reason != CRhinoUserInterfaceObject::FocusReason::Pointer;
    const auto prior = overlay.focus;
    const auto previous = overlay.focus_viewport;
    overlay.focus_document = document.RuntimeSerialNumber();
    overlay.focus_viewport = viewport != 0U ? viewport : viewport_for(overlay, overlay.focus_document).transform(serial_of).value_or(0U);
    const auto selected = overlay.part_of(part);
    const auto menu = [](const Held_part& held) static { return magic_enum::enum_flags_test(held.row().flags, rhino_part_flags_menu); };
    const auto opener = prior && previous == overlay.focus_viewport && prior->at.list == part.list ? overlay.part_of(*prior) : std::nullopt;
    overlay.opener = !navigated || !selected || !menu(*selected) ? std::nullopt : opener && !menu(*opener) ? prior : overlay.opener;
    overlay.focus = selected.transform(&Held_part::reference);
    overlay.navigated_at = navigated ? overlay.pointer : std::nullopt;
    const auto target = overlay.focus;
    const auto serial = overlay.focus_viewport;
    const auto canvas = overlay.canvas;
    const auto mounted = values::borrowed(canvas.get());
    const auto cleared = [](Canvas& surface [[clang::lifetimebound]]) static -> Canvas& {
        surface.clear_hover();
        return surface;
    };
    const auto receiving = navigated ? mounted.transform(cleared) : mounted;
    std::ranges::for_each(receiving | std::views::filter([](const Canvas& surface) { return !surface.HasKeyboardFocus(); }), [&](Canvas& surface) { surface.take_keyboard_focus(document, reason); });
    const auto current = [&] { return overlay.focus == target && overlay.focus_viewport == serial; };
    const auto loses_focus = [&](const drawing::List_access& held) { return held.list->handle != part.list && current() && held.list->interaction.focus_viewport == previous; };
    auto departed = prior.and_then([&overlay](const Part_reference& left) { return overlay.access_to(left.at.list); }) | std::views::filter(loses_focus);
    std::ranges::for_each(departed, [now](const drawing::List_access& held) {
        interaction::interact(*held.list, now, [](drawing::Interaction& next) static {
            next.focused.reset();
            next.focus_viewport = 0U;
        });
    });
    std::ranges::for_each(overlay.lists(), [&](const std::shared_ptr<drawing::List>& shown) {
        interaction::interact(*shown, now, [&](drawing::Interaction& next) {
            const bool retained = current();
            const bool receives = retained && shown->handle == part.list;
            const bool unhovers = retained && navigated && next.hover_viewport == serial;
            const auto focused = receives && navigated && target ? target->index_in(*shown) : std::nullopt;
            next = drawing::Interaction{
                .pointer = next.pointer,
                .station = next.station,
                .modifiers = next.modifiers,
                .hovered = unhovers ? std::nullopt : next.hovered,
                .hover_viewport = unhovers ? 0U : next.hover_viewport,
                .focused = receives ? focused : next.focused,
                .focus_viewport = receives ? focused ? serial : 0U : next.focus_viewport,
                .pressed = next.pressed
            };
        });
    });
    const auto reached = current() && navigated ? overlay.focused() : std::nullopt;
    announce(reached.and_then([&](const Part& focused) { return readout_of(overlay.list_of(focused.list), focused.part, document, serial, now); }));
}

auto focus(State& state, std::uint32_t document, drawing::Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    const values::Protected_region region;

    struct Candidate {
        std::shared_ptr<Overlay> overlay;
        double distance;
    };

    const auto candidates = [&](const CRhinoViewport& viewport, ON_2iPoint middle, const ON_Xform& screen) {
        const ON_2dPoint center{static_cast<double>(middle.x), static_cast<double>(middle.y)};
        const auto distance = [&](const Overlay& overlay) {
            return std::ranges::fold_left(overlay.lists(), ON_UNSET_POSITIVE_VALUE, [&](double nearest, const std::shared_ptr<drawing::List>& list) {
                ON_BoundingBox box = drawing::bounds_of(*list, viewport, now);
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

auto handle_mouse_down(Overlay& overlay,
    const CRhinoDoc& source,
    const CRhinoViewport& origin,
    const CRhinoMouseEventArgs& mouse,
    const Pointer_position& pointer,
    std::optional<Pointer_hit> hit,
    drawing::Clock::time_point now) -> void {
    const bool secondary = mouse.MouseButton() == CRhinoMouseCallback::right_mouse_button;
    const bool acceptable = mouse.MouseButton() == CRhinoMouseCallback::left_mouse_button || (secondary && overlay.has_secondary(hit));
    const auto model = source.RuntimeSerialNumber();
    const auto serial = origin.RuntimeSerialNumber();
    const auto act = [&](const Held_part& held, CRhinoDoc& document, const CRhinoViewport& viewport) {
        drawing::List& list = *held.list;
        const rhino_part& part = held.row();
        const auto target = held.part();
        const bool resets = !secondary && part.step.count != 0U && (interaction::modifiers() & NSEventModifierFlagCommand) != 0U;
        const auto port = [&] { return list.evaluation(pointer.viewport); };
        const auto down = interaction::pointer_of(mouse, mouse.MousePosition3d(), now);
        const auto observed = pointer_at(viewport, down, *hit);
        const auto acquire = [&] { return interaction::acquire(held.list, held.index, model, now, observed); };
        const auto capture = [&](std::optional<NSCursor*> cursor) {
            const auto canvas = overlay.canvas;
            std::ranges::for_each(values::borrowed(canvas.get()), [&](Canvas& surface) {
                std::ranges::for_each(cursor, [&](NSCursor* appearance) { surface.SetCursor(appearance); });
                surface.capture_mouse(document);
            });
        };
        const auto reset = [&] {
            return interaction::rest_of(list, part.step.first)
                .transform([&](double rest) { return apply_change(overlay, mouse, {.target = held, .component = part.step.first, .value = rest}, now, true); })
                .value_or(std::expected<void, values::Rhino_error>{});
        };
        const auto press = [&] -> std::expected<void, values::Rhino_error> {
            const auto authority = acquire();
            overlay.gesture = Pressing{.list = held.list, .authority = authority, .target = held.reference(), .down = down, .viewport = pointer.viewport, .position = pointer};
            interaction::interact(list, now, [&](drawing::Interaction& next) { next.pressed = drawing::Press{.part = target.part, .faulted = false, .hold = authority->contact.hold}; });
            capture(std::nullopt);
            authority->announce();
            return {};
        };
        const auto solve = [&] {
            const auto authority = acquire();
            return start_solving(held.list, target.part, viewport, down, pointer, authority).transform([&](Solving solving) {
                solving.state->aperture = hit->aperture;
                solving.state->grabbed = !solving.state->held->drag->pull && !hit->source && (observed.flags & rhino_display_pointer_flags_world) != 0U
                                             ? std::optional{std::bit_cast<ON_3dPoint>(observed.world)}
                                             : std::nullopt;
                overlay.gesture = std::move(solving);
                capture(NSCursor.closedHandCursor);
                authority->announce();
            });
        };
        const auto launch_command = [&] {
            const auto canvas = overlay.canvas;
            return values::require(canvas != nullptr, values::Rhino_error::declined).and_then([&] {
                const auto authority = acquire();
                overlay.gesture = Waiting{.target = held, .viewport = pointer.viewport, .authority = authority};
                authority->announce();
                return values::require(authority->active() && overlay.gesture.authority() == authority, values::Rhino_error::declined).transform([&] { canvas->RunCommand(mouse); });
            });
        };
        const auto begin = [&](rhino_input_kind kind) -> std::expected<void, values::Rhino_error> {
            switch (kind) {
            case rhino_input_kind_passive:
                return {};
            case rhino_input_kind_press:
            case rhino_input_kind_choose:
                return press();
            case rhino_input_kind_hold: {
                const auto projected = [&](drawing::Evaluation& evaluation) { return drawing::Reader{list, evaluation, target.part}; };
                const bool scrubs =
                    drawing::drag_of(*list.rows, target.part).transform([](const rhino_drag& drag) { return magic_enum::enum_flags_test(drag.flags, rhino_drag_flags_scrub); }).value_or(false);
                return magic_enum::enum_flags_test(part.flags, rhino_part_flags_transverse)        ? press()
                       : scrubs                                                                    ? solve()
                       : port().transform(projected).transform(drawing::faces_eye).value_or(false) ? enter_at(overlay, target, mouse, now)
                       : document.InGet() != nullptr                                               ? solve()
                                                                                                   : launch_command();
            }
            case rhino_input_kind_enclose:
            case rhino_input_kind_carry:
                return launch_command();
            }
            __builtin_verbose_trap("hosts", "input kind outside rhino_input_kind");
        };
        const auto raise_secondary = [&] {
            return part.secondary.count == 0U ? std::expected<void, values::Rhino_error>{}
                                              : run(overlay,
                                                    held,
                                                    viewport,
                                                    part.secondary.first,
                                                    hit->point(),
                                                    now,
                                                    rhino_display_contact{
                                                        .hold = 0U,
                                                        .initiating_part = part.id,
                                                        .editing_part = part.id,
                                                        .captured_definition = held.defined,
                                                        .definition = held.defined,
                                                        .origin = observed,
                                                        .sampled = observed,
                                                        .part = target.part,
                                                        .reserved = 0U
                                                    });
        };
        const auto primary = [&] {
            auto fields = overlay.fields(target, pointer.viewport);
            const ON_3dPoint at{ON_2dPoint{pointer.at}};
            const auto field = std::ranges::find_if(fields, [&](const drawing::Field& value) { return value.box.IsPointIn(at); });
            return field == fields.end() ? begin(part.input.kind) : enter_value(overlay, document, target, std::nullopt, now, *field, pointer.viewport);
        };
        return secondary ? raise_secondary() : resets ? reset() : primary();
    };
    const auto pressed = acceptable && vacate(overlay, now) && hit ? overlay.part_of(hit->target) : std::nullopt;
    std::ranges::for_each(pressed, [&](const Held_part& held) {
        const auto live_document = [model] {
            auto* const found = CRhinoDoc::FromRuntimeSerialNumber(model);
            return values::borrowed(found != nullptr && !found->IsClosing() ? found : nullptr);
        };
        std::ranges::for_each(live_document(), [&](CRhinoDoc& live) {
            take_focus(overlay, live, held.part(), CRhinoUserInterfaceObject::FocusReason::Pointer, now, serial);
            return values::build_from(
                [&](CRhinoDoc& document, const CRhinoViewport& viewport) {
                    const auto current = overlay.part_of(hit->target);
                    const bool keeps = current && current->row().input.kind == held.row().input.kind && viewport.DocumentRuntimeSerialNumber() == model && overlay.shows(viewport)
                                       && drawing::belongs_to(current->row(), viewport.ViewportId()) && !drawing::is_disabled(*current->list, current->index)
                                       && !current->list->marked[current->index].hidden && !magic_enum::enum_flags_test(current->rows->presence, rhino_presence_flags_hidden)
                                       && (!hit->aperture || hit->target.defined == current->defined);
                    return values::require(keeps, values::Rhino_error::declined).and_then([&] { return act(*current, document, viewport); });
                },
                values::present(live_document(), values::Rhino_error::declined),
                values::present(viewport::viewport_of(serial), values::Rhino_error::declined));
        });
    });
}

auto handle_mouse_move(Overlay& overlay, Hover_state& hovered, const CRhinoMouseEventArgs& mouse, const Pointer_position& pointer, std::optional<Pointer_hit> hit, drawing::Clock::time_point now)
    -> std::optional<Hover> {
    const auto* const view = mouse.Viewport();
    const auto captured = overlay.gesture.held<Pressing>().transform([](const Pressing& held) static { return held; });
    const auto direct = [&](const Pressing& pressed) {
        const auto& list = pressed.list;
        const auto part = pressed.current();
        const bool same_view = view != nullptr && view->RuntimeSerialNumber() == pressed.viewport && overlay.shows(*view);
        const auto frame = same_view && part ? focus_view(*list, *view) : std::nullopt;
        const bool armed = same_view && part && eligible(*list, *part) && pressed.authority->active();
        const ON_2dVector travel = ON_2dPoint{pointer.device} - ON_2dPoint{pressed.position.device};
        const auto choose = [&] -> std::optional<std::uint32_t> {
            const rhino_part& row = list->rows->parts[*part];
            const ON_Xform model = frame->screen * frame->placements[*part].frame.sized;
            const ON_2dPoint origin{model * ON_3dPoint::Origin};
            const auto projection = [&](const ON_3dVector& axis) { return travel * (ON_2dPoint{model * (ON_3dPoint::Origin + axis)} - origin).UnitVector(); };
            const double along = projection(ON_3dVector::YAxis);
            const auto target = std::fabs(along) > std::fabs(projection(ON_3dVector::XAxis)) ? (along < 0.0 ? row.negative_y : row.positive_y) : *part;
            return target < frame->placements.size() && eligible(*list, target) && drawing::belongs_to(list->rows->parts[target], view->ViewportId()) ? std::optional{target} : std::nullopt;
        };
        const auto transfer = [&](std::uint32_t target) {
            const auto start =
                target == *part ? std::expected<interaction::Pointer, values::Rhino_error>{pressed.down} : interaction::pointer_at(*view, frame->placements[target].frame.origin, std::nullopt, now);
            return start.and_then([&](const interaction::Pointer& place) {
                const auto current = [&] { return overlay.gesture.authority() == pressed.authority && pressed.authority->active(); };
                return values::require(current(), values::Rhino_error::declined)
                    .and_then([&] { return start_solving(list, target, *view, place, pressed.position, pressed.authority); })
                    .transform([&](Solving solving) {
                        solving.state->offset = place.screen - pressed.down.screen;
                        solving.state->grabbed = pressed.down.point.IsValid() ? std::optional{pressed.down.point} : std::nullopt;
                        overlay.gesture = std::move(solving);
                    });
            });
        };
        const auto threshold = RhinoApp().AppSettings().MouseSettings().m_mouse_move_grip_tol;
        const bool transverse = armed && frame && magic_enum::enum_flags_test(list->rows->parts[*part].flags, rhino_part_flags_transverse);
        const auto chosen = transverse && travel.Length() > threshold * frame->dpi ? choose() : std::nullopt;
        std::ranges::for_each(chosen, transfer);
        abandon(overlay, now, !armed && overlay.gesture.authority() == pressed.authority);
    };
    std::ranges::for_each(captured, direct);

    const auto active = overlay.gesture.held<Solving>().transform([](const Solving& held) static { return held.state; });
    const auto advance = [&](const std::shared_ptr<Pointer_drag>& drag) -> std::optional<Hover> {
        const auto owns = [&] {
            return overlay.gesture.authority() == drag->held->authority
                   && viewport::viewport_of(pointer.viewport).transform([&](const CRhinoViewport& current) { return admits(overlay, *drag, current); }).value_or(false);
        };
        const auto track = [&] {
            drag->moved = drag->moving(pointer);
            return values::require(drag->moved, values::Rhino_error::declined)
                .and_then([&] { return solve(*drag, *view, mouse, pointer, now, owns); })
                .transform([&](const ON_Xform& transform) -> std::optional<Hover> {
                    drag->solver->preview(transform);
                    drawing::redraw(*drag->held->list);
                    return std::nullopt;
                })
                .value_or(std::nullopt);
        };
        const auto relinquish = [&] {
            abandon(overlay, now, overlay.gesture.authority() == drag->held->authority);
            return hover_in(overlay, hovered, hit, now);
        };
        return view != nullptr && owns() ? track() : relinquish();
    };
    return active ? advance(*active) : hover_in(overlay, hovered, hit, now);
}

auto handle_mouse_up(Overlay& overlay, const CRhinoMouseEventArgs& mouse, const Pointer_position& pointer, std::optional<Pointer_hit> hit, drawing::Clock::time_point now) -> void {
    const auto* const view = mouse.Viewport();
    const auto released = [&](const Held_part& held) { return hit && hit->target == held.reference() && retains(overlay, held); };
    const auto release_drag = [&](const std::shared_ptr<Pointer_drag>& state) {
        auto& solving = *state;
        const auto authority = solving.held->authority;
        const auto owns = [&] {
            return overlay.gesture.authority() == authority
                   && viewport::viewport_of(pointer.viewport).transform([&](const CRhinoViewport& current) { return admits(overlay, solving, current); }).value_or(false);
        };
        const auto take = [&] {
            return owns() ? overlay.gesture.take<Solving>().transform([](Solving ended) {
                ended.state->solver.reset();
                return std::move(ended.state->held);
            })
                          : std::nullopt;
        };
        const auto numeric = [&] {
            const auto& sample = solving.held->accepted;
            return sample && sample->contact && sample->contact->sampled.viewport_serial == pointer.viewport && (sample->contact->sampled.flags & rhino_display_pointer_flags_device) == 0U;
        };
        const auto relinquish = [&] -> std::expected<void, values::Rhino_error> {
            abandon(overlay, now, overlay.gesture.authority() == authority);
            return {};
        };
        const auto finish = [&] {
            return values::present(take(), values::Rhino_error::declined).and_then([&](interaction::Hold held) {
                std::ranges::for_each(entry_for(overlay, authority), [&](const std::shared_ptr<Entry>& entry) { entry->close(overlay, now, true); });
                return commit(overlay, std::move(held), now);
            });
        };
        const auto move = [&] {
            const auto result = solve(solving, *view, mouse, pointer, now, owns);
            const bool accepted = result || (result.error() == values::Rhino_error::missing && solving.accepted.has_value());
            return accepted ? finish() : relinquish();
        };
        const auto click_in_place = [&] {
            const auto target = solving.held->part().and_then([&](std::uint32_t part) { return Held_part::at(solving.held->list, part); });
            auto contact = interaction::contact_of(*solving.held);
            const auto observed = interaction::pointer_of(mouse, mouse.MousePosition3d(), now);
            std::ranges::for_each(contact, [&](rhino_display_contact& observation) { observation.sampled = pointer_at(*view, observed, values::borrowed<const Pointer_hit>(hit ? &*hit : nullptr)); });
            return values::present(take(), values::Rhino_error::declined).and_then([&](interaction::Hold held) {
                const bool offered = target && released(*target) && stage_of(overlay.gesture) == Stage::idle && target->row().click.count != 0U;
                const auto invoke = [&] {
                    interaction::dismiss(std::move(held), now);
                    return click(overlay, mouse, *target, Activation::invoke, now, contact);
                };
                return offered ? invoke() : std::expected<void, values::Rhino_error>{};
            });
        };
        const auto end = [&] { return numeric() ? finish() : solving.moving(pointer) ? move() : click_in_place(); };
        return view != nullptr && owns() ? values::require(!solving.sampling, values::Rhino_error::declined).and_then(end) : relinquish();
    };
    const auto press = [&](Pressing held) {
        const auto target = overlay.part_of(held.target);
        const bool armed = view != nullptr && held.current() && held.authority && held.authority->active() && pointer.viewport == held.viewport && target && eligible(*target->list, target->index)
                           && released(*target);
        const auto settle = boost::scope::make_scope_exit([&, list = held.list] noexcept { values::contain([&] { drawing::settle(*list, now); }); });
        release(held, now);
        const auto invoke = [&] {
            auto contact = held.authority->contact;
            contact.definition = target->defined;
            contact.part = target->index;
            const auto observed = interaction::pointer_of(mouse, mouse.MousePosition3d(), now);
            contact.sampled = pointer_at(*view, observed, *hit);
            const auto& input = target->row().input;
            const bool chooses = input.kind == rhino_input_kind_choose;
            const bool opens_field = input.kind == rhino_input_kind_hold && target->row().click.count == 0U;
            const auto capture = chooses ? held.authority : nullptr;
            const auto activate_here = [&] { return activate(overlay, mouse, *target, Activation::invoke, hit->point(), now, contact, capture); };
            const auto field = [&] {
                held.authority->contact = contact;
                cancel(held.authority, now);
                return values::require(stage_of(overlay.gesture) == Stage::idle && retains(overlay, *target), values::Rhino_error::declined).and_then(activate_here);
            };
            const auto result = values::require(chooses || opens_field || held.authority->finish(), values::Rhino_error::declined).and_then([&] { return opens_field ? field() : activate_here(); });
            cancel(capture, now);
            return result;
        };
        const auto abandoned = [&] -> std::expected<void, values::Rhino_error> {
            cancel(held.authority, now);
            return {};
        };
        return armed && held.authority->active() && !held.authority->superseded_press && retains(overlay, *target) && stage_of(overlay.gesture) == Stage::idle ? invoke() : abandoned();
    };
    const auto down = is_primary(mouse) ? overlay.gesture.take<Pressing>() : std::nullopt;
    std::ranges::for_each(down, press);
    const auto drag = is_primary(mouse) && !down ? overlay.gesture.held<Solving>().transform([](const Solving& held) static { return held.state; }) : std::nullopt;
    std::ranges::for_each(drag, release_drag);
}

auto handle_double_click(Overlay& overlay, const CRhinoMouseEventArgs& mouse, Part hit, drawing::Clock::time_point now) -> bool {
    return is_primary(mouse) && enter_at(overlay, hit, mouse, now).has_value();
}

auto step_scroll(Overlay& overlay, const CRhinoMouseEventArgs& mouse, std::optional<Part> pointed, const Scroll& scroll, drawing::Clock::time_point now) -> void {
    const auto port = values::borrowed<const CRhinoViewport>(mouse.Viewport());
    const auto serial = port.transform(serial_of).value_or(0U);
    const auto active = overlay.gesture.held<Stepping>().transform([](const Stepping& held) static { return held.state; });
    const auto eligible_target = [&](Part part) {
        const auto held = overlay.part_of(part);
        return held && port && held->row().scroll.count != 0U && eligible(*held->list, part.part) && drawing::belongs_to(held->row(), port->ViewportId()) && overlay.shows(*port) ? held : std::nullopt;
    };
    const auto ended = scroll.phase == Scroll_phase::ended;
    const auto adjust = [&](const Held_part& held, const std::shared_ptr<Step_edit>& current) {
        const auto authority = current->held->authority;
        const auto owns = [&] { return authority->active() && overlay.gesture.authority() == authority; };
        const auto update = [&] {
            auto& edit = *current;
            edit.sampling = true;
            const auto done = boost::scope::make_scope_exit([&edit] noexcept { edit.sampling = false; });
            auto& list = *held.list;
            const auto component = held.row().scroll.first;
            const auto increments = [&](double span) { return scroll.distance / span * interaction::increments_across(list, component); };
            double whole{};
            edit.steps = std::modf(edit.steps + (scroll.precise ? drawing::span_of(list, *port, held.index, now).transform(increments).value_or(0.0) : scroll.distance), &whole);
            const auto nudge = [&] {
                interaction::record(*edit.held, *port, interaction::pointer_of(mouse, mouse.MousePosition3d(), now));
                const auto value = interaction::step_value(list, component, list.values[component].current, whole);
                return interaction::apply_move(*edit.held, component, value, now).and_then([&] {
                    return values::require(owns(), values::Rhino_error::declined).transform([&] { edit.moved = true; });
                });
            };
            const auto finish = [&] {
                return values::present(overlay.gesture.take<Stepping>(), values::Rhino_error::declined).and_then([&](Stepping stepping) { return commit_steps(overlay, std::move(stepping), now); });
            };
            const auto relinquish = [&](values::Rhino_error refusal) -> std::expected<void, values::Rhino_error> {
                abandon(overlay, now, overlay.gesture.authority() == authority);
                return std::unexpected{refusal};
            };
            const bool completes = ended || (whole != 0.0 && scroll.phase == Scroll_phase::unphased);
            const auto sampled = whole == 0.0 ? std::expected<void, values::Rhino_error>{} : nudge();
            const auto outcome = sampled.or_else(relinquish).and_then([&] { return completes && owns() ? finish() : std::expected<void, values::Rhino_error>{}; });
            drawing::redraw(list);
            return outcome;
        };
        return values::require(!current->sampling && owns(), values::Rhino_error::declined).and_then(update);
    };
    const auto begin = [&](const Held_part& held) {
        const auto pointer = interaction::pointer_of(mouse, mouse.MousePosition3d(), now);
        return vacate(overlay, now).and_then([&] { return values::present(viewport::viewport_of(serial), values::Rhino_error::declined); }).and_then([&](const CRhinoViewport& view) {
            return values::require(retains(overlay, held) && overlay.shows(view), values::Rhino_error::declined)
                .and_then([&] { return press_value(held, held.row().scroll.first, view, pointer, pointer_at(view, pointer)); })
                .and_then([&](interaction::Hold opened) {
                    const auto edit = std::make_shared<Step_edit>(Step_edit{.held = std::move(opened), .viewport = serial});
                    overlay.gesture = Stepping{edit};
                    const auto authority = edit->held->authority;
                    authority->announce();
                    return values::require(edit->held != nullptr, values::Rhino_error::declined).and_then([&] { return adjust(held, edit); });
                });
        });
    };
    const bool continuing = active && scroll.phase != Scroll_phase::began;
    const auto target = continuing ? held_of(overlay.gesture).and_then(eligible_target) : pointed.and_then(eligible_target);
    const bool cancelled = scroll.phase == Scroll_phase::cancelled || (continuing && ((*active)->viewport != serial || !target));
    abandon(overlay, now, cancelled && active && overlay.gesture.authority() == (*active)->held->authority);
    std::ranges::for_each(target, [&](const Held_part& held) {
        return values::require(!cancelled && (continuing || !ended), values::Rhino_error::declined).and_then([&] { return continuing ? adjust(held, *active) : begin(held); });
    });
}

auto handle_run_command(Overlay& overlay, drawing::Scene& display, CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, drawing::Clock::time_point now) -> std::optional<CRhinoCommand::result> {
    const auto queued = overlay.gesture.held<Waiting>().transform([](const Waiting& waiting) { return waiting.authority; });
    return queued.and_then([&](const std::shared_ptr<interaction::Authority>& authority) { return overlay.gesture.take<Waiting>(Running{authority}); }).and_then([&](const Waiting& waiting) {
        const auto authority = waiting.authority;
        const auto reference = waiting.target.reference();
        const auto end = [&] { return overlay.gesture.authority() == authority ? overlay.gesture.take<Running>() : std::nullopt; };
        const auto finish = boost::scope::make_scope_exit([&] noexcept { values::contain(end); });
        const auto* const view = mouse.Viewport();
        const bool owned = authority->active() && view != nullptr && view->RuntimeSerialNumber() == waiting.viewport && overlay.shows(*view) && mouse.Document() == &document;
        const auto current = [&] {
            return overlay.part_of(reference).and_then([&](const Held_part& held) {
                const bool compatible = held.row().input.kind == waiting.target.row().input.kind && eligible(*held.list, held.index)
                                        && drawing::belongs_to(held.row(), std::bit_cast<ON_UUID>(authority->contact.origin.viewport));
                return compatible ? std::optional{held} : std::nullopt;
            });
        };
        const auto target = owned && !authority->superseded_press ? current() : std::nullopt;
        const auto select = [&](const Held_part& selected) {
            authority->retarget(selected.index);
            return interaction::result_of(click(overlay, mouse, selected, Activation::invoke, now, authority->contact));
        };
        const auto perform = [&](const Held_part& started) {
            authority->retarget(started.index);
            return interaction::drag(display, started.list, started.index, document, mouse, now, authority).or_else([&] {
                const auto ended = end();
                const auto released = ended && !authority->revoked && !authority->superseded_press ? current() : std::nullopt;
                const auto clicked = released && released->row().click.count != 0U ? released : std::nullopt;
                return clicked.transform(select).or_else([&] {
                    canceled(*started.list, *authority);
                    return std::optional{CRhinoCommand::nothing};
                });
            });
        };
        const auto decline = [&] {
            cancel(authority, now);
            return std::optional{CRhinoCommand::nothing};
        };
        return target.and_then(perform).or_else(decline);
    });
}

auto handle_key(Overlay& overlay, CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, const Key& key, drawing::Clock::time_point now) -> bool {
    const auto origin = values::borrowed<const CRhinoViewport>(mouse.Viewport());
    const auto menu = origin.and_then([&](const CRhinoViewport& view) { return dismissal_of(overlay, view.ViewportId()); });
    const auto stops = stops_in(overlay, origin, menu);
    const auto focused = overlay.focused();
    const auto pointed = [&] -> std::optional<Part> {
        const auto& interaction = menu->list->interaction;
        return interaction.hover_viewport == origin->RuntimeSerialNumber() ? interaction.hovered.transform([&](std::uint32_t index) { return Part{.list = menu->list->handle, .part = index}; })
                                                                           : std::nullopt;
    };
    const auto selected = menu && !overlay.navigated() ? pointed() : focused;
    const auto focus = !menu || (selected && std::ranges::contains(stops, *selected)) ? selected : std::nullopt;
    const auto canvas = overlay.canvas;
    const auto navigate = [&](Part part) { take_focus(overlay, document, part, CRhinoUserInterfaceObject::FocusReason::Navigation, now, origin.transform(serial_of).value_or(0U)); };
    const auto yield = [&](bool consumed) {
        canvas->release_keyboard_focus(document);
        return consumed;
    };
    const auto traverse = [&](Direction direction) {
        const auto next = next_of(std::views::all(stops), focus, direction, std::identity{}, menu.has_value());
        std::ranges::for_each(next, navigate);
        return next || menu || canvas->MoveKeyboardFocusToSibling(direction == Direction::forward, &document) || yield(true);
    };
    const auto act = [&](std::optional<Part> target, auto perform) {
        return target.and_then([&](Part part) { return overlay.part_of(part); })
            .transform([&](const Held_part& held) {
                return focus_view(*held.list, origin).transform([&](drawing::Evaluation& view) { return takes_focus(*held.list, view, held.index) && perform(held, view); }).value_or(false);
            })
            .value_or(false);
    };
    return canvas
           && key.visit(values::Overloaded{
               [&](Cancel) {
                   const auto reverted = [&] {
                       abandon(overlay, now);
                       return true;
                   };
                   const auto dismiss = [&](const Held_part& closed) { return run(overlay, closed, *origin, closed.row().click.first, ON_3dPoint::Origin, now).has_value(); };
                   return stage_of(overlay.gesture) != Stage::idle ? reverted() : menu.transform(dismiss).value_or(false) || yield(false);
               },
               traverse,
               [&](Activation action) {
                   return (menu || overlay.navigated())
                          && act(focus, [&](const Held_part& held, drawing::Evaluation&) { return activate(overlay, mouse, held, action, ON_3dPoint::Origin, now).has_value(); });
               },
               [&](Adjust arrow) {
                   return menu ? traverse(arrow.direction) : act(focus, [&](const Held_part& held, drawing::Evaluation& view) {
                       const rhino_part& row = held.row();
                       const bool chooses = row.input.kind == rhino_input_kind_choose;
                       const auto cycle = [&] {
                           const auto next = next_of(choices_of(*held.list, view, row.input.component), held.index, arrow.direction, std::identity{}, true);
                           const auto target = next && *next != held.index ? Held_part::at(held.list, *next) : std::nullopt;
                           return target.transform(choice_of);
                       };
                       const auto step = [&] {
                           const auto component = row.step.first;
                           return Change{.target = held, .component = component, .value = interaction::step_value(*held.list, component, held.list->values[component].current, arrow.steps)};
                       };
                       const auto change = chooses ? cycle() : row.step.count != 0U ? std::optional{step()} : std::nullopt;
                       const auto apply = [&](const Change& next) {
                           const auto select = [&] {
                               navigate(next.target.part());
                               return apply_change(overlay, mouse, next, now);
                           };
                           return (chooses ? select() : apply_change(overlay, mouse, next, now)).has_value();
                       };
                       return (chooses || change) && (!vacate(overlay, now) || !retains(overlay, held) || change.transform(apply).value_or(true));
                   });
               }
           });
}

}
