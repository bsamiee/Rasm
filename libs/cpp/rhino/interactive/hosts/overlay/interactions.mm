#include "rhino/interactive/hosts/overlay/interactions.hpp"

#import <AppKit/NSCursor.h>
#import <AppKit/NSEvent.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum_flags.hpp>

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

#include "rhino/core/decoding.hpp"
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
    std::uint64_t defined;
    rasm_rhino_range secondary;
    rasm_rhino_range step;
    rasm_rhino_input_kind kind;
};

struct Raise_edit {
    Part target;
    std::uint64_t defined;
    std::uint32_t edit;
};

struct Reset_value {
    std::uint32_t component;
};

struct Begin_solving {
    Part target;
};

struct Down_transition : std::variant<std::monostate, Raise_edit, Reset_value, Pressing, Begin_solving, Dragging> {
    using variant::variant;
};

struct Choose_value {
    Part target;
    double value;
    std::uint32_t component;
};

struct Up_transition : std::variant<std::monostate, Waiting, Running, Stepping, Solving, Pressing, Choose_value, Raise_edit> {
    using variant::variant;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [POINTERS]

constexpr auto decide_pointer(Part target, Pointer_down event, Pointer_snapshot snapshot) -> Down_transition {
    const auto primary = [&] -> Down_transition {
        switch (snapshot.kind) {
        case rasm_rhino_input_kind_passive:
            return std::monostate{};
        case rasm_rhino_input_kind_press:
        case rasm_rhino_input_kind_choose:
            return Pressing{.part = target, .defined = snapshot.defined};
        case rasm_rhino_input_kind_hold:
            return event.in_get ? Down_transition{Begin_solving{.target = target}} : Down_transition{Dragging{.part = target.part}};
        case rasm_rhino_input_kind_enclose:
        case rasm_rhino_input_kind_carry:
            return Dragging{.part = target.part};
        }
        unreachable_enumerator();
    };
    const auto secondary =
        snapshot.secondary.count == 0U ? Down_transition{std::monostate{}} : Down_transition{Raise_edit{.target = target, .defined = snapshot.defined, .edit = snapshot.secondary.first}};
    return event.secondary ? secondary : event.command && snapshot.step.count != 0U ? Down_transition{Reset_value{.component = snapshot.step.first}} : primary();
}

auto decide_pointer(Gesture gesture, const std::invocable<const Pressing&> auto& release) -> Up_transition {
    return std::move(gesture).visit<Up_transition>(Overloaded{
        [&](const Pressing& pressing) -> Up_transition {
            const auto released = release(pressing);
            return released && released->kind == rasm_rhino_input_kind_choose  ? Up_transition{Choose_value{.target = pressing.part, .value = released->choice, .component = released->component}}
                   : released && released->kind == rasm_rhino_input_kind_press ? Up_transition{Raise_edit{.target = pressing.part, .defined = pressing.defined, .edit = released->edit}}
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
    return std::move(gesture).visit<std::optional<Case>>(Overloaded{
        [&](Case matched) {
            gesture = std::monostate{};
            return matched;
        },
        [](const auto&) { return std::nullopt; },
    });
}

auto commit_steps(Overlay& overlay, Stepping stepping, scene::Clock::time_point now) -> void {
    run(overlay, stepping.mouse, Waiting{.list = stepping.list, .action = Committing{.held = std::move(stepping.held)}}, now);
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LISTS]

auto owns(const scene::Rows& rows, const Target& target, std::uint32_t part) -> bool {
    return part < rows.parts.size() && (target.cell ? scene::contains(target.parts, part) : rows.parts[part].frame_kind != rasm_rhino_frame_kind_screen && !rows.facts[part].in_cell);
}

auto selection_of(const Target& target, std::optional<ON_4iRect> port) -> scene::Selection { return {.port = target.cell ? port : std::nullopt, .parts = target.parts}; }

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
        const auto list = overlay.list_of(handle);
        const auto cancel = [&] {
            input::cancel(*list, std::move(held), now);
            scene::redraw(*list);
        };
        list ? cancel() : void();
    };
    std::move(gesture).visit(Overloaded{
        [](One_of<std::monostate, Running> auto) {},
        [&](Solving holding) {
            holding.solver.reset();
            released(holding.list, std::move(holding.held));
        },
        [&](Stepping holding) { released(holding.list, std::move(holding.held)); },
        [&](Waiting waiting) {
            std::move(waiting.action)
                .visit(Overloaded{
                    [](One_of<Dragging, Raising> auto) {},
                    [&](Committing committing) { released(waiting.list, std::move(committing.held)); },
                });
        },
        [&](const Pressing& pressing) {
            const auto list = overlay.list_of(pressing.part.list);
            std::ranges::for_each(borrowed(list.get()), [&](scene::List& shown) { update_interaction(shown, now, [](scene::Interaction& next) { next.pressed.reset(); }); });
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

auto enter_value(const std::shared_ptr<Overlay>& overlay, CRhinoDoc& document, Part part, scene::Clock::time_point now, std::optional<wchar_t> initial) -> bool {
    const std::shared_ptr<scene::List> list = overlay->list_of(part.list);
    const auto editable = list != nullptr && part.part < list->rows->parts.size() && list->rows->parts[part.part].step.count != 0U;
    return borrowed(editable ? list.get() : nullptr)
        .transform([&](scene::List& shown) {
            const std::uint32_t component = shown.rows->parts[part.part].step.first;
            const auto& format = shown.rows->formats[shown.rows->components[component].format];
            const ON_wString text = initial ? ON_wString{*initial, 1} : scene::format(*shown.rows, format, shown.values[component].current, document);
            auto next = typed_entry_of(overlay, part, scene::viewless(shown, now).placements[part.part].origin, text);
            return require(adopt(overlay->binding, next), Refusal::declined)
                .transform([&] {
                    overlay->end_typed(true);
                    overlay->typed = next;
                    next->TakeKeyboardFocus(&document);
                    std::ranges::for_each(initial, [&](wchar_t) { next->SetSelection(text.Length(), 0); });
                    return true;
                })
                .value_or(false);
        })
        .value_or(false);
}

auto center_of(const CRhinoViewport& viewport) -> std::optional<ON_2iPoint> {
    ON_4iRect port{};
    return viewport.VP().GetScreenPort(&port.left, &port.right, &port.bottom, &port.top) ? std::optional{port.CenterPoint()} : std::nullopt;
}

auto mouse_at(const Overlay& overlay, unsigned int document) -> std::optional<CRhinoMouseEventArgs> {
    const auto chosen = overlay.pointer.and_then([&](const Pointer_position& last) {
        CRhinoViewport* const viewport = CRhinoViewport::FromRuntimeSerialNumber(last.viewport);
        return borrowed(viewport != nullptr && (document == 0U || viewport->DocumentRuntimeSerialNumber() == document) && overlay.shows(*viewport) ? viewport : nullptr);
    });
    return chosen
        .or_else([&] {
            const auto fallback = document == 0U ? overlay.binding.document : document;
            return borrowed(CRhinoDoc::FromRuntimeSerialNumber(fallback)).and_then([](const CRhinoDoc& doc) { return borrowed(doc.ActiveView()); }).and_then([&](CRhinoView& view) {
                return borrowed(overlay.shows(view.ActiveViewport()) ? &view.ActiveViewport() : nullptr);
            });
        })
        .transform([&](CRhinoViewport& viewport) {
            const bool same_viewport = overlay.pointer && overlay.pointer->viewport == viewport.RuntimeSerialNumber();
            const ON_2iPoint at = same_viewport ? ON_2iPoint{ON_Round(static_cast<double>(overlay.pointer->device.x)), ON_Round(static_cast<double>(overlay.pointer->device.y))}
                                                : center_of(viewport).value_or(ON_2iPoint::Origin);
            return CRhinoMouseEventArgs{at.x, at.y, CRhinoMouseCallback::no_mouse_button, &viewport};
        });
}

auto run(Overlay& overlay, const CRhinoMouseEventArgs& mouse, Waiting waiting, scene::Clock::time_point now) -> void {
    const auto start = [&] {
        overlay.gesture = std::move(waiting);
        overlay.canvas->RunCommand(mouse);
    };
    vacate(overlay, now) ? start() : revert(overlay, std::move(waiting), now);
}

auto commit(Overlay& overlay, const CRhinoMouseEventArgs& mouse, rasm_rhino_handle list, std::optional<std::uint32_t> part, std::uint32_t component, double value, scene::Clock::time_point now)
    -> bool {
    const std::shared_ptr<scene::List> found = overlay.list_of(list);
    const CRhinoViewport* const viewport = mouse.Viewport();
    const CRhinoDoc* const document = mouse.Document();
    const auto defined = found ? found->defined : 0U;
    return require(found && viewport != nullptr && document != nullptr && vacate(overlay, now) && found->current(defined), Refusal::declined)
        .and_then([&] {
            return part ? input::press(found, *part, *viewport, input::pointer_of(mouse, mouse.MousePosition3d(), now), document->RuntimeSerialNumber())
                        : input::press(found, std::array{component}, document->RuntimeSerialNumber());
        })
        .and_then([&](input::Hold held) {
            return input::apply_move(*found, held, component, value, now)
                .transform([&] { run(overlay, mouse, Waiting{.list = list, .action = Committing{.held = std::move(held)}}, now); })
                .transform_error([&](Refusal error) {
                    input::cancel(*found, std::move(held), now);
                    return error;
                });
        })
        .has_value();
}

auto raise(Overlay& overlay, const CRhinoMouseEventArgs& mouse, rasm_rhino_handle list, std::uint32_t edit, ON_wString text, scene::Clock::time_point now) -> void {
    const auto source = overlay.list_of(list);
    source && !source->pending ? run(overlay, mouse, Waiting{.list = list, .defined = source->defined, .action = Raising{.text = std::move(text), .edit = edit}}, now) : void();
}

auto locate_in(const Overlay& overlay, const CRhinoMouseEventArgs& mouse, std::span<const Target> targets, std::optional<ON_4iRect> port) -> std::optional<Part> {
    return borrowed(mouse.Viewport()).and_then([&](const CRhinoViewport& viewport) {
        const ON_2dPoint pixel{mouse.MousePositionDP()};
        return std::ranges::fold_left(targets, std::optional<std::pair<Part, scene::Hit>>{}, [&](auto best, const Target& target) {
            const std::shared_ptr<scene::List> list = overlay.list_of(target.list);
            scene::Selection selection = selection_of(target, port);
            selection.responsive = true;
            const std::optional<scene::Hit> hit = list == nullptr ? std::nullopt : scene::pick(*list, viewport, pixel, selection);
            return hit && (!best || scene::pick_rank(*hit) < scene::pick_rank(best->second)) ? std::optional{std::pair{Part{.list = target.list, .part = hit->part}, *hit}} : best;
        }).transform([](const auto& located) { return located.first; });
    });
}

auto hover_in(const Overlay& overlay, CRhinoUserInterfaceObject& self, std::optional<Part>& hovered, std::span<const Target> targets, std::optional<Part> hit, scene::Clock::time_point now) -> void {
    const std::uint32_t held = input::modifiers();
    std::ranges::for_each(targets, [&](const Target& target) {
        const auto list = overlay.list_of(target.list);
        std::ranges::for_each(borrowed(list.get()), [&](scene::List& shown) {
            update_interaction(shown, now, [&](scene::Interaction& next) {
                next.hovered = hit && hit->list == target.list ? std::optional{hit->part} : next.hovered && owns(*shown.rows, target, *next.hovered) ? std::nullopt : next.hovered;
                next.modifiers = held;
            });
        });
    });
    std::ranges::for_each(borrowed(std::exchange(hovered, hit) == hit ? nullptr : &self), [&](CRhinoUserInterfaceObject& shown) {
        const auto list = hit ? overlay.list_of(hit->list) : nullptr;
        const auto part = borrowed(list != nullptr && hit->part < list->rows->parts.size() ? &list->rows->parts[hit->part] : nullptr);
        shown.SetCursor(part ? cursor_of(part->input.kind) : nil);
        shown.SetTooltip(part && part->tooltip.count != 0U ? scene::text_of(*list->rows, part->tooltip).Array() : L"");
    });
}

auto take_focus(
    Overlay& overlay, const CRhinoUserInterfaceObject& self, Focusable& focusable, CRhinoDoc& document, Part part, CRhinoUserInterfaceObject::FocusReason reason, scene::Clock::time_point now)
    -> void {
    overlay.focus_document = document.RuntimeSerialNumber();
    std::ranges::for_each(overlay.lists, [&](rasm_rhino_handle handle) {
        const auto list = overlay.list_of(handle);
        std::ranges::for_each(borrowed(list.get()), [&](scene::List& shown) {
            update_interaction(shown, now, [&](scene::Interaction& next) {
                next.focused = handle == part.list && reason != CRhinoUserInterfaceObject::FocusReason::Pointer ? std::optional{part.part} : std::nullopt;
            });
        });
    });
    overlay.focus = Focus{.part = part, .reason = reason};
    std::ranges::for_each(borrowed(self.HasKeyboardFocus() ? nullptr : &focusable), [&](Focusable& taker) { taker.take_keyboard_focus(document, reason); });
    const auto list = reason == CRhinoUserInterfaceObject::FocusReason::Pointer ? nullptr : overlay.list_of(part.list);
    std::ranges::for_each(borrowed(list && part.part < list->rows->parts.size() ? list.get() : nullptr), [&](scene::List& shown) {
        const scene::Reader reader{shown, scene::viewless(shown, now), part.part};
        announce(readout_text_of(reader, reader.row().readout, document));
    });
}

auto handle_mouse_down(Overlay& overlay,
    CRhinoUserInterfaceObject& self,
    Focusable& focusable,
    CRhinoDoc& document,
    const CRhinoViewport& viewport,
    const CRhinoMouseEventArgs& mouse,
    std::optional<Part> hit,
    scene::Clock::time_point now) -> void {
    const auto list = vacate(overlay, now) && hit ? overlay.list_of(hit->list) : nullptr;
    const auto down = [&] -> Down_transition {
        const auto rows = list->rows;
        const rasm_rhino_part& part = rows->parts[hit->part];
        const Pointer_snapshot snapshot{.defined = list->defined, .secondary = part.secondary, .step = part.step, .kind = part.input.kind};
        take_focus(overlay, self, focusable, document, *hit, CRhinoUserInterfaceObject::FocusReason::Pointer, now);
        const auto active = overlay.list_of(hit->list);
        const auto action = [&] {
            const bool secondary = mouse.MouseButton() == CRhinoMouseCallback::right_mouse_button;
            const bool command = !secondary && (input::modifiers() & NSEventModifierFlagCommand) != 0U;
            const bool in_get = !secondary && (!command || snapshot.step.count == 0U) && snapshot.kind == rasm_rhino_input_kind_hold && document.InGet() != nullptr;
            return decide_pointer(*hit, Pointer_down{.secondary = secondary, .command = command, .in_get = in_get}, snapshot);
        };
        return active == list && active->rows == rows && !active->pending ? action() : Down_transition{std::monostate{}};
    };
    (list && hit->part < list->rows->parts.size() ? down() : Down_transition{std::monostate{}})
        .visit(Overloaded{
            [](std::monostate) {},
            [&](Raise_edit edit) { raise(overlay, mouse, edit.target.list, edit.edit, {}, now); },
            [&](Reset_value reset) {
                std::ranges::for_each(input::rest_of(*list, reset.component), [&](double rest) {
                    const bool committed = commit(overlay, mouse, hit->list, hit->part, reset.component, rest, now);
                    std::ranges::for_each(borrowed(committed ? nullptr : list.get()), [](scene::List& shown) { scene::redraw(shown); });
                });
            },
            [&](Pressing pressing) {
                overlay.gesture = pressing;
                update_interaction(*list, now, [&](scene::Interaction& next) { next.pressed = scene::Press{.part = pressing.part.part, .faulted = false}; });
                focusable.capture_mouse(document);
            },
            [&](Begin_solving begin) {
                const auto _ =
                    input::press(list, begin.target.part, viewport, input::pointer_of(mouse, mouse.MousePosition3d(), now), document.RuntimeSerialNumber()).and_then([&](input::Hold solving) {
                        auto solver = std::make_unique<input::Resolver>(solving.drag->settings, document.RuntimeSerialNumber());
                        return solver->configured()
                            .transform([&] {
                                overlay.gesture = Solving{.solver = std::move(solver), .held = std::move(solving), .list = begin.target.list};
                                self.SetCursor(NSCursor.closedHandCursor);
                                focusable.capture_mouse(document);
                            })
                            .transform_error([&](Refusal error) {
                                solver.reset();
                                input::cancel(*list, std::move(solving), now);
                                return error;
                            });
                    });
            },
            [&](Dragging dragging) { run(overlay, mouse, Waiting{.list = hit->list, .defined = list->defined, .action = dragging}, now); },
        });
}

namespace {

auto solve(Solving& solving, scene::List& list, const CRhinoMouseEventArgs& mouse, scene::Clock::time_point now) -> std::expected<ON_Xform, Refusal> {
    return solving.solver->at(mouse, now).and_then([&](const input::Pointer& pointer) {
        return present(mouse.Viewport(), Refusal::missing).and_then([&](const CRhinoViewport& viewport) { return input::apply_move(list, solving.held, viewport, pointer); });
    });
}

}

auto handle_mouse_move(Overlay& overlay,
    CRhinoUserInterfaceObject& self,
    std::optional<Part>& hovered,
    std::span<const Target> targets,
    const CRhinoMouseEventArgs& mouse,
    std::optional<Part> hit,
    scene::Clock::time_point now) -> bool {
    return overlay.gesture.visit(Overloaded{
        [&](Solving& solving) {
            const auto list = overlay.list_of(solving.list);
            std::ranges::for_each(borrowed(list.get()), [&](scene::List& shown) {
                const auto _ = solve(solving, shown, mouse, now).transform([&](const ON_Xform& xform) {
                    solving.moved = true;
                    solving.solver->preview(xform);
                    scene::redraw(shown);
                });
            });
            return false;
        },
        [&](const One_of<std::monostate, Waiting, Running, Pressing, Stepping> auto&) {
            const bool moved = hovered != hit;
            hover_in(overlay, self, hovered, targets, hit, now);
            return moved;
        },
    });
}

auto handle_mouse_up(Overlay& overlay, const CRhinoMouseEventArgs& mouse, std::span<const Target> targets, std::optional<ON_4iRect> port, scene::Clock::time_point now) -> void {
    const auto release = [&](const Pressing& pressed) {
        const auto list = overlay.list_of(pressed.part.list);
        const bool same = list && list->current(pressed.defined) && locate_in(overlay, mouse, targets, port) == pressed.part && list->current(pressed.defined);
        return same ? std::optional{list->rows->parts[pressed.part.part].input} : std::nullopt;
    };
    const auto clear = [&](Part target, bool committed = true) {
        std::ranges::for_each(
            !committed || stage_of(overlay.gesture) != Stage::commanded ? std::optional{target} : std::nullopt, [&](Part released) { revert(overlay, Pressing{.part = released}, now); });
    };
    decide_pointer(std::exchange(overlay.gesture, std::monostate{}), release)
        .visit(Overloaded{
            [&](Solving solving) {
                const std::shared_ptr<scene::List> solved = overlay.list_of(solving.list);
                std::ranges::for_each(borrowed(solved.get()), [&](scene::List& shown) {
                    const bool resolved = !solving.moved || solve(solving, shown, mouse, now).has_value();
                    solving.solver.reset();
                    const auto placed = [&] {
                        const bool dropped = input::drop(shown, std::move(solving.held), now).has_value();
                        std::ranges::for_each(borrowed(dropped ? nullptr : &shown), [](scene::List& held) { scene::redraw(held); });
                    };
                    resolved ? placed() : input::cancel(shown, std::move(solving.held), now);
                });
            },
            [&](Pressing released) { clear(released.part); },
            [&](Choose_value choice) {
                const bool moved = commit(overlay, mouse, choice.target.list, choice.target.part, choice.component, choice.value, now);
                clear(choice.target, moved);
            },
            [&](Raise_edit edit) {
                clear(edit.target);
                run(overlay, mouse, Waiting{.list = edit.target.list, .defined = edit.defined, .action = Raising{.text = {}, .edit = edit.edit}}, now);
            },
            [&](One_of<std::monostate, Waiting, Running, Stepping> auto&& held) { overlay.gesture = std::forward<decltype(held)>(held); },
        });
}

auto handle_double_click(const std::shared_ptr<Overlay>& overlay, CRhinoDoc& document, Part hit, scene::Clock::time_point now) -> bool {
    const std::shared_ptr<scene::List> list = overlay->list_of(hit.list);
    const bool editable = list != nullptr && hit.part < list->rows->parts.size() && list->rows->parts[hit.part].input.kind == rasm_rhino_input_kind_hold;
    return editable && enter_value(overlay, document, hit, now);
}

auto step_scroll(
    Overlay& overlay, const CRhinoMouseEventArgs& mouse, std::optional<Part> pointed, std::optional<ON_4iRect> port, double delta, bool precise, Scroll_phase phase, scene::Clock::time_point now)
    -> void {
    const CRhinoDoc* const document = mouse.Document();
    const CRhinoViewport* const viewport = mouse.Viewport();
    const auto chosen = pointed.or_else([&] { return overlay.focus.transform([](const Focus& focus) { return focus.part; }); });
    const std::shared_ptr<scene::List> list = document != nullptr && viewport != nullptr && chosen ? overlay.list_of(chosen->list) : nullptr;
    const bool steppable = list != nullptr && chosen->part < list->rows->parts.size() && list->rows->parts[chosen->part].step.count != 0U;
    const bool cancelled = phase == Scroll_phase::cancelled;
    const bool ended = phase == Scroll_phase::ended;
    const bool applies = steppable && !cancelled;
    const auto finish = [&](Stepping held) { cancelled ? revert(overlay, std::move(held), now) : commit_steps(overlay, std::move(held), now); };
    const auto advance = [&](Part target) {
        auto active = extract<Stepping>(overlay.gesture)
                          .and_then([&](Stepping held) -> std::optional<Stepping> {
                              const bool continues = phase != Scroll_phase::began && held.list == target.list && held.held.part() == target.part && held.mouse.Viewport() == viewport;
                              return continues ? std::optional{std::move(held)} : (finish(std::move(held)), std::nullopt);
                          })
                          .or_else([&] {
                              auto pressed = require(!ended && vacate(overlay, now), Refusal::declined).and_then([&] {
                                  return input::press(list, target.part, *viewport, input::pointer_of(mouse, mouse.MousePosition3d(), now), document->RuntimeSerialNumber());
                              });
                              return pressed ? std::optional{Stepping{.list = target.list, .held = *std::move(pressed), .mouse = mouse}} : std::nullopt;
                          });
        std::ranges::for_each(std::move(active), [&](Stepping& current) {
            const std::uint32_t component = list->rows->parts[target.part].step.first;
            const double travelled =
                current.steps
                + (precise ? scene::span_of(*list, *viewport, port, target.part).transform([&](double span) { return delta / span * input::increments_across(*list, component); }).value_or(0.0)
                           : delta);
            const double whole = std::trunc(travelled);
            current.steps = travelled - whole;
            const auto step = [&] {
                const double value = input::step_value(*list, component, list->values[component].current, whole);
                return input::apply_move(*list, current.held, component, value, now).transform([&] { scene::redraw(*list); });
            };
            const auto keep = [&] { overlay.gesture = std::move(current); };
            whole != 0.0 && !step() ? revert(overlay, std::move(current), now) : ended || (phase == Scroll_phase::unphased && whole != 0.0) ? finish(std::move(current)) : keep();
        });
    };
    const auto stop = [&] { std::ranges::for_each(cancelled || ended ? extract<Stepping>(overlay.gesture) : std::nullopt, [&](Stepping& held) { finish(std::move(held)); }); };
    applies ? advance(*chosen) : stop();
}

auto handle_run_command(Overlay& overlay, scene::State& state, CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, scene::Clock::time_point now) -> std::optional<CRhinoCommand::result> {
    return extract<Waiting>(overlay.gesture).transform([&](Waiting waiting) {
        const auto list = overlay.list_of(waiting.list);
        const auto ran = [&] {
            overlay.gesture = Running{.list = waiting.list};
            const auto finish = boost::scope::make_scope_exit([&] noexcept {
                const bool current = overlay.gesture.visit(Overloaded{
                    [&](const Running& running) { return running.list == waiting.list; },
                    [](const auto&) { return false; },
                });
                std::ranges::for_each(current ? std::optional{std::ref(overlay.gesture)} : std::nullopt, [](Gesture& held) { held = std::monostate{}; });
            });
            return std::move(waiting.action)
                .visit(Overloaded{
                    [&](const Dragging& dragging) { return input::drag(state, list, dragging.part, document, mouse, now); },
                    [&](Committing committing) {
                        const auto part = committing.held.part();
                        const auto readout = part && *part < list->rows->parts.size() ? part.transform([&](std::uint32_t index) {
                            const scene::Reader reader{*list, scene::viewless(*list, now), index};
                            return readout_text_of(reader, reader.row().readout, document);
                        })
                                                                                      : std::nullopt;
                        const auto dropped = input::drop(*list, std::move(committing.held), now);
                        std::ranges::for_each(dropped ? readout : std::nullopt, announce);
                        return input::result_of(dropped);
                    },
                    [&](const Raising& raising) {
                        const auto text = utf16_of(raising.text);
                        return input::result_of(input::raise(*list, {.text = text, .edit = raising.edit, .kind = rasm_rhino_display_event_kind_ran}));
                    },
                });
        };
        const bool ready = list
                           && waiting.action.visit(Overloaded{
                               [](const Committing&) { return true; },
                               [&](const One_of<Dragging, Raising> auto&) { return list->current(waiting.defined); },
                           });
        return ready ? ran() : CRhinoCommand::nothing;
    });
}

auto handle_key(Overlay& overlay,
    CRhinoUserInterfaceObject& self,
    Focusable& focusable,
    CRhinoDoc& document,
    std::span<const Target> targets,
    const CRhinoMouseEventArgs& mouse,
    const Key_stroke& stroke,
    scene::Clock::time_point now) -> bool {
    const auto focus = overlay.focus;
    const auto list = focus ? overlay.list_of(focus->part.list) : nullptr;
    const auto edit = list ? stroke.edit_in(*list->rows) : std::nullopt;
    const auto navigate = [&](Part part) { take_focus(overlay, self, focusable, document, part, CRhinoUserInterfaceObject::FocusReason::Navigation, now); };
    const auto released = [&] {
        focusable.release_keyboard_focus(document);
        return false;
    };
    const Overloaded perform{
        [](std::monostate) { return true; },
        [&](const Key_commit& change) {
            const Part part{.list = focus->part.list, .part = change.part};
            std::ranges::for_each(change.part == focus->part.part ? std::nullopt : std::optional{part}, navigate);
            return commit(overlay, mouse, part.list, part.part, change.component, change.value, now);
        },
        [&](const Raising& raising) {
            raise(overlay, mouse, focus->part.list, raising.edit, raising.text, now);
            return true;
        },
    };
    const auto keyed = [&](Key command) -> bool {
        switch (command) {
        case Key::cancel: {
            const auto reverted = [&] {
                revert(overlay, std::exchange(overlay.gesture, std::monostate{}), now);
                return true;
            };
            const auto dismissed = [&] {
                scene::redraw(*list);
                return true;
            };
            return stage_of(overlay.gesture) == Stage::held ? reverted() : dismiss(overlay, mouse, now) ? dismissed() : released();
        }
        case Key::forward:
        case Key::backward: {
            const bool forward = command == Key::forward;
            const auto next = next_of(stops_of(overlay, targets), focus->part, forward);
            std::ranges::for_each(next, navigate);
            return next || self.MoveKeyboardFocusToSibling(forward, &document) || enter_panels(overlay, document, forward, now) || !released();
        }
        case Key::press:
        case Key::increase:
        case Key::decrease: {
            const auto owner = std::ranges::find_if(targets, [&](const Target& target) { return target.list == focus->part.list && owns(*list->rows, target, focus->part.part); });
            const auto selected = owner == targets.end() || list->pending ? std::nullopt : key_action_of(*list, *owner, focus->part.part, command, stroke.modifiers);
            const auto defined = list->defined;
            return selected && (!vacate(overlay, now) || !list->current(defined) || selected->visit(perform));
        }
        }
        unreachable_enumerator();
    };
    std::ranges::for_each(edit, [&](std::uint32_t bound) { raise(overlay, mouse, focus->part.list, bound, {}, now); });
    return edit || (list && stroke.navigation && keyed(*stroke.navigation));
}

}
