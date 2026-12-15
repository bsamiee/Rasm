#include "rhino/interactive/hosts/overlay/interactions.hpp"

#import <AppKit/NSCursor.h>
#import <AppKit/NSEvent.h>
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

struct Cursor {
    rasm_rhino_input_kind kind;
    NSCursor* (*shape)();
};

constexpr std::array cursors{Cursor{.kind = rasm_rhino_input_kind_passive, .shape = [] -> NSCursor* { return nil; }},
    Cursor{.kind = rasm_rhino_input_kind_press, .shape = [] { return NSCursor.pointingHandCursor; }},
    Cursor{.kind = rasm_rhino_input_kind_choose, .shape = [] { return NSCursor.pointingHandCursor; }},
    Cursor{.kind = rasm_rhino_input_kind_hold, .shape = [] { return NSCursor.openHandCursor; }},
    Cursor{.kind = rasm_rhino_input_kind_enclose, .shape = [] { return NSCursor.crosshairCursor; }},
    Cursor{.kind = rasm_rhino_input_kind_carry, .shape = [] { return NSCursor.dragCopyCursor; }}};

static_assert(scene::indexed(cursors, &Cursor::kind));

auto readout_of(const std::shared_ptr<scene::List>& list, std::uint32_t part, const CRhinoDoc& document, scene::Clock::time_point now) -> std::optional<ON_wString> {
    return row_of(list, &scene::Rows::parts, part).transform([&](const Held_row<rasm_rhino_part>& held) {
        const scene::Reader reader{*held.list, scene::viewless(*held.list, now), part};
        return readout_text_of(reader, held.row.get().readout, document);
    });
}

// --- [GESTURES]

template <typename Case>
auto held_as(Gesture& gesture [[clang::lifetimebound]]) -> std::optional<Case&> {
    return gesture.visit<std::optional<Case&>>(Overloaded{[](Case& held) { return std::optional<Case&>{held}; }, [](auto&) { return std::nullopt; }});
}

template <typename Case>
auto extract(Gesture& gesture, Gesture next = {}) -> std::optional<Case> {
    return held_as<Case>(gesture).transform([&](Case& held) {
        const boost::scope::scope_exit replaced{[&] noexcept { gesture = std::move(next); }};
        return std::move(held);
    });
}

auto release(const Overlay& overlay, const Pressing& pressing, scene::Clock::time_point now) -> void {
    overlay.with_list(pressing.part.list, [now](scene::List& shown) { input::interact(shown, now, [](scene::Interaction& next) { next.pressed.reset(); }); });
}

auto commit_steps(Overlay& overlay, Stepping stepping, scene::Clock::time_point now) -> std::expected<void, Refusal> {
    return run(overlay, stepping.mouse, Committing{.held = std::move(stepping.held)}, now);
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

auto stage_of(const Gesture& gesture) -> Stage {
    return gesture.visit(Overloaded{[](std::monostate) { return Stage::idle; },
        [](const One_of<Waiting, Running> auto&) { return Stage::commanded; },
        [](const One_of<Pressing, Solving, Stepping> auto&) { return Stage::held; }});
}

auto abandon(const Overlay& overlay, Gesture& gesture, scene::Clock::time_point now) -> void {
    std::exchange(gesture, Gesture{})
        .visit(Overloaded{[&](const Pressing& pressing) { release(overlay, pressing, now); }, [](const One_of<std::monostate, Waiting, Running, Solving, Stepping> auto&) {}});
}

auto vacate(Overlay& overlay, scene::Clock::time_point now) -> std::expected<void, Refusal> {
    return (stage_of(overlay.gesture) == Stage::commanded ? Gesture{} : std::exchange(overlay.gesture, Gesture{}))
        .visit<std::expected<void, Refusal>>(Overloaded{[&](Stepping stepping) { return commit_steps(overlay, std::move(stepping), now); },
            [&](const Pressing& pressing) {
                release(overlay, pressing, now);
                return std::expected<void, Refusal>{};
            },
            [](const One_of<std::monostate, Waiting, Running, Solving> auto&) { return std::expected<void, Refusal>{}; }})
        .and_then([&overlay] { return require(stage_of(overlay.gesture) != Stage::commanded, Refusal::declined); });
}

auto enter_value(const std::shared_ptr<Overlay>& overlay, CRhinoDoc& document, Part part, scene::Clock::time_point now, std::optional<wchar_t> initial) -> bool {
    const auto open = [&](const Held_row<rasm_rhino_part>& held) {
        scene::List& shown = *held.list;
        const std::uint32_t component = held.row.get().step.first;
        const auto& format = held.rows->formats[held.rows->components[component].format];
        const ON_wString text = initial ? ON_wString{*initial, 1} : scene::format(*held.rows, format, shown.values[component].current, document);
        const auto entry = typed_entry_of(overlay, part, scene::viewless(shown, now).placements[part.part].frame.origin, text);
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

auto viewport_for(const Overlay& overlay, unsigned int document) -> std::optional<CRhinoViewport&> {
    const auto shown = [&](CRhinoViewport& viewport) { return borrowed((document == 0U || viewport.DocumentRuntimeSerialNumber() == document) && overlay.shows(viewport) ? &viewport : nullptr); };
    return overlay.pointer.and_then([](const Pointer_position& last) { return borrowed(CRhinoViewport::FromRuntimeSerialNumber(last.viewport)); }).and_then(shown).or_else([&] {
        return borrowed(CRhinoDoc::FromRuntimeSerialNumber(document == 0U ? overlay.binding.document : document))
            .and_then([](const CRhinoDoc& doc) { return borrowed(doc.ActiveView()); })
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

auto run(Overlay& overlay, const CRhinoMouseEventArgs& mouse, Waiting waiting, scene::Clock::time_point now) -> std::expected<void, Refusal> {
    return vacate(overlay, now).transform([&] {
        overlay.gesture = std::move(waiting);
        overlay.canvas->RunCommand(mouse);
    });
}

auto commit(Overlay& overlay, const CRhinoMouseEventArgs& mouse, rasm_rhino_handle list, std::optional<std::uint32_t> part, std::uint32_t component, double value, scene::Clock::time_point now)
    -> std::expected<void, Refusal> {
    const std::shared_ptr<scene::List> found = overlay.list_of(list);
    const CRhinoViewport* const viewport = mouse.Viewport();
    const CRhinoDoc* const document = mouse.Document();
    const auto defined = found ? found->defined : 0U;
    return require(found && viewport != nullptr && document != nullptr, Refusal::declined)
        .and_then([&] { return vacate(overlay, now); })
        .and_then([&] { return require(found->current(defined), Refusal::declined); })
        .and_then([&] {
            return part ? input::press(found, *part, *viewport, input::pointer_of(mouse, mouse.MousePosition3d(), now), document->RuntimeSerialNumber())
                        : input::press(found, std::array{component}, document->RuntimeSerialNumber());
        })
        .and_then([&](input::Hold held) { return input::apply_move(*held, component, value, now).and_then([&] { return run(overlay, mouse, Committing{.held = std::move(held)}, now); }); })
        .or_else([&](Refusal refusal) -> std::expected<void, Refusal> {
            std::ranges::for_each(borrowed<const scene::List>(found.get()), [](const scene::List& refused) { scene::redraw(refused); });
            return std::unexpected{refusal};
        });
}

auto raise(Overlay& overlay, const CRhinoMouseEventArgs& mouse, rasm_rhino_handle list, std::uint32_t edit, ON_wString text, scene::Clock::time_point now) -> std::expected<void, Refusal> {
    const auto source = overlay.list_of(list);
    return require(source && !source->pending, Refusal::declined).and_then([&] {
        return run(overlay, mouse, Raising{.edits = {Raised{.defined = source->defined, .list = list, .edit = edit, .text = std::move(text)}}}, now);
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
            input::interact(shown, now, [&](scene::Interaction& next) {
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
        input::interact(*shown, now, [&](scene::Interaction& next) { next.focused = navigated && shown->handle == part.list ? std::optional{part.part} : std::nullopt; });
    });
    auto shortcuts = std::exchange(overlay.focus, std::nullopt).transform([](Focus prior) { return std::move(prior.shortcuts); });
    overlay.focus = Focus{.part = part, .shortcuts = shortcuts ? *std::move(shortcuts) : shortcuts_of(overlay.weak_from_this())};
    const auto unfocused = [&self] { return borrowed(self.object().HasKeyboardFocus() ? nullptr : &self); };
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
        const bool resets = !secondary && part.step.count != 0U && (input::modifiers() & NSEventModifierFlagCommand) != 0U;
        const auto reset = [&] {
            return input::rest_of(list, part.step.first)
                .transform([&](double rest) { return commit(overlay, mouse, target.list, target.part, part.step.first, rest, now); })
                .value_or(std::expected<void, Refusal>{});
        };
        const auto press = [&] -> std::expected<void, Refusal> {
            overlay.gesture = Pressing{.part = target, .defined = list.defined};
            input::interact(list, now, [&](scene::Interaction& next) { next.pressed = scene::Press{.part = target.part, .faulted = false}; });
            self.capture_mouse(document);
            return {};
        };
        const auto solve = [&] {
            return input::press(held.list, target.part, viewport, input::pointer_of(mouse, mouse.MousePosition3d(), now), document.RuntimeSerialNumber()).and_then([&](input::Hold solving) {
                auto solver = std::make_unique<input::Resolver>(solving->drag->settings, document.RuntimeSerialNumber());
                return solver->configured().transform([&] {
                    overlay.gesture = Solving{.held = std::move(solving), .solver = std::move(solver)};
                    self.object().SetCursor(NSCursor.closedHandCursor);
                    self.capture_mouse(document);
                });
            });
        };
        const auto drag = [&] { return run(overlay, mouse, Dragging{.defined = list.defined, .list = target.list, .part = target.part}, now); };
        const auto begin = [&] {
            return visit_enumerator(part.input.kind,
                Overloaded{[](magic_enum::enum_constant<rasm_rhino_input_kind_passive>) { return std::expected<void, Refusal>{}; },
                    [&](One_of<magic_enum::enum_constant<rasm_rhino_input_kind_press>, magic_enum::enum_constant<rasm_rhino_input_kind_choose>> auto) { return press(); },
                    [&](magic_enum::enum_constant<rasm_rhino_input_kind_hold>) { return document.InGet() != nullptr ? solve() : drag(); },
                    [&](One_of<magic_enum::enum_constant<rasm_rhino_input_kind_enclose>, magic_enum::enum_constant<rasm_rhino_input_kind_carry>> auto) { return drag(); }});
        };
        const auto raise_secondary = [&] { return part.secondary.count == 0U ? std::expected<void, Refusal>{} : raise(overlay, mouse, target.list, part.secondary.first, {}, now); };
        return secondary ? raise_secondary() : resets ? reset() : begin();
    };
    const auto target = [&] { return vacate(overlay, now).transform([&hit] { return hit; }).value_or(std::nullopt); };
    std::ranges::for_each(target(), [&](Part part) {
        std::ranges::for_each(overlay.part_of(part), [&](const Held_row<rasm_rhino_part>& held) {
            take_focus(overlay, self, document, part, CRhinoUserInterfaceObject::FocusReason::Pointer, now);
            const bool unchanged = overlay.list_of(part.list) == held.list && held.list->rows == held.rows && !held.list->pending;
            return require(unchanged, Refusal::declined).and_then([&] { return act(part, held); });
        });
    });
}

namespace {

auto solve(Solving& solving, const CRhinoMouseEventArgs& mouse, scene::Clock::time_point now) -> std::expected<ON_Xform, Refusal> {
    return solving.solver->at(mouse, now).and_then([&](const input::Pointer& pointer) {
        return present(mouse.Viewport(), Refusal::missing).and_then([&](const CRhinoViewport& viewport) { return input::apply_move(*solving.held, viewport, pointer); });
    });
}

}

auto handle_mouse_move(
    Overlay& overlay, Focusable& self, std::optional<Part>& hovered, std::span<const Target> targets, const CRhinoMouseEventArgs& mouse, std::optional<Part> hit, scene::Clock::time_point now)
    -> std::optional<Hover> {
    return overlay.gesture.visit<std::optional<Hover>>(Overloaded{[&](Solving& solving) {
                                                                      return solve(solving, mouse, now)
                                                                          .transform([&](const ON_Xform& xform) {
                                                                              solving.moved = true;
                                                                              solving.solver->preview(xform);
                                                                              scene::redraw(*solving.held->list);
                                                                              return std::optional<Hover>{};
                                                                          })
                                                                          .value_or(std::nullopt);
                                                                  },
        [&](const One_of<std::monostate, Waiting, Running, Pressing, Stepping> auto&) { return hover_in(overlay, self, hovered, targets, hit, now); }});
}

auto handle_mouse_up(Overlay& overlay, const CRhinoMouseEventArgs& mouse, std::span<const Target> targets, std::optional<ON_4iRect> port, scene::Clock::time_point now) -> void {
    auto solved = extract<Solving>(overlay.gesture);
    const auto pressed = extract<Pressing>(overlay.gesture);
    std::ranges::for_each(solved, [&](Solving& solving) {
        const auto settled = solving.moved ? solve(solving, mouse, now).transform([](const ON_Xform&) {}) : std::expected<void, Refusal>{};
        return settled.and_then([&] {
            solving.solver.reset();
            return input::drop(std::move(solving.held), now);
        });
    });
    std::ranges::for_each(pressed, [&](const Pressing& held) {
        release(overlay, held, now);
        const auto list = overlay.list_of(held.part.list);
        const bool released = list && list->current(held.defined) && locate_in(overlay, mouse, targets, port) == held.part && list->current(held.defined);
        const rasm_rhino_input input = released ? list->rows->parts[held.part.part].input : rasm_rhino_input{};
        return visit_enumerator(input.kind,
            Overloaded{[&](magic_enum::enum_constant<rasm_rhino_input_kind_press>) {
                           return run(overlay, mouse, Raising{.edits = {Raised{.defined = held.defined, .list = held.part.list, .edit = input.edit}}}, now);
                       },
                [&](magic_enum::enum_constant<rasm_rhino_input_kind_choose>) { return commit(overlay, mouse, held.part.list, held.part.part, input.component, input.choice, now); },
                [](One_of<magic_enum::enum_constant<rasm_rhino_input_kind_passive>,
                    magic_enum::enum_constant<rasm_rhino_input_kind_hold>,
                    magic_enum::enum_constant<rasm_rhino_input_kind_enclose>,
                    magic_enum::enum_constant<rasm_rhino_input_kind_carry>> auto) { return std::expected<void, Refusal>{}; }});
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
    const auto finish = [&](Stepping& held) { return commit_steps(overlay, std::move(held), now); };
    const auto stepping = [&overlay] { return held_as<Stepping>(overlay.gesture); };
    const auto advance = [&](const std::shared_ptr<scene::List>& list, Part target, std::uint32_t component) {
        const auto resume = [&](Stepping& current) {
            const bool continues = scroll.phase != Scroll_phase::began && current.held->list == list && current.held->part() == target.part && current.mouse.Viewport() == viewport;
            return borrowed(continues ? &current : nullptr);
        };
        const auto begin = [&] {
            std::ranges::for_each(extract<Stepping>(overlay.gesture), finish);
            const bool begun = require(!ended, Refusal::declined)
                                   .and_then([&] { return vacate(overlay, now); })
                                   .and_then([&] { return input::press(list, target.part, *viewport, input::pointer_of(mouse, mouse.MousePosition3d(), now), document->RuntimeSerialNumber()); })
                                   .transform([&](input::Hold pressed) { overlay.gesture = Stepping{.held = std::move(pressed), .mouse = mouse}; })
                                   .has_value();
            return begun ? stepping() : std::nullopt;
        };
        std::ranges::for_each(stepping().and_then(resume).or_else(begin), [&](Stepping& current) {
            const auto increments = [&](double span) { return scroll.distance / span * input::increments_across(*list, component); };
            const double travelled = current.steps + (scroll.precise ? scene::span_of(*list, *viewport, port, target.part).transform(increments).value_or(0.0) : scroll.distance);
            const double whole = std::trunc(travelled);
            const bool stepped = std::fabs(whole) > 0.0;
            current.steps = travelled - whole;
            const auto moved = stepped ? input::apply_move(*current.held, component, input::step_value(*list, component, list->values[component].current, whole), now) : std::expected<void, Refusal>{};
            auto over = !moved || ended || (stepped && scroll.phase == Scroll_phase::unphased) ? extract<Stepping>(overlay.gesture) : std::nullopt;
            return moved.transform([&] {
                scene::redraw(*list);
                std::ranges::for_each(over, finish);
            });
        });
    };
    const auto stop = [&] {
        const auto over = [&] { return cancelled || ended ? extract<Stepping>(overlay.gesture) : std::nullopt; };
        std::ranges::for_each(over(), [&](Stepping& held) { return ended ? finish(held) : std::expected<void, Refusal>{}; });
    };
    shown && shown->row.get().step.count != 0U ? advance(shown->list, *chosen, shown->row.get().step.first) : stop();
}

auto handle_run_command(Overlay& overlay, scene::State& state, CRhinoDoc& document, const CRhinoMouseEventArgs& mouse, scene::Clock::time_point now) -> std::optional<CRhinoCommand::result> {
    return extract<Waiting>(overlay.gesture, Running{}).transform([&](Waiting waiting) {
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
        return std::move(waiting).visit<CRhinoCommand::result>(Overloaded{[&](const Dragging& dragging) {
                                                                              const auto list = overlay.list_of(dragging.list);
                                                                              return list && list->current(dragging.defined) ? input::drag(state, list, dragging.part, document, mouse, now)
                                                                                                                             : CRhinoCommand::nothing;
                                                                          },
            [&](Committing committing) {
                const auto readout = committing.held->part().and_then([&](std::uint32_t part) { return readout_of(committing.held->list, part, document, now); });
                return input::result_of(input::drop(std::move(committing.held), now).transform([&readout] { std::ranges::for_each(readout, announce); }));
            },
            [&](const Raising& raising) { return std::ranges::fold_left(raising.edits, CRhinoCommand::nothing, sounded); }});
    });
}

auto handle_key(Overlay& overlay, Focusable& self, CRhinoDoc& document, std::span<const Target> targets, const CRhinoMouseEventArgs& mouse, const Key_stroke& stroke, scene::Clock::time_point now)
    -> bool {
    const auto focus = overlay.focus.transform([](const Focus& held) { return held.part; });
    const auto list = focus ? overlay.list_of(focus->list) : nullptr;
    const auto edit = list ? stroke.edit_in(*list->rows) : std::nullopt;
    const auto navigate = [&](Part part) { take_focus(overlay, self, document, part, CRhinoUserInterfaceObject::FocusReason::Navigation, now); };
    const auto released = [&] {
        self.release_keyboard_focus(document);
        return false;
    };
    const Overloaded perform{[](std::monostate) { return true; },
        [&](const Key_commit& change) {
            const Part part{.list = focus->list, .part = change.part};
            const auto elsewhere = [&] { return part == *focus ? std::nullopt : std::optional{part}; };
            std::ranges::for_each(elsewhere(), navigate);
            return commit(overlay, mouse, part.list, part.part, change.component, change.value, now).has_value();
        },
        [&](Key_raise raised) { return raise(overlay, mouse, focus->list, raised.edit, {}, now).has_value(); }};
    const Overloaded keyed{[&](Cancel) {
                               const auto reverted = [&] {
                                   abandon(overlay, overlay.gesture, now);
                                   return true;
                               };
                               return stage_of(overlay.gesture) == Stage::held ? reverted() : dismiss(overlay, mouse, now) || released();
                           },
        [&](Traverse traverse) {
            const auto next = next_of(stops_of(overlay, targets), focus, traverse.direction);
            std::ranges::for_each(next, navigate);
            return next || self.object().MoveKeyboardFocusToSibling(traverse.direction == Direction::forward, &document) || enter_panels(overlay, document, traverse.direction, now) || !released();
        },
        [&](One_of<Activate, Adjust> auto change) {
            const std::uint32_t part = focus->part;
            const auto owner = std::ranges::find_if(targets, [&](const Target& target) { return target.list == focus->list && eligible(*list, target, part); });
            const auto action = owner == targets.end() || list->pending ? std::nullopt : key_action_of(*list, *owner, part, change);
            const auto defined = list->defined;
            return action && (!vacate(overlay, now) || !list->current(defined) || action->visit(perform));
        }};
    std::ranges::for_each(edit, [&](std::uint32_t bound) { return raise(overlay, mouse, focus->list, bound, {}, now); });
    return edit || (list && stroke.navigation && stroke.navigation->visit(keyed));
}

}
