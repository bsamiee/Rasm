#include "rhino/interactive/hosts/overlay/interactions.hpp"

#import <AppKit/NSCursor.h>
#import <AppKit/NSEvent.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum_switch.hpp>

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

// --- [OPERATIONS] ----------------------------------------------------------------------

auto cursor_of(rasm_rhino_input_kind kind) -> NSCursor* {
    return magic_enum::enum_switch<NSCursor*>(
        Overloaded{
            [](magic_enum::enum_constant<rasm_rhino_input_kind_passive>) -> NSCursor* { return nil; },
            [](One_of<magic_enum::enum_constant<rasm_rhino_input_kind_press>, magic_enum::enum_constant<rasm_rhino_input_kind_choose>> auto) { return NSCursor.pointingHandCursor; },
            [](magic_enum::enum_constant<rasm_rhino_input_kind_hold>) { return NSCursor.openHandCursor; },
            [](magic_enum::enum_constant<rasm_rhino_input_kind_enclose>) { return NSCursor.crosshairCursor; },
            [](magic_enum::enum_constant<rasm_rhino_input_kind_carry>) { return NSCursor.dragCopyCursor; },
        },
        kind,
        nil);
}

auto readout_of(const Overlay& overlay, Part part, const CRhinoDoc& document, scene::Clock::time_point now) -> std::optional<ON_wString> {
    return overlay.part_of(part).transform([&](const Held_row<rasm_rhino_part>& held) {
        const scene::Reader reader{*held.list, scene::viewless(*held.list, now), part.part};
        return readout_text_of(reader, held.row.get().readout, document);
    });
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

auto commit_steps(Overlay& overlay, Stepping stepping, scene::Clock::time_point now) -> void { run(overlay, stepping.mouse, Committing{.list = stepping.list, .held = std::move(stepping.held)}, now); }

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
        const auto found = overlay.list_of(handle);
        const auto _ = present(found.get(), Refusal::missing).transform([&](scene::List& shown) {
            input::cancel(shown, std::move(held), now);
            scene::redraw(shown);
        });
    };
    std::move(gesture).visit(Overloaded{
        [](One_of<std::monostate, Running> auto) {},
        [&](Solving holding) {
            holding.solver.reset();
            released(holding.list, std::move(holding.held));
        },
        [&](Stepping holding) { released(holding.list, std::move(holding.held)); },
        [&](Waiting waiting) {
            std::move(waiting).visit(Overloaded{
                [](const One_of<Dragging, Raising> auto&) {},
                [&](Committing committing) { released(committing.list, std::move(committing.held)); },
            });
        },
        [&](const Pressing& pressing) { overlay.with_list(pressing.part.list, [now](scene::List& shown) { update_interaction(shown, now, [](scene::Interaction& next) { next.pressed.reset(); }); }); },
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
    const auto open = [&](const Held_row<rasm_rhino_part>& held) {
        scene::List& shown = *held.list;
        const std::uint32_t component = held.row.get().step.first;
        const auto& format = held.rows->formats[held.rows->components[component].format];
        const ON_wString text = initial ? ON_wString{*initial, 1} : scene::format(*held.rows, format, shown.values[component].current, document);
        const auto entry = typed_entry_of(overlay, part, scene::viewless(shown, now).placements[part.part].origin, text);
        return require(adopt(overlay->binding, entry), Refusal::declined)
            .transform([&] {
                std::ranges::for_each(borrowed(overlay->typed.get()), [&](const Typed_entry& prior) { overlay->end_typed(prior); });
                overlay->typed = entry;
                entry->TakeKeyboardFocus(&document);
                std::ranges::for_each(initial, [&](wchar_t) { entry->SetSelection(text.Length(), 0); });
            })
            .has_value();
    };
    const auto held = overlay->part_of(part);
    return held && held->row.get().step.count != 0U && open(*held);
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
    -> std::expected<void, Refusal> {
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
                .transform([&] { run(overlay, mouse, Committing{.list = list, .held = std::move(held)}, now); })
                .transform_error([&](Refusal error) {
                    input::cancel(*found, std::move(held), now);
                    return error;
                });
        })
        .transform_error([&](Refusal error) {
            overlay.with_list(list, [](const scene::List& refused) { scene::redraw(refused); });
            return error;
        });
}

auto raise(Overlay& overlay, const CRhinoMouseEventArgs& mouse, rasm_rhino_handle list, std::uint32_t edit, ON_wString text, scene::Clock::time_point now) -> void {
    const auto source = overlay.list_of(list);
    const auto _ = require(source && !source->pending, Refusal::declined).transform([&] {
        run(overlay, mouse, Raising{.edits = {Raised{.defined = source->defined, .list = list, .edit = edit, .text = std::move(text)}}}, now);
    });
}

auto locate_in(const Overlay& overlay, const CRhinoMouseEventArgs& mouse, std::span<const Target> targets, std::optional<ON_4iRect> port) -> std::optional<Part> {
    struct Located : scene::Hit {
        rasm_rhino_handle list;
    };

    return borrowed(mouse.Viewport()).and_then([&](const CRhinoViewport& viewport) {
        const ON_2dPoint pixel{mouse.MousePositionDP()};
        return scene::nearest_of(targets, [&](const Target& target) {
            const std::shared_ptr<scene::List> list = overlay.list_of(target.list);
            const scene::Selection shown = selection_of(target, port);
            return borrowed(list.get())
                .and_then([&](scene::List& picked) { return scene::pick(picked, viewport, pixel, {.port = shown.port, .parts = shown.parts, .responsive = true}); })
                .transform([&target](const scene::Hit& hit) { return Located{hit, target.list}; });
        }).transform([](const Located& located) { return Part{.list = located.list, .part = located.part}; });
    });
}

auto hover_in(const Overlay& overlay, Focusable& self, std::optional<Part>& hovered, std::span<const Target> targets, std::optional<Part> hit, scene::Clock::time_point now) -> std::optional<Hover> {
    const std::uint32_t held = input::modifiers();
    std::ranges::for_each(targets, [&](const Target& target) {
        overlay.with_list(target.list, [&](scene::List& shown) {
            update_interaction(shown, now, [&](scene::Interaction& next) {
                next.hovered = hit && hit->list == target.list ? std::optional{hit->part} : next.hovered && owns(*shown.rows, target, *next.hovered) ? std::nullopt : next.hovered;
                next.modifiers = held;
            });
        });
    });
    const auto look = [&] {
        const auto found = hit.and_then([&overlay](Part part) { return overlay.part_of(part); });
        const rasm_rhino_part part = found ? found->row.get() : rasm_rhino_part{};
        return Hover{.cursor = cursor_of(part.input.kind), .tooltip = part.tooltip.count != 0U ? scene::text_of(*found->rows, part.tooltip) : ON_wString::EmptyString};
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
    std::ranges::for_each(overlay.lists, [&](rasm_rhino_handle handle) {
        overlay.with_list(handle,
            [&](scene::List& shown) { update_interaction(shown, now, [&](scene::Interaction& next) { next.focused = navigated && handle == part.list ? std::optional{part.part} : std::nullopt; }); });
    });
    overlay.focus = Focus{.part = part, .reason = reason};
    std::ranges::for_each(
        borrowed(&self) | std::views::filter([](Focusable& held) { return !held.object().HasKeyboardFocus(); }), [&](Focusable& unfocused) { unfocused.take_keyboard_focus(document, reason); });
    std::ranges::for_each(navigated ? readout_of(overlay, part, document, now) : std::nullopt, announce);
}

auto handle_mouse_down(Overlay& overlay, Focusable& self, CRhinoDoc& document, const CRhinoViewport& viewport, const CRhinoMouseEventArgs& mouse, std::optional<Part> hit, scene::Clock::time_point now)
    -> void {
    const auto act = [&](Part target, const Held_row<rasm_rhino_part>& held) {
        scene::List& list = *held.list;
        const rasm_rhino_part& part = held.row;
        const bool secondary = mouse.MouseButton() == CRhinoMouseCallback::right_mouse_button;
        const bool resets = !secondary && part.step.count != 0U && (input::modifiers() & NSEventModifierFlagCommand) != 0U;
        const auto reset = [&] {
            std::ranges::for_each(input::rest_of(list, part.step.first), [&](double rest) { const auto _ = commit(overlay, mouse, target.list, target.part, part.step.first, rest, now); });
        };
        const auto press = [&] {
            overlay.gesture = Pressing{.part = target, .defined = list.defined};
            update_interaction(list, now, [&](scene::Interaction& next) { next.pressed = scene::Press{.part = target.part, .faulted = false}; });
            self.capture_mouse(document);
        };
        const auto solve = [&] {
            const auto _ = input::press(held.list, target.part, viewport, input::pointer_of(mouse, mouse.MousePosition3d(), now), document.RuntimeSerialNumber()).and_then([&](input::Hold solving) {
                auto solver = std::make_unique<input::Resolver>(solving.drag->settings, document.RuntimeSerialNumber());
                return solver->configured()
                    .transform([&] {
                        overlay.gesture = Solving{.solver = std::move(solver), .held = std::move(solving), .list = target.list};
                        self.object().SetCursor(NSCursor.closedHandCursor);
                        self.capture_mouse(document);
                    })
                    .transform_error([&](Refusal error) {
                        solver.reset();
                        input::cancel(list, std::move(solving), now);
                        return error;
                    });
            });
        };
        const auto drag = [&] { run(overlay, mouse, Dragging{.defined = list.defined, .list = target.list, .part = target.part}, now); };
        const auto begin = [&] {
            magic_enum::enum_switch(Overloaded{
                                        [](magic_enum::enum_constant<rasm_rhino_input_kind_passive>) {},
                                        [&](One_of<magic_enum::enum_constant<rasm_rhino_input_kind_press>, magic_enum::enum_constant<rasm_rhino_input_kind_choose>> auto) { press(); },
                                        [&](magic_enum::enum_constant<rasm_rhino_input_kind_hold>) { document.InGet() != nullptr ? solve() : drag(); },
                                        [&](One_of<magic_enum::enum_constant<rasm_rhino_input_kind_enclose>, magic_enum::enum_constant<rasm_rhino_input_kind_carry>> auto) { drag(); },
                                    },
                part.input.kind);
        };
        const auto raise_secondary = [&] {
            std::ranges::for_each(scene::indices_of(part.secondary) | std::views::take(1), [&](std::uint32_t edit) { raise(overlay, mouse, target.list, edit, {}, now); });
        };
        secondary ? raise_secondary() : resets ? reset() : begin();
    };
    std::ranges::for_each(vacate(overlay, now) ? hit : std::nullopt, [&](Part target) {
        std::ranges::for_each(overlay.part_of(target), [&](const Held_row<rasm_rhino_part>& held) {
            take_focus(overlay, self, document, target, CRhinoUserInterfaceObject::FocusReason::Pointer, now);
            const auto unchanged = [&held](const Held_row<rasm_rhino_part>& found) { return found.list == held.list && found.rows == held.rows && !found.list->pending; };
            std::ranges::for_each(overlay.part_of(target) | std::views::filter(unchanged), [&](const Held_row<rasm_rhino_part>& settled) { act(target, settled); });
        });
    });
}

namespace {

auto solve(Solving& solving, scene::List& list, const CRhinoMouseEventArgs& mouse, scene::Clock::time_point now) -> std::expected<ON_Xform, Refusal> {
    return solving.solver->at(mouse, now).and_then([&](const input::Pointer& pointer) {
        return present(mouse.Viewport(), Refusal::missing).and_then([&](const CRhinoViewport& viewport) { return input::apply_move(list, solving.held, viewport, pointer); });
    });
}

}

auto handle_mouse_move(
    Overlay& overlay, Focusable& self, std::optional<Part>& hovered, std::span<const Target> targets, const CRhinoMouseEventArgs& mouse, std::optional<Part> hit, scene::Clock::time_point now)
    -> std::optional<Hover> {
    return overlay.gesture.visit<std::optional<Hover>>(Overloaded{
        [&](Solving& solving) {
            overlay.with_list(solving.list, [&](scene::List& shown) {
                const auto _ = solve(solving, shown, mouse, now).transform([&](const ON_Xform& xform) {
                    solving.moved = true;
                    solving.solver->preview(xform);
                    scene::redraw(shown);
                });
            });
            return std::nullopt;
        },
        [&](const One_of<std::monostate, Waiting, Running, Pressing, Stepping> auto&) { return hover_in(overlay, self, hovered, targets, hit, now); },
    });
}

auto handle_mouse_up(Overlay& overlay, const CRhinoMouseEventArgs& mouse, std::span<const Target> targets, std::optional<ON_4iRect> port, scene::Clock::time_point now) -> void {
    std::exchange(overlay.gesture, std::monostate{})
        .visit(Overloaded{
            [&](Solving solving) {
                overlay.with_list(solving.list, [&](scene::List& shown) {
                    const bool resolved = !solving.moved || solve(solving, shown, mouse, now).has_value();
                    solving.solver.reset();
                    const auto place = [&] {
                        const auto _ = input::drop(shown, std::move(solving.held), now).transform_error([&shown](Refusal error) {
                            scene::redraw(shown);
                            return error;
                        });
                    };
                    resolved ? place() : input::cancel(shown, std::move(solving.held), now);
                });
            },
            [&](const Pressing& pressed) {
                const auto list = overlay.list_of(pressed.part.list);
                const bool released = list && list->current(pressed.defined) && locate_in(overlay, mouse, targets, port) == pressed.part && list->current(pressed.defined);
                const rasm_rhino_input input = released ? list->rows->parts[pressed.part.part].input : rasm_rhino_input{};
                const bool committed = input.kind == rasm_rhino_input_kind_choose && commit(overlay, mouse, pressed.part.list, pressed.part.part, input.component, input.choice, now).has_value();
                std::ranges::for_each(committed && stage_of(overlay.gesture) == Stage::commanded ? std::nullopt : std::optional{pressed}, [&](Pressing ended) { revert(overlay, ended, now); });
                std::ranges::for_each(input.kind == rasm_rhino_input_kind_press ? std::optional{Raised{.defined = pressed.defined, .list = pressed.part.list, .edit = input.edit}} : std::nullopt,
                    [&](const Raised& raised) { run(overlay, mouse, Raising{.edits = {raised}}, now); });
            },
            [&](One_of<std::monostate, Waiting, Running, Stepping> auto held) { overlay.gesture = std::move(held); },
        });
}

auto handle_double_click(const std::shared_ptr<Overlay>& overlay, CRhinoDoc& document, Part hit, scene::Clock::time_point now) -> bool {
    const auto held = overlay->part_of(hit);
    return held && held->row.get().input.kind == rasm_rhino_input_kind_hold && enter_value(overlay, document, hit, now);
}

auto step_scroll(Overlay& overlay, const CRhinoMouseEventArgs& mouse, std::optional<Part> pointed, std::optional<ON_4iRect> port, const Scroll& scroll, scene::Clock::time_point now) -> void {
    const CRhinoDoc* const document = mouse.Document();
    const CRhinoViewport* const viewport = mouse.Viewport();
    const bool cancelled = scroll.phase == Scroll_phase::cancelled;
    const bool ended = scroll.phase == Scroll_phase::ended;
    const auto chosen = pointed.or_else([&] { return overlay.focus.transform([](const Focus& focus) { return focus.part; }); });
    const auto shown = document != nullptr && viewport != nullptr && !cancelled ? chosen.and_then([&](Part part) { return overlay.part_of(part); }) : std::nullopt;
    const auto finish = [&](Stepping held) { cancelled ? revert(overlay, std::move(held), now) : commit_steps(overlay, std::move(held), now); };
    const auto advance = [&](const std::shared_ptr<scene::List>& list, Part target, std::uint32_t component) {
        const auto resume = [&](Stepping held) -> std::optional<Stepping> {
            const bool continues = scroll.phase != Scroll_phase::began && held.list == target.list && held.held.part() == target.part && held.mouse.Viewport() == viewport;
            const auto replace = [&] -> std::optional<Stepping> {
                finish(std::move(held));
                return std::nullopt;
            };
            return continues ? std::optional{std::move(held)} : replace();
        };
        const auto begin = [&] -> std::optional<Stepping> {
            auto pressed = require(!ended && vacate(overlay, now), Refusal::declined).and_then([&] {
                return input::press(list, target.part, *viewport, input::pointer_of(mouse, mouse.MousePosition3d(), now), document->RuntimeSerialNumber());
            });
            return pressed ? std::optional{Stepping{.list = target.list, .held = *std::move(pressed), .mouse = mouse}} : std::nullopt;
        };
        std::ranges::for_each(extract<Stepping>(overlay.gesture).and_then(resume).or_else(begin), [&](Stepping& current) {
            const auto increments = [&](double span) { return scroll.distance / span * input::increments_across(*list, component); };
            const double travelled = current.steps + (scroll.precise ? scene::span_of(*list, *viewport, port, target.part).transform(increments).value_or(0.0) : scroll.distance);
            const double whole = std::trunc(travelled);
            current.steps = travelled - whole;
            const auto step = [&] {
                const double value = input::step_value(*list, component, list->values[component].current, whole);
                return input::apply_move(*list, current.held, component, value, now).transform([&] { scene::redraw(*list); }).has_value();
            };
            const bool stepped = std::fabs(whole) > 0.0;
            const auto keep = [&] { overlay.gesture = std::move(current); };
            stepped && !step() ? revert(overlay, std::move(current), now) : ended || (stepped && scroll.phase == Scroll_phase::unphased) ? finish(std::move(current)) : keep();
        });
    };
    const auto stop = [&] { std::ranges::for_each(cancelled || ended ? extract<Stepping>(overlay.gesture) : std::nullopt, [&](Stepping& held) { finish(std::move(held)); }); };
    shown && shown->row.get().step.count != 0U ? advance(shown->list, *chosen, shown->row.get().step.first) : stop();
}

auto handle_run_command(Overlay& overlay, scene::State& state, CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, scene::Clock::time_point now) -> std::optional<CRhinoCommand::result> {
    return extract<Waiting>(overlay.gesture).transform([&](Waiting waiting) {
        overlay.gesture = Running{};
        const auto finish = boost::scope::make_scope_exit([&overlay] noexcept { overlay.gesture = std::monostate{}; });
        const auto sounded = [&](CRhinoCommand::result held, const Raised& raised) {
            const auto list = overlay.list_of(raised.list);
            const auto sound = [&] {
                const auto text = utf16_of(raised.text);
                return input::result_of(input::raise(*list, {.text = text, .edit = raised.edit, .kind = rasm_rhino_display_event_kind_ran}));
            };
            const CRhinoCommand::result made = list && list->current(raised.defined) ? sound() : CRhinoCommand::nothing;
            return made == CRhinoCommand::nothing || held == CRhinoCommand::failure ? held : made;
        };
        return std::move(waiting).visit<CRhinoCommand::result>(Overloaded{
            [&](const Dragging& dragging) {
                const auto list = overlay.list_of(dragging.list);
                return list && list->current(dragging.defined) ? input::drag(state, list, dragging.part, document, mouse, now) : CRhinoCommand::nothing;
            },
            [&](Committing committing) {
                const auto list = overlay.list_of(committing.list);
                return borrowed(list.get())
                    .transform([&](scene::List& shown) {
                        const auto readout = committing.held.part().and_then([&](std::uint32_t part) { return readout_of(overlay, Part{.list = committing.list, .part = part}, document, now); });
                        const auto dropped = input::drop(shown, std::move(committing.held), now);
                        std::ranges::for_each(dropped ? readout : std::nullopt, announce);
                        return input::result_of(dropped);
                    })
                    .value_or(CRhinoCommand::nothing);
            },
            [&](const Raising& raising) { return std::ranges::fold_left(raising.edits, CRhinoCommand::nothing, sounded); },
        });
    });
}

auto handle_key(Overlay& overlay, Focusable& self, CRhinoDoc& document, std::span<const Target> targets, const CRhinoMouseEventArgs& mouse, const Key_stroke& stroke, scene::Clock::time_point now)
    -> bool {
    const auto focus = overlay.focus;
    const auto list = focus ? overlay.list_of(focus->part.list) : nullptr;
    const auto edit = list ? stroke.edit_in(*list->rows) : std::nullopt;
    const auto navigate = [&](Part part) { take_focus(overlay, self, document, part, CRhinoUserInterfaceObject::FocusReason::Navigation, now); };
    const auto released = [&] {
        self.release_keyboard_focus(document);
        return false;
    };
    const Overloaded perform{
        [](std::monostate) { return true; },
        [&](const Key_commit& change) {
            const Part part{.list = focus->part.list, .part = change.part};
            std::ranges::for_each(part == focus->part ? std::nullopt : std::optional{part}, navigate);
            return commit(overlay, mouse, part.list, part.part, change.component, change.value, now).has_value();
        },
        [&](Key_raise raised) {
            raise(overlay, mouse, focus->part.list, raised.edit, {}, now);
            return true;
        },
    };
    const Overloaded keyed{
        [&](Cancel) {
            const auto reverted = [&] {
                revert(overlay, std::exchange(overlay.gesture, std::monostate{}), now);
                return true;
            };
            return stage_of(overlay.gesture) == Stage::held ? reverted() : dismiss(overlay, mouse, now) || released();
        },
        [&](Traverse traverse) {
            const auto next = next_of(stops_of(overlay, targets), focus->part, traverse.direction);
            std::ranges::for_each(next, navigate);
            return next || self.object().MoveKeyboardFocusToSibling(traverse.direction == Direction::forward, &document) || enter_panels(overlay, document, traverse.direction, now) || !released();
        },
        [&](One_of<Activate, Adjust> auto change) {
            const std::uint32_t part = focus->part.part;
            const auto owner = std::ranges::find_if(targets, [&](const Target& target) { return target.list == focus->part.list && eligible(*list, target, part); });
            const auto action = owner == targets.end() || list->pending ? std::nullopt : key_action_of(*list, *owner, part, change);
            const auto defined = list->defined;
            return action && (!vacate(overlay, now) || !list->current(defined) || action->visit(perform));
        },
    };
    std::ranges::for_each(edit, [&](std::uint32_t bound) { raise(overlay, mouse, focus->part.list, bound, {}, now); });
    return edit || (list && stroke.navigation && stroke.navigation->visit(keyed));
}

}
