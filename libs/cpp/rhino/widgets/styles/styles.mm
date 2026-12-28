#include "styles.hpp"

#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <iterator>
#include <limits>
#include <optional>
#include <ranges>
#include <span>

#include "data/outcomes/overloaded.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/geometry.h"
#include "rhino/identities.h"
#include "rhino/pixels.h"
#include "rhino/pixels.hpp"
#include "rhino/widgets/drawing/views.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/evaluations.hpp"
#include "rhino/widgets/lists/lists.hpp"
#include "rhino/widgets/lists/readers.hpp"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/lists/states.hpp"
#include "rhino/widgets/motion/motions.hpp"
#include "rhino/widgets/motion/scalars.hpp"
#include "transitions.hpp"

using data::outcomes::Overloaded;

namespace rhino::widgets {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TIMES]

namespace {

auto latest_of(const Reader& reader) -> Clock::time_point {
    return std::ranges::fold_left(reader.rows().facts[reader.part()].reads | std::views::transform([&reader](std::uint32_t component) { return reader.list().values[component].changed; }),
        Clock::time_point{},
        std::ranges::max);
}

auto advanced(const Reader& reader, const rhino_style& row, rhino_style_state state, Clock::time_point since, Clock::time_point now) -> std::optional<double> {
    return reader.evaluation().complete ? std::nullopt : progress(std::span{row.states}[state].transition, spans_of(reader.rows(), row).states[state], since, now);
}

}

auto entry_of(const Reader& reader, const rhino_style& row, rhino_style_state state, Clock::time_point now) -> std::optional<double> {
    const Change& change = reader.list().changes[reader.part()];
    return change.to == state && (change.hover_viewport == 0U || change.hover_viewport == reader.evaluation().view.serial) ? advanced(reader, row, state, change.at, now) : std::nullopt;
}

// --- [PAINTS]

namespace {

auto paint_of(const Reader& reader, const rhino_paint& paint) noexcept -> ON_Color {
    const std::span<const rhino_stop> stops = slice(reader.rows().stops, paint.stops);
    const auto color = [&reader](const auto& held) { return color_at(reader, held.color_components, held.color); };
    const auto position = [&reader](const rhino_stop& stop) { return evaluate(reader, stop.position); };
    const auto between = [&](const rhino_stop& lower, const rhino_stop& upper, double at) {
        const double from = position(lower);
        const double span = position(upper) - from;
        return lerp(color(lower), color(upper), span > 0.0 ? (at - from) / span : 1.0);
    };
    const auto sampled = [&](double at) {
        const auto upper = std::ranges::find_if(stops, [&](const rhino_stop& stop) { return position(stop) >= at; });
        return upper == stops.begin() ? color(stops.front()) : upper == stops.end() ? color(stops.back()) : between(*std::ranges::prev(upper), *upper, at);
    };
    return stops.empty() ? color(paint) : sampled(evaluate(reader, paint.at));
}

auto style_fields(const Reader& reader, const rhino_style& row, rhino_style_state state, std::optional<double> entry) {
    return [&reader, states = std::span{row.states}, state, entry](auto member) {
        using widgets::lerp;
        using std::lerp;
        const Overloaded resolve{
            [&reader](const rhino_scalar& value) { return evaluate(reader, value); }, [&reader](const rhino_paint& paint) { return paint_of(reader, paint); }, [](double value) static { return value; }
        };
        const auto current = resolve(std::invoke(member, states[state]));
        return entry ? lerp(resolve(std::invoke(member, states[reader.list().changes[reader.part()].from])), current, *entry) : current;
    };
}

}

auto color_at(const Reader& reader, rhino_range components, rhino_color color) -> ON_Color {
    const std::span<const rhino_scalar> hsva = slice(reader.rows().scalars, components);
    const auto stated = [&] {
        ON_Color blended;
        blended.SetHSV(evaluate(reader, hsva[0]), evaluate(reader, hsva[1]), evaluate(reader, hsva[2]));
        blended.SetFractionalAlpha(1.0 - std::clamp(evaluate(reader, hsva[3]), 0.0, 1.0));
        return blended;
    };
    return hsva.empty() ? values::color_of(color) : stated();
}

// --- [PRESENCES]

namespace {

auto facing(const Reader& reader, const rhino_style& row) -> double {
    const auto band = std::bit_cast<ON_Interval>(row.fade);
    const auto motions = drag_motions(reader.rows(), reader.part());
    const auto opacity = [&](const rhino_motion& motion) {
        const bool single = std::has_single_bit(motion.axes);
        const auto normal = static_cast<std::size_t>(single ? std::countr_zero(motion.axes) : std::countr_one(motion.axes));
        const bool along = single && motion.kind != rhino_motion_kind_rotate;
        return sight_alignment(reader, axes_of(frame_of(motion.plane))[normal])
            .transform([&](double alignment) { return band.ClampedNormalizedParameterAt(along ? 1.0 - alignment : alignment); })
            .value_or(1.0);
    };
    return band.IsIncreasing() && !motions.empty() && !rides(motions.front()) && motions.front().axes != 0U && motions.front().axes != (1U << coordinates) - 1U ? opacity(motions.front()) : 1.0;
}

auto distance_to(const Reader& reader, const ON_2dPoint& pointer) -> double {
    const Evaluation& evaluation = reader.evaluation();
    return screen_point(evaluation.screen, reader.placement().frame.origin)
        .transform([&](const ON_2dPoint& at) { return at.DistanceTo((1.0 / evaluation.dpi) * pointer); })
        .value_or(std::numeric_limits<double>::infinity());
}

auto nearness_of(const Reader& reader, const rhino_interval& approach) -> double {
    const auto pointer = reader.pointer();
    const double distance = pointer ? distance_to(reader, *pointer) : std::numeric_limits<double>::infinity();
    return distance >= approach.t1 ? 0.0 : distance <= approach.t0 ? 1.0 : 1.0 - std::bit_cast<ON_Interval>(approach).NormalizedParameterAt(distance);
}

auto revealed_of(const Reader& reader, const rhino_style& row) -> double {
    switch (row.reveal) {
    case rhino_reveal_always:
        return 1.0;
    case rhino_reveal_engaged:
        return engaged(reader) ? 1.0 : 0.0;
    case rhino_reveal_held:
        return in_group(reader.rows(), reader.row().group, reader.list().interaction.held()) ? 1.0 : 0.0;
    case rhino_reveal_near:
        return engaged(reader) ? 1.0 : nearness_of(reader, row.approach);
    }
    __builtin_verbose_trap("drawing", "reveal outside rhino_reveal");
}

auto inactive_of(const Reader& reader, const rhino_style& row, Clock::time_point now) -> double {
    return reader.list()
        .interaction.held()
        .transform([&](std::uint32_t held) {
            const Rows& rows = reader.rows();
            const bool spared = in_group(rows, reader.row().group, held)
                                || std::ranges::any_of(rows.facts[reader.part()].reads, [&](std::uint32_t component) { return std::ranges::binary_search(rows.facts[held].writes, component); });
            return spared ? 0.0 : advanced(reader, row, rhino_style_state_pressed, reader.list().changes[held].at, now).value_or(1.0);
        })
        .value_or(0.0);
}

auto presence_of(const Reader& reader, const rhino_style& row, double inactive) -> double { return reader.placement().shown * facing(reader, row) * std::lerp(1.0, row.inactive_opacity, inactive); }

auto leaving_of(const Reader& reader, const rhino_style& row, Clock::time_point now) -> double {
    return reader.list()
        .left
        .transform([&](Clock::time_point left) { return progress(row.leave, spans_of(reader.rows(), row).leave, left, now).transform([](double time) static { return 1.0 - time; }).value_or(0.0); })
        .value_or(1.0);
}

auto opacity_of(const Reader& reader, const rhino_style& row, Clock::time_point now) -> double {
    const rhino_style_state state = reader.placement().state;
    const auto field = style_fields(reader, row, state, entry_of(reader, row, state, now));
    return field(&rhino_state_style::opacity) * presence_of(reader, row, inactive_of(reader, row, now)) * leaving_of(reader, row, now);
}

}

auto engaged(const Reader& reader) -> bool {
    const Rows& rows = reader.rows();
    const Interaction& interaction = reader.list().interaction;
    const std::uint32_t group = reader.row().group;
    return std::ranges::any_of(std::array{interaction.hovered, interaction.held(), interaction.focused}, std::bind_front(in_group, std::cref(rows), group));
}

auto approached(const List_snapshot& list, Evaluation& evaluation, const ON_2dPoint& pointer) -> bool {
    return std::ranges::any_of(list.rows->nearby, [&](std::uint32_t part) {
        const Reader reader{list, evaluation, part};
        const auto prior = reader.pointer();
        const double distance = std::min(distance_to(reader, pointer), prior ? distance_to(reader, *prior) : std::numeric_limits<double>::infinity());
        return std::ranges::any_of(themes_of(reader.rows(), reader.row()), [distance](const rhino_style& row) { return row.reveal == rhino_reveal_near && distance < row.approach.t1; });
    });
}

auto show(const Reader& reader, const View& view, Clock::time_point now) -> void {
    const rhino_part& part = reader.row();
    const rhino_style& row = style_of(reader, part.style);
    const List_snapshot& list = reader.list();
    Evaluation& evaluation = reader.evaluation();
    Placement& placement = evaluation.placements[reader.part()];
    const bool authored = belongs_to(part, view.id) && (!evaluation.complete || outputs(reader.rows(), part));
    const double revealed = !authored || evaluation.placements[part.group].crowded ? 0.0 : revealed_of(reader, row);
    const double target = revealed > 0.0 ? revealed * std::fmin(std::fmax(evaluate(reader, part.shown), 0.0), 1.0) : 0.0;
    const double seconds = spans_of(reader.rows(), row).states[placement.state];
    const double step =
        seconds > 0.0 && !evaluation.complete ? Clock::elapsed(std::max({evaluation.at, list.changes[reader.part()].at, latest_of(reader)}), now) / seconds : std::numeric_limits<double>::infinity();
    const double copies = std::round(evaluate(reader, part.repeat));
    placement.shown = std::clamp(target, placement.shown - step, placement.shown + step);
    placement.copies = copies > 1.0 && copies <= std::numeric_limits<std::uint32_t>::max() ? static_cast<std::uint32_t>(copies) : 1U;
    placement.visible =
        authored && placement.frame.ahead && placement.shown > 0.0 && !list.marked[reader.part()].hidden && !magic_enum::enum_flags_test(reader.rows().presence, rhino_presence_flags_hidden);
    placement.opacity = placement.visible ? opacity_of(reader, row, now) : 0.0;
    evaluation.fading = evaluation.fading || !identical(placement.shown, target);
}

// --- [LOOKS]

namespace {

auto resolve_style(const Reader& reader, const rhino_style& row, rhino_style_state state, std::optional<double> entry = std::nullopt) -> Resolved_style {
    const auto field = style_fields(reader, row, state, entry);
    const auto corner = [&field](std::size_t at) { return field([at](const rhino_state_style& styled) { return static_cast<double>(std::span{styled.corners}[at]); }); };
    const auto dash_of = [&](rhino_style_state from) {
        const std::span states{row.states};
        return reader.rows().dash_of(states[from].dash).or_else([&] { return reader.rows().dash_of(states[rhino_style_state_idle].dash); }).value_or(std::span<const double>{});
    };
    const auto lengths = dash_of(state);
    return {
        .row = std::cref(row),
        .fill = field(&rhino_state_style::fill),
        .stroke = field(&rhino_state_style::stroke),
        .ink = field(&rhino_state_style::ink),
        .halo = field(&rhino_state_style::halo),
        .width = field(&rhino_state_style::width),
        .opacity = field(&rhino_state_style::opacity),
        .extent = field(&rhino_state_style::extent),
        .inner = field(&rhino_state_style::inner),
        .corners = {corner(0U), corner(1U), corner(2U), corner(3U)},
        .font_size = field(&rhino_state_style::font_size),
        .dpi = reader.evaluation().dpi,
        .halo_width = field(&rhino_state_style::halo_width),
        .dash = {.lengths = lengths, .previous = entry ? dash_of(reader.list().changes[reader.part()].from) : lengths, .transition = entry.value_or(1.0)}
    };
}

}

auto resolved_style_of(const Reader& reader, std::uint32_t style, rhino_style_state state, Clock::time_point now) -> Resolved_style {
    const rhino_style& row = style_of(reader, style);
    Resolved_style resolved = resolve_style(reader, row, state, entry_of(reader, row, state, now));
    const double inactive = inactive_of(reader, row, now);
    const auto previewed = advanced(reader, row, state, latest_of(reader), now);
    const auto tinted = [&tint = reader.list().marked[reader.part()].tint](const ON_Color& color) { return tint && visible(color) ? with_opacity(*tint, 1.0 - color.FractionAlpha()) : color; };
    resolved.stroke = tinted(resolved.stroke);
    resolved.ink = tinted(resolved.ink);
    resolved.halo = previewed.transform([&](double time) { return lerp(paint_of(reader, row.preview), resolved.halo, time); }).value_or(resolved.halo);
    resolved.width *= std::lerp(1.0, row.inactive_width, inactive);
    resolved.opacity *= presence_of(reader, row, inactive) * leaving_of(reader, row, now);
    return resolved;
}

auto readout_state_of(const Reader& reader) -> rhino_style_state {
    const rhino_style_state state = reader.placement().state;
    const auto refused = [&](const rhino_readout_run& run) { return evaluate(reader, run.refused) > 0.0 && evaluate(reader, run.unless) <= 0.0; };
    const bool fault = std::ranges::any_of(slice(reader.rows().readout_runs, reader.row().readout), refused);
    const bool focused = reader.list().interaction.focused == reader.part() && state == rhino_style_state_idle;
    return fault ? rhino_style_state_faulted : focused ? rhino_style_state_focused : state;
}

auto readout_style_of(const Reader& reader, Clock::time_point now) -> Resolved_style {
    const Resolved_style style = resolved_style_of(reader, reader.row().readout_style, readout_state_of(reader), now);
    return reader.row().style == reader.row().readout_style ? style : fade(style, revealed_of(reader, style.row));
}

auto fade(Resolved_style style, double opacity) -> Resolved_style {
    style.opacity *= opacity;
    return style;
}

auto resolved_style_of(const Reader& reader, Clock::time_point now) -> Resolved_style { return resolved_style_of(reader, reader.row().style, reader.placement().state, now); }

auto resolved_style_of(const List_snapshot& list, Evaluation& evaluation, std::uint32_t style, rhino_style_state state) -> Resolved_style {
    const Reader reader{list, evaluation, 0U};
    return resolve_style(reader, style_of(reader, style), state);
}

}
