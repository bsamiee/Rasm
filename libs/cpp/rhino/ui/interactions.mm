#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include "rhino/ui/interactions.hpp"

#import <AppKit/NSCursor.h>
#import <AppKit/NSEvent.h>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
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
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/status.hpp"
#include "rhino/ui/state.hpp"

namespace rasm::rhino::ui {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Location {
    Part part;
    display::Hit hit;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LISTS]

auto choices_of(const display::List& list [[clang::lifetimebound]], std::uint32_t component) {
    return display::indices_of(list.rows.parts) | std::views::filter([&list, component](std::uint32_t part) {
               const rasm_rhino_input& input = list.rows.parts[part].input;
               return input.kind == rasm_rhino_input_kind_choose && input.component == component;
           });
}

// --- [POINTERS]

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

// --- [GESTURES]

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

auto commit_steps(Overlay& overlay, Stepping stepping, display::Clock::time_point now) -> void {
    run(overlay, stepping.mouse, Waiting{.list = stepping.list, .action = Committing{.held = std::move(stepping.held)}}, now);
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

}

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
                              const auto chosen = [&list, &row](std::uint32_t choice) { return display::equal(list->values[row.input.component].current, list->rows.parts[choice].input.choice); };
                              return owns(list->rows, target, part) && row.input.kind != rasm_rhino_input_kind_passive && !magic_enum::enum_flags_test(row.flags, rasm_rhino_part_flags_disabled)
                                     && (row.input.kind != rasm_rhino_input_kind_choose || chosen(part)
                                         || std::ranges::none_of(choices_of(*list, row.input.component), [part, &chosen](std::uint32_t other) { return other < part || chosen(other); }));
                          })
                        | std::views::transform([&target](std::uint32_t part) { return Part{.list = target.list, .part = part}; });
             })
           | std::views::join
           | std::ranges::to<std::vector>();
}

auto update_interaction(display::List& list, display::Clock::time_point now, const std::function<void(display::Interaction&)>& change) -> void {
    display::Interaction next = list.interaction;
    change(next);
    if (next != list.interaction) {
        display::enter(list, next, now);
        display::redraw(list);
    }
}

// --- [GESTURES]

auto stage_of(const Gesture& gesture) noexcept -> Stage {
    return gesture.visit(Overloaded{
        [](const std::monostate&) { return Stage::idle; },
        [](const Waiting&) { return Stage::commanded; },
        [](const Running&) { return Stage::commanded; },
        [](const Pressing&) { return Stage::held; },
        [](const Solving&) { return Stage::held; },
        [](const Stepping&) { return Stage::held; },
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
        [](std::monostate) {},
        [](Running) {},
        [&](Waiting waiting) {
            std::move(waiting.action)
                .visit(Overloaded{
                    [](Dragging) {},
                    [&](Committing committing) { released(waiting.list, std::move(committing.held)); },
                    [](Raising) {},
                });
        },
        [&](Solving solving) { released(solving.list, std::move(solving.held)); },
        [&](Stepping stepping) { released(stepping.list, std::move(stepping.held)); },
        [&](const Pressing& pressing) {
            if (const std::shared_ptr<display::List> list = overlay.list_of(pressing.part.list)) {
                update_interaction(*list, now, [](display::Interaction& next) { next.pressed.reset(); });
            }
        },
    });
}

auto vacate(Overlay& overlay, display::Clock::time_point now) -> bool {
    if (std::optional<Stepping> stepping = extract<Stepping>(overlay.gesture)) {
        commit_steps(overlay, *std::move(stepping), now);
    } else if (stage_of(overlay.gesture) != Stage::commanded) {
        revert(overlay, std::exchange(overlay.gesture, std::monostate{}), now);
    }
    return stage_of(overlay.gesture) != Stage::commanded;
}

auto enter_value(const std::shared_ptr<Overlay>& overlay, CRhinoDoc& document, Part part, display::Clock::time_point now) -> void {
    const std::shared_ptr<display::List> list = overlay->list_of(part.list);
    if (list == nullptr || part.part >= list->rows.parts.size() || list->rows.parts[part.part].step.count == 0U) {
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

auto center_of(const CRhinoViewport& viewport) -> std::optional<ON_2iPoint> {
    ON_4iRect port{};
    return viewport.VP().GetScreenPort(&port.left, &port.right, &port.bottom, &port.top) ? std::optional{port.CenterPoint()} : std::nullopt;
}

auto mouse_at() -> std::optional<CRhinoMouseEventArgs> {
    return borrowed(RhinoApp().ActiveView()).transform([](CRhinoView& view) {
        CRhinoViewport& viewport = view.ActiveViewport();
        const ON_2iPoint center = center_of(viewport).value_or(ON_2iPoint::Origin);
        return CRhinoMouseEventArgs{center.x, center.y, CRhinoMouseCallback::no_mouse_button, &viewport};
    });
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

auto locate_in(const Overlay& overlay, const CRhinoMouseEventArgs& mouse, std::span<const Target> targets, std::optional<ON_4iRect> port) -> std::optional<Part> {
    const CRhinoViewport* const viewport = mouse.Viewport();
    if (viewport == nullptr) {
        return std::nullopt;
    }
    const ON_2dPoint pixel{mouse.MousePositionDP()};
    return std::ranges::fold_left(targets,
                                  std::optional<Location>{},
                                  [&](std::optional<Location> best, const Target& target) {
                                      const std::shared_ptr<display::List> list = overlay.list_of(target.list);
                                      display::Selection selection = selection_of(target, port);
                                      selection.responsive = true;
                                      const std::optional<display::Hit> hit = list == nullptr ? std::nullopt : display::pick(*list, *viewport, pixel, selection);
                                      return hit && (!best || std::tie(hit->distance, hit->depth) < std::tie(best->hit.distance, best->hit.depth))
                                                 ? std::optional{Location{.part = {.list = target.list, .part = hit->part}, .hit = *hit}}
                                                 : best;
                                  })
        .transform([](const Location& located) { return located.part; });
}

auto hover_in(const Overlay& overlay, CRhinoUserInterfaceObject& self, std::optional<Part>& hovered, std::span<const Target> targets, std::optional<Part> hit, display::Clock::time_point now) -> void {
    const std::uint32_t held = input::modifiers();
    for (const auto& [target, list] : targets | std::views::transform([&overlay](const Target& entry) {
                                          return std::pair{std::cref(entry), overlay.list_of(entry.list)};
                                      }) | std::views::filter([](const auto& entry) { return entry.second != nullptr; })) {
        const std::optional<std::uint32_t> prior = list->interaction.hovered;
        const bool owned = prior.transform([&](std::uint32_t part) { return owns(list->rows, target, part); }).value_or(false);
        const std::optional<std::uint32_t> active = hit && hit->list == target.get().list ? std::optional{hit->part} : owned ? std::nullopt : prior;
        update_interaction(*list, now, [&](display::Interaction& next) {
            next.hovered = active;
            next.modifiers = held;
        });
    }
    if (std::exchange(hovered, hit) != hit) {
        const std::shared_ptr<display::List> list = !hit ? nullptr : overlay.list_of(hit->list);
        const rasm_rhino_part* const part = list == nullptr || hit->part >= list->rows.parts.size() ? nullptr : &list->rows.parts[hit->part];
        self.SetCursor(part == nullptr ? nil : cursor_of(part->input.kind, false));
        self.SetTooltip(part == nullptr || part->tooltip.count == 0U ? L"" : display::text_of(list->rows, part->tooltip).Array());
    }
}

auto take_focus(
    Overlay& overlay, const CRhinoUserInterfaceObject& self, Focusable& focusable, CRhinoDoc& document, Part part, CRhinoUserInterfaceObject::FocusReason reason, display::Clock::time_point now)
    -> void {
    for (const auto& [handle, list] : overlay.lists | std::views::transform([&overlay](rasm_rhino_handle held) {
                                          return std::pair{held, overlay.list_of(held)};
                                      }) | std::views::filter([](const auto& entry) { return entry.second != nullptr; })) {
        update_interaction(
            *list, now, [&](display::Interaction& next) { next.focused = handle == part.list && reason != CRhinoUserInterfaceObject::FocusReason::Pointer ? std::optional{part.part} : std::nullopt; });
    }
    overlay.focus = Focus{.part = part, .reason = reason};
    if (!self.HasKeyboardFocus()) {
        focusable.take_keyboard_focus(document, reason);
    }
    if (const std::shared_ptr<display::List> list = reason == CRhinoUserInterfaceObject::FocusReason::Pointer ? nullptr : overlay.list_of(part.list);
        list != nullptr && part.part < list->rows.parts.size()) {
        const display::Reader reader{*list, display::viewless(*list, now), part.part};
        announce(readout_text_of(reader, reader.row().readout, document));
    }
}

auto handle_mouse_down(Overlay& overlay,
                       CRhinoUserInterfaceObject& self,
                       Focusable& focusable,
                       CRhinoDoc& document,
                       const CRhinoViewport& viewport,
                       const CRhinoMouseEventArgs& mouse,
                       std::optional<Part> hit,
                       display::Clock::time_point now) -> void {
    if (!vacate(overlay, now)) {
        return;
    }
    const std::shared_ptr<display::List> list = hit ? overlay.list_of(hit->list) : nullptr;
    if (list == nullptr || hit->part >= list->rows.parts.size()) {
        return;
    }
    const rasm_rhino_part& part = list->rows.parts[hit->part];
    take_focus(overlay, self, focusable, document, *hit, CRhinoUserInterfaceObject::FocusReason::Pointer, now);
    if (mouse.MouseButton() == CRhinoMouseCallback::right_mouse_button) {
        if (part.secondary.count != 0U) {
            raise(overlay, mouse, hit->list, part.secondary.first, {}, now);
        }
        return;
    }
    if ((input::modifiers() & NSEventModifierFlagCommand) != 0U && part.step.count != 0U) {
        if (const std::optional<double> rest = input::rest_of(*list, part.step.first)) {
            commit(overlay, mouse, hit->list, hit->part, part.step.first, *rest, now);
        }
        return;
    }
    switch (part.input.kind) {
    case rasm_rhino_input_kind_passive:
        return;
    case rasm_rhino_input_kind_press:
    case rasm_rhino_input_kind_choose:
        overlay.gesture = Pressing{.part = *hit};
        update_interaction(*list, now, [&](display::Interaction& state) { state.pressed = display::Press{.part = hit->part, .faulted = false}; });
        focusable.capture_mouse(document);
        return;
    case rasm_rhino_input_kind_hold:
        if (document.InGet() == nullptr) {
            run(overlay, mouse, Waiting{.list = hit->list, .action = Dragging{.part = hit->part}}, now);
            return;
        }
        if (std::expected<input::Hold, Refusal> solving = input::press(list, hit->part, viewport, input::pointer_of(mouse, mouse.MousePosition3d(), now), document.RuntimeSerialNumber())) {
            auto solver = std::make_unique<CRhinoGripUserInterfaceObject>(mouse.MousePosition3d());
            if (solving->drag) {
                input::apply(solving->drag->settings, *solver);
            }
            overlay.gesture = Solving{.list = hit->list, .held = *std::move(solving), .solver = std::move(solver)};
            self.SetCursor(cursor_of(part.input.kind, true));
            focusable.capture_mouse(document);
        }
        return;
    case rasm_rhino_input_kind_enclose:
    case rasm_rhino_input_kind_carry:
        run(overlay, mouse, Waiting{.list = hit->list, .action = Dragging{.part = hit->part}}, now);
        return;
    }
    unreachable_enumerator();
}

auto handle_mouse_move(Overlay& overlay,
                       CRhinoUserInterfaceObject& self,
                       std::optional<Part>& hovered,
                       std::span<const Target> targets,
                       const CRhinoViewport& viewport,
                       const CRhinoMouseEventArgs& mouse,
                       std::optional<ON_4iRect> port,
                       display::Clock::time_point now) -> bool {
    bool moved = false;
    overlay.gesture.visit(Overloaded{
        [&](Solving& solving) {
            const ON_3dPoint point = solving.solver->ComputeDragPoint(mouse);
            if (const std::shared_ptr<display::List> list = overlay.list_of(solving.list)) {
                input::move(*list, solving.held, viewport, input::pointer_of(mouse, point, now));
                display::redraw(*list);
            }
        },
        [&](auto&) {
            const std::optional<Part> hit = locate_in(overlay, mouse, targets, port);
            moved = hovered != hit;
            hover_in(overlay, self, hovered, targets, hit, now);
        },
    });
    return moved;
}

auto handle_mouse_up(Overlay& overlay, const CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, std::span<const Target> targets, std::optional<ON_4iRect> port, display::Clock::time_point now)
    -> void {
    if (std::optional<Solving> solving = extract<Solving>(overlay.gesture)) {
        const std::shared_ptr<display::List> list = overlay.list_of(solving->list);
        CRhinoGet* const get = document.InGet();
        if (list != nullptr && input::drop(*list, std::move(solving->held), now) && get != nullptr) {
            get->SetImmediateTimeout();
        }
        return;
    }
    if (std::optional<Pressing> pressing = extract<Pressing>(overlay.gesture)) {
        const std::shared_ptr<display::List> list = overlay.list_of(pressing->part.list);
        const std::optional<rasm_rhino_input> same_input = list != nullptr && pressing->part.part < list->rows.parts.size() && locate_in(overlay, mouse, targets, port) == pressing->part
                                                               ? std::optional{list->rows.parts[pressing->part.part].input}
                                                               : std::nullopt;
        if (same_input && same_input->kind == rasm_rhino_input_kind_choose) {
            commit(overlay, mouse, pressing->part.list, pressing->part.part, same_input->component, same_input->choice, now);
        }
        if (stage_of(overlay.gesture) != Stage::commanded) {
            revert(overlay, *pressing, now);
        }
        if (same_input && same_input->kind == rasm_rhino_input_kind_press) {
            raise(overlay, mouse, pressing->part.list, same_input->edit, {}, now);
        }
    }
}

auto handle_double_click(const std::shared_ptr<Overlay>& overlay, CRhinoDoc& document, Part hit, display::Clock::time_point now) -> void {
    const std::shared_ptr<display::List> list = overlay == nullptr ? nullptr : overlay->list_of(hit.list);
    if (list != nullptr && hit.part < list->rows.parts.size() && list->rows.parts[hit.part].input.kind == rasm_rhino_input_kind_hold) {
        enter_value(overlay, document, hit, now);
    }
}

auto step_scroll(Overlay& overlay, const CRhinoMouseEventArgs& mouse, std::optional<ON_4iRect> port, double delta, bool precise, Scroll_phase phase, display::Clock::time_point now) -> void {
    const CRhinoDoc* const document = mouse.Document();
    const CRhinoViewport* const viewport = mouse.Viewport();
    const std::optional<Focus> focus = overlay.focus;
    if (document == nullptr || viewport == nullptr || !focus) {
        return;
    }
    const Part target = focus->part;
    const std::shared_ptr<display::List> list = overlay.list_of(target.list);
    if (list == nullptr || target.part >= list->rows.parts.size() || list->rows.parts[target.part].step.count == 0U) {
        return;
    }
    const auto reuse = [&] -> std::optional<Stepping> {
        return phase == Scroll_phase::began ? std::nullopt : extract<Stepping>(overlay.gesture).and_then([&](Stepping held) {
            if (held.list == target.list && held.held.part() == target.part) {
                return std::optional{std::move(held)};
            }
            overlay.gesture = std::move(held);
            return std::optional<Stepping>{};
        });
    };
    std::optional<Stepping> active = reuse().or_else([&] -> std::optional<Stepping> {
        std::expected<input::Hold, Refusal> pressed = vacate(overlay, now)
                                                          ? input::press(list, target.part, *viewport, input::pointer_of(mouse, mouse.MousePosition3d(), now), document->RuntimeSerialNumber())
                                                          : std::unexpected{Refusal::declined};
        return pressed ? std::optional{Stepping{.list = target.list, .held = *std::move(pressed), .mouse = mouse}} : std::nullopt;
    });
    if (!active) {
        return;
    }
    if (phase == Scroll_phase::cancelled) {
        input::cancel(*list, std::move(active->held), now);
        return;
    }
    const std::uint32_t component = list->rows.parts[target.part].step.first;
    const double steps =
        precise ? display::span_of(*list, *viewport, port, target.part).transform([&](double span) { return delta / span * input::increments_across(*list, component); }).value_or(0.0) : delta;
    active->steps += steps;
    const double whole = std::trunc(active->steps);
    active->steps -= whole;
    if (whole != 0.0) {
        input::move(*list, active->held, component, input::step_value(*list, component, list->values[component].current, whole), now);
        display::redraw(*list);
    }
    if (phase == Scroll_phase::ended || (phase == Scroll_phase::unphased && whole != 0.0)) {
        commit_steps(overlay, *std::move(active), now);
    } else {
        overlay.gesture = *std::move(active);
    }
}

auto handle_run_command(Overlay& overlay, display::State& state, CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, display::Clock::time_point now) -> std::optional<CRhinoCommand::result> {
    std::optional<Waiting> waiting = extract<Waiting>(overlay.gesture);
    if (!waiting) {
        return std::nullopt;
    }
    const std::shared_ptr<display::List> list = overlay.list_of(waiting->list);
    if (list == nullptr) {
        return CRhinoCommand::nothing;
    }
    overlay.gesture = Running{.list = waiting->list};
    const CRhinoCommand::result result = std::move(waiting->action)
                                             .visit(Overloaded{
                                                 [&](const Dragging& dragging) { return input::drag(state, list, dragging.part, document, mouse, now); },
                                                 [&](Committing committing) {
                                                     const std::optional<ON_wString> readout = committing.held.part().transform([&](std::uint32_t part) {
                                                         const display::Reader reader{*list, display::viewless(*list, now), part};
                                                         return readout_text_of(reader, reader.row().readout, document);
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
    if (stage_of(overlay.gesture) == Stage::commanded) {
        overlay.gesture = std::monostate{};
    }
    return result;
}

namespace {

auto dispatch_key_action(Overlay& overlay,
                         CRhinoUserInterfaceObject& self,
                         Focusable& focusable,
                         CRhinoDoc& document,
                         const CRhinoMouseEventArgs& mouse,
                         rasm_rhino_handle target,
                         const Key_action& resolved,
                         display::Clock::time_point now) -> void {
    if (!vacate(overlay, now)) {
        return;
    }
    resolved.visit(Overloaded{
        [](std::monostate) {},
        [&](const Key_commit& change) {
            if (change.focuses) {
                take_focus(overlay, self, focusable, document, Part{.list = target, .part = change.part}, CRhinoUserInterfaceObject::FocusReason::Navigation, now);
            }
            commit(overlay, mouse, target, change.part, change.component, change.value, now);
        },
        [&](const Raising& raising) { raise(overlay, mouse, target, raising.edit, raising.text, now); },
    });
}

}

auto handle_key_down(Overlay& overlay,
                     CRhinoUserInterfaceObject& self,
                     Focusable& focusable,
                     CRhinoDoc& document,
                     std::span<const Target> targets,
                     const CRhinoMouseEventArgs& mouse,
                     unsigned int key,
                     std::uint32_t held,
                     std::expected<Key, Refusal> keyed,
                     display::Clock::time_point now) -> bool {
    const std::optional<Focus> focus = overlay.focus;
    const std::shared_ptr<display::List> list = focus ? overlay.list_of(focus->part.list) : nullptr;
    if (list == nullptr) {
        return false;
    }
    const auto named = std::ranges::find_if(list->rows.keys, [key, held](const rasm_rhino_key_edit& row) { return row.key == key && row.modifiers == held; });
    if (named != list->rows.keys.end()) {
        raise(overlay, mouse, focus->part.list, named->edit, {}, now);
        return true;
    }
    if (keyed == Key::cancel) {
        const bool escaped = escape(overlay, *list, mouse, now);
        if (!escaped) {
            focusable.release_keyboard_focus(document);
        }
        return escaped;
    }
    if (const bool forward = keyed == Key::forward; forward || keyed == Key::backward) {
        if (const std::optional<Part> next = next_of(stops_of(overlay, targets), focus->part, forward)) {
            take_focus(overlay, self, focusable, document, *next, CRhinoUserInterfaceObject::FocusReason::Navigation, now);
        } else if (!self.MoveKeyboardFocusToSibling(forward, &document) && !enter_panels(overlay, document, forward, now)) {
            focusable.release_keyboard_focus(document);
        }
        return true;
    }
    const std::optional<Key_action> action = keyed.transform([&](Key pressed) { return key_action_of(*list, focus->part.part, pressed, held); }).value_or(std::nullopt);
    return action
        .transform([&](const Key_action& resolved) {
            dispatch_key_action(overlay, self, focusable, document, mouse, focus->part.list, resolved, now);
            return true;
        })
        .value_or(false);
}

}
