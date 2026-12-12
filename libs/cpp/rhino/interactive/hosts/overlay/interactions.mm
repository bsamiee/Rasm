#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include "rhino/interactive/hosts/overlay/interactions.hpp"

#import <AppKit/NSCursor.h>
#import <AppKit/NSEvent.h>
#include <boost/scope/scope_exit.hpp>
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
            return Pressing{.part = target};
        case rasm_rhino_input_kind_hold:
            return event.in_get ? Down_transition{Begin_solving{.target = target}} : Down_transition{Dragging{.part = target.part}};
        case rasm_rhino_input_kind_enclose:
        case rasm_rhino_input_kind_carry:
            return Dragging{.part = target.part};
        }
        unreachable_enumerator();
    };
    const auto secondary = snapshot.secondary.count == 0U ? Down_transition{std::monostate{}} : Down_transition{Raise_edit{.target = target, .edit = snapshot.secondary.first}};
    return event.secondary ? secondary : event.command && snapshot.step.count != 0U ? Down_transition{Reset_value{.component = snapshot.step.first}} : primary();
}

auto decide_pointer(Gesture gesture, const std::invocable<Part> auto& release) -> Up_transition {
    return std::move(gesture).visit<Up_transition>(Overloaded{
        [&](const Pressing& pressing) -> Up_transition {
            const auto released = release(pressing.part);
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
    auto active = gesture.visit(Overloaded{
        [](Case& held) -> std::optional<Case> { return std::move(held); },
        [](auto&) -> std::optional<Case> { return std::nullopt; },
    });
    if (active) {
        gesture = std::monostate{};
    }
    return active;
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
                     const std::vector<rasm_rhino_part>& parts = list->rows->parts;
                     const rasm_rhino_part& row = parts[part];
                     const auto chosen = [&](std::uint32_t choice) { return scene::equal(list->values[row.input.component].current, parts[choice].input.choice); };
                     const auto leads = [&](std::uint32_t other) { return other < part || chosen(other); };
                     return owns(*list->rows, target, part) && row.input.kind != rasm_rhino_input_kind_passive && !magic_enum::enum_flags_test(row.flags, rasm_rhino_part_flags_disabled)
                            && (row.input.kind != rasm_rhino_input_kind_choose || chosen(part) || std::ranges::none_of(choices_of(*list, row.input.component), leads));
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
        const auto found = overlay.list_of(handle);
        if (found) {
            input::cancel(*found, std::move(held), now);
            scene::redraw(*found);
        }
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
    const auto eligible = list != nullptr && part.part < list->rows->parts.size() && list->rows->parts[part.part].step.count != 0U;
    return borrowed(eligible ? list.get() : nullptr)
        .transform([&](scene::List& shown) {
            const std::uint32_t component = shown.rows->parts[part.part].step.first;
            const auto& format = shown.rows->formats[shown.rows->components[component].format];
            const ON_wString text = initial ? ON_wString{*initial, 1} : scene::format(*shown.rows, format, shown.values[component].current, document);
            auto next = typed_entry_of(overlay, part, scene::viewless(shown, now).placements[part.part].origin, text);
            return require(adopt(overlay->binding, next), Refusal::declined)
                .transform([&] {
                    auto previous = std::exchange(overlay->typed, next);
                    std::ranges::for_each(borrowed(previous.get()), [](Typed_entry& held) { retire(held); });
                    Protected_region::end(std::move(previous));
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
    if (!vacate(overlay, now)) {
        revert(overlay, std::move(waiting), now);
        return;
    }
    overlay.gesture = std::move(waiting);
    overlay.canvas->RunCommand(mouse);
}

auto commit(Overlay& overlay, const CRhinoMouseEventArgs& mouse, rasm_rhino_handle list, std::optional<std::uint32_t> part, std::uint32_t component, double value, scene::Clock::time_point now)
    -> bool {
    const std::shared_ptr<scene::List> found = overlay.list_of(list);
    const CRhinoViewport* const viewport = mouse.Viewport();
    const CRhinoDoc* const document = mouse.Document();
    if (!found || viewport == nullptr || document == nullptr || !vacate(overlay, now)) {
        return false;
    }
    auto pressed = part ? input::press(found, *part, *viewport, input::pointer_of(mouse, mouse.MousePosition3d(), now), document->RuntimeSerialNumber())
                        : input::press(found, std::array{component}, document->RuntimeSerialNumber());
    return std::move(pressed)
        .transform([&](input::Hold held) {
            const bool moved = input::apply_move(*found, held, component, value, now).has_value();
            if (moved) {
                run(overlay, mouse, Waiting{.list = list, .action = Committing{.held = std::move(held)}}, now);
            } else {
                input::cancel(*found, std::move(held), now);
            }
            return moved;
        })
        .value_or(false);
}

auto raise(Overlay& overlay, const CRhinoMouseEventArgs& mouse, rasm_rhino_handle list, std::uint32_t edit, ON_wString text, scene::Clock::time_point now) -> void {
    run(overlay, mouse, Waiting{.list = list, .action = Raising{.text = std::move(text), .edit = edit}}, now);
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
    const bool moved = std::exchange(hovered, hit) != hit;
    std::ranges::for_each(borrowed(moved ? &self : nullptr), [&](CRhinoUserInterfaceObject& object) {
        const auto list = hit ? overlay.list_of(hit->list) : nullptr;
        const auto part = borrowed(list != nullptr && hit->part < list->rows->parts.size() ? &list->rows->parts[hit->part] : nullptr);
        object.SetCursor(part ? cursor_of(part->input.kind) : nil);
        object.SetTooltip(part && part->tooltip.count != 0U ? scene::text_of(*list->rows, part->tooltip).Array() : L"");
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
    std::ranges::for_each(borrowed(!self.HasKeyboardFocus() ? &focusable : nullptr), [&](Focusable& target) { target.take_keyboard_focus(document, reason); });
    const auto list = reason == CRhinoUserInterfaceObject::FocusReason::Pointer ? nullptr : overlay.list_of(part.list);
    std::ranges::for_each(borrowed(list != nullptr && part.part < list->rows->parts.size() ? list.get() : nullptr), [&](scene::List& shown) {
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
    if (!list || hit->part >= list->rows->parts.size()) {
        return;
    }
    const auto rows = list->rows;
    const rasm_rhino_part& part = rows->parts[hit->part];
    const Pointer_snapshot snapshot{.secondary = part.secondary, .step = part.step, .kind = part.input.kind};
    take_focus(overlay, self, focusable, document, *hit, CRhinoUserInterfaceObject::FocusReason::Pointer, now);
    const auto active = overlay.list_of(hit->list);
    const auto down = [&] {
        const bool secondary = mouse.MouseButton() == CRhinoMouseCallback::right_mouse_button;
        const bool command = !secondary && (input::modifiers() & NSEventModifierFlagCommand) != 0U;
        const bool in_get = !secondary && (!command || snapshot.step.count == 0U) && snapshot.kind == rasm_rhino_input_kind_hold && document.InGet() != nullptr;
        return decide_pointer(*hit, Pointer_down{.secondary = secondary, .command = command, .in_get = in_get}, snapshot);
    };
    (active == list && active->rows == rows ? down() : Down_transition{std::monostate{}})
        .visit(Overloaded{
            [](std::monostate) {},
            [&](Raise_edit edit) { raise(overlay, mouse, edit.target.list, edit.edit, {}, now); },
            [&](Reset_value reset) {
                const auto rest = input::rest_of(*list, reset.component);
                if (rest && !commit(overlay, mouse, hit->list, hit->part, reset.component, *rest, now)) {
                    scene::redraw(*list);
                }
            },
            [&](Pressing pressing) {
                overlay.gesture = pressing;
                update_interaction(*list, now, [&](scene::Interaction& next) { next.pressed = scene::Press{.part = pressing.part.part, .faulted = false}; });
                focusable.capture_mouse(document);
            },
            [&](Begin_solving begin) {
                const auto _ =
                    input::press(list, begin.target.part, viewport, input::pointer_of(mouse, mouse.MousePosition3d(), now), document.RuntimeSerialNumber()).transform([&](input::Hold solving) {
                        auto solver = std::make_unique<input::Resolver>(solving.drag->settings, document.RuntimeSerialNumber());
                        if (!solver->configured()) {
                            solver.reset();
                            input::cancel(*list, std::move(solving), now);
                            return;
                        }
                        overlay.gesture = Solving{.solver = std::move(solver), .held = std::move(solving), .list = begin.target.list};
                        self.SetCursor(NSCursor.closedHandCursor);
                        focusable.capture_mouse(document);
                    });
            },
            [&](Dragging dragging) { run(overlay, mouse, Waiting{.list = hit->list, .action = dragging}, now); },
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
    const auto release = [&](Part pressed) {
        const auto list = overlay.list_of(pressed.list);
        const auto rows = list == nullptr ? nullptr : list->rows;
        const bool same = rows && pressed.part < rows->parts.size() && locate_in(overlay, mouse, targets, port) == pressed && list->rows == rows;
        return same ? std::optional{rows->parts[pressed.part].input} : std::nullopt;
    };
    const auto clear = [&](Part target) {
        std::ranges::for_each(borrowed(stage_of(overlay.gesture) != Stage::commanded ? &overlay : nullptr), [&](Overlay& current) { revert(current, Pressing{.part = target}, now); });
    };
    decide_pointer(std::exchange(overlay.gesture, std::monostate{}), release)
        .visit(Overloaded{
            [&](Solving solving) {
                const std::shared_ptr<scene::List> solved = overlay.list_of(solving.list);
                std::ranges::for_each(borrowed(solved.get()), [&](scene::List& shown) {
                    const bool resolved = !solving.moved || solve(solving, shown, mouse, now).has_value();
                    solving.solver.reset();
                    if (!resolved) {
                        input::cancel(shown, std::move(solving.held), now);
                    } else if (!input::drop(shown, std::move(solving.held), now)) {
                        scene::redraw(shown);
                    }
                });
            },
            [&](Pressing released) { clear(released.part); },
            [&](Choose_value choice) {
                const bool moved = commit(overlay, mouse, choice.target.list, choice.target.part, choice.component, choice.value, now);
                if (!moved || stage_of(overlay.gesture) != Stage::commanded) {
                    revert(overlay, Pressing{.part = choice.target}, now);
                }
            },
            [&](Raise_edit edit) {
                clear(edit.target);
                raise(overlay, mouse, edit.target.list, edit.edit, {}, now);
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
            std::ranges::for_each(borrowed(whole != 0.0 ? list.get() : nullptr), [&](scene::List& shown) {
                input::move(shown, current.held, component, input::step_value(shown, component, shown.values[component].current, whole), now);
                scene::redraw(shown);
            });
            const bool stopped = ended || (phase == Scroll_phase::unphased && whole != 0.0);
            stopped ? finish(std::move(current)) : static_cast<void>(overlay.gesture = std::move(current));
        });
    };
    std::ranges::for_each(applies ? chosen : std::nullopt, advance);
    std::ranges::for_each(!applies && (cancelled || ended) ? extract<Stepping>(overlay.gesture) : std::nullopt, [&](Stepping& held) { finish(std::move(held)); });
}

auto handle_run_command(Overlay& overlay, scene::State& state, CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, scene::Clock::time_point now) -> std::optional<CRhinoCommand::result> {
    return extract<Waiting>(overlay.gesture).transform([&](Waiting waiting) {
        const auto list = overlay.list_of(waiting.list);
        if (!list) {
            return CRhinoCommand::nothing;
        }
        overlay.gesture = Running{.list = waiting.list};
        const auto finish = boost::scope::make_scope_exit([&] noexcept {
            const bool current = overlay.gesture.visit(Overloaded{
                [&](const Running& running) { return running.list == waiting.list; },
                [](const auto&) { return false; },
            });
            if (current) {
                overlay.gesture = std::monostate{};
            }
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
    const auto focus = overlay.focus;
    const auto list = focus ? overlay.list_of(focus->part.list) : nullptr;
    if (!list) {
        return false;
    }
    const auto key_matches = [character = binding_key(key), flags = binding_flags(held)](const rasm_rhino_key_edit& row) { return row.key == character && row.modifiers == flags; };
    const auto bound = std::ranges::find_if(list->rows->keys, key_matches);
    if (bound != list->rows->keys.end()) {
        raise(overlay, mouse, focus->part.list, bound->edit, {}, now);
        return true;
    }
    if (!keyed) {
        return false;
    }
    const Overloaded perform{
        [](std::monostate) { return true; },
        [&](const Key_commit& change) {
            const Part part{.list = focus->part.list, .part = change.part};
            if (change.focuses) {
                take_focus(overlay, self, focusable, document, part, CRhinoUserInterfaceObject::FocusReason::Navigation, now);
            }
            return commit(overlay, mouse, part.list, part.part, change.component, change.value, now);
        },
        [&](const Raising& raising) {
            raise(overlay, mouse, focus->part.list, raising.edit, raising.text, now);
            return true;
        },
    };
    const Key command = *keyed;
    switch (command) {
    case Key::cancel:
        if (stage_of(overlay.gesture) == Stage::held) {
            revert(overlay, std::exchange(overlay.gesture, std::monostate{}), now);
            return true;
        }
        if (dismiss(overlay, mouse, now)) {
            scene::redraw(*list);
            return true;
        }
        focusable.release_keyboard_focus(document);
        return false;
    case Key::forward:
    case Key::backward: {
        const bool forward = command == Key::forward;
        const auto next = next_of(stops_of(overlay, targets), focus->part, forward);
        if (next) {
            take_focus(overlay, self, focusable, document, *next, CRhinoUserInterfaceObject::FocusReason::Navigation, now);
        } else if (!self.MoveKeyboardFocusToSibling(forward, &document) && !enter_panels(overlay, document, forward, now)) {
            focusable.release_keyboard_focus(document);
        }
        return true;
    }
    case Key::press:
    case Key::increase:
    case Key::decrease: {
        const auto selected = key_action_of(*list, focus->part.part, command, held);
        return selected && (!vacate(overlay, now) || selected->visit(perform));
    }
    }
    unreachable_enumerator();
}

}
