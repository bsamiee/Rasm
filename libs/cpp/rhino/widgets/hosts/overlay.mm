#include "overlay.hxx"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <cwctype>
#include <expected>
#include <functional>
#include <memory>
#include <numbers>
#include <optional>
#include <ranges>
#include <string_view>
#include <tuple>
#include <utility>
#include <variant>
#include <vector>

#import <AppKit/NSAccessibility.h>
#import <AppKit/NSApplication.h>
#import <AppKit/NSCursor.h>
#import <AppKit/NSEvent.h>
#import <AppKit/NSWindow.h>
#import <Foundation/NSString.h>
#include <ankerl/unordered_dense.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/requirements.hxx"
#include "rhino/arguments.hxx"
#include "rhino/boundary.hxx"
#include "rhino/errors.hxx"
#include "rhino/identities.h"
#include "rhino/identities.hxx"
#include "rhino/threads.hxx"
#include "rhino/viewport/displays.hxx"
#include "rhino/widgets/drawing/styles.hxx"
#include "rhino/widgets/drawing/views.hxx"
#include "rhino/widgets/interaction/drags.hxx"
#include "rhino/widgets/interaction/events.hxx"
#include "rhino/widgets/interaction/gestures.hxx"
#include "rhino/widgets/interaction/guides.hxx"
#include "rhino/widgets/interaction/holds.hxx"
#include "rhino/widgets/interaction/pointers.hxx"
#include "rhino/widgets/lists/display_lists.h"
#include "rhino/widgets/lists/display_lists.hxx"
#include "rhino/widgets/lists/evaluations.hxx"
#include "rhino/widgets/lists/motions.hxx"
#include "rhino/widgets/lists/rows.hxx"
#include "rhino/widgets/lists/scalars.hxx"
#include "rhino/widgets/primitives/picking.hxx"
#include "rhino/widgets/primitives/shapes.hxx"
#include "rhino/widgets/text/formats.hxx"
#include "rhino/widgets/text/labels.hxx"
#include "rhino/widgets/text/lettering.hxx"

#include "entries.hxx"
#include "scenes.h"
#include "scenes.hxx"

using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::One_of;
using data::outcomes::Overloaded;
using data::outcomes::present;
using data::outcomes::require;

namespace rhino::widgets {

// --- [VALUES] --------------------------------------------------------------------------

namespace {

constexpr auto chord_modifiers = NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagCommand;

// --- [TYPES] ---------------------------------------------------------------------------

struct Scroll {
    double distance;
    bool precise;
    NSEventPhase phase;
};

struct Value_edit {
    Held_part target;
    std::uint32_t component;
    double value;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PARTS]

auto available(const List& list, std::uint32_t part) -> bool {
    return !is_disabled(list, part) && !list.marked[part].hidden && !magic_enum::enum_flags_test(list.rows->presence, rhino_presence_flags_hidden);
}

auto eligible(const List& list, std::uint32_t part) -> bool { return part < list.rows->parts.size() && list.rows->parts[part].input.kind != rhino_input_kind_passive && available(list, part); }

auto dismissal_of(const Overlay& overlay, const ON_UUID& viewport) -> std::optional<Held_part> {
    const auto is_dismissal = [&](const rhino_part& part) { return menu_backdrop(part) && belongs_to(part, viewport); };
    auto dismissals = overlay.lists() | std::views::transform([&](const std::shared_ptr<List>& shown) {
        const auto& parts = shown->rows->parts;
        const auto back = std::ranges::find_last_if(parts, is_dismissal);
        return back.empty() ? std::nullopt : Held_part::at(shown, static_cast<std::uint32_t>(back.begin() - parts.begin()));
    }) | std::views::join;
    return borrowed(dismissals.begin(), dismissals.end());
}

auto focus_view(List& list, std::optional<const CRhinoViewport&> viewport) -> std::optional<Evaluation&> {
    return viewport.and_then([&list](const CRhinoViewport& view) { return shown_in(list, view, std::nullopt, View_source::published); }).and_then([&list](Evaluation& evaluation) {
        return borrowed(evaluation.published->defined == list.defined ? &evaluation : nullptr);
    });
}

auto takes_focus(const List& list, Evaluation& view, std::uint32_t part) -> bool { return eligible(list, part) && is_selected(Reader{list, view, part}, {}); }

auto stops_in(const Overlay& overlay, std::optional<const CRhinoViewport&> viewport, const std::optional<Held_part>& menu, std::optional<Clock::time_point> offline = {}) -> std::vector<Part> {
    std::vector<Part> stops;
    std::ranges::for_each(overlay.lists(), [&](const std::shared_ptr<List>& list) {
        const auto view = focus_view(*list, viewport).or_else([&] { return offline.transform([&](auto now) -> Evaluation& { return viewless(*list, now); }); });
        const auto& parts = list->rows->parts;
        const auto offered = [&](std::uint32_t part) {
            const bool in_menu = !menu || (list == menu->list && part > menu->index && magic_enum::enum_flags_test(parts[part].flags, rhino_part_flags_menu));
            return view && in_menu && takes_focus(*list, *view, part);
        };
        const auto candidates = indices_of(parts) | std::views::filter(offered) | std::ranges::to<std::vector>();
        ankerl::unordered_dense::map<std::uint32_t, std::uint32_t> choices;
        const auto selected = [&](std::uint32_t part) {
            const auto& input = parts[part].input;
            return equal(list->values[input.component].current, input.choice);
        };
        const auto chooses = [&](std::uint32_t part) { return parts[part].input.kind == rhino_input_kind_choose; };
        std::ranges::for_each(candidates | std::views::filter(chooses), [&](std::uint32_t part) {
            const auto [chosen, first] = choices.try_emplace(parts[part].input.component, part);
            chosen->second = !first && !selected(chosen->second) && selected(part) ? part : chosen->second;
        });
        const auto retained = [&](std::uint32_t part) { return !chooses(part) || choices.at(parts[part].input.component) == part; };
        stops.append_range(candidates | std::views::filter(retained) | std::views::transform([handle = list->handle](std::uint32_t part) { return Part{.list = handle, .part = part}; }));
    });
    return stops;
}

}

auto Held_part::available_in(const CRhinoViewport& viewport) const -> bool { return list->current(defined) && belongs_to(row(), viewport.ViewportId()) && available(*list, index); }

auto stops_of(const Overlay& overlay, const CRhinoViewport& viewport) -> std::vector<Part> {
    return overlay.shows(viewport) ? stops_in(overlay, viewport, dismissal_of(overlay, viewport.ViewportId())) : std::vector<Part>{};
}

auto stops_of(const Overlay& overlay, const ON_UUID& id) -> std::vector<Part> {
    return ON_UuidIsNil(id) ? stops_in(overlay, {}, {}, overlay.last_at)
                            : viewport::viewport_in(overlay.binding.document, std::bit_cast<rhino_uuid>(id))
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
        const double gear = gear_of(flags);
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
    const auto shown = [&](CRhinoViewport& view) { return borrowed(covers(document, view) && overlay.shows(view) ? &view : nullptr); };
    const auto at = [&](unsigned int serial) { return viewport::viewport_of(serial).and_then(shown); };
    const auto authority = overlay.gesture.authority();
    const auto editor = borrowed(overlay.entry.get()).transform(&CRhinoUserInterfaceObject::IsBoundToViewport).value_or(0U);
    const unsigned int captured = authority ? authority->contact.origin.viewport_serial : 0U;
    const auto focused = overlay.focus ? overlay.focus_viewport : 0U;
    const unsigned int fixed = editor != 0U ? editor : captured != 0U ? captured : focused != 0U ? focused : overlay.binding.viewport;
    const auto pointed = [&] { return overlay.pointer.transform(&Pointer_position::viewport).and_then(at); };
    const auto active = [&] {
        const auto serial = document == CRhinoDoc::NullRuntimeSerialNumber ? overlay.binding.document : document;
        return borrowed(CRhinoDoc::FromRuntimeSerialNumber(serial == CRhinoDoc::NullRuntimeSerialNumber ? CRhinoDoc::ModelessUserInterfaceDocSerialNumber() : serial))
            .and_then([](const CRhinoDoc& doc) { return borrowed(doc.ActiveView()); })
            .and_then([&shown](CRhinoView& view) { return shown(view.ActiveViewport()); });
    };
    return fixed != 0U ? at(fixed) : pointed().or_else(active);
}

namespace {

auto mouse_at(const Overlay& overlay, unsigned int document) -> std::optional<CRhinoMouseEventArgs> {
    return viewport_for(overlay, document).transform([&](CRhinoViewport& viewport) {
        const bool same_viewport = overlay.pointer && overlay.pointer->viewport == viewport.RuntimeSerialNumber();
        const ON_2iPoint at = same_viewport ? ON_2iPoint{ON_Round(static_cast<double>(overlay.pointer->device.x)), ON_Round(static_cast<double>(overlay.pointer->device.y))}
                                            : center_of(viewport).value_or(ON_2iPoint::Origin);
        return CRhinoMouseEventArgs{at.x, at.y, CRhinoMouseCallback::no_mouse_button, &viewport};
    });
}

auto locate_in(const Overlay& overlay, const CRhinoViewport& viewport, ON_2dPoint pixel, Clock::time_point now) -> std::optional<Pointer_hit> {
    struct Located : Hit {
        Part_reference target;
    };

    const auto live = [&](const std::shared_ptr<List>& list) { return magic_enum::enum_flags_test(presentation(*list, viewport).flags, rhino_display_presentation_flags_live); };
    return nearest_of(overlay.lists() | std::views::filter(live), [&](const std::shared_ptr<List>& list) {
        const auto definition = list->defined;
        const auto picked = waits(overlay, *list, viewport) ? std::nullopt : pick(*list, viewport, pixel, {.responsive = true}, now, View_source::published);
        return picked.and_then([&](Hit hit) {
            const Part_reference target{.at = {.list = list->handle, .part = hit.part}, .defined = definition, .id = hit.identity};
            return target.index_in(*list).transform([&](std::uint32_t part) {
                hit.part = part;
                return Located{hit, {.at = {.list = list->handle, .part = part}, .defined = list->defined, .id = hit.identity}};
            });
        });
    }).transform([](const Located& located) {
        const auto world = located.source || located.surface || !located.selection_point.IsValid() ? located.contact_world : std::optional{located.selection_point};
        return Pointer_hit{.target = located.target, .station = located.selection_point, .surface = located.surface, .source = located.source, .world = world, .pictured = located.pictured};
    });
}

auto approach(const Overlay& overlay, const Pointer_position& pointer, Clock::time_point now) -> void {
    const Interaction::Pointer held{.viewport = pointer.viewport, .at = ON_2dPoint{pointer.device}};
    const auto active = viewport::viewport_of(pointer.viewport);
    std::ranges::for_each(overlay.lists(), [&](const std::shared_ptr<List>& list) {
        const auto near = [&] {
            return active.and_then([&](const CRhinoViewport& view) { return shown_in(*list, view, now); })
                .transform([&](Evaluation& evaluation) { return approached(*list, evaluation, held.at); })
                .value_or(false);
        };
        const auto& interaction = list->interaction;
        const bool pointing = interaction.hovered.part && !interaction.held() && list->rows->parts[*interaction.hovered.part].readout.count != 0U;
        const bool crossed = interaction.pointer && interaction.pointer->viewport != pointer.viewport;
        const bool changed = interaction.pointer != held && (list->rows->tracks_pointer || pointing || (!list->rows->nearby.empty() && (crossed || near())));
        list->interaction.pointer = held;
        const auto refresh = changed ? borrowed(list.get()) : std::nullopt;
        std::ranges::for_each(refresh, [](List& shown) static {
            ++shown.revision;
            redraw(shown);
        });
    });
}

auto hover_over(Overlay& overlay, Hover_state& hovered, const std::optional<Pointer_hit>& hit, Clock::time_point now) -> std::optional<Hover> {
    const std::uint32_t held = modifiers();
    const auto active_serial = overlay.pointer.transform(&Pointer_position::viewport).value_or(0U);
    const auto former = hovered.target;
    std::ranges::for_each(overlay.lists(), [&](const std::shared_ptr<List>& list) {
        const auto part = hit && hit->part().list == list->handle ? hit->target.index_in(*list) : std::nullopt;
        const bool resumed =
            part && former && former->target.at.list == list->handle && former->target.defined != list->defined && former->target.index_in(*list) == part && list->interaction.hovered.part == part;
        const auto station = part.and_then([&](std::uint32_t index) {
            const auto motions = drag_motions(*list->rows, index);
            return std::ranges::contains(motions, rhino_motion_kind_outward, &rhino_motion::kind) ? std::optional{hit->station} : std::nullopt;
        });
        interact(*list, now, [&](Interaction& next) {
            std::ranges::for_each(station, [&](const ON_3dPoint& at) { next.station = at; });
            const auto& current = next.hovered;
            const bool owns = current.viewport == active_serial || (former && former->target.at.list == list->handle && former->viewport == current.viewport);
            const auto entering = part || owns || !current.part ? std::optional{Interaction::Target::at(part, active_serial)} : std::nullopt;
            std::ranges::for_each(entering, [&](const Interaction::Target& update) {
                next.hovered = update;
                next.modifiers = held;
                next.pointer = overlay.pointer ? list->interaction.pointer : std::nullopt;
            });
        });
        const auto adopted = resumed ? std::optional{Event::in(rhino_display_event_kind_hovered, viewport::viewport_of(active_serial), list->interaction.hovered.part)} : std::nullopt;
        std::ranges::for_each(adopted, [&](const Event& event) { notify(*list, event); });
    });
    const auto found = hit.and_then([&overlay](const Pointer_hit& at) { return overlay.part_of(at.target); });
    const auto target = found.transform([&](const Held_part& row) { return Hover_target{.target = row.reference(), .viewport = active_serial, .adjustable = row.row().step.count != 0U}; });
    const auto previous = std::exchange(hovered.target, target);
    const auto look = [&](const Held_part& row) {
        const rhino_part& part = row.row();
        const auto pull = [&] {
            const auto axis = row.list->evaluation(active_serial).transform([&](Evaluation& evaluation) { return pull_of(Reader{*row.list, evaluation, row.index}); });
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
        return Hover{.cursor = cursor(part.input.kind), .tooltip = part.tooltip.count != 0U ? text_of(*row.rows, part.tooltip) : ON_wString::EmptyString};
    };
    const auto focus_of = [&](const Hover_target& selected) { return std::tuple{overlay.part_of(selected.target).transform(&Held_part::part), selected.viewport, selected.adjustable}; };
    const auto typed_at = [&](CRhinoDoc& document, const ON_UUID& viewport) {
        const std::shared_ptr<const Overlays> shown = overlay.siblings.lock();
        const bool resting = document.InCommand() == 0 && document.InGet() == nullptr && overlay.gesture.stage() == Stage::idle && (shown == nullptr || !shown->typing()) && !overlay.navigated();
        const auto taken = resting && target && target->adjustable ? target : std::nullopt;
        const auto given_back = resting && !taken && !dismissal_of(overlay, viewport) ? borrowed(overlay.canvas.get()) : std::nullopt;
        std::ranges::for_each(taken, [&](const Hover_target& stepped) { take_focus(overlay, document, stepped.target.at, CRhinoUserInterfaceObject::FocusReason::Pointer, now, stepped.viewport); });
        std::ranges::for_each(given_back, [&document](Canvas& canvas) { canvas.release_keyboard_focus(document.RuntimeSerialNumber()); });
    };
    const auto changed_focus = previous.transform(focus_of) != target.transform(focus_of) ? target.or_else([&] { return previous; }) : std::nullopt;
    const auto viewport = changed_focus.and_then([](const Hover_target& selected) { return viewport::viewport_of(selected.viewport); });
    std::ranges::for_each(viewport, [&](const CRhinoViewport& view) {
        const auto document = borrowed(CRhinoDoc::FromRuntimeSerialNumber(view.DocumentRuntimeSerialNumber()));
        std::ranges::for_each(document, [&](CRhinoDoc& owning) { typed_at(owning, view.ViewportId()); });
    });
    const auto appearance = [&] { return target.and_then([&](const Hover_target& at) { return overlay.part_of(at.target); }).transform(look).value_or(Hover{}); };
    const auto changed = previous != target && hovered.target == target ? std::optional{appearance()} : std::nullopt;
    return changed.and_then([&hovered](Hover next) { return std::exchange(hovered.appearance, next) == next ? std::nullopt : std::optional{std::move(next)}; });
}

auto hover_in(Overlay& overlay, Hover_state& hovered, std::optional<Pointer_hit> hit, Clock::time_point now) -> std::optional<Hover> {
    return overlay.navigated() || overlay.entry ? std::nullopt : hover_over(overlay, hovered, hit, now);
}

// --- [GESTURES]

auto readout_of(const std::shared_ptr<List>& list, std::uint32_t part, const CRhinoDoc& document, unsigned int viewport, Clock::time_point now) -> std::optional<ON_wString> {
    return Held_part::at(list, part).transform([&](const Held_part& held) {
        const Reader reader{*held.list, viewless(*held.list, now), part};
        return std::ranges::fold_left(readout_words_of(reader, held.row().readout, 0U, document, format_space(viewport)) | std::views::transform(&Word::text), ON_wString{}, std::plus{});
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

auto hit_contact(const CRhinoViewport& viewport, Pointer pointer, const Pointer_hit& hit) -> rhino_display_pointer {
    pointer.point = hit.world.value_or(hit.source ? ON_3dPoint::UnsetPoint : pointer.point);
    return pointer_contact(viewport, pointer, hit.source);
}

auto clear_press(const Pressing& pressing, Clock::time_point now) -> void {
    std::ranges::for_each(pressing.current(), [&](std::uint32_t) { interact(*pressing.list, now, [](Interaction& next) { next.pressed.reset(); }); });
}

auto cancel(const std::shared_ptr<Authority>& authority, Clock::time_point now) -> void {
    const auto list = authority && authority->finish() ? authority->list.lock() : nullptr;
    std::ranges::for_each(borrowed(list.get()), [&](List& held) {
        authority->canceled(held);
        settle(held, now);
    });
}

auto entry_for(const Overlay& overlay, const std::shared_ptr<Authority>& authority) -> std::optional<std::shared_ptr<Entry>> {
    return authority && overlay.entry && overlay.entry->authority() == authority ? std::optional{overlay.entry} : std::nullopt;
}

auto commit_steps(Overlay& overlay, Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    return present(overlay.gesture.take<std::shared_ptr<Step_edit>>(), values::Rhino_error::declined).and_then([&](const std::shared_ptr<Step_edit>& edit) {
        auto held = std::move(edit->held);
        return edit->moved ? commit(overlay, std::move(held), now) : std::expected<void, values::Rhino_error>{};
    });
}

auto admits(const Overlay& overlay, const Pointer_drag& drag, const CRhinoViewport& view) -> bool {
    const auto& active = *drag.held;
    const auto same_view = drag.down.viewport == view.RuntimeSerialNumber();
    const auto original = viewport::viewport_of(drag.down.viewport);
    const auto portable = drag.grabbed && !active.drag->pull && active.drag->guide.sets(rhino_drag_flags_portable);
    return active.authority->active() && active.authority->document == view.DocumentRuntimeSerialNumber() && overlay.shows(view) && overlay.list_of(active.list->handle) == active.list
           && magic_enum::enum_flags_test(presentation(*active.list, view).flags, rhino_display_presentation_flags_live) && original && overlay.shows(*original)
           && (same_view || (portable && !drag.pictured))
           && active.part()
                  .transform([&](std::uint32_t part) {
                      const auto& row = active.list->rows->parts[part];
                      return eligible(*active.list, part) && row.input.kind == rhino_input_kind_hold && belongs_to(row, view.ViewportId()) && belongs_to(row, original->ViewportId())
                             && (!drag.pictured || active.list->rows->facts[part].picture);
                  })
                  .value_or(false);
}

auto ownership_of(const Overlay& overlay [[clang::lifetimebound]], const Pointer_drag& drag [[clang::lifetimebound]], unsigned int serial) {
    return [&overlay, &drag, serial, authority = drag.held->authority] {
        return overlay.gesture.authority() == authority && viewport::viewport_of(serial).transform([&](const CRhinoViewport& current) { return admits(overlay, drag, current); }).value_or(false);
    };
}

auto solve(Pointer_drag& dragging, const CRhinoViewport& viewport, const CRhinoMouseEventArgs& mouse, const Pointer_position& position, Clock::time_point now, std::invocable auto owns)
    -> std::expected<ON_Xform, values::Rhino_error> {
    Holding& held = *dragging.held;
    const auto& drag = *held.drag;
    return require(!dragging.sampling && owns(), values::Rhino_error::declined).and_then([&] {
        dragging.sampling = true;
        const auto done = boost::scope::make_scope_exit([&dragging] noexcept { dragging.sampling = false; });
        const auto observed = pointer_of(mouse, now);
        auto observation = pointer_contact(viewport, observed);
        const auto& origin = held.authority->contact.origin;
        const double scale = origin.dpi > 0.0 && observation.dpi > 0.0 ? origin.dpi / observation.dpi : 1.0;
        const auto captured = known(observation.device).transform([&](ON_2dPoint device) { return ON_2dPoint{device.x * scale, device.y * scale}; });
        const auto scrub = [&](Pointer pointer) {
            const auto delta = captured.and_then([&](ON_2dPoint device) { return known(origin.device).transform([&](ON_2dPoint initial) { return device - initial; }); });
            pointer.screen = delta.transform([&](ON_2dVector movement) { return drag.screen + movement; }).value_or(observed.screen);
            return pointer;
        };
        const auto source =
            position.viewport == dragging.down.viewport ? dragging.pictured.and_then([&](const ON_Xform& picture) { return screen_point(picture, ON_3dPoint{position.device}); }) : std::nullopt;
        observation.source = source.transform([](ON_2dPoint at) { return std::bit_cast<rhino_vector2d>(at); }).value_or(observation.source);
        const auto remap = [&](const ON_3dPoint& grabbed) -> std::optional<ON_2dVector> {
            ON_Xform screen;
            const auto projected = [&](const ON_Xform& transform) -> std::optional<ON_2dVector> {
                const auto anchor = screen_point(transform, drag.start);
                const auto contact = screen_point(transform, grabbed);
                return anchor && contact ? std::optional{*anchor - *contact} : std::nullopt;
            };
            return viewport.VP().GetXform(ON::world_cs, ON::screen_cs, screen) ? projected(screen) : std::nullopt;
        };
        const auto offset = position.viewport == dragging.down.viewport ? std::optional{dragging.offset} : dragging.grabbed.and_then(remap);
        const auto read = drag.pull ? std::expected<Pointer, values::Rhino_error>{scrub(observed)}
                                    : present(offset, values::Rhino_error::missing).and_then([&](const ON_2dVector& shifted) { return dragging.solver->at(mouse, shifted, now); });
        return read.and_then([&](const Pointer& sample) -> std::expected<ON_Xform, values::Rhino_error> {
            const auto previous = dragging.accepted;
            const bool same = previous && previous->viewport == position.viewport && previous->pointer.same_input(sample);
            const auto apply = [&] -> std::expected<ON_Xform, values::Rhino_error> {
                held.observation = Pointer_observation{.at = now, .pointer = observation};
                const auto restore_observation = boost::scope::make_scope_exit([&held] noexcept { held.observation.reset(); });
                return apply_move(held, viewport, sample).and_then([&](const ON_Xform& transform) {
                    return require(owns(), values::Rhino_error::declined).transform([&] {
                        dragging.accepted = Accepted_pointer{.pointer = sample, .transform = transform, .viewport = position.viewport};
                        return transform;
                    });
                });
            };
            return require(owns(), values::Rhino_error::declined).and_then([&] { return same ? std::expected<ON_Xform, values::Rhino_error>{previous->transform} : apply(); });
        });
    });
}

auto start_dragging(const std::shared_ptr<List>& list, std::uint32_t part, const CRhinoViewport& viewport, const Pointer& at, const Pointer_position& down, const std::shared_ptr<Authority>& authority)
    -> std::expected<std::shared_ptr<Pointer_drag>, values::Rhino_error> {
    return press(list, part, at, viewport.DocumentRuntimeSerialNumber(), viewport, authority).and_then([&](Hold held) {
        auto solver = std::make_unique<Resolver>(held->drag->guide, held->authority->document);
        return solver->configured().transform([&] { return std::make_shared<Pointer_drag>(Pointer_drag{.held = std::move(held), .solver = std::move(solver), .down = down}); });
    });
}

auto choice_of(Held_part target) -> Value_edit {
    const rhino_input input = target.row().input;
    return {.target = std::move(target), .component = input.component, .value = input.choice};
}

auto vacate(Overlay& overlay, Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    const auto edit = overlay.gesture.editing<Step_edit>();
    const auto cancel_held = [&] {
        overlay.gesture.abandon(overlay.gesture.stage() == Stage::held ? overlay.gesture.authority() : nullptr, now);
        return std::expected<void, values::Rhino_error>{};
    };
    return (edit && !edit->sampling ? commit_steps(overlay, now) : cancel_held()).and_then([&] { return require(overlay.gesture.stage() == Stage::idle, values::Rhino_error::declined); });
}

auto retains(const Overlay& overlay, const Held_part& held) -> bool { return held.list->current(held.defined) && overlay.list_of(held.list->handle) == held.list; }

auto press_value(Overlay& overlay, const Held_part& target, std::uint32_t component, unsigned int serial, const Pointer& pointer, bool from_pointer, const std::shared_ptr<Authority>& capture = {})
    -> std::expected<Hold, values::Rhino_error> {
    return vacate(overlay, pointer.at).and_then([&] { return present(viewport::viewport_of(serial), values::Rhino_error::declined); }).and_then([&](const CRhinoViewport& view) {
        return require(retains(overlay, target) && overlay.shows(view), values::Rhino_error::declined).and_then([&] {
            const auto document = view.DocumentRuntimeSerialNumber();
            const auto id = view.ViewportId();
            const auto authority = capture ? capture : acquire(target.list, target.index, document, pointer.at, from_pointer ? pointer_contact(view, pointer) : pointer_contact(view));
            auto pressed = drag_of(*target.rows, target.index) ? press(target.list, target.index, pointer, document, view, authority)
                                                               : press(target.list, std::array{component}, document, pointer.at, target.index, authority);
            return std::move(pressed).transform([id](Hold held) {
                held->viewport = id;
                return held;
            });
        });
    });
}

auto apply_change(Overlay& overlay, const CRhinoMouseEventArgs& mouse, const Value_edit& change, Clock::time_point now, bool from_pointer = false, const std::shared_ptr<Authority>& capture = {})
    -> std::expected<void, values::Rhino_error> {
    const Held_part& target = change.target;
    const auto begin = [&](const CRhinoViewport& view) { return press_value(overlay, target, change.component, view.RuntimeSerialNumber(), pointer_of(mouse, now), from_pointer, capture); };
    return present(mouse.Viewport(), values::Rhino_error::declined)
        .and_then(begin)
        .and_then([&](Hold held) {
            held->authority->announce();
            return require(held->authority->active(), values::Rhino_error::declined).and_then([&] { return apply_move(*held, change.component, change.value, now); }).and_then([&] {
                return commit(overlay, std::move(held), now);
            });
        })
        .or_else([&](values::Rhino_error refusal) -> std::expected<void, values::Rhino_error> {
            redraw(*target.list);
            return std::unexpected{refusal};
        });
}

auto run(
    Overlay& overlay, const Held_part& held, std::optional<const CRhinoViewport&> view, std::uint32_t edit, ON_3dPoint point, Clock::time_point now, std::optional<rhino_display_contact> contact = {})
    -> std::expected<void, values::Rhino_error> {
    auto event = Event::in(rhino_display_event_kind_ran, view, held.index, point, edit);
    event.contact = contact.or_else([&] { return view.transform([&](const CRhinoViewport& current) { return contact_of(held.defined, held.index, pointer_contact(current)); }); });
    const auto origin = view.transform(serial_of);
    const auto still_shown = [&](const CRhinoViewport& current) { return overlay.shows(current) && belongs_to(held.row(), event.viewport); };
    const auto ready = contact && contact->hold != 0U ? require(overlay.gesture.stage() == Stage::idle, values::Rhino_error::declined) : vacate(overlay, now);
    return ready.and_then([&] {
        const bool scoped = origin.and_then([](unsigned int serial) { return viewport::viewport_of(serial); }).transform(still_shown).value_or(!origin);
        return require(scoped && retains(overlay, held), values::Rhino_error::declined).and_then([&] { return raise(*held.list, event); });
    });
}

auto enter_at(Overlay& overlay, Part target, const CRhinoMouseEventArgs& mouse, Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    const auto port = borrowed(mouse.Viewport()).transform(serial_of).value_or(0U);
    return present(mouse.Document(), values::Rhino_error::declined).and_then([&](CRhinoDoc& document) { return enter_value(overlay, document, target, std::nullopt, now, std::nullopt, port); });
}

auto click(Overlay& overlay, const CRhinoMouseEventArgs& mouse, const Held_part& held, Activation action, Clock::time_point now, std::optional<rhino_display_contact> contact = {})
    -> std::expected<void, values::Rhino_error> {
    const rhino_range stated = held.row().click;
    const ON_2dPoint at = contact.and_then([](const rhino_display_contact& pressed) { return known(pressed.sampled.source); }).value_or(ON_2dPoint::Origin);
    return action == Activation::invoke && stated.count != 0U ? run(overlay, held, borrowed<const CRhinoViewport>(mouse.Viewport()), stated.first, at, now, contact)
                                                              : enter_at(overlay, held.part(), mouse, now);
}

auto activate(Overlay& overlay,
    const CRhinoMouseEventArgs& mouse,
    const Held_part& target,
    Activation action,
    ON_3dPoint point,
    Clock::time_point now,
    std::optional<rhino_display_contact> contact = {},
    const std::shared_ptr<Authority>& capture = {}) -> std::expected<void, values::Rhino_error> {
    switch (target.row().input.kind) {
    case rhino_input_kind_press:
        return run(overlay, target, borrowed<const CRhinoViewport>(mouse.Viewport()), target.row().input.edit, point, now, contact);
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

auto Gesture::stage() const -> Stage {
    return visit(Overloaded{
        [](std::monostate) { return Stage::idle; },
        [](const One_of<Waiting, Running> auto&) { return Stage::commanded; },
        [](const One_of<Pressing, std::shared_ptr<Pointer_drag>, std::shared_ptr<Step_edit>> auto&) { return Stage::held; }
    });
}

auto Gesture::target() const -> std::optional<Part> {
    return visit(Overloaded{
        [](const Waiting& active) { return std::optional{active.target.part()}; },
        [](const Pressing& active) {
            return active.authority && active.authority->active() ? active.current().transform([&](std::uint32_t index) { return Part{.list = active.list->handle, .part = index}; }) : std::nullopt;
        },
        []<One_of<Pointer_drag, Step_edit> Edit>(const std::shared_ptr<Edit>& active) {
            const auto& held = active->held;
            return held ? held->part().transform([&held](std::uint32_t part) { return Part{.list = held->list->handle, .part = part}; }) : std::nullopt;
        },
        [](const One_of<std::monostate, Running> auto&) { return std::optional<Part>{}; }
    });
}

auto Gesture::authority() const -> std::shared_ptr<Authority> {
    return visit(Overloaded{
        [](std::monostate) { return std::shared_ptr<Authority>{}; },
        [](const One_of<Waiting, Running, Pressing> auto& held) { return held.authority; },
        []<One_of<Pointer_drag, Step_edit> Edit>(const std::shared_ptr<Edit>& active) { return active->held ? active->held->authority : nullptr; }
    });
}

auto waits(const Overlay& overlay, const List& list, const CRhinoViewport& viewport) -> bool {
    const bool asked = magic_enum::enum_flags_test(list.rows->presence, rhino_presence_flags_waits) && overlay.gesture.stage() == Stage::idle;
    return asked
           && borrowed(CRhinoDoc::FromRuntimeSerialNumber(viewport.DocumentRuntimeSerialNumber())).transform([](const CRhinoDoc& document) { return document.InGet() != nullptr; }).value_or(false);
}

auto commit(const Overlay& overlay, Hold held, Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    return require(overlay.gesture.stage() == Stage::idle && held->authority->active(), values::Rhino_error::declined).and_then([&] {
        const auto document = borrowed(CRhinoDoc::FromRuntimeSerialNumber(held->authority->document));
        const auto viewport = held->authority->contact.sampled.viewport_serial;
        const auto text = document.and_then([&](const CRhinoDoc& doc) { return held->part().and_then([&](std::uint32_t part) { return readout_of(held->list, part, doc, viewport, now); }); });
        return drop(std::move(held), now).transform([&] { announce(text); });
    });
}

auto Gesture::abandon(std::shared_ptr<Authority> capture, Clock::time_point now) -> void {
    const auto ended = capture && capture == authority() ? std::optional{std::exchange(*this, Gesture{})} : std::nullopt;
    std::ranges::for_each(ended, [&](const Gesture& prior) {
        capture->at = now;
        capture->revoke();
        prior.visit(Overloaded{
            [&](const Waiting& waiting) { cancel(waiting.authority, now); },
            [&](const Pressing& pressed) {
                clear_press(pressed, now);
                cancel(pressed.authority, now);
            },
            [](const One_of<std::monostate, Running, std::shared_ptr<Pointer_drag>, std::shared_ptr<Step_edit>> auto&) {}
        });
    });
}

auto interrupt(const Overlays& overlays, const std::shared_ptr<List>& list, std::uint64_t hold, Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    return present(authority_for(*list, hold), values::Rhino_error::missing).transform([&](const std::shared_ptr<Authority>& authority) {
        const auto snapshot = overlays.snapshot();
        authority->at = now;
        authority->revoke();
        std::ranges::for_each(snapshot, [&](const std::shared_ptr<Overlay>& overlay) {
            overlay->interrupt_scroll(list->handle, hold);
            std::ranges::for_each(entry_for(*overlay, authority), [&](const std::shared_ptr<Entry>& entry) { entry->close(*overlay, now); });
            overlay->gesture.abandon(authority, now);
        });
    });
}

namespace {

auto unfocus(const Overlay& owner, const std::optional<Part_reference>& previous, unsigned int viewport, Clock::time_point now) -> void {
    const auto list = previous ? owner.list_of(previous->at.list) : nullptr;
    const auto departed = borrowed(list && list->interaction.focused.viewport == viewport ? list.get() : nullptr);
    std::ranges::for_each(departed, [now](List& held) { interact(held, now, [](Interaction& next) { next.focused = {}; }); });
}

}

auto take_focus(Overlay& overlay, CRhinoDoc& document, Part part, CRhinoUserInterfaceObject::FocusReason reason, Clock::time_point now, unsigned int viewport) -> void {
    const bool navigated = reason != CRhinoUserInterfaceObject::FocusReason::Pointer;
    const auto prior = overlay.focus;
    const auto previous = overlay.focus_viewport;
    const auto model = document.RuntimeSerialNumber();
    overlay.focus_document = model;
    overlay.focus_viewport = viewport != 0U ? viewport : viewport_for(overlay, overlay.focus_document).transform(serial_of).value_or(0U);
    const auto selected = overlay.part_of(part);
    const auto menu = [](const Held_part& held) static { return magic_enum::enum_flags_test(held.row().flags, rhino_part_flags_menu); };
    const auto navigation = [&] {
        const auto opener = prior && previous == overlay.focus_viewport && prior->at.list == part.list ? overlay.part_of(*prior) : std::nullopt;
        const auto parent = opener && !menu(*opener) ? prior : overlay.navigation.and_then(&Overlay::Navigation::opener);
        return Overlay::Navigation{.pointer = overlay.pointer, .opener = menu(*selected) ? parent : std::nullopt};
    };
    overlay.navigation = navigated && selected ? std::optional{navigation()} : std::nullopt;
    overlay.focus = selected.transform(&Held_part::reference);
    const auto target = overlay.focus;
    const auto serial = overlay.focus_viewport;
    const auto canvas = overlay.canvas;
    const auto current = [&] { return overlay.focus == target && overlay.focus_viewport == serial && overlay.focus_document == model; };
    const auto navigating_canvas = borrowed(navigated ? canvas.get() : nullptr);
    std::ranges::for_each(navigating_canvas, &Canvas::clear_hover);
    const auto receiving = borrowed(canvas && current() && !canvas->HasKeyboardFocus() ? canvas.get() : nullptr);
    std::ranges::for_each(receiving, [&](Canvas& surface) { surface.SetKeyboardFocus(&document, reason); });
    unfocus(overlay, prior && prior->at.list != part.list && current() ? prior : std::nullopt, previous, now);
    std::ranges::for_each(overlay.lists() | std::views::take_while([&](const auto&) { return current(); }), [&](const std::shared_ptr<List>& shown) {
        const auto focused = shown->handle == part.list ? Interaction::Target::at(navigated && target ? target->index_in(*shown) : std::nullopt, serial) : shown->interaction.focused;
        interact(*shown, now, [&](Interaction& next) {
            next.hovered = next.hovered.leaving(navigated ? std::optional{serial} : std::nullopt);
            next.focused = focused;
        });
    });
    const auto reached = current() && navigated && target ? overlay.part_of(*target) : std::nullopt;
    announce(reached.and_then([&](const Held_part& focused) {
        return values::open_document(model).transform([&](const CRhinoDoc& live) { return readout_of(focused.list, focused.index, live, serial, now); }).value_or(std::nullopt);
    }));
}

auto focus(State& state, std::uint32_t document, Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    const values::Protected_region region;

    struct Candidate {
        std::shared_ptr<Overlay> overlay;
        double distance;
    };

    const auto candidates = [&](const CRhinoViewport& viewport, ON_2iPoint middle, const ON_Xform& screen) {
        const ON_2dPoint center{static_cast<double>(middle.x), static_cast<double>(middle.y)};
        const auto distance = [&](const Overlay& overlay) {
            return std::ranges::fold_left(overlay.lists(), ON_UNSET_POSITIVE_VALUE, [&](double nearest, const std::shared_ptr<List>& list) {
                ON_BoundingBox box = bounds_of(*list, viewport, now);
                return box.IsValid() && box.Transform(screen) ? std::min(nearest, ON_2dPoint{box.Center()}.DistanceTo(center)) : nearest;
            });
        };
        auto shown = state.overlays->snapshot()
                     | std::views::filter([&viewport](const std::shared_ptr<Overlay>& held) { return held->shows(viewport); })
                     | std::views::transform([&](const std::shared_ptr<Overlay>& held) { return Candidate{.overlay = held, .distance = distance(*held)}; })
                     | std::ranges::to<std::vector>();
        std::ranges::stable_sort(shown, {}, &Candidate::distance);
        return shown;
    };
    return values::document_of(document).and_then([&](CRhinoDoc& target) {
        return present(target.ActiveView(), values::Rhino_error::missing).and_then([&](const CRhinoView& view) {
            const CRhinoViewport& viewport = view.ActiveViewport();
            ON_Xform screen;
            const auto middle = viewport.VP().GetXform(ON::world_cs, ON::screen_cs, screen) ? center_of(viewport) : std::nullopt;
            const auto nearest = middle ? candidates(viewport, *middle, screen) : std::vector<Candidate>{};
            return require(!nearest.empty(), values::Rhino_error::missing).and_then([&] {
                return require(std::ranges::any_of(nearest, [&](const Candidate& held) { return held.overlay->canvas->enter(target, Direction::forward, now); }), values::Rhino_error::declined);
            });
        });
    });
}

namespace {

auto handle_mouse_down(Overlay& overlay, const CRhinoDoc& source, const CRhinoMouseEventArgs& mouse, const Pointer_position& pointer, std::optional<Pointer_hit> hit, Clock::time_point now) -> void {
    const bool secondary = mouse.MouseButton() == CRhinoMouseCallback::right_mouse_button;
    const bool acceptable = mouse.MouseButton() == CRhinoMouseCallback::left_mouse_button || (secondary && overlay.has_secondary(hit));
    const auto model = source.RuntimeSerialNumber();
    const auto serial = pointer.viewport;
    const auto act = [&](const Held_part& held, CRhinoDoc& document, const CRhinoViewport& viewport) {
        List& list = *held.list;
        const rhino_part& part = held.row();
        const auto target = held.part();
        const bool resets = !secondary && part.step.count != 0U && (modifiers() & NSEventModifierFlagCommand) != 0U;
        const auto port = [&] { return list.evaluation(pointer.viewport); };
        const auto down = pointer_of(mouse, now);
        const auto observed = hit_contact(viewport, down, *hit);
        const auto acquire = [&] { return widgets::acquire(held.list, held.index, model, now, observed); };
        const auto capture = [&](std::optional<NSCursor*> cursor) {
            const auto canvas = overlay.canvas;
            std::ranges::for_each(borrowed(canvas.get()), [&](Canvas& surface) {
                std::ranges::for_each(cursor, [&](NSCursor* appearance) { surface.SetCursor(appearance); });
                surface.SetMouseCapture(&document);
            });
        };
        const auto reset = [&] {
            return rest_of(list, part.step.first)
                .transform([&](double rest) { return apply_change(overlay, mouse, {.target = held, .component = part.step.first, .value = rest}, now, true); })
                .value_or(std::expected<void, values::Rhino_error>{});
        };
        const auto press = [&] -> std::expected<void, values::Rhino_error> {
            const auto authority = acquire();
            overlay.gesture = Pressing{.list = held.list, .authority = authority, .target = held.reference(), .down = down, .position = pointer};
            interact(list, now, [&](Interaction& next) { next.pressed = Press{.part = target.part, .faulted = false, .hold = authority->contact.hold}; });
            capture(std::nullopt);
            authority->announce();
            return {};
        };
        const auto solve = [&] {
            const auto authority = acquire();
            return start_dragging(held.list, target.part, viewport, down, pointer, authority).transform([&](std::shared_ptr<Pointer_drag> dragging) {
                dragging->pictured = hit->pictured;
                dragging->grabbed = !dragging->held->drag->pull && !hit->source ? known(observed.world) : std::nullopt;
                overlay.gesture = std::move(dragging);
                capture(NSCursor.closedHandCursor);
                authority->announce();
            });
        };
        const auto launch_command = [&] {
            const auto canvas = overlay.canvas;
            return require(canvas != nullptr, values::Rhino_error::declined).and_then([&] {
                const auto authority = acquire();
                overlay.gesture = Waiting{.target = held, .authority = authority};
                authority->announce();
                return require(authority->active() && overlay.gesture.authority() == authority, values::Rhino_error::declined).transform([&] { canvas->RunCommand(mouse); });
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
                const auto projected = [&](Evaluation& evaluation) { return Reader{list, evaluation, target.part}; };
                const bool scrubs = drag_of(*list.rows, target.part).transform([](const rhino_drag& drag) { return magic_enum::enum_flags_test(drag.flags, rhino_drag_flags_scrub); }).value_or(false);
                return magic_enum::enum_flags_test(part.flags, rhino_part_flags_transverse) ? press()
                       : scrubs                                                             ? solve()
                       : port().transform(projected).transform(faces_eye).value_or(false)   ? enter_at(overlay, target, mouse, now)
                       : document.InGet() != nullptr                                        ? solve()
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
                                              : run(overlay, held, viewport, part.secondary.first, hit->point(), now, contact_of(held.defined, target.part, observed));
        };
        const auto primary = [&] {
            auto fields = overlay.fields(target, pointer.viewport);
            const ON_3dPoint at{ON_2dPoint{pointer.at}};
            const auto field = std::ranges::find_if(fields, [&](const Field& value) { return value.box.IsPointIn(at); });
            return field == fields.end() ? begin(part.input.kind) : enter_value(overlay, document, target, std::nullopt, now, *field, pointer.viewport);
        };
        return secondary ? raise_secondary() : resets ? reset() : primary();
    };
    const auto pressed = acceptable && vacate(overlay, now) && hit ? overlay.part_of(hit->target) : std::nullopt;
    std::ranges::for_each(pressed, [&](const Held_part& held) {
        return values::open_document(model).and_then([&](CRhinoDoc& live) {
            take_focus(overlay, live, held.part(), CRhinoUserInterfaceObject::FocusReason::Pointer, now, serial);
            return build_from(
                [&](CRhinoDoc& document, const CRhinoViewport& viewport) {
                    const auto current = overlay.part_of(hit->target);
                    const bool keeps = current && current->row().input.kind == held.row().input.kind && viewport.DocumentRuntimeSerialNumber() == model && overlay.shows(viewport)
                                       && current->available_in(viewport) && (!hit->pictured || hit->target.defined == current->defined);
                    return require(keeps, values::Rhino_error::declined).and_then([&] { return act(*current, document, viewport); });
                },
                values::open_document(model),
                present(viewport::viewport_of(serial), values::Rhino_error::declined));
        });
    });
}

auto handle_mouse_move(Overlay& overlay, Hover_state& hovered, const CRhinoMouseEventArgs& mouse, const Pointer_position& pointer, std::optional<Pointer_hit> hit, Clock::time_point now)
    -> std::optional<Hover> {
    const auto* const view = mouse.Viewport();
    const std::optional<Pressing> captured = data::outcomes::alternative<Pressing>(overlay.gesture);
    const auto direct = [&](const Pressing& pressed) {
        const auto& list = pressed.list;
        const auto part = pressed.current();
        const bool same_view = view != nullptr && view->RuntimeSerialNumber() == pressed.position.viewport && overlay.shows(*view);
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
            return target < frame->placements.size() && eligible(*list, target) && belongs_to(list->rows->parts[target], view->ViewportId()) ? std::optional{target} : std::nullopt;
        };
        const auto transfer = [&](std::uint32_t target) {
            const auto start = target == *part ? std::expected<Pointer, values::Rhino_error>{pressed.down} : pointer_at(*view, frame->placements[target].frame.origin, std::nullopt, now);
            return start.and_then([&](const Pointer& place) {
                const auto current = [&] { return overlay.gesture.authority() == pressed.authority && pressed.authority->active(); };
                return require(current(), values::Rhino_error::declined)
                    .and_then([&] { return start_dragging(list, target, *view, place, pressed.position, pressed.authority); })
                    .and_then([&](std::shared_ptr<Pointer_drag> dragging) {
                        return require(current(), values::Rhino_error::declined).transform([&] {
                            dragging->offset = place.screen - pressed.down.screen;
                            dragging->grabbed = pressed.down.point.IsValid() ? std::optional{pressed.down.point} : std::nullopt;
                            overlay.gesture = std::move(dragging);
                        });
                    });
            });
        };
        const auto threshold = RhinoApp().AppSettings().MouseSettings().m_mouse_move_grip_tol;
        const bool transverse = armed && frame && magic_enum::enum_flags_test(list->rows->parts[*part].flags, rhino_part_flags_transverse);
        const auto chosen = transverse && travel.Length() > threshold * frame->dpi ? choose() : std::nullopt;
        std::ranges::for_each(chosen, transfer);
        overlay.gesture.abandon(armed ? nullptr : pressed.authority, now);
    };
    std::ranges::for_each(captured, direct);

    const auto active = overlay.gesture.editing<Pointer_drag>();
    const auto advance = [&](const std::shared_ptr<Pointer_drag>& drag) -> std::optional<Hover> {
        const auto owns = ownership_of(overlay, *drag, pointer.viewport);
        const auto track = [&] {
            drag->moved = drag->moving(pointer);
            return require(drag->moved, values::Rhino_error::declined)
                .and_then([&] { return solve(*drag, *view, mouse, pointer, now, owns); })
                .transform([&](const ON_Xform& transform) -> std::optional<Hover> {
                    drag->solver->preview(transform);
                    redraw(*drag->held->list);
                    return std::nullopt;
                })
                .value_or(std::nullopt);
        };
        const auto relinquish = [&] {
            overlay.gesture.abandon(drag->held->authority, now);
            return hover_in(overlay, hovered, hit, now);
        };
        return view != nullptr && owns() ? track() : relinquish();
    };
    return active ? advance(active) : hover_in(overlay, hovered, hit, now);
}

auto handle_mouse_up(Overlay& overlay, const CRhinoMouseEventArgs& mouse, const Pointer_position& pointer, std::optional<Pointer_hit> hit, Clock::time_point now) -> void {
    const auto* const view = mouse.Viewport();
    const auto released = [&](const Held_part& held) { return hit && hit->target == held.reference() && retains(overlay, held); };
    const auto release_drag = [&](Pointer_drag& dragging) {
        const auto authority = dragging.held->authority;
        const auto owns = ownership_of(overlay, dragging, pointer.viewport);
        const auto take = [&] {
            return owns() ? overlay.gesture.take<std::shared_ptr<Pointer_drag>>().transform([](std::shared_ptr<Pointer_drag> ended) {
                ended->solver.reset();
                return std::move(ended->held);
            })
                          : std::nullopt;
        };
        const auto numeric = [&] {
            const auto& sample = dragging.held->accepted;
            return sample && sample->contact.sampled.viewport_serial == pointer.viewport && !known(sample->contact.sampled.device);
        };
        const auto relinquish = [&] -> std::expected<void, values::Rhino_error> {
            overlay.gesture.abandon(authority, now);
            return {};
        };
        const auto finish = [&] {
            return present(take(), values::Rhino_error::declined).and_then([&](Hold held) {
                std::ranges::for_each(entry_for(overlay, authority), [&](const std::shared_ptr<Entry>& entry) { entry->close(overlay, now, true); });
                return commit(overlay, std::move(held), now);
            });
        };
        const auto move = [&] {
            const auto result = solve(dragging, *view, mouse, pointer, now, owns);
            const bool accepted = result || (result.error() == values::Rhino_error::missing && dragging.accepted.has_value());
            return accepted ? finish() : relinquish();
        };
        const auto click_in_place = [&] {
            const auto target = dragging.held->part().and_then([&](std::uint32_t part) { return Held_part::at(dragging.held->list, part); });
            auto contact = dragging.held->contact();
            const auto observed = pointer_of(mouse, now);
            contact.sampled = hit ? hit_contact(*view, observed, *hit) : pointer_contact(*view, observed);
            return present(take(), values::Rhino_error::declined).and_then([&](Hold held) {
                const bool offered = target && released(*target) && overlay.gesture.stage() == Stage::idle && target->row().click.count != 0U;
                const auto invoke = [&] {
                    dismiss(std::move(held), now);
                    return click(overlay, mouse, *target, Activation::invoke, now, contact);
                };
                return offered ? target->list->read(now, invoke) : std::expected<void, values::Rhino_error>{};
            });
        };
        const auto end = [&] { return numeric() ? finish() : dragging.moving(pointer) ? move() : click_in_place(); };
        return view != nullptr && owns() ? require(!dragging.sampling, values::Rhino_error::declined).and_then(end) : relinquish();
    };
    const auto press = [&](Pressing held) {
        const auto target = overlay.part_of(held.target);
        const bool armed = view != nullptr && held.current() && held.authority && held.authority->active() && pointer.viewport == held.position.viewport && target
                           && eligible(*target->list, target->index) && released(*target);
        const auto settle = boost::scope::make_scope_exit([&, list = held.list] noexcept { values::contain([&] { widgets::settle(*list, now); }); });
        clear_press(held, now);
        const auto invoke = [&] {
            auto contact = held.authority->contact;
            contact.definition = target->defined;
            contact.part = target->index;
            const auto observed = pointer_of(mouse, now);
            contact.sampled = hit_contact(*view, observed, *hit);
            const auto& input = target->row().input;
            const bool chooses = input.kind == rhino_input_kind_choose;
            const bool opens_field = input.kind == rhino_input_kind_hold && target->row().click.count == 0U;
            const auto capture = chooses ? held.authority : nullptr;
            const auto activate_here = [&] { return activate(overlay, mouse, *target, Activation::invoke, hit->point(), now, contact, capture); };
            const auto field = [&] {
                held.authority->contact = contact;
                cancel(held.authority, now);
                return require(overlay.gesture.stage() == Stage::idle && retains(overlay, *target), values::Rhino_error::declined).and_then(activate_here);
            };
            const auto result = require(chooses || opens_field || held.authority->finish(), values::Rhino_error::declined).and_then([&] { return opens_field ? field() : activate_here(); });
            cancel(capture, now);
            return result;
        };
        const auto abandoned = [&] -> std::expected<void, values::Rhino_error> {
            cancel(held.authority, now);
            return {};
        };
        return armed && held.authority->active() && !held.authority->superseded_press && retains(overlay, *target) && overlay.gesture.stage() == Stage::idle ? invoke() : abandoned();
    };
    const bool primary = is_primary(mouse);
    const auto down = primary ? overlay.gesture.take<Pressing>() : std::nullopt;
    std::ranges::for_each(down, press);
    const auto drag = primary && !down ? overlay.gesture.editing<Pointer_drag>() : nullptr;
    std::ranges::for_each(borrowed(drag.get()), release_drag);
}

auto handle_double_click(Overlay& overlay, const CRhinoMouseEventArgs& mouse, Part hit, Clock::time_point now) -> bool { return is_primary(mouse) && enter_at(overlay, hit, mouse, now).has_value(); }

auto step_scroll(Overlay& overlay, const CRhinoMouseEventArgs& mouse, std::optional<Part> pointed, const Scroll& scroll, Clock::time_point now) -> void {
    const auto port = borrowed<const CRhinoViewport>(mouse.Viewport());
    const auto serial = port.transform(serial_of).value_or(0U);
    const auto active = overlay.gesture.editing<Step_edit>();
    const auto eligible_target = [&](Part part) {
        const auto held = overlay.part_of(part);
        return held && port && held->row().scroll.count != 0U && eligible(*held->list, part.part) && belongs_to(held->row(), port->ViewportId()) && overlay.shows(*port) ? held : std::nullopt;
    };
    const bool ended = (scroll.phase & NSEventPhaseEnded) != 0U;
    const bool began = (scroll.phase & (NSEventPhaseBegan | NSEventPhaseMayBegin)) != 0U;
    const bool unphased = scroll.phase == NSEventPhaseNone;
    const auto adjust = [&](const Held_part& held, const std::shared_ptr<Step_edit>& current) {
        const auto authority = current->held->authority;
        const auto owns = [&] { return authority->active() && overlay.gesture.authority() == authority; };
        const auto update = [&](const CRhinoViewport& view) {
            auto& edit = *current;
            edit.sampling = true;
            const auto done = boost::scope::make_scope_exit([&edit] noexcept { edit.sampling = false; });
            auto& list = *held.list;
            const auto component = held.row().scroll.first;
            const auto increments = [&](double span) { return scroll.distance / span * increments_across(list, component); };
            double whole{};
            edit.steps = std::modf(edit.steps + (scroll.precise ? span_of(list, view, held.index, now).transform(increments).value_or(0.0) : scroll.distance), &whole);
            const auto nudge = [&] {
                record(*edit.held, view, pointer_of(mouse, now));
                const auto value = step_value(list, component, list.values[component].current, whole);
                return apply_move(*edit.held, component, value, now).and_then([&] { return require(owns(), values::Rhino_error::declined).transform([&] { edit.moved = true; }); });
            };
            const auto relinquish = [&](values::Rhino_error refusal) -> std::expected<void, values::Rhino_error> {
                overlay.gesture.abandon(authority, now);
                return std::unexpected{refusal};
            };
            const bool completes = ended || (whole != 0.0 && unphased);
            const auto sampled = whole == 0.0 ? std::expected<void, values::Rhino_error>{} : nudge();
            const auto outcome = sampled.or_else(relinquish).and_then([&] { return completes && owns() ? commit_steps(overlay, now) : std::expected<void, values::Rhino_error>{}; });
            redraw(list);
            return outcome;
        };
        return require(!current->sampling && owns() && retains(overlay, held), values::Rhino_error::declined)
            .and_then([&] { return present(viewport::viewport_of(serial), values::Rhino_error::declined); })
            .and_then(update);
    };
    const auto begin = [&](const Held_part& held) {
        return press_value(overlay, held, held.row().scroll.first, serial, pointer_of(mouse, now), true).and_then([&](Hold opened) {
            const auto edit = std::make_shared<Step_edit>(Step_edit{.held = std::move(opened)});
            overlay.gesture = edit;
            const auto authority = edit->held->authority;
            authority->announce();
            return require(edit->held != nullptr, values::Rhino_error::declined).and_then([&] { return adjust(held, edit); });
        });
    };
    const auto captured = active ? overlay.gesture.target() : std::nullopt;
    const auto capture = active && active->held ? active->held->authority : nullptr;
    const bool same_view = capture && capture->contact.origin.viewport_serial == serial;
    const bool continuing = capture && !began && (!unphased || (captured == pointed && same_view));
    const auto target = (continuing ? captured : pointed).and_then(eligible_target);
    const bool cancelled = (scroll.phase & NSEventPhaseCancelled) != 0U || (continuing && (!same_view || !target));
    overlay.gesture.abandon(cancelled || (!continuing && !target) ? capture : nullptr, now);
    std::ranges::for_each(target,
        [&](const Held_part& held) { return require(!cancelled && (continuing || !ended), values::Rhino_error::declined).and_then([&] { return continuing ? adjust(held, active) : begin(held); }); });
}

auto handle_run_command(Overlay& overlay, Scene& display, CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, Clock::time_point now) -> std::optional<CRhinoCommand::result> {
    return overlay.gesture.take<Waiting>(Running{overlay.gesture.authority()}).and_then([&](const Waiting& waiting) {
        const auto authority = waiting.authority;
        const auto reference = waiting.target.reference();
        const auto end = [&] { return overlay.gesture.authority() == authority ? overlay.gesture.take<Running>() : std::nullopt; };
        const auto finish = boost::scope::make_scope_exit([&] noexcept { values::contain(end); });
        const auto* const view = mouse.Viewport();
        const bool owned = authority->active() && view != nullptr && view->RuntimeSerialNumber() == authority->contact.origin.viewport_serial && overlay.shows(*view) && mouse.Document() == &document;
        const auto current = [&] {
            return overlay.part_of(reference).and_then([&](const Held_part& held) {
                const bool compatible =
                    held.row().input.kind == waiting.target.row().input.kind && eligible(*held.list, held.index) && belongs_to(held.row(), std::bit_cast<ON_UUID>(authority->contact.origin.viewport));
                return compatible ? std::optional{held} : std::nullopt;
            });
        };
        const auto target = owned && !authority->superseded_press ? current() : std::nullopt;
        const auto select = [&](const Held_part& selected) {
            authority->retarget(selected.index);
            return result_of(click(overlay, mouse, selected, Activation::invoke, now, authority->contact));
        };
        const auto perform = [&](const Held_part& started) {
            authority->retarget(started.index);
            return drag(display, started.list, started.index, document, mouse, now, authority).or_else([&] {
                const auto ended = end();
                const auto released = ended && !authority->revoked && !authority->superseded_press ? current() : std::nullopt;
                const auto clicked = released && released->row().click.count != 0U ? released : std::nullopt;
                return clicked.transform(select).or_else([&] {
                    authority->canceled(*started.list);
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

auto handle_key(Overlay& overlay, CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, const Key& key, Clock::time_point now) -> bool {
    const auto model = document.RuntimeSerialNumber();
    const auto origin = borrowed<const CRhinoViewport>(mouse.Viewport());
    const auto menu = origin.and_then([&](const CRhinoViewport& view) { return dismissal_of(overlay, view.ViewportId()); });
    const auto menu_stops = menu ? stops_in(overlay, origin, menu) : std::vector<Part>{};
    const auto focused = overlay.focused();
    const auto pointed = [&] -> std::optional<Part> {
        const auto& interaction = menu->list->interaction;
        return interaction.hovered.viewport == origin->RuntimeSerialNumber() ? interaction.hovered.part.transform([&](std::uint32_t index) { return Part{.list = menu->list->handle, .part = index}; })
                                                                             : std::nullopt;
    };
    const auto selected = menu && !overlay.navigated() ? pointed() : focused;
    const auto focus = !menu || (selected && std::ranges::contains(menu_stops, *selected)) ? selected : std::nullopt;
    const auto canvas = overlay.canvas;
    const auto navigate = [&](Part part) { take_focus(overlay, document, part, CRhinoUserInterfaceObject::FocusReason::Navigation, now, origin.transform(serial_of).value_or(0U)); };
    const auto yield = [&](std::optional<Direction> sibling) {
        canvas->release_keyboard_focus(model, sibling);
        return sibling.has_value();
    };
    const auto traverse = [&](Direction direction) {
        const auto next = menu ? next_of(std::views::all(menu_stops), focus, direction, std::identity{}, true) : next_of(stops_in(overlay, origin, menu), focus, direction);
        std::ranges::for_each(next, navigate);
        return next || menu || yield(direction);
    };
    const auto act = [&](std::optional<Part> target, auto perform) {
        return target.and_then([&](Part part) { return overlay.part_of(part); })
            .transform([&](const Held_part& held) {
                return focus_view(*held.list, origin).transform([&](Evaluation& view) { return takes_focus(*held.list, view, held.index) && perform(held, view); }).value_or(false);
            })
            .value_or(false);
    };
    return canvas
           && key.visit(Overloaded{
               [&](Cancel) {
                   const auto reverted = [&] {
                       overlay.gesture.abandon(overlay.gesture.authority(), now);
                       return true;
                   };
                   const auto dismiss = [&](const Held_part& closed) { return run(overlay, closed, *origin, closed.row().click.first, ON_3dPoint::Origin, now).has_value(); };
                   return overlay.gesture.stage() != Stage::idle ? reverted() : menu.transform(dismiss).value_or(false) || yield(std::nullopt);
               },
               traverse,
               [&](Activation action) {
                   return (menu || overlay.navigated()) && act(focus, [&](const Held_part& held, Evaluation&) { return activate(overlay, mouse, held, action, ON_3dPoint::Origin, now).has_value(); });
               },
               [&](Adjust arrow) {
                   return menu ? traverse(arrow.direction) : act(focus, [&](const Held_part& held, Evaluation& view) {
                       const rhino_part& row = held.row();
                       const bool chooses = row.input.kind == rhino_input_kind_choose;
                       const auto cycle = [&] {
                           const auto choice = [&](std::uint32_t index) {
                               const auto& input = held.rows->parts[index].input;
                               return input.kind == rhino_input_kind_choose && input.component == row.input.component && takes_focus(*held.list, view, index);
                           };
                           const auto next = next_of(indices_of(held.rows->parts) | std::views::filter(choice), held.index, arrow.direction, std::identity{}, true);
                           const auto target = next && *next != held.index ? Held_part::at(held.list, *next) : std::nullopt;
                           return target.transform(choice_of);
                       };
                       const auto step = [&] {
                           const auto component = row.step.first;
                           return Value_edit{.target = held, .component = component, .value = step_value(*held.list, component, held.list->values[component].current, arrow.steps)};
                       };
                       const auto change = chooses ? cycle() : row.step.count != 0U ? std::optional{step()} : std::nullopt;
                       const auto apply = [&](const Value_edit& next) {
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

// --- [BINDINGS]

auto Binding::shows(const CRhinoViewport& port) const -> bool { return covers(document, port) && (viewport == 0U || viewport == port.RuntimeSerialNumber()); }

auto Binding::outputs(const CRhinoDisplayPipeline& pipeline) const -> bool {
    const auto port = viewport::active_viewport_of(pipeline);
    const auto model = borrowed(pipeline.GeometrySource()).transform([](const CRhinoDoc& doc) static { return doc.RuntimeSerialNumber(); }).or_else([&] {
        return port.transform(&CRhinoViewport::DocumentRuntimeSerialNumber);
    });
    const auto id = pipeline.VP().ViewportId();
    const auto bound = viewport::viewport_of(viewport);
    const auto matches = [&](const CRhinoViewport& target) {
        return model == target.DocumentRuntimeSerialNumber() && (port ? port->RuntimeSerialNumber() == target.RuntimeSerialNumber() : id == target.ViewportId());
    };
    return (document == CRhinoDoc::NullRuntimeSerialNumber || model == document) && (viewport == 0U || bound.transform(matches).value_or(false));
}

auto is_in_viewport(const CRhinoViewport& viewport, ON_2fPoint device) -> bool {
    const ON_2dPoint point{device};
    const auto inside_detail = [&](const CRhinoDetailViewObject& object) {
        const auto* const page = object.ParentPageView();
        return page != nullptr && const_cast<CRhinoDetailViewObject&>(object).ScreenPointInBoundary(page->MainViewport(), {ON_Round(point.x), ON_Round(point.y)});
    };
    return point.IsValid() && borrowed(CRhinoDetailViewObject::FromViewport(&viewport)).transform(inside_detail).value_or(true);
}

auto add_user_interface_object(const Binding& binding, const std::shared_ptr<CRhinoUserInterfaceObject>& object) -> bool {
    object->BindToViewport(binding.viewport);
    CRhinoDoc* const document = CRhinoDoc::FromRuntimeSerialNumber(binding.document);
    return document != nullptr ? document->AddUserInterfaceObject(object, binding.owner) : binding.document == CRhinoDoc::NullRuntimeSerialNumber && object->RegisterForAllDocuments();
}

auto remove_user_interface_object(CRhinoUserInterfaceObject& object) -> bool {
    CRhinoDoc* const document = CRhinoDoc::FromRuntimeSerialNumber(object.DocumentRuntimeSerialNumber());
    return document != nullptr ? document->RemoveUserInterfaceObject(object.RuntimeSerialNumber()) : object.UnregisterFromAllDocuments();
}

// --- [CANVAS]

namespace {

auto show_hover(CRhinoUserInterfaceObject& canvas, const Hover& hover) -> void {
    canvas.SetCursor(hover.cursor);
    canvas.SetTooltip(hover.tooltip.Array());
}

}

Canvas::Canvas(std::weak_ptr<Overlay> overlay) noexcept
    : overlay_{std::move(overlay)} {
    SetReceivesTrackpadScrollEvents(true);
    SetReceivesMouseWheelEvents(true);
    SetDisplayOrder(1);
}

auto Canvas::Draw(CRhinoDisplayPipeline& pipeline) -> void {
    const Clock::time_point now = Clock::now();
    values::contain([&] {
        const values::Protected_region region;
        const auto owner = overlay_.lock();
        const auto state = owner ? lock_scene(owner->display) : nullptr;
        const auto drawn = viewport::active_viewport_of(pipeline).and_then(
            [&](const CRhinoViewport& active) { return borrowed(state && !viewport::output_pass(pipeline) && owner->shows(active) ? &active : nullptr); });
        std::ranges::for_each(drawn, [&](const CRhinoViewport& port) {
            owner->last_at = now;
            const auto showing = [&](const std::shared_ptr<List>& list) { return !waits(*owner, *list, port); };
            std::ranges::for_each(owner->lists() | std::views::filter(showing), [&](const std::shared_ptr<List>& list) { List_access{.state = state, .list = list}.draw(pipeline, {}, now); });
            const auto stale = [&](const Pointer_position& at) { return at.viewport == port.RuntimeSerialNumber() && (!last_hit_ || last_hit_->key != key_of(*owner, port, at)); };
            const auto outdated = [&] { return (owner->entry && !viewport::viewport_of(owner->entry->IsBoundToViewport())) || std::ranges::any_of(owner->idle_pointer(), stale); };
            const auto refresh = !refreshing_ && outdated() ? std::optional{[weak = overlay_, now] {
                const auto current = weak.lock();
                const auto mounted = current ? borrowed(current->canvas.get()) : std::nullopt;
                std::ranges::for_each(mounted, [&](Canvas& canvas) {
                    canvas.refreshing_ = false;
                    canvas.redefined(*current, std::max(now, current->last_at));
                });
            }}
                                                            : std::nullopt;
            std::ranges::for_each(refresh, [this](const auto& update) {
                values::post(update);
                refreshing_ = true;
            });
        });
    });
}

auto Canvas::key_of(const Overlay& owner, const CRhinoViewport& viewport, const Pointer_position& pointer) -> Mouse_key {
    const auto pipeline = screen_pipeline_of(viewport);
    const auto& projection = pipeline ? pipeline->VP() : viewport.VP();
    const auto digest = [&](std::uint64_t mixed, const std::shared_ptr<List>& list) {
        const auto evaluation = list->evaluation(pointer.viewport);
        const auto words = std::to_array<std::uint64_t>(
            {list->handle.index,
                list->handle.generation,
                list->defined,
                list->revision,
                waits(owner, *list, viewport),
                evaluation.transform(&Evaluation::revision).value_or(0U),
                evaluation.transform(&Evaluation::refreshes).value_or(0U),
                evaluation.and_then([](const Evaluation& value) static { return value.frame.transform(&Frame::serial); }).value_or(0U)});
        return std::ranges::fold_left(words, mixed, widgets::mixed);
    };
    return {
        .revision = std::ranges::fold_left(owner.lists(), std::uint64_t{pipeline ? pipeline->RuntimeSerialNumber() : 0U}, digest),
        .viewport = pointer.viewport,
        .at = pointer.device,
        .projection = projection.ViewProjectionContentHash(),
        .clip = projection.ClipModXform(),
        .scale = pipeline ? pipeline->DpiScale() : 1.0F
    };
}

auto Canvas::hit(const Overlay& owner, const CRhinoViewport& viewport, const Pointer_position& pointer, Clock::time_point now) -> std::optional<Pointer_hit> {
    return current(last_hit_, key_of(owner, viewport, pointer), [&](const Mouse_key&) { return locate_in(owner, viewport, ON_2dPoint{pointer.device}, now); }).hit;
}

auto Canvas::clear_hover() -> void {
    hovered_ = {};
    show_hover(*this, Hover{});
}

auto Canvas::redefined(Overlay& overlay, Clock::time_point now) -> void {
    const values::Protected_region region;
    const auto capture = overlay.gesture.authority();
    const auto editor = overlay.entry;
    std::ranges::for_each(borrowed(editor.get()), [&](Entry& entry) { entry.refresh(overlay, now); });
    overlay.gesture.abandon(capture && !viewport_for(overlay, overlay.focus_document) ? capture : nullptr, now);
    const auto refreshed = [&](const Pointer_position& at) {
        const auto viewport = viewport::viewport_of(at.viewport);
        const auto repick = [&](const CRhinoViewport& shown) {
            approach(overlay, at, now);
            std::ranges::for_each(hover_in(overlay, hovered_, hit(overlay, shown, at, now), now), [this](const Hover& hover) { show_hover(*this, hover); });
        };
        const auto shown = viewport.and_then([&](const CRhinoViewport& port) { return borrowed(overlay.shows(port) && is_in_viewport(port, at.device) ? &port : nullptr); });
        shown ? repick(*shown) : unpoint(overlay, now, false);
    };
    std::ranges::for_each(overlay.idle_pointer(), refreshed);
}

auto Canvas::IsMouseOver(const CRhinoMouseEventArgs& mouse) -> bool {
    const Clock::time_point now = Clock::now();
    return values::contain(false, [&] {
        const values::Protected_region region;
        const std::shared_ptr<Overlay> owner = overlay_.lock();
        const CRhinoViewport* const viewport = mouse.Viewport();
        const auto check = [&](Overlay& shown) {
            const auto pointer = Pointer_position::of(*viewport, mouse);
            const auto admit = [&] {
                const auto idle = borrowed(shown.gesture.stage() == Stage::idle && is_primary(mouse) ? &shown : nullptr);
                std::ranges::for_each(idle, [&](Overlay& ready) { approach(ready, pointer, now); });
                const auto picked = hit(shown, *viewport, pointer, now);
                return is_primary(mouse) ? picked.has_value() || CRhinoUserInterfaceObject::IsMouseOver(mouse)
                                         : mouse.MouseButton() == CRhinoMouseCallback::right_mouse_button && shown.has_secondary(picked);
            };
            return is_in_viewport(*viewport, pointer.device) && admit();
        };
        return owner != nullptr && owner->gesture.stage() != Stage::commanded && ((HasMouseCapture() && is_primary(mouse)) || (viewport != nullptr && owner->shows(*viewport) && check(*owner)));
    });
}

auto Canvas::CameraDepth(const ON_Plane& camera) const -> double {
    const Clock::time_point now = Clock::now();
    return values::contain(ON_UNSET_VALUE, [&] {
        const std::shared_ptr<Overlay> owner = overlay_.lock();
        const auto depth = [&](const Overlay& shown) {
            return std::ranges::fold_left(shown.lists(), CRhinoUserInterfaceObject::CameraDepth(camera), [&](double nearest, const std::shared_ptr<List>& list) {
                double closest = ON_UNSET_VALUE;
                double farthest = ON_UNSET_VALUE;
                const bool measured = camera.GetDistanceToBoundingBox(bounds_of(*list, std::nullopt, now), &closest, &farthest);
                return measured && (!ON_IsValid(nearest) || closest < nearest) ? closest : nearest;
            });
        };
        return owner == nullptr ? CRhinoUserInterfaceObject::CameraDepth(camera) : depth(*owner);
    });
}

// --- [POINTER_EVENTS]

namespace {

auto navigating(Overlay& overlay) -> std::optional<Overlay&> { return borrowed(!overlay.entry && overlay.navigated() ? &overlay : nullptr); }

auto point_in(const Overlay& owner, const CRhinoViewport& viewport, std::optional<ON_2dPoint> at, std::optional<double> dpi = {}) -> void {
    const auto sampled = pointer_contact(viewport, std::nullopt, at, dpi);
    const auto event = Event::in(rhino_display_event_kind_hovered, viewport, std::nullopt);
    std::ranges::for_each(owner.lists(), [&](const std::shared_ptr<List>& list) {
        const auto& hover = list->interaction.hovered;
        const auto part = hover.viewport == sampled.viewport_serial ? hover.part : std::nullopt;
        auto raised = event;
        raised.held = part.value_or(no_part);
        raised.contact = contact_of(list->defined, part, sampled);
        notify(*list, raised);
    });
}

}

auto Canvas::unpoint(Overlay& owner, Clock::time_point now, bool interrupt) -> void {
    owner.last_at = now;
    const auto previous = std::exchange(owner.pointer, std::nullopt);
    last_hit_.reset();
    const auto capture = interrupt ? owner.gesture.authority() : nullptr;
    std::ranges::for_each(entry_for(owner, capture), [&](const std::shared_ptr<Entry>& entry) { entry->close(owner, now); });
    owner.gesture.abandon(capture, now);
    std::ranges::for_each(hover_in(owner, hovered_, std::nullopt, now), [this](const Hover& hover) { show_hover(*this, hover); });
    const auto left = owner.pointer || owner.gesture.authority() ? std::nullopt : previous.and_then([](const Pointer_position& pointer) static { return viewport::viewport_of(pointer.viewport); });
    std::ranges::for_each(left, [&](const CRhinoViewport& port) { point_in(owner, port, std::nullopt); });
}

auto Canvas::on_pointer(const CRhinoMouseEventArgs& mouse, Clock::time_point now, std::invocable auto built_in, auto work, bool continuing) -> void {
    values::contain([&] {
        const values::Protected_region region;
        std::invoke(std::move(built_in));
        const auto owner = overlay_.lock();
        std::ranges::for_each(borrowed(owner.get()), [&](Overlay& overlay) {
            const bool captured = continuing && overlay.gesture.captures_pointer();
            const auto port = borrowed(mouse.Viewport());
            const auto pointer = port.transform([&](const CRhinoViewport& viewport) { return Pointer_position::of(viewport, mouse); });
            const bool shown = pointer && overlay.shows(*port) && is_in_viewport(*port, pointer->device);
            const auto deliver = [&](const Pointer_position& at) {
                const auto pick = [&] {
                    const auto live = shown && overlay.pointer == at ? viewport::viewport_of(at.viewport) : std::nullopt;
                    return live.and_then([&](const CRhinoViewport& viewport) { return hit(overlay, viewport, at, now); });
                };
                overlay.last_at = now;
                const auto previous = std::exchange(overlay.pointer, shown ? std::optional{at} : std::nullopt);
                const auto departed = overlay.gesture.stage() == Stage::idle && overlay.navigation && overlay.navigation->pointer != at ? navigating(overlay) : std::nullopt;
                std::ranges::for_each(departed, [now](Overlay& left) { left.blur(now); });
                const auto current = borrowed((overlay.pointer == at || captured) && overlay.canvas.get() == this ? &overlay : nullptr);
                std::ranges::for_each(current, [&](Overlay& active) { std::invoke(std::move(work), active, at, now, pick); });
                const auto moved = shown && previous != at && overlay.pointer == at && overlay.gesture.stage() == Stage::idle ? viewport::viewport_of(at.viewport) : std::nullopt;
                std::ranges::for_each(moved, [&](const CRhinoViewport& entered) { point_in(overlay, entered, ON_2dPoint{at.device}, static_cast<double>(mouse.DpiScale())); });
            };
            pointer && (shown || captured) ? deliver(*pointer) : unpoint(overlay, now, overlay.gesture.stage() == Stage::held);
        });
    });
}

auto Canvas::OnMouseEnter(const CRhinoMouseEventArgs& mouse) -> void {
    on_pointer(
        mouse,
        Clock::now(),
        [] static {},
        [&](Overlay& overlay, const Pointer_position&, Clock::time_point now, auto pick) {
            std::ranges::for_each(hover_in(overlay, hovered_, pick(), now), [this](const Hover& hover) { show_hover(*this, hover); });
            CRhinoUserInterfaceObject::OnMouseEnter(mouse);
        });
}

auto Canvas::OnMouseLeave(const CRhinoMouseEventArgs& mouse) -> void {
    const Clock::time_point now = Clock::now();
    values::contain([&] {
        const values::Protected_region region;
        CRhinoUserInterfaceObject::OnMouseLeave(mouse);
        const auto owner = overlay_.lock();
        const auto leaving = borrowed(mouse.Viewport()).transform([](const CRhinoViewport& viewport) { return viewport.RuntimeSerialNumber(); });
        const auto exited = borrowed(owner.get()).and_then([&](Overlay& shown) { return borrowed(!leaving || !shown.pointer || shown.pointer->viewport == *leaving ? &shown : nullptr); });
        std::ranges::for_each(exited, [&](Overlay& shown) { unpoint(shown, now, !HasMouseCapture() && shown.gesture.captures_pointer()); });
    });
}

auto Canvas::OnMouseDown(const CRhinoMouseEventArgs& mouse) -> void {
    on_pointer(
        mouse,
        Clock::now(),
        [&] { CRhinoUserInterfaceObject::OnMouseDown(mouse); },
        [&](Overlay& overlay, const Pointer_position& pointer, Clock::time_point now, auto pick) {
            std::ranges::for_each(navigating(overlay), [now](Overlay& left) { left.blur(now); });
            const auto selected = pick();
            std::ranges::for_each(borrowed(mouse.Document()), [&](CRhinoDoc& document) { handle_mouse_down(overlay, document, mouse, pointer, selected, now); });
        });
}

auto Canvas::OnMouseMove(const CRhinoMouseEventArgs& mouse) -> void {
    on_pointer(
        mouse,
        Clock::now(),
        [&] { CRhinoUserInterfaceObject::OnMouseMove(mouse); },
        [&](Overlay& overlay, const Pointer_position& pointer, Clock::time_point now, auto pick) {
            const bool dragging = overlay.gesture.editing<Pointer_drag>() != nullptr;
            const auto changed = overlay.entry && dragging ? std::nullopt : handle_mouse_move(overlay, hovered_, mouse, pointer, dragging ? std::nullopt : pick(), now);
            std::ranges::for_each(changed, [&](const Hover& hover) {
                show_hover(*this, hover);
                CRhinoUserInterfaceObject::OnMouseLeave(mouse);
                CRhinoUserInterfaceObject::OnMouseEnter(mouse);
            });
        },
        true);
}

auto Canvas::OnMouseUp(const CRhinoMouseEventArgs& mouse) -> void {
    on_pointer(
        mouse,
        Clock::now(),
        [&] { CRhinoUserInterfaceObject::OnMouseUp(mouse); },
        [&](Overlay& overlay, const Pointer_position& pointer, Clock::time_point now, auto pick) {
            const auto capture = overlay.gesture.authority();
            const auto finishing = is_primary(mouse) ? entry_for(overlay, capture) : std::nullopt;
            std::ranges::for_each(finishing, [&](const std::shared_ptr<Entry>& entry) { entry->finish_pointer(overlay, now); });
            const auto retained = borrowed(capture == overlay.gesture.authority() ? &overlay : nullptr);
            std::ranges::for_each(retained, [&](Overlay& held) { handle_mouse_up(held, mouse, pointer, pick(), now); });
            const auto changed = hover_in(overlay, hovered_, pick(), now);
            show_hover(*this, changed.or_else([this] { return hovered_.appearance; }).value_or(Hover{}));
        },
        true);
}

auto Canvas::OnMouseDoubleClick(const CRhinoMouseEventArgs& mouse) -> void {
    on_pointer(
        mouse,
        Clock::now(),
        [&] { CRhinoUserInterfaceObject::OnMouseDoubleClick(mouse); },
        [&](Overlay& overlay, const Pointer_position&, Clock::time_point now, auto pick) {
            std::ranges::for_each(pick(), [&](const Pointer_hit& hit) { return handle_double_click(overlay, mouse, hit.part(), now); });
            last_hit_.reset();
        });
}

auto Canvas::scroll(const CRhinoMouseEventArgs& mouse, Clock::time_point now, double fallback, bool trackpad, std::invocable auto built_in) -> void {
    values::contain([&] {
        const values::Protected_region region;
        NSEvent* const event = NSApp.currentEvent;
        const bool wheel = event != nil && event.type == NSEventTypeScrollWheel;
        const bool precise = wheel && trackpad && event.hasPreciseScrollingDeltas;
        const Scroll input{.distance = precise ? event.scrollingDeltaY : wheel ? event.deltaY : fallback, .precise = precise, .phase = wheel ? event.phase : NSEventPhaseNone};
        const bool coasting = wheel && event.momentumPhase != NSEventPhaseNone;
        std::invoke(std::move(built_in));
        const auto delivered = borrowed(coasting || (input.phase == NSEventPhaseNone && input.distance == 0.0) ? nullptr : &input);
        std::ranges::for_each(delivered, [&](const Scroll& movement) {
            on_pointer(
                mouse,
                now,
                [] static {},
                [&](Overlay& shown, const Pointer_position&, Clock::time_point at, auto pick) {
                    std::ranges::for_each(navigating(shown), [at](Overlay& left) { left.blur(at); });
                    step_scroll(shown, mouse, pick().transform(&Pointer_hit::part), movement, at);
                });
        });
    });
}

auto Canvas::OnMouseWheel(const CRhinoMouseEventArgs& mouse, int delta) -> void {
    scroll(mouse, Clock::now(), std::clamp(delta, -1, 1), false, [&] { CRhinoUserInterfaceObject::OnMouseWheel(mouse, delta); });
}

auto Canvas::OnTrackpadScroll(const CRhinoMouseEventArgs& mouse, float horizontal, float vertical) -> void {
    scroll(mouse, Clock::now(), static_cast<double>(vertical), true, [&] { CRhinoUserInterfaceObject::OnTrackpadScroll(mouse, horizontal, vertical); });
}

auto Canvas::OnRunCommand(const CRhinoCommandContext& context, const CRhinoMouseEventArgs& mouse) -> CRhinoCommand::result {
    const Clock::time_point now = Clock::now();
    return values::contain(CRhinoCommand::failure, [&] {
        const values::Protected_region region;
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        const auto state = overlay ? lock_scene(overlay->display) : nullptr;
        CRhinoDoc* const document = context.Document();
        const auto run_in = [&] {
            overlay->last_at = now;
            return handle_run_command(*overlay, *state, *document, mouse, now);
        };
        const auto handled = overlay != nullptr && state != nullptr && document != nullptr ? run_in() : std::nullopt;
        return handled ? *handled : CRhinoUserInterfaceObject::OnRunCommand(context, mouse);
    });
}

// --- [KEYBOARD]

namespace {

auto type_in(Overlay& overlay, CRhinoDoc& document, Part target, unsigned int viewport, wchar_t key, Clock::time_point now) -> bool {
    const auto accelerate = [&] {
        auto fields = overlay.fields(target, viewport);
        const auto at = std::ranges::find(fields, std::towupper(static_cast<wint_t>(key)), &Field::accelerator);
        return at != fields.end() && enter_value(overlay, document, target, std::nullopt, now, *at, viewport).has_value();
    };
    const bool numeric = digit_of(key).has_value() || std::wstring_view{L"-+.(=\u066B"}.contains(key);
    return numeric ? enter_value(overlay, document, target, key, now, std::nullopt, viewport).has_value() : accelerate();
}

auto active_focus() noexcept -> std::weak_ptr<Overlay>& {
    [[clang::no_destroy]] static std::weak_ptr<Overlay> current;
    return current;
}

auto record_focus(Overlay& overlay) -> void {
    active_focus() = overlay.weak_from_this();
    const auto serial = overlay.entry ? overlay.entry->DocumentRuntimeSerialNumber() : overlay.focus ? overlay.focus_document : overlay.binding.document;
    overlay.focus_document = serial != CRhinoDoc::NullRuntimeSerialNumber ? serial : CRhinoDoc::ModelessUserInterfaceDocSerialNumber();
    const auto viewport = [&] { return viewport_for(overlay, overlay.focus_document).transform(serial_of).value_or(0U); };
    overlay.focus_viewport = overlay.entry ? overlay.entry->IsBoundToViewport() : overlay.focus_viewport != 0U ? overlay.focus_viewport : viewport();
}

}

auto Canvas::OnCharacter(unsigned int character, unsigned int flags) -> bool { return on_key(Key_delivery::character, character, flags, Clock::now()); }

auto Canvas::OnKeyDown(unsigned int key, unsigned int flags) -> bool { return on_key(Key_delivery::key_down, key, flags, Clock::now()); }

auto Canvas::on_key(Key_delivery delivery, unsigned int key, unsigned int flags, Clock::time_point now) -> bool {
    return values::contain(false, [&] {
        const values::Protected_region region;
        const bool handled = delivery == Key_delivery::character ? CRhinoUserInterfaceObject::OnCharacter(key, flags) : CRhinoUserInterfaceObject::OnKeyDown(key, flags);
        const auto owner = overlay_.lock();
        const auto dispatch = [&](Overlay& shown) {
            const Key_stroke stroke = key_stroke_of(delivery, key, flags, NSApp.currentEvent);
            const auto deliver = [&](const CRhinoMouseEventArgs& mouse) {
                auto* const document = mouse.Document();
                const auto stage = shown.gesture.stage();
                const auto typed = [&](wchar_t character) {
                    const auto* const viewport = mouse.Viewport();
                    const auto target = stage == Stage::held ? shown.gesture.target() : shown.focused().or_else([&] {
                        return shown.pointer.and_then([&](const Pointer_position& pointer) {
                            return viewport != nullptr && pointer.viewport == viewport->RuntimeSerialNumber() && shown.shows(*viewport) && is_in_viewport(*viewport, pointer.device)
                                       ? hit(shown, *viewport, pointer, now).transform(&Pointer_hit::part)
                                       : std::nullopt;
                        });
                    });
                    return viewport != nullptr && target && type_in(shown, *document, *target, viewport->RuntimeSerialNumber(), character, now);
                };
                shown.last_at = now;
                const bool blocked = document == nullptr || stage == Stage::commanded || (stage == Stage::idle && (document->InGet() != nullptr || document->InCommand() > 0));
                return !blocked && ((stroke.navigation && handle_key(shown, *document, mouse, *stroke.navigation, now)) || (stroke.typed && typed(*stroke.typed)));
            };
            const bool used = (stroke.event != nil && consumed_key_ == stroke.event) || mouse_at(shown, shown.focus_document).transform(deliver).value_or(false);
            consumed_key_ = used ? stroke.event : nil;
            return used;
        };
        return handled || (owner && !owner->entry && dispatch(*owner));
    });
}

auto Canvas::release_keyboard_focus(unsigned int document, std::optional<Direction> sibling) -> void {
    const auto transfer = [&](Direction direction) {
        return values::open_document(document).transform([&](CRhinoDoc& doc) { return MoveKeyboardFocusToSibling(direction == Direction::forward, &doc); }).value_or(false);
    };
    const bool transferred = sibling.transform(transfer).value_or(false);
    const auto release = transferred ? std::nullopt : values::open_document(document).transform([](CRhinoDoc& doc) { return borrowed(&doc); }).value_or(std::nullopt);
    std::ranges::for_each(release, [this](CRhinoDoc& doc) { ReleaseKeyboardFocus(&doc); });
}

auto Overlay::clear_focus() -> std::optional<unsigned int> {
    navigation.reset();
    const auto prior = std::exchange(focus, std::nullopt);
    const auto previous = std::exchange(focus_viewport, 0U);
    return prior ? std::optional{previous} : std::nullopt;
}

auto Overlay::blur(Clock::time_point now) -> void {
    const auto prior = focus;
    std::ranges::for_each(clear_focus(), [&](unsigned int viewport) { unfocus(*this, prior, viewport, now); });
}

auto Canvas::enter(CRhinoDoc& document, Direction direction, Clock::time_point now, FocusReason reason) -> bool {
    return values::contain(false, [&] {
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        const auto entry = borrowed(overlay.get()).and_then([&](const Overlay& shown) {
            return viewport_for(shown, document.RuntimeSerialNumber()).and_then([&](const CRhinoViewport& port) {
                return next_of(stops_of(shown, port), std::nullopt, direction).transform([&](Part part) { return std::pair{part, port.RuntimeSerialNumber()}; });
            });
        });
        std::ranges::for_each(entry, [&](const auto& target) {
            const auto [part, serial] = target;
            overlay->last_at = now;
            take_focus(*overlay, document, part, reason, now, serial);
        });
        return entry.has_value();
    });
}

auto Canvas::OnKeyboardFocusChanged(bool focused) -> void {
    const auto now = Clock::now();
    values::contain([&] {
        const values::Protected_region region;
        CRhinoUserInterfaceObject::OnKeyboardFocusChanged(focused);
        const auto owner = overlay_.lock();
        std::ranges::for_each(borrowed(owner.get()), [&](Overlay& overlay) {
            overlay.last_at = now;
            const auto gain = [&] {
                record_focus(overlay);
                return require(!overlay.focused(), values::Rhino_error::declined).and_then([&] { return values::document_of(overlay.focus_document); }).and_then([&](CRhinoDoc& target) {
                    const Direction direction = (modifiers() & NSEventModifierFlagShift) == 0U ? Direction::forward : Direction::backward;
                    return require(enter(target, direction, now, KeyboardFocusReason()), values::Rhino_error::declined);
                });
            };
            const auto lose = [&] {
                return require(!overlay.entry, values::Rhino_error::declined).transform([&] {
                    const auto capture = !HasMouseCapture() && overlay.gesture.stage() == Stage::held ? overlay.gesture.authority() : nullptr;
                    overlay.blur(now);
                    overlay.gesture.abandon(capture, now);
                });
            };
            return focused ? gain() : lose();
        });
    });
}

auto Entry::OnKeyboardFocusChanged(bool focused) -> void {
    const auto now = Clock::now();
    values::contain([&] {
        const values::Protected_region region;
        CRhinoUserInterfaceTextBox::OnKeyboardFocusChanged(focused);
        const auto owner = overlay_.lock();
        const auto current = borrowed(owner.get()).and_then([this](Overlay& overlay) { return borrowed(overlay.entry.get() == this ? &overlay : nullptr); });
        std::ranges::for_each(current, [&](Overlay& overlay) {
            const auto lose = [&] { changed_ ? static_cast<void>(accept(overlay, now, false)) : close(overlay, now); };
            focused ? record_focus(overlay) : lose();
        });
    });
}

auto Canvas::AcceptsKeyboardFocus() const -> bool {
    return values::contain(false, [&] {
        const values::Protected_region region;
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        const auto ready = [&] {
            return overlay && viewport_for(*overlay, overlay->focus_document).transform([&](const CRhinoViewport& viewport) { return !stops_of(*overlay, viewport).empty(); }).value_or(false);
        };
        return CRhinoUserInterfaceObject::AcceptsKeyboardFocus() || ready();
    });
}

auto Overlays::typing() const -> bool {
    const auto editing = [](const std::shared_ptr<Overlay>& owner) static {
        const auto entry = owner ? owner->entry : nullptr;
        return entry && entry->authority()->active() && owner->part_of(entry->target()).has_value();
    };
    return std::ranges::any_of(overlays, editing, &std::weak_ptr<Overlay>::lock);
}

auto Overlays::snapshot() const -> std::vector<std::shared_ptr<Overlay>> {
    const auto live = [](const std::weak_ptr<Overlay>& owner) static {
        auto held = owner.lock();
        return held ? std::optional{std::move(held)} : std::nullopt;
    };
    return overlays | std::views::transform(live) | std::views::join | std::ranges::to<std::vector>();
}

auto focused_input(unsigned int document) -> std::optional<Focused_input> {
    const auto owner = active_focus().lock();
    const bool entering = owner && owner->entry && owner->entry->HasKeyboardFocus();
    const bool focused = entering || (owner && owner->canvas && owner->canvas->HasKeyboardFocus());
    const bool same = focused && owner->focus_document == document;
    return focused ? std::optional{Focused_input{.focused = same, .entering = same && entering}} : std::nullopt;
}

// --- [OVERLAYS]

Overlay::Overlay(std::weak_ptr<Scene> state, std::weak_ptr<const Overlays> shown, const Binding& bound, Clock::time_point now) noexcept
    : display{std::move(state)}, siblings{std::move(shown)}, binding{bound}, last_at{now} {}

Overlay::~Overlay() noexcept {
    const values::Protected_region region;
    const auto ended = std::exchange(canvas, nullptr);
    values::Protected_region::retire(ended);
    values::contain([this] { std::ranges::for_each(borrowed(entry.get()), [this](Entry& current) { current.close(*this, last_at); }); });
    values::contain([this] { gesture.abandon(gesture.authority(), last_at); });
    values::contain([&] { std::ranges::for_each(borrowed(ended.get()), remove_user_interface_object); });
}

auto Overlay::mount() -> std::expected<void, values::Rhino_error> {
    const auto install = [&] {
        auto next = std::make_shared<Canvas>(weak_from_this());
        return require(add_user_interface_object(binding, next), values::Rhino_error::declined).transform([&] { canvas = std::move(next); });
    };
    return canvas ? std::expected<void, values::Rhino_error>{} : install();
}

auto Overlay::attachment(rhino_handle list) const -> std::shared_ptr<Attached> {
    const auto matches = [list](const std::shared_ptr<Attached>& held) { return held->list && held->list->handle == list; };
    return attached ? data::outcomes::find(*attached, matches).value_or(nullptr) : nullptr;
}

auto Overlay::attach(const std::shared_ptr<List>& list, rhino_handle host) -> void {
    const auto insert = [&] {
        auto entries = attached ? std::make_shared<std::vector<std::shared_ptr<Attached>>>(*attached) : std::make_shared<std::vector<std::shared_ptr<Attached>>>();
        std::erase_if(*entries, [](const std::shared_ptr<Attached>& held) static { return held->list == nullptr; });
        const auto weak = weak_from_this();
        const auto target = list->handle;
        auto monitor = std::make_unique<Gestures>(
            list,
            [weak, target](const CRhinoViewport& port) {
                const auto owner = weak.lock();
                return owner && owner->shows(port) && owner->list_of(target);
            },
            [weak, target](std::uint32_t part, const CRhinoMouseEventArgs& mouse, Clock::time_point at) {
                const auto owner = weak.lock();
                const auto* const port = mouse.Viewport();
                return owner && port != nullptr && is_in_viewport(*port, mouse.MousePositionDP()) && handle_double_click(*owner, mouse, {.list = target, .part = part}, at);
            },
            [weak](Hold held, Clock::time_point at) {
                const auto owner = weak.lock();
                return present(owner.get(), values::Rhino_error::missing).and_then([&](Overlay& overlay) {
                    overlay.last_at = at;
                    return commit(overlay, std::move(held), at);
                });
            });
        entries->push_back(std::make_shared<Attached>(Attached{.list = list, .hosts = {host}, .gestures = std::move(monitor)}));
        attached = std::move(entries);
    };
    const auto shared = attachment(list->handle);
    shared ? shared->hosts.push_back(host) : insert();
}

auto Overlay::detach(rhino_handle list, rhino_handle host, Clock::time_point now) -> void {
    const auto current = attachment(list);
    const auto detached = [host](Attached& held) {
        const bool last = std::erase(held.hosts, host) != 0U && held.hosts.empty();
        auto released = last ? std::exchange(held.list, nullptr) : nullptr;
        std::ranges::for_each(borrowed(released.get()), [&](const List&) { held.gestures.reset(); });
        return released;
    };
    const auto ended = current ? detached(*current) : nullptr;
    std::ranges::for_each(borrowed(ended.get()), [&](List& left) {
        const auto capture = gesture.authority();
        const auto previous = focus && focus->at.list == list ? clear_focus() : std::nullopt;
        const auto editor = entry && entry->target().at.list == list ? entry : nullptr;
        std::ranges::for_each(borrowed(editor.get()), [&](Entry& shown) { shown.close(*this, now); });
        gesture.abandon(capture && capture->list.lock().get() == &left ? capture : nullptr, now);
        const auto viewport = binding.viewport != 0U ? std::optional{binding.viewport} : pointer.transform(&Pointer_position::viewport);
        interact(left, now, [&](Interaction& next) {
            next.pointer = next.pointer.and_then([&](const Interaction::Pointer& at) { return viewport == at.viewport ? std::nullopt : std::optional{at}; });
            next.hovered = next.hovered.leaving(viewport);
            next.focused = next.focused.leaving(previous);
        });
        const auto released = borrowed(previous && !focus && !entry ? canvas.get() : nullptr);
        std::ranges::for_each(released, [this](Canvas& shown) { shown.release_keyboard_focus(focus_document); });
        std::ranges::for_each(borrowed(canvas.get()), [&](Canvas& shown) { shown.redefined(*this, now); });
    });
}

auto Overlay::interrupt_scroll(rhino_handle list, std::uint64_t hold) const -> void {
    const auto current = attachment(list);
    const auto monitored = current ? borrowed(current->gestures.get()) : std::nullopt;
    std::ranges::for_each(monitored, [hold](Gestures& gestures) { gestures.interrupt(hold); });
}

auto Overlay::shows(const CRhinoViewport& viewport) const -> bool {
    const auto state = lock_scene(display);
    const auto registered = [&](const std::shared_ptr<Attached>& held) { return held->current(*state).has_value(); };
    return state && binding.shows(viewport) && state->unobstructed(viewport) && attached && std::ranges::any_of(*attached, registered);
}

auto Overlay::list_of(rhino_handle list) const -> std::shared_ptr<List> {
    const auto held = attachment(list);
    const auto state = lock_scene(display);
    return held && state ? held->current(*state).value_or(nullptr) : nullptr;
}

// --- [HOSTS]

namespace {

auto binding_of(const rhino_user_interface_object& overlay) -> std::expected<Binding, values::Rhino_error> {
    const auto id = std::bit_cast<ON_UUID>(overlay.viewport);
    return build_from([&overlay](unsigned int document, unsigned int bound) { return Binding{.owner = std::bit_cast<ON_UUID>(overlay.owner), .document = document, .viewport = bound}; },
        overlay.document == CRhinoDoc::NullRuntimeSerialNumber
            ? std::expected<unsigned int, values::Rhino_error>{CRhinoDoc::NullRuntimeSerialNumber}
            : values::document_of(overlay.document).and_then([](const CRhinoDoc& document) -> std::expected<unsigned int, values::Rhino_error> {
                  return require(!document.IsHeadless(), values::Rhino_error::unsupported).transform([&document] { return document.RuntimeSerialNumber(); });
              }),
        ON_UuidIsNil(id) ? std::expected<unsigned int, values::Rhino_error>{0U} : viewport::viewport_in(overlay.document, overlay.viewport).transform(serial_of));
}

auto attach_overlay(Scene& display, Overlays& shown, const Binding& binding, const std::shared_ptr<List>& list, Clock::time_point now) -> std::expected<rhino_handle, values::Rhino_error> {
    std::erase_if(shown.overlays, [](const std::weak_ptr<Overlay>& held) { return held.expired(); });
    auto existing = shown.overlays | std::views::transform(&std::weak_ptr<Overlay>::lock);
    const auto found = ON_UuidIsNil(binding.owner) ? existing.end() : std::ranges::find_if(existing, [&binding](const auto& other) { return other && other->binding == binding; });
    const auto create = [&] {
        auto made = std::make_shared<Overlay>(display.weak_from_this(), shown.weak_from_this(), binding, now);
        shown.overlays.push_back(made);
        return made;
    };
    const std::shared_ptr<Overlay> current = found == existing.end() ? create() : *found;
    current->last_at = now;
    return current->mount().and_then([&] { return display.lists.copy(list->handle); }).and_then([&](const std::shared_ptr<List>& attached) {
        return add_host(display, [&](rhino_handle host) { return std::make_shared<Attachment>(attached, current, host); });
    });
}

}

Attachment::Attachment(const std::shared_ptr<List>& list, std::shared_ptr<Overlay> overlay, rhino_handle host)
    : Host{std::vector{list->handle}}, overlay_{std::move(overlay)}, host_{host} {
    overlay_->attach(list, host_);
}

Attachment::~Attachment() noexcept {
    values::contain([this] { overlay_->detach(lists().front(), host_, overlay_->last_at); });
}

auto Attachment::attached(const CRhinoViewport& viewport) const -> bool { return overlay_->binding.shows(viewport); }

auto Attachment::shows(const CRhinoViewport& viewport) const -> bool {
    const auto current = overlay_->list_of(lists().front());
    return current && overlay_->shows(viewport) && !waits(*overlay_, *current, viewport);
}

auto Attachment::outputs(const CRhinoDisplayPipeline& pipeline) const -> bool {
    const auto state = lock_scene(overlay_->display);
    const auto port = viewport::active_viewport_of(pipeline).or_else([&] {
        const auto* const model = pipeline.GeometrySource();
        const auto view = viewport::viewport_in(model != nullptr ? model->RuntimeSerialNumber() : overlay_->binding.document, std::bit_cast<rhino_uuid>(pipeline.VP().ViewportId()));
        return view.transform([](const CRhinoViewport& resolved) { return borrowed(&resolved); }).value_or(std::nullopt);
    });
    return state && overlay_->binding.outputs(pipeline) && port.transform([&](const CRhinoViewport& view) { return state->unobstructed(view); }).value_or(true);
}

auto Attachment::redefined(Clock::time_point now) -> void {
    values::contain([this, now] {
        overlay_->last_at = now;
        Overlay& owner = *overlay_;
        const auto canvas = owner.canvas;
        const auto viewport = owner.focus_viewport;
        const auto port = viewport::viewport_of(viewport);
        const auto live = [&](const Held_part& held) {
            const auto& shown = held.row().shown;
            const auto visible = [&] {
                const auto sample = shown_in(*held.list, *port, now);
                return sample && evaluate(Reader{*held.list, *sample, held.index}, shown) > 0.0;
            };
            return port && owner.shows(*port) && held.available_in(*port) && !waits(owner, *held.list, *port) && (shown.program.count == 0U ? shown.constant > 0.0 : held.list->read(now, visible));
        };
        const auto retained = [&](const Held_part& held) {
            const bool active = held.row().input.kind != rhino_input_kind_passive;
            const auto pointer_field = [&] { return held.row().step.count != 0U || !owner.fields(held.part(), viewport).empty(); };
            return (owner.navigation ? active && owner.navigated() : active || pointer_field()) && live(held);
        };
        const auto lost = owner.focus && owner.focus->at.list == lists().front() && !owner.entry && !std::ranges::any_of(owner.part_of(*owner.focus), retained);
        const auto departing = borrowed(lost ? &owner : nullptr);
        std::ranges::for_each(departing, [&](Overlay& leaving) {
            const auto document = leaving.focus_document;
            const auto prior = leaving.navigation.and_then(&Overlay::Navigation::opener);
            const auto opener = canvas && canvas->HasKeyboardFocus() ? prior.and_then([&](const Part_reference& part) { return leaving.part_of(part); }) : std::nullopt;
            const auto leave = [&] {
                leaving.blur(now);
                const auto released = borrowed(canvas && !leaving.focus && !leaving.entry && leaving.canvas == canvas ? canvas.get() : nullptr);
                std::ranges::for_each(released, [document](Canvas& shown) { shown.release_keyboard_focus(document); });
            };
            const auto live_document =
                opener && live(*opener) && opener->row().input.kind != rhino_input_kind_passive ? values::open_document(document) : std::unexpected{values::Rhino_error::missing};
            live_document ? take_focus(leaving, *live_document, opener->part(), CRhinoUserInterfaceObject::FocusReason::Navigation, now, viewport) : leave();
        });
        std::ranges::for_each(borrowed(owner.canvas.get()), [&](Canvas& shown) { shown.redefined(owner, now); });
    });
}

auto add_ui_object(Scene& display, Overlays& overlays, rhino_handle list, const rhino_user_interface_object& overlay, Clock::time_point now) -> std::expected<rhino_handle, values::Rhino_error> {
    return build_from(
        [&](const std::shared_ptr<List>& found, const Binding& binding) { return attach_overlay(display, overlays, binding, found, now); }, display.lists.copy(list), binding_of(overlay));
}

}
