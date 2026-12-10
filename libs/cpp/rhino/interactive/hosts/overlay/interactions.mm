#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include "rhino/interactive/hosts/overlay/interactions.hpp"

#import <AppKit/NSCursor.h>
#import <AppKit/NSEvent.h>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/core/decoding.hpp"
#include "rhino/core/handles.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/core/runtime.h"
#include "rhino/core/status.hpp"
#include "rhino/interactive/gestures/drags.hpp"
#include "rhino/interactive/hosts/overlay/cells.hpp"
#include "rhino/interactive/hosts/overlay/overlay.hpp"
#include "rhino/interactive/hosts/overlay/panels.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/formats.hpp"
#include "rhino/interactive/scene/model.hpp"

namespace rasm::rhino::ui {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Pointer_down {
    bool secondary;
    bool command;
    bool in_get;
};

struct Pointer_snapshot {
    rasm_rhino_range secondary;
    rasm_rhino_range step;
    rasm_rhino_input_kind kind;
};

struct Raise_edit {
    Part target;
    std::uint32_t edit;
};

struct Reset_value {
    std::uint32_t component;
};

struct Begin_solving {
    Part target;
};

using Down_transition = std::variant<std::monostate, Raise_edit, Reset_value, Pressing, Begin_solving, Dragging>;

struct Choose_value {
    Part target;
    double value;
    std::uint32_t component;
};

using Up_transition = std::variant<std::monostate, Waiting, Running, Stepping, Solving, Pressing, Choose_value, Raise_edit>;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [POINTERS]

constexpr auto decide_pointer(Part target, Pointer_down event, Pointer_snapshot snapshot) -> Down_transition {
    if (event.secondary) {
        return snapshot.secondary.count == 0U ? Down_transition{std::monostate{}} : Down_transition{Raise_edit{.target = target, .edit = snapshot.secondary.first}};
    }
    if (event.command && snapshot.step.count != 0U) {
        return Reset_value{.component = snapshot.step.first};
    }
    switch (snapshot.kind) {
    case rasm_rhino_input_kind_passive:
        return std::monostate{};
    case rasm_rhino_input_kind_press:
    case rasm_rhino_input_kind_choose:
        return Pressing{.part = target};
    case rasm_rhino_input_kind_hold:
        return event.in_get ? Down_transition{Begin_solving{.target = target}} : Down_transition{Dragging{.part = target.part}};
    case rasm_rhino_input_kind_enclose:
    case rasm_rhino_input_kind_carry:
        return Dragging{.part = target.part};
    }
    unreachable_enumerator();
}

auto decide_pointer(Gesture gesture, const std::optional<rasm_rhino_input>& released) -> Up_transition {
    return std::move(gesture).visit<Up_transition>(Overloaded{
        [&](const Pressing& pressing) -> Up_transition {
            return released && released->kind == rasm_rhino_input_kind_choose  ? Up_transition{Choose_value{.target = pressing.part, .value = released->choice, .component = released->component}}
                   : released && released->kind == rasm_rhino_input_kind_press ? Up_transition{Raise_edit{.target = pressing.part, .edit = released->edit}}
                                                                               : Up_transition{pressing};
        },
        [](One_of<std::monostate, Waiting, Running, Stepping, Solving> auto&& held) { return std::forward<decltype(held)>(held); },
    });
}

auto cursor_of(rasm_rhino_input_kind kind) -> NSCursor* {
    switch (kind) {
    case rasm_rhino_input_kind_passive:
        return nil;
    case rasm_rhino_input_kind_press:
    case rasm_rhino_input_kind_choose:
        return NSCursor.pointingHandCursor;
    case rasm_rhino_input_kind_hold:
        return NSCursor.openHandCursor;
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

auto commit_steps(Overlay& overlay, Stepping stepping, scene::Clock::time_point now) -> void {
    run(overlay, stepping.mouse, Waiting{.list = stepping.list, .action = Committing{.held = std::move(stepping.held)}}, now);
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LISTS]

auto owns(const scene::Rows& rows, const Target& target, std::uint32_t part) -> bool {
    return target.cell ? scene::contains(target.parts, part) : rows.parts[part].frame_kind != rasm_rhino_frame_kind_screen && !rows.facts[part].in_cell;
}

auto selection_of(const Target& target, std::optional<ON_4iRect> port) -> scene::Selection { return {.port = target.cell ? port : std::nullopt, .parts = target.parts}; }

auto stops_of(const Overlay& overlay, std::span<const Target> targets) -> std::vector<Part> {
    return targets
           | std::views::transform([&overlay](const Target& target) {
                 const std::shared_ptr<scene::List> list = overlay.list_of(target.list);
                 return scene::indices_of(list == nullptr ? rasm_rhino_range{} : target.parts)
                        | std::views::filter([list, &target](std::uint32_t part) {
                              const std::vector<rasm_rhino_part>& parts = list->rows->parts;
                              const rasm_rhino_part& row = parts[part];
                              const auto chosen = [&](std::uint32_t choice) { return scene::equal(list->values[row.input.component].current, parts[choice].input.choice); };
                              const auto leads = [&](std::uint32_t other) { return other < part || chosen(other); };
                              return owns(*list->rows, target, part) && row.input.kind != rasm_rhino_input_kind_passive && !magic_enum::enum_flags_test(row.flags, rasm_rhino_part_flags_disabled)
                                     && (row.input.kind != rasm_rhino_input_kind_choose || chosen(part) || std::ranges::none_of(choices_of(*list, row.input.component), leads));
                          })
                        | std::views::transform([&target](std::uint32_t part) { return Part{.list = target.list, .part = part}; });
             })
           | std::views::join
           | std::ranges::to<std::vector>();
}

// --- [GESTURES]

auto stage_of(const Gesture& gesture) noexcept -> Stage {
    return gesture.visit(Overloaded{
        [](std::monostate) { return Stage::idle; },
        [](const One_of<Waiting, Running> auto&) { return Stage::commanded; },
        [](const One_of<Pressing, Solving, Stepping> auto&) { return Stage::held; },
    });
}

auto revert(const Overlay& overlay, Gesture gesture, scene::Clock::time_point now) -> void {
    const auto released = [&overlay, now](rasm_rhino_handle handle, input::Hold held) {
        if (const std::shared_ptr<scene::List> list = overlay.list_of(handle)) {
            input::cancel(*list, std::move(held), now);
            scene::redraw(*list);
        }
    };
    std::move(gesture).visit(Overloaded{
        [](One_of<std::monostate, Running> auto) {},
        [&](One_of<Solving, Stepping> auto holding) { released(holding.list, std::move(holding.held)); },
        [&](Waiting waiting) {
            std::move(waiting.action)
                .visit(Overloaded{
                    [](One_of<Dragging, Raising> auto) {},
                    [&](Committing committing) { released(waiting.list, std::move(committing.held)); },
                });
        },
        [&](const Pressing& pressing) {
            if (const std::shared_ptr<scene::List> list = overlay.list_of(pressing.part.list)) {
                update_interaction(*list, now, [](scene::Interaction& next) { next.pressed.reset(); });
            }
        },
    });
}

auto vacate(Overlay& overlay, scene::Clock::time_point now) -> bool {
    std::exchange(overlay.gesture, std::monostate{})
        .visit(Overloaded{
            [&](One_of<Waiting, Running> auto commanded) { overlay.gesture = std::move(commanded); },
            [&](Stepping stepping) { commit_steps(overlay, std::move(stepping), now); },
            [&](One_of<std::monostate, Pressing, Solving> auto abandoned) { revert(overlay, std::move(abandoned), now); },
        });
    return stage_of(overlay.gesture) != Stage::commanded;
}

auto enter_value(const std::shared_ptr<Overlay>& overlay, CRhinoDoc& document, Part part, scene::Clock::time_point now) -> void {
    const std::shared_ptr<scene::List> list = overlay->list_of(part.list);
    if (list != nullptr && part.part < list->rows->parts.size() && list->rows->parts[part.part].step.count != 0U) {
        const std::uint32_t component = list->rows->parts[part.part].step.first;
        if (overlay->typed != nullptr) {
            retire(*overlay->typed);
        }
        overlay->typed = typed_entry_of(overlay,
                                        part,
                                        scene::viewless(*list, now).placements[part.part].origin,
                                        scene::format(*list, list->rows->formats[list->rows->components[component].format], list->values[component].current, document));
        if (adopt(overlay->binding, overlay->typed)) {
            overlay->typed->TakeKeyboardFocus(&document);
        }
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

auto run(Overlay& overlay, const CRhinoMouseEventArgs& mouse, Waiting waiting, scene::Clock::time_point now) -> void {
    if (vacate(overlay, now)) {
        overlay.gesture = std::move(waiting);
        overlay.canvas->RunCommand(mouse);
    } else {
        revert(overlay, std::move(waiting), now);
    }
}

auto commit(Overlay& overlay, const CRhinoMouseEventArgs& mouse, rasm_rhino_handle list, std::optional<std::uint32_t> part, std::uint32_t component, double value, scene::Clock::time_point now)
    -> void {
    const std::shared_ptr<scene::List> found = overlay.list_of(list);
    const CRhinoViewport* const viewport = mouse.Viewport();
    const CRhinoDoc* const document = mouse.Document();
    if (found != nullptr && viewport != nullptr && document != nullptr && vacate(overlay, now)) {
        if (std::expected<input::Hold, Refusal> held = part ? input::press(found, *part, *viewport, input::pointer_of(mouse, mouse.MousePosition3d(), now), document->RuntimeSerialNumber())
                                                            : input::press(found, std::span{&component, 1U}, document->RuntimeSerialNumber())) {
            if (input::apply_move(*found, *held, component, value, now)) {
                run(overlay, mouse, Waiting{.list = list, .action = Committing{.held = *std::move(held)}}, now);
            } else {
                input::cancel(*found, *std::move(held), now);
            }
        }
    }
}

auto raise(Overlay& overlay, const CRhinoMouseEventArgs& mouse, rasm_rhino_handle list, std::uint32_t edit, ON_wString text, scene::Clock::time_point now) -> void {
    run(overlay, mouse, Waiting{.list = list, .action = Raising{.text = std::move(text), .edit = edit}}, now);
}

auto locate_in(const Overlay& overlay, const CRhinoMouseEventArgs& mouse, std::span<const Target> targets, std::optional<ON_4iRect> port) -> std::optional<Part> {
    return borrowed(mouse.Viewport()).and_then([&](const CRhinoViewport& viewport) {
        const ON_2dPoint pixel{mouse.MousePositionDP()};
        return std::ranges::fold_left(targets,
                                      std::optional<std::pair<Part, scene::Hit>>{},
                                      [&](auto best, const Target& target) {
                                          const std::shared_ptr<scene::List> list = overlay.list_of(target.list);
                                          scene::Selection selection = selection_of(target, port);
                                          selection.responsive = true;
                                          const std::optional<scene::Hit> hit = list == nullptr ? std::nullopt : scene::pick(*list, viewport, pixel, selection);
                                          return hit && (!best || std::tie(hit->distance, hit->depth) < std::tie(best->second.distance, best->second.depth))
                                                     ? std::optional{std::pair{Part{.list = target.list, .part = hit->part}, *hit}}
                                                     : best;
                                      })
            .transform([](const auto& located) { return located.first; });
    });
}

auto hover_in(const Overlay& overlay, CRhinoUserInterfaceObject& self, std::optional<Part>& hovered, std::span<const Target> targets, std::optional<Part> hit, scene::Clock::time_point now) -> void {
    const std::uint32_t held = input::modifiers();
    for (const Target& target : targets) {
        if (const std::shared_ptr<scene::List> list = overlay.list_of(target.list)) {
            update_interaction(*list, now, [&](scene::Interaction& next) {
                next.hovered = hit && hit->list == target.list ? std::optional{hit->part} : next.hovered && owns(*list->rows, target, *next.hovered) ? std::nullopt : next.hovered;
                next.modifiers = held;
            });
        }
    }
    if (std::exchange(hovered, hit) != hit) {
        const std::shared_ptr<scene::List> list = hit ? overlay.list_of(hit->list) : nullptr;
        const std::optional<const rasm_rhino_part&> part =
            list == nullptr || hit->part >= list->rows->parts.size() ? std::nullopt : std::optional<const rasm_rhino_part&>{list->rows->parts[hit->part]};
        self.SetCursor(part ? cursor_of(part->input.kind) : nil);
        self.SetTooltip(part && part->tooltip.count != 0U ? scene::text_of(*list->rows, part->tooltip).Array() : L"");
    }
}

auto take_focus(
    Overlay& overlay, const CRhinoUserInterfaceObject& self, Focusable& focusable, CRhinoDoc& document, Part part, CRhinoUserInterfaceObject::FocusReason reason, scene::Clock::time_point now)
    -> void {
    for (const rasm_rhino_handle handle : overlay.lists) {
        if (const std::shared_ptr<scene::List> list = overlay.list_of(handle)) {
            update_interaction(*list, now, [&](scene::Interaction& next) {
                next.focused = handle == part.list && reason != CRhinoUserInterfaceObject::FocusReason::Pointer ? std::optional{part.part} : std::nullopt;
            });
        }
    }
    overlay.focus = Focus{.part = part, .reason = reason};
    if (!self.HasKeyboardFocus()) {
        focusable.take_keyboard_focus(document, reason);
    }
    if (const std::shared_ptr<scene::List> list = reason == CRhinoUserInterfaceObject::FocusReason::Pointer ? nullptr : overlay.list_of(part.list);
        list != nullptr && part.part < list->rows->parts.size()) {
        const scene::Reader reader{*list, scene::viewless(*list, now), part.part};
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
                       scene::Clock::time_point now) -> void {
    const std::shared_ptr<scene::List> list = vacate(overlay, now) && hit ? overlay.list_of(hit->list) : nullptr;
    if (list == nullptr || hit->part >= list->rows->parts.size()) {
        return;
    }
    take_focus(overlay, self, focusable, document, *hit, CRhinoUserInterfaceObject::FocusReason::Pointer, now);
    if (hit->part >= list->rows->parts.size()) {
        return;
    }
    const rasm_rhino_part& part = list->rows->parts[hit->part];
    const Pointer_snapshot snapshot{.secondary = part.secondary, .step = part.step, .kind = part.input.kind};
    const bool secondary = mouse.MouseButton() == CRhinoMouseCallback::right_mouse_button;
    const bool command = !secondary && (input::modifiers() & NSEventModifierFlagCommand) != 0U;
    const bool in_get = !secondary && (!command || snapshot.step.count == 0U) && snapshot.kind == rasm_rhino_input_kind_hold && document.InGet() != nullptr;
    decide_pointer(*hit, Pointer_down{.secondary = secondary, .command = command, .in_get = in_get}, snapshot)
        .visit(Overloaded{
            [](std::monostate) {},
            [&](Raise_edit edit) { raise(overlay, mouse, edit.target.list, edit.edit, {}, now); },
            [&](Reset_value reset) {
                for (const double rest : input::rest_of(*list, reset.component)) {
                    commit(overlay, mouse, hit->list, hit->part, reset.component, rest, now);
                }
            },
            [&](Pressing pressing) {
                overlay.gesture = pressing;
                update_interaction(*list, now, [&](scene::Interaction& next) { next.pressed = scene::Press{.part = pressing.part.part, .faulted = false}; });
                focusable.capture_mouse(document);
            },
            [&](Begin_solving begin) {
                if (std::expected<input::Hold, Refusal> solving =
                        input::press(list, begin.target.part, viewport, input::pointer_of(mouse, mouse.MousePosition3d(), now), document.RuntimeSerialNumber())) {
                    auto solver = std::make_unique<CRhinoGripUserInterfaceObject>(mouse.MousePosition3d());
                    for (const input::Drag& drag : solving->drag) {
                        input::apply(drag.settings, *solver);
                    }
                    overlay.gesture = Solving{.list = begin.target.list, .held = *std::move(solving), .solver = std::move(solver)};
                    self.SetCursor(NSCursor.closedHandCursor);
                    focusable.capture_mouse(document);
                }
            },
            [&](Dragging dragging) { run(overlay, mouse, Waiting{.list = hit->list, .action = dragging}, now); },
        });
}

auto handle_mouse_move(Overlay& overlay,
                       CRhinoUserInterfaceObject& self,
                       std::optional<Part>& hovered,
                       std::span<const Target> targets,
                       const CRhinoViewport& viewport,
                       const CRhinoMouseEventArgs& mouse,
                       std::optional<ON_4iRect> port,
                       scene::Clock::time_point now) -> bool {
    return overlay.gesture.visit(Overloaded{
        [&](Solving& solving) {
            const ON_3dPoint point = solving.solver->ComputeDragPoint(mouse);
            if (const std::shared_ptr<scene::List> list = overlay.list_of(solving.list)) {
                input::move(*list, solving.held, viewport, input::pointer_of(mouse, point, now));
                scene::redraw(*list);
            }
            return false;
        },
        [&](const One_of<std::monostate, Waiting, Running, Pressing, Stepping> auto&) {
            const std::optional<Part> hit = locate_in(overlay, mouse, targets, port);
            const bool moved = hovered != hit;
            hover_in(overlay, self, hovered, targets, hit, now);
            return moved;
        },
    });
}

auto handle_mouse_up(Overlay& overlay, const CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, std::span<const Target> targets, std::optional<ON_4iRect> port, scene::Clock::time_point now)
    -> void {
    Gesture gesture = std::exchange(overlay.gesture, std::monostate{});
    const std::optional<Part> pressed = gesture.visit<std::optional<Part>>(Overloaded{
        [](const Pressing& pressing) { return pressing.part; },
        [](const One_of<std::monostate, Waiting, Running, Stepping, Solving> auto&) { return std::nullopt; },
    });
    const std::shared_ptr<scene::List> list = pressed ? overlay.list_of(pressed->list) : nullptr;
    const std::optional<rasm_rhino_input> same_input =
        list != nullptr && pressed->part < list->rows->parts.size() && locate_in(overlay, mouse, targets, port) == pressed ? std::optional{list->rows->parts[pressed->part].input} : std::nullopt;
    const auto clear = [&](Part target) {
        if (stage_of(overlay.gesture) != Stage::commanded) {
            revert(overlay, Pressing{.part = target}, now);
        }
    };
    decide_pointer(std::move(gesture), same_input)
        .visit(Overloaded{
            [&](Solving solving) {
                const std::shared_ptr<scene::List> solved = overlay.list_of(solving.list);
                CRhinoGet* const get = document.InGet();
                if (solved != nullptr && input::drop(*solved, std::move(solving.held), now) && get != nullptr) {
                    get->SetImmediateTimeout();
                }
            },
            [&](Pressing released) { clear(released.part); },
            [&](Choose_value choice) {
                commit(overlay, mouse, choice.target.list, choice.target.part, choice.component, choice.value, now);
                clear(choice.target);
            },
            [&](Raise_edit edit) {
                clear(edit.target);
                raise(overlay, mouse, edit.target.list, edit.edit, {}, now);
            },
            [&](One_of<std::monostate, Waiting, Running, Stepping> auto&& held) { overlay.gesture = std::forward<decltype(held)>(held); },
        });
}

auto handle_double_click(const std::shared_ptr<Overlay>& overlay, CRhinoDoc& document, Part hit, scene::Clock::time_point now) -> void {
    const std::shared_ptr<scene::List> list = overlay->list_of(hit.list);
    if (list != nullptr && hit.part < list->rows->parts.size() && list->rows->parts[hit.part].input.kind == rasm_rhino_input_kind_hold) {
        enter_value(overlay, document, hit, now);
    }
}

auto step_scroll(Overlay& overlay, const CRhinoMouseEventArgs& mouse, std::optional<ON_4iRect> port, double delta, bool precise, Scroll_phase phase, scene::Clock::time_point now) -> void {
    const CRhinoDoc* const document = mouse.Document();
    const CRhinoViewport* const viewport = mouse.Viewport();
    const std::optional<Focus> focus = overlay.focus;
    const std::shared_ptr<scene::List> list = document != nullptr && viewport != nullptr && focus ? overlay.list_of(focus->part.list) : nullptr;
    if (list == nullptr || focus->part.part >= list->rows->parts.size() || list->rows->parts[focus->part.part].step.count == 0U) {
        return;
    }
    const Part target = focus->part;
    std::optional<Stepping> active = extract<Stepping>(overlay.gesture)
                                         .and_then([&](Stepping held) -> std::optional<Stepping> {
                                             if (phase != Scroll_phase::began && held.list == target.list && held.held.part() == target.part) {
                                                 return held;
                                             }
                                             commit_steps(overlay, std::move(held), now);
                                             return std::nullopt;
                                         })
                                         .or_else([&] -> std::optional<Stepping> {
                                             std::expected<input::Hold, Refusal> pressed =
                                                 vacate(overlay, now)
                                                     ? input::press(list, target.part, *viewport, input::pointer_of(mouse, mouse.MousePosition3d(), now), document->RuntimeSerialNumber())
                                                     : std::unexpected{Refusal::declined};
                                             return pressed ? std::optional{Stepping{.list = target.list, .held = *std::move(pressed), .mouse = mouse}} : std::nullopt;
                                         });
    if (active && phase == Scroll_phase::cancelled) {
        input::cancel(*list, std::move(active->held), now);
    } else if (active) {
        const std::uint32_t component = list->rows->parts[target.part].step.first;
        const double travelled =
            active->steps
            + (precise ? scene::span_of(*list, *viewport, port, target.part).transform([&](double span) { return delta / span * input::increments_across(*list, component); }).value_or(0.0) : delta);
        const double whole = std::trunc(travelled);
        active->steps = travelled - whole;
        if (whole != 0.0) {
            input::move(*list, active->held, component, input::step_value(*list, component, list->values[component].current, whole), now);
            scene::redraw(*list);
        }
        if (phase == Scroll_phase::ended || (phase == Scroll_phase::unphased && whole != 0.0)) {
            commit_steps(overlay, *std::move(active), now);
        } else {
            overlay.gesture = *std::move(active);
        }
    }
}

auto handle_run_command(Overlay& overlay, scene::State& state, CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, scene::Clock::time_point now) -> std::optional<CRhinoCommand::result> {
    return extract<Waiting>(overlay.gesture).transform([&](Waiting waiting) {
        const std::shared_ptr<scene::List> list = overlay.list_of(waiting.list);
        if (list == nullptr) {
            return CRhinoCommand::nothing;
        }
        overlay.gesture = Running{.list = waiting.list};
        const CRhinoCommand::result result = std::move(waiting.action)
                                                 .visit(Overloaded{
                                                     [&](const Dragging& dragging) { return input::drag(state, list, dragging.part, document, mouse, now); },
                                                     [&](Committing committing) {
                                                         const std::optional<ON_wString> readout = committing.held.part().transform([&](std::uint32_t part) {
                                                             const scene::Reader reader{*list, scene::viewless(*list, now), part};
                                                             return readout_text_of(reader, reader.row().readout, document);
                                                         });
                                                         const std::expected<void, Refusal> dropped = input::drop(*list, std::move(committing.held), now);
                                                         if (readout && dropped) {
                                                             announce(*readout);
                                                         }
                                                         return input::result_of(dropped);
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
    });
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
                     scene::Clock::time_point now) -> bool {
    const std::optional<Focus> focus = overlay.focus;
    const std::shared_ptr<scene::List> list = focus ? overlay.list_of(focus->part.list) : nullptr;
    if (list == nullptr) {
        return false;
    }
    const auto named = std::ranges::find_if(list->rows->keys, [key, held](const rasm_rhino_key_edit& row) { return row.key == key && row.modifiers == held; });
    if (named != list->rows->keys.end()) {
        raise(overlay, mouse, focus->part.list, named->edit, {}, now);
        return true;
    }
    if (keyed == Key::cancel) {
        if (stage_of(overlay.gesture) == Stage::held) {
            revert(overlay, std::exchange(overlay.gesture, std::monostate{}), now);
        } else if (dismiss(overlay, mouse, now)) {
            scene::redraw(*list);
        } else {
            focusable.release_keyboard_focus(document);
            return false;
        }
        return true;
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
    if (action && vacate(overlay, now)) {
        action->visit(Overloaded{
            [](std::monostate) {},
            [&](const Key_commit& change) {
                if (change.focuses) {
                    take_focus(overlay, self, focusable, document, Part{.list = focus->part.list, .part = change.part}, CRhinoUserInterfaceObject::FocusReason::Navigation, now);
                }
                commit(overlay, mouse, focus->part.list, change.part, change.component, change.value, now);
            },
            [&](const Raising& raising) { raise(overlay, mouse, focus->part.list, raising.edit, raising.text, now); },
        });
    }
    return action.has_value();
}

}
