#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <chrono>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/core/status.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/formats.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/rulers.hpp"
#include "rhino/interactive/scene/screen.hpp"

namespace rasm::rhino::scene {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Step {
    rasm_rhino_operation_kind kind;
    Operand operand;
    auto (*run)(const Reader& reader, std::span<double> stack, std::size_t top, const rasm_rhino_operation& operation) noexcept [[clang::nonallocating]] -> std::size_t;
};

struct Motion_frame {
    std::reference_wrapper<const Reader> reader;
    std::reference_wrapper<const rasm_rhino_motion> motion;
    ON_Plane plane;
    std::array<double, coordinates> values;

    auto moves(std::uint32_t axis) const -> bool { return (motion.get().axes & (1U << axis)) != 0U; }

    auto amount(std::uint32_t axis) const -> double {
        const auto rank = static_cast<std::uint32_t>(std::popcount(motion.get().axes & ((1U << axis) - 1U)));
        const std::size_t index = std::min(rank, motion.get().components.count - 1U);
        return moves(axis) ? motion_value_of(reader, motion, index, values[index]) : 0.0;
    }

    auto translated() const -> ON_Xform { return ON_Xform::TranslationTransformation((amount(0U) * plane.xaxis) + (amount(1U) * plane.yaxis) + (amount(2U) * plane.zaxis)); }

    auto rotated() const -> ON_Xform {
        const std::array directions{plane.xaxis, plane.yaxis, plane.zaxis};
        auto turns = std::views::indices(coordinates)
                     | std::views::filter(std::bind_front(&Motion_frame::moves, this))
                     | std::views::transform([&](std::uint32_t axis) { return ON_Xform::RotationTransformationFromAngleRadians(amount(axis), directions[axis], plane.origin); });
        return std::ranges::fold_left(turns, ON_Xform::IdentityTransformation, std::multiplies{});
    }

    auto scaled() const -> ON_Xform {
        const auto factor = [&](std::uint32_t axis) { return moves(axis) ? amount(axis) : 1.0; };
        return ON_Xform::ScaleTransformation(plane, factor(0U), factor(1U), factor(2U));
    }

    auto carried() const -> ON_Xform {
        std::array<ON_3dPoint, 1> points{};
        std::array<ON_3dVector, 1> tangents{};
        sample(reader, motion.get().rail, std::span{values}.first(1U), points, tangents);
        const auto turned = [&] {
            ON_Xform rotation;
            rotation.Rotation(plane.xaxis, tangents[0], plane.origin);
            return rotation;
        };
        const bool follows = magic_enum::enum_flags_test(motion.get().flags, rasm_rhino_motion_flags_follows_tangent) && tangents[0].IsNotZero();
        return ON_Xform::TranslationTransformation(points[0] - plane.origin) * (follows ? turned() : ON_Xform::IdentityTransformation);
    }
};

struct Motion_row {
    rasm_rhino_motion_kind kind;
    auto (Motion_frame::*moved)() const -> ON_Xform;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SCALARS]

auto along(const ON_Xform& xform, const std::array<double, coordinates>& point, std::size_t axis) noexcept [[clang::nonallocating]] -> double {
    const auto rows = std::bit_cast<std::array<std::array<double, 4>, 4>>(xform.m_xform);
    const auto row = [&rows, &point](std::size_t index) noexcept {
        const auto [x, y, z, w] = rows[index];
        return (x * point[0]) + (y * point[1]) + (z * point[2]) + w;
    };
    return row(axis) / row(coordinates);
}

auto moved(const ON_Xform& xform, const std::array<double, coordinates>& point) noexcept [[clang::nonallocating]] -> std::array<double, coordinates> {
    return {along(xform, point, 0U), along(xform, point, 1U), along(xform, point, 2U)};
}

template <auto Operand>
auto push(const Reader& reader, std::span<double> stack, std::size_t top, const rasm_rhino_operation& operation) noexcept [[clang::nonallocating]] -> std::size_t {
    stack[top] = Operand(reader, operation);
    return top + 1U;
}

template <auto Combine>
auto fold(const Reader&, std::span<double> stack, std::size_t top, const rasm_rhino_operation&) noexcept [[clang::nonallocating]] -> std::size_t {
    stack[top - 2U] = static_cast<double>(Combine(stack[top - 2U], stack[top - 1U]));
    return top - 1U;
}

auto placed_axis(const Reader& reader, const rasm_rhino_operation& operation) noexcept [[clang::nonallocating]] -> double {
    const Evaluation& evaluation = reader.evaluation();
    const auto point = std::bit_cast<std::array<double, coordinates>>(evaluation.placements[operation.component].frame.origin);
    const bool crosses = reader.row().frame_kind == rasm_rhino_frame_kind_screen && reader.rows().parts[operation.component].frame_kind != rasm_rhino_frame_kind_screen;
    return along(reader.placement().frame.inverse, crosses ? moved(evaluation.cell_inverses[reader.part()], moved(evaluation.screen, point)) : point, operation.axis);
}

constexpr std::array steps{
    Step{
        .kind = rasm_rhino_operation_kind_constant,
        .operand = Operand::leaf,
        .run = &push<[](const Reader&, const rasm_rhino_operation& operation) static noexcept { return operation.constant; }>,
    },
    Step{
        .kind = rasm_rhino_operation_kind_component,
        .operand = Operand::component,
        .run = &push<[](const Reader& reader, const rasm_rhino_operation& operation) static noexcept { return reader.value(operation.component); }>,
    },
    Step{
        .kind = rasm_rhino_operation_kind_initial,
        .operand = Operand::component,
        .run = &push<[](const Reader& reader, const rasm_rhino_operation& operation) static noexcept { return reader.list().values[operation.component].initial; }>,
    },
    Step{
        .kind = rasm_rhino_operation_kind_requested,
        .operand = Operand::component,
        .run = &push<[](const Reader& reader, const rasm_rhino_operation& operation) static noexcept { return reader.list().values[operation.component].requested; }>,
    },
    Step{.kind = rasm_rhino_operation_kind_placed, .operand = Operand::placed, .run = &push<placed_axis>},
    Step{
        .kind = rasm_rhino_operation_kind_state,
        .operand = Operand::state,
        .run = &push<[](const Reader& reader, const rasm_rhino_operation& operation) static noexcept { return static_cast<double>(reader.evaluation().placements[operation.component].state); }>,
    },
    Step{
        .kind = rasm_rhino_operation_kind_modifier,
        .operand = Operand::leaf,
        .run = &push<[](const Reader& reader, const rasm_rhino_operation& operation) static noexcept {
            return operation.component != 0U && (reader.list().interaction.modifiers & operation.component) == operation.component ? 1.0 : 0.0;
        }>,
    },
    Step{
        .kind = rasm_rhino_operation_kind_point_size,
        .operand = Operand::leaf,
        .run = &push<[](const Reader& reader, const rasm_rhino_operation&) static noexcept { return reader.evaluation().point_size; }>,
    },
    Step{.kind = rasm_rhino_operation_kind_add, .operand = Operand::binary, .run = &fold<std::plus{}>},
    Step{.kind = rasm_rhino_operation_kind_subtract, .operand = Operand::binary, .run = &fold<std::minus{}>},
    Step{.kind = rasm_rhino_operation_kind_multiply, .operand = Operand::binary, .run = &fold<std::multiplies{}>},
    Step{.kind = rasm_rhino_operation_kind_divide, .operand = Operand::binary, .run = &fold<std::divides{}>},
    Step{.kind = rasm_rhino_operation_kind_power, .operand = Operand::binary, .run = &fold<[](double left, double right) static noexcept { return std::pow(left, right); }>},
    Step{
        .kind = rasm_rhino_operation_kind_logarithm,
        .operand = Operand::binary,
        .run = &fold<[](double left, double right) static noexcept { return std::log(left) / std::log(right); }>,
    },
    Step{.kind = rasm_rhino_operation_kind_minimum, .operand = Operand::binary, .run = &fold<[](double left, double right) static noexcept { return std::fmin(left, right); }>},
    Step{.kind = rasm_rhino_operation_kind_maximum, .operand = Operand::binary, .run = &fold<[](double left, double right) static noexcept { return std::fmax(left, right); }>},
    Step{.kind = rasm_rhino_operation_kind_less, .operand = Operand::binary, .run = &fold<std::less{}>},
    Step{.kind = rasm_rhino_operation_kind_equal, .operand = Operand::binary, .run = &fold<equal>},
    Step{.kind = rasm_rhino_operation_kind_cosine, .operand = Operand::binary, .run = &fold<[](double left, double right) static noexcept { return left * std::cos(right); }>},
    Step{.kind = rasm_rhino_operation_kind_sine, .operand = Operand::binary, .run = &fold<[](double left, double right) static noexcept { return left * std::sin(right); }>},
    Step{.kind = rasm_rhino_operation_kind_arctangent, .operand = Operand::binary, .run = &fold<[](double left, double right) static noexcept { return std::atan2(left, right); }>},
};
static_assert(indexed(steps, &Step::kind));

auto run(const Reader& reader, rasm_rhino_range program) noexcept [[clang::nonallocating]] -> double {
    const std::span<double> stack{reader.evaluation().stack};
    const std::size_t depth = std::ranges::fold_left(slice(reader.rows().operations, program), std::size_t{0}, [&reader, stack](std::size_t top, const rasm_rhino_operation& operation) noexcept {
        return steps[std::to_underlying(operation.kind)].run(reader, stack, top, operation);
    });
    return stack[depth - 1U];
}

// --- [TIMES]

auto progress(const rasm_rhino_transition& transition, Clock::time_point since, Clock::time_point now) -> std::optional<double> {
    const auto eased = [&transition](double time) {
        std::array<double, 3> roots{};
        const int count =
            ON_SolveCubicEquation(1.0 + (3.0 * transition.x1) - (3.0 * transition.x2), (3.0 * transition.x2) - (6.0 * transition.x1), 3.0 * transition.x1, -time, roots.data(), &roots[1], &roots[2]);
        const auto real = roots | std::views::take(std::max(count, 0));
        const auto inside = std::ranges::find_if(real, [](double root) { return root >= 0.0 && root <= 1.0; });
        const std::array<double, 4> heights{0.0, transition.y1, transition.y2, 1.0};
        double height = time;
        ON_EvaluateBezier(1, false, 4, 1, heights.data(), 0.0, 1.0, 0, inside == real.end() ? time : *inside, 1, &height);
        return height;
    };
    const double elapsed = Clock::elapsed(since, now);
    return elapsed < transition.seconds ? std::optional{eased(elapsed / transition.seconds)} : std::nullopt;
}

auto latest_of(const Reader& reader) -> Clock::time_point {
    return std::ranges::fold_left(reader.rows().facts[reader.part()].reads | std::views::transform([&reader](std::uint32_t component) { return reader.list().values[component].changed; }),
        Clock::time_point{},
        std::ranges::max);
}

// --- [PAINTS]

auto mix(const ON_Color& from, const ON_Color& to, double time) -> ON_Color {
    ON_4fColor blended{from};
    blended.BlendTo(static_cast<float>(time), ON_4fColor{to});
    return static_cast<ON_Color>(blended);
}

auto paint_of(const Reader& reader, const rasm_rhino_paint& paint) noexcept -> ON_Color {
    const std::span<const rasm_rhino_stop> stops = slice(reader.rows().stops, paint.stops);
    const auto color = [&reader](const auto& held) { return color_at(reader, held.color_components, held.color); };
    const auto position = [&reader](const rasm_rhino_stop& stop) { return evaluate(reader, stop.position); };
    const auto between = [&](const rasm_rhino_stop& lower, const rasm_rhino_stop& upper, double at) {
        const double from = position(lower);
        const double span = position(upper) - from;
        return mix(color(lower), color(upper), span > 0.0 ? (at - from) / span : 1.0);
    };
    const auto sampled = [&](double at) {
        const auto upper = std::ranges::find_if(stops, [&](const rasm_rhino_stop& stop) { return position(stop) >= at; });
        return upper == stops.begin() ? color(stops.front()) : upper == stops.end() ? color(stops.back()) : between(*std::ranges::prev(upper), *upper, at);
    };
    return stops.empty() ? color(paint) : sampled(evaluate(reader, paint.at));
}

// --- [LOOKS]

auto resolve_look(const Reader& reader, const rasm_rhino_style& row, rasm_rhino_style_state state) -> Look {
    const rasm_rhino_state_style& styled = std::span{row.states}[state];
    const auto scalar = [&](const rasm_rhino_scalar& held) { return evaluate(reader, held); };
    const auto paint = [&](const rasm_rhino_paint& held) { return paint_of(reader, held); };
    return {
        .row = std::cref(row),
        .fill = paint(styled.fill),
        .stroke = paint(styled.stroke),
        .ink = paint(styled.ink),
        .halo = paint(styled.halo),
        .width = scalar(styled.width),
        .opacity = scalar(styled.opacity),
        .extent = scalar(styled.extent),
        .inner = scalar(styled.inner),
        .corner = scalar(styled.corner),
        .font_size = scalar(styled.font_size),
        .dpi = reader.evaluation().dpi,
        .halo_width = styled.halo_width,
        .dash_on = styled.dash_on,
        .dash_off = styled.dash_off,
    };
}

auto blend(const std::same_as<Look> auto& from, const std::same_as<Look> auto& to, double time) -> Look {
    const Overloaded between{
        [](const std::reference_wrapper<const rasm_rhino_style>&, const std::reference_wrapper<const rasm_rhino_style>& row) static { return row; },
        [time](const ON_Color& start, const ON_Color& end) { return mix(start, end, time); },
        [time](double start, double end) { return std::lerp(start, end, time); },
    };
    const auto& [... starts] = from;
    const auto& [... ends] = to;
    return {between(starts, ends)...};
}

auto facing(const Reader& reader, const rasm_rhino_style& row) -> double {
    const std::span<const rasm_rhino_motion> motions = drag_slice(reader.rows(), reader.part(), reader.rows().motions, &rasm_rhino_drag::motions);
    const std::uint32_t axes = motions.empty() ? 0U : motions.front().axes;
    const bool single = std::has_single_bit(axes);
    const auto band = std::bit_cast<ON_Interval>(row.fade);
    const bool fades = band.IsIncreasing() && axes != 0U && axes != (1U << coordinates) - 1U && motions.front().kind != rasm_rhino_motion_kind_along;
    return (fades ? borrowed<const CRhinoViewport>(CRhinoViewport::FromRuntimeSerialNumber(reader.evaluation().viewport)) : std::nullopt)
        .transform([&](const CRhinoViewport& viewport) {
            const ON_Plane plane = frame_of(motions.front().plane);
            const ON_Plane frame = frame_of(reader.row().frame);
            const ON_3dVector axis = std::array{plane.xaxis, plane.yaxis, plane.zaxis}[static_cast<std::size_t>(single ? std::countr_zero(axes) : std::countr_one(axes))];
            ON_3dVector direction = reader.placement().frame.xform * ON_3dVector{axis * frame.xaxis, axis * frame.yaxis, axis * frame.zaxis};
            const double measure = direction.Unitize() ? std::fabs(direction * viewport.VP().CameraZ()) : 1.0;
            return band.ClampedNormalizedParameterAt(single && motions.front().kind != rasm_rhino_motion_kind_rotate ? 1.0 - measure : measure);
        })
        .value_or(1.0);
}

auto entry_of(const Reader& reader, const rasm_rhino_style& row, rasm_rhino_style_state state, Clock::time_point now) -> std::optional<double> {
    const Change& change = reader.list().changes[reader.part()];
    return !reader.evaluation().complete && change.to == state ? progress(std::span{row.states}[state].transition, change.at, now) : std::nullopt;
}

auto inactive_of(const Reader& reader, const rasm_rhino_style& row, Clock::time_point now) -> double {
    return reader.list()
        .interaction.held()
        .transform([&](std::uint32_t held) {
            const Rows& rows = reader.rows();
            const bool spared = rows.parts[held].group == reader.row().group
                                || std::ranges::any_of(rows.facts[reader.part()].reads, [&](std::uint32_t component) { return std::ranges::binary_search(rows.facts[held].writes, component); });
            return spared ? 0.0 : reader.evaluation().complete ? 1.0 : progress(std::span{row.states}[rasm_rhino_style_state_pressed].transition, reader.list().changes[held].at, now).value_or(1.0);
        })
        .value_or(0.0);
}

auto presence_of(const Reader& reader, const rasm_rhino_style& row, double inactive) -> double {
    return reader.placement().shown * facing(reader, row) * std::lerp(1.0, row.inactive_opacity, inactive);
}

auto opacity_of(const Reader& reader, Clock::time_point now) -> double {
    const rasm_rhino_style& row = style_of(reader, reader.row().style);
    const rasm_rhino_style_state state = reader.placement().state;
    const auto styled = [&](rasm_rhino_style_state held) { return evaluate(reader, std::span{row.states}[held].opacity); };
    const double entered = styled(state);
    return entry_of(reader, row, state, now).transform([&](double time) { return std::lerp(styled(reader.list().changes[reader.part()].from), entered, time); }).value_or(entered)
           * presence_of(reader, row, inactive_of(reader, row, now));
}

// --- [VIEWS]

auto ground_of(const CDisplayPipelineAttributes& attributes, std::optional<const CRhinoView&> view) -> ON_Color {
    const auto corners = [&attributes] { return mix(mix(attributes.m_GradTopLeft, attributes.m_GradTopRight, 0.5), mix(attributes.m_GradBotLeft, attributes.m_GradBotRight, 0.5), 0.5); };
    const auto application = [&view] {
        const CRhinoAppSettings& settings = RhinoApp().AppSettings();
        return view && view->IsPageView() ? settings.AppearanceSettings().m_pageview_paper_color : settings.ViewportBackgroundColor();
    };
    const auto mode = attributes.m_eFillMode;
    return mode == FBFM_SOLID_COLOR ? ON_Color{attributes.m_SolidColor} : mode == FBFM_GRADIENT_2_COLOR || mode == FBFM_GRADIENT_4_COLOR ? corners() : application();
}

auto dark_of(const ON_Color& ground) -> bool {
    const auto linear = [](double channel) { return channel <= 0.04045 ? channel / 12.92 : std::pow((channel + 0.055) / 1.055, 2.4); };
    const double luminance = (0.2126 * linear(ground.FractionRed())) + (0.7152 * linear(ground.FractionGreen())) + (0.0722 * linear(ground.FractionBlue()));
    const auto contrast = [](double lighter, double darker) { return (lighter + 0.05) / (darker + 0.05); };
    return contrast(1.0, luminance) >= contrast(luminance, 0.0);
}

// --- [PLACEMENTS]

constexpr std::array motions{
    Motion_row{.kind = rasm_rhino_motion_kind_translate, .moved = &Motion_frame::translated},
    Motion_row{.kind = rasm_rhino_motion_kind_rotate, .moved = &Motion_frame::rotated},
    Motion_row{.kind = rasm_rhino_motion_kind_scale, .moved = &Motion_frame::scaled},
    Motion_row{.kind = rasm_rhino_motion_kind_along, .moved = &Motion_frame::carried},
};
static_assert(indexed(motions, &Motion_row::kind));

auto motion_at(const Reader& reader, const rasm_rhino_motion& motion, std::invocable<std::size_t> auto value_at) -> ON_Xform {
    const ON_Plane plane = frame_at(reader, motion.plane, motion.origin);
    const auto by_kind = [&] {
        const auto value = [&value_at, last = std::size_t{motion.components.count} - 1U](std::size_t index) { return value_at(std::min(index, last)); };
        return std::invoke(motions[std::to_underlying(motion.kind)].moved, Motion_frame{.reader = reader, .motion = motion, .plane = plane, .values = {value(0U), value(1U), value(2U)}});
    };
    return moves_plane(motion) ? ON_Xform::RotationTransformation(plane, plane_at(value_at)) : by_kind();
}

auto framed(const ON_Plane& plane) -> ON_Xform { return ON_Xform{plane.origin, plane.xaxis, plane.yaxis, plane.zaxis}; }

auto place(const Reader& reader, const View& view) -> void {
    Part_frame& frame = reader.evaluation().placements[reader.part()].frame;
    frame.inverse = ON_Xform::IdentityTransformation;
    frame = part_frame_of(reader, view);
}

auto show(const Reader& reader, Clock::time_point now) -> void {
    const rasm_rhino_part& part = reader.row();
    const List_snapshot& list = reader.list();
    Evaluation& evaluation = reader.evaluation();
    Placement& placement = evaluation.placements[reader.part()];
    const double target = std::fmin(std::fmax(evaluate(reader, part.shown), 0.0), 1.0);
    const double seconds = std::span{style_of(reader, part.style).states}[placement.state].transition.seconds;
    const double step =
        seconds > 0.0 && !evaluation.complete ? Clock::elapsed(std::max({evaluation.at, list.changes[reader.part()].at, latest_of(reader)}), now) / seconds : std::numeric_limits<double>::infinity();
    const double copies = std::round(evaluate(reader, part.repeat));
    placement.shown += std::clamp(target - placement.shown, -step, step);
    placement.copies = copies > 1.0 && copies <= std::numeric_limits<std::uint32_t>::max() ? static_cast<std::uint32_t>(copies) : 1U;
    placement.visible = placement.frame.ahead && placement.shown > 0.0 && !list.marked[reader.part()].hidden && !magic_enum::enum_flags_test(reader.rows().presence, rasm_rhino_presence_flags_hidden);
    placement.opacity = placement.visible ? opacity_of(reader, now) : 0.0;
    evaluation.fading = evaluation.fading || !identical(placement.shown, target);
}

// --- [REFRESHING]

auto sample_values(List& list, Evaluation& evaluation, Clock::time_point now) -> void {
    const auto timed_alike = [](const Value& left, const Value& right) static { return left.changed == right.changed && identical(left.transition, right.transition); };
    const auto sampled = [&](std::span<const Value> alike) {
        const rasm_rhino_transition& transition = alike.front().transition;
        const auto time = evaluation.complete ? std::nullopt : progress(transition, alike.front().changed, now);
        evaluation.components.append_range(alike | std::views::transform([&transition, time](const Value& value) {
            const double end = transition.seconds > 0.0 ? value.requested : value.current;
            return time ? std::lerp(value.from, end, *time) : end;
        }));
    };
    evaluation.components.clear();
    std::ranges::for_each(std::span<const Value>{list.values} | std::views::chunk_by(timed_alike), sampled);
    evaluation.sampled_revision = list.revision;
    std::ranges::for_each(std::views::zip(evaluation.complete ? std::span<Value>{} : std::span{list.values}, evaluation.components), [](const auto& entry) {
        auto [value, current] = entry;
        value.current = current;
    });
}

auto build_ghost(const List& list, Evaluation& evaluation, std::uint32_t held) -> void {
    const Reader ghost{list, evaluation, held, Source::initial};
    const rasm_rhino_range ghosted = style_of(ghost, ghost.row().style).ghosted_opacity > 0.0 ? ghost.row().primitives : rasm_rhino_range{};
    evaluation.ghosted.resize(ghosted.count);
    std::ranges::for_each(indices_of(ghosted), [&ghost](std::uint32_t primitive) { build(ghost, primitive); });
}

}

// --- [STATES]

auto operand_of(rasm_rhino_operation_kind kind) noexcept -> Operand { return steps[std::to_underlying(kind)].operand; }

auto is_disabled(const List_snapshot& list, std::uint32_t part) -> bool {
    const Rows& rows = *list.rows;
    const auto held = [&list, &rows](std::uint32_t index) {
        return magic_enum::enum_flags_test(rows.parts[index].flags, rasm_rhino_part_flags_disabled) || rows.facts[index].locked || list.marked[index].locked;
    };
    return magic_enum::enum_flags_test(rows.presence, rasm_rhino_presence_flags_disabled) || held(part) || held(rows.parts[part].group);
}

auto state_of(const List_snapshot& list, std::uint32_t part, const Interaction& interaction, std::span<const double> values) -> rasm_rhino_style_state {
    const Rows& rows = *list.rows;
    const std::uint32_t group = rows.parts[part].group;
    const auto grouped = [&rows, group](std::optional<std::uint32_t> held) { return held.transform([&rows](std::uint32_t index) { return rows.parts[index].group; }) == group; };
    const auto selected = [&list, &rows, values](std::uint32_t index) {
        const rasm_rhino_input& input = rows.parts[index].input;
        return list.marked[index].selected || (input.kind == rasm_rhino_input_kind_choose && equal(values.empty() ? list.values[input.component].current : values[input.component], input.choice));
    };
    const bool faulted = interaction.pressed.transform([](const Press& press) { return press.faulted; }).value_or(false);
    return is_disabled(list, part)             ? rasm_rhino_style_state_disabled
           : grouped(interaction.held())       ? (faulted ? rasm_rhino_style_state_faulted : rasm_rhino_style_state_pressed)
           : selected(part) || selected(group) ? rasm_rhino_style_state_selected
           : grouped(interaction.hovered)      ? rasm_rhino_style_state_hover
                                               : rasm_rhino_style_state_idle;
}

auto change_of(const List_snapshot& list, std::uint32_t part, rasm_rhino_style_state from, rasm_rhino_style_state to, Clock::time_point now) -> std::optional<Change> {
    return from != to && list.changes[part].to != to ? std::optional{Change{.at = now, .from = from, .to = to}} : std::nullopt;
}

auto record(List& list, std::uint32_t part, const Change& change) -> void {
    list.changes[part] = change;
    list.settled = std::max(list.settled, Clock::after(change.at, list.rows->longest_transition));
}

// --- [PROJECTIONS]

auto projection_of(const Reader& reader, const ON_4iRect& view, const ON_4iRect& cell) -> ON_Viewport {
    const auto fitted = [&cell](const ON_Viewport& source) {
        ON_Viewport projected{source};
        double aspect = 0.0;
        const auto ratio = projected.SetScreenPort(cell.left, cell.right, cell.bottom, cell.top, 0, 1) && projected.GetScreenPortAspect(aspect) ? std::optional{aspect} : std::nullopt;
        std::ranges::for_each(ratio, [&](double fits) { projected.SetFrustumAspect(fits); });
        return projected;
    };
    const auto flat = [&view] {
        const double depth = std::max({std::abs(view.right - view.left), std::abs(view.bottom - view.top), 1});
        ON_Viewport pixels;
        pixels.SetProjection(ON::parallel_view);
        pixels.SetCameraLocation(ON_3dPoint{0.0, 0.0, -depth});
        pixels.SetCameraDirection(ON_3dVector::ZAxis);
        pixels.SetCameraUp(-ON_3dVector::YAxis);
        pixels.SetFrustum(view.left, view.right, -view.bottom, -view.top, 0.5 * depth, 1.5 * depth);
        pixels.SetScreenPort(view.left, view.right, view.bottom, view.top, 0, 1);
        return pixels;
    };
    return reader.rows().facts[reader.part()].projection.transform(fitted).or_else([&] { return std::optional{flat()}; }).value();
}

auto is_flat(const rasm_rhino_part& part) noexcept -> bool { return part.frame_kind == rasm_rhino_frame_kind_screen && part.projection.count == 0U; }

auto prefix_of(const rasm_rhino_part& part, const ON_4iRect& cell, double dpi) -> ON_Xform {
    return part.projection.count == 0U ? ON_Xform::TranslationTransformation(cell.left, cell.top, 0.0) * ON_Xform::DiagonalTransformation(dpi, dpi, 1.0) : ON_Xform::IdentityTransformation;
}

auto device_of(const ON_Viewport& projection, const ON_Xform& prefix) -> std::optional<ON_Xform> {
    ON_Xform screen;
    return projection.GetXform(ON::world_cs, ON::screen_cs, screen) ? std::optional{screen * prefix} : std::nullopt;
}

auto cell_device_of(const Reader& reader, const CRhinoViewport& viewport, std::optional<ON_4iRect> cell) -> std::optional<ON_Xform> {
    ON_4iRect port{};
    return cell && viewport.VP().GetScreenPort(&port.left, &port.right, &port.bottom, &port.top)
               ? device_of(projection_of(reader, port, *cell), prefix_of(reader.row(), *cell, reader.evaluation().dpi))
               : std::nullopt;
}

auto view_of(const CRhinoDisplayPipeline& pipeline) -> std::optional<View> {
    const CRhinoViewport* const rhino = pipeline.GetRhinoVP();
    const CDisplayPipelineAttributes* const attributes = pipeline.DisplayAttrs();
    const ON_Viewport& viewport = pipeline.VP();
    ON_Xform camera;
    ON_Xform device;
    ON_Xform local;
    ON_4iRect port{};
    const bool known = rhino != nullptr && attributes != nullptr && viewport.GetXform(ON::world_cs, ON::camera_cs, camera) && viewport.GetXform(ON::world_cs, ON::screen_cs, device)
                       && viewport.GetXform(ON::screen_cs, ON::world_cs, local) && viewport.GetScreenPort(&port.left, &port.right, &port.bottom, &port.top);
    const auto projected = [&] {
        const auto rows = std::bit_cast<std::array<std::array<double, 4>, 4>>(device.m_xform);
        return Projection{.camera = camera, .device = {rows[0], rows[1], rows[3]}, .clip = viewport.ClipModXform()};
    };
    return known ? std::optional{View{
                       .viewport = viewport,
                       .document = borrowed<const CRhinoDoc>(pipeline.GeometrySource()),
                       .projection = projected(),
                       .device = device,
                       .local = local,
                       .port = port,
                       .dpi = dpi_of(pipeline),
                       .point_size = static_cast<double>(attributes->m_nPointSize),
                       .serial = rhino->RuntimeSerialNumber(),
                       .dark = dark_of(ground_of(*attributes, borrowed<const CRhinoView>(pipeline.GetRhinoView()))),
                   }}
                 : std::nullopt;
}

auto part_frame_of(const Reader& reader, const View& view) -> Part_frame {
    const rasm_rhino_part& part = reader.row();
    const ON_Plane frame = frame_at(reader, part.frame, part.origin);
    const ON_Xform moved = std::ranges::fold_left(slice(reader.rows().motions, part.motions) | std::views::transform([&reader](const rasm_rhino_motion& motion) {
        return motion_at(reader, motion, [&reader, first = motion.components.first](std::size_t index) { return reader.value(first + static_cast<std::uint32_t>(index)); });
    }),
        ON_Xform::IdentityTransformation,
        std::multiplies{});
    const ON_Xform xform = moved * framed(frame);
    const ON_3dPoint placed = moved * frame.origin;
    const bool faces = part.frame_kind == rasm_rhino_frame_kind_facing;
    const auto scaled = [&] {
        double pixels = 0.0;
        const bool measured = view.viewport && view.viewport->GetWorldToScreenScale(placed, &pixels) && pixels > 0.0;
        const ON_Plane facing = view.viewport.transform([&placed](const ON_Viewport& viewport) { return ON_Plane{placed, viewport.CameraX(), viewport.CameraY()}; })
                                    .value_or(ON_Plane{placed, ON_3dVector::XAxis, ON_3dVector::YAxis});
        return (faces ? framed(facing) : xform) * ON_Xform::DiagonalTransformation(measured ? reader.evaluation().dpi / pixels : 0.0);
    };
    const bool sizes = faces || part.frame_kind == rasm_rhino_frame_kind_sized;
    const ON_Xform sized = sizes ? scaled() : xform;
    return {
        .xform = xform,
        .sized = sized,
        .inverse = sized.Inverse(),
        .origin = placed,
        .offset = place_of(reader, part.repeat_offset) - ON_3dPoint::Origin,
        .rotation = evaluate(reader, part.repeat_rotation),
        .ahead = !sizes || !view.viewport || !view.viewport->IsPerspectiveProjection() || (view.projection.camera * placed).z < 0.0,
    };
}

auto copy_of(const Placement& placement, std::uint32_t copy) -> ON_Xform {
    const double times = copy;
    return copy == 0U ? ON_Xform::IdentityTransformation
                      : ON_Xform::TranslationTransformation(times * placement.frame.offset)
                            * ON_Xform::RotationTransformationFromAngleRadians(times * placement.frame.rotation, ON_3dVector::ZAxis, ON_3dPoint::Origin);
}

// --- [EVALUATIONS]

auto evaluation_for(List& list, unsigned int viewport, bool complete) -> Evaluation& {
    const Rows& rows = *list.rows;
    const auto found = std::ranges::find_if(list.evaluations, [viewport, complete](const Evaluation& held) { return held.viewport == viewport && held.complete == complete; });
    return found != list.evaluations.end() ? *found
                                           : list.evaluations.emplace_back(Evaluation{
                                                 .memos = std::vector<Memo>(rows.programs.size()),
                                                 .stack = std::vector<double>(std::max(rows.stack, std::size_t{1})),
                                                 .placements = std::vector<Placement>(rows.parts.size()),
                                                 .cell_inverses = std::vector<ON_Xform>(rows.parts.size(), ON_Xform::IdentityTransformation),
                                                 .built = std::vector<Primitive_cache>(rows.primitives.size()),
                                                 .tracks = decltype(Evaluation::tracks)(rows.rails.size()),
                                                 .readouts = std::vector<std::optional<Text>>(rows.parts.size()),
                                                 .viewport = viewport,
                                                 .complete = complete,
                                             });
}

auto is_animating(const List_snapshot& list, const Evaluation& evaluation, Clock::time_point now) -> bool { return now < list.settled || evaluation.fading; }

auto refresh(List& list, Evaluation& evaluation, const View& view, Clock::time_point now) -> Evaluation& {
    const Rows& rows = *list.rows;
    evaluation.dpi = view.dpi * rows.scale;
    evaluation.point_size = view.point_size;
    evaluation.dark = view.dark;
    evaluation.screen = ON_Xform::DiagonalTransformation(1.0 / evaluation.dpi, 1.0 / evaluation.dpi, 1.0) * view.device;
    const Refresh_key key{
        .values =
            {
                .lettering = {.defined = list.defined, .formatting = formatting_of(view.document), .dark = view.dark},
                .revision = list.revision,
                .tick = !evaluation.complete && is_animating(list, evaluation, now) ? now.time_since_epoch().count() : Clock::rep{},
                .sizes = {evaluation.dpi, view.point_size},
            },
        .view = {.projection = view.projection, .cells = evaluation.cell_revision},
    };
    const std::optional<Refresh_key> prior = std::exchange(evaluation.refreshed, key);
    const auto reader_at = [&](std::uint32_t part) { return Reader{list, evaluation, part}; };
    const auto resolved = [&](const Refresh_rows& due) -> Evaluation& {
        evaluation.refreshes += 1U;
        evaluation.bounds.reset();
        std::ranges::for_each(due.frames, [&](std::uint32_t part) { place(reader_at(part), view); });
        std::ranges::for_each(due.presences, [&](std::uint32_t part) { show(reader_at(part), now); });
        std::ranges::for_each(due.primitives, [&](std::uint32_t primitive) { build(reader_at(rows.owners[primitive]), primitive); });
        std::ranges::for_each(list.interaction.held(), std::bind_front(build_ghost, std::cref(list), std::ref(evaluation)));
        evaluation.at = now;
        return evaluation;
    };
    const auto revalued = [&](const Refresh_rows& due) -> Evaluation& {
        sample_values(list, evaluation, now);
        evaluation.revision += 1U;
        evaluation.fading = false;
        std::ranges::for_each(indices_of(rows.parts), [&](std::uint32_t part) {
            const rasm_rhino_style_state state = state_of(list, part, list.interaction, evaluation.components);
            const rasm_rhino_style_state held = std::exchange(evaluation.placements[part].state, state);
            std::ranges::for_each(change_of(list, part, prior && !evaluation.complete ? held : state, state, now), std::bind_front(record, std::ref(list), part));
        });
        return resolved(due);
    };
    return !prior || prior->values.lettering.defined != list.defined ? revalued(rows.defined)
           : prior->values != key.values                             ? revalued(rows.valued)
           : prior->view != key.view                                 ? resolved(rows.viewed)
                                                                     : evaluation;
}

auto fit_to_port(const List& list, Evaluation& evaluation, const Selection& selection, double dpi) -> bool {
    const std::span<const rasm_rhino_part> parts = list.rows->parts;
    const bool changed = selection.port
                             .transform([&](const ON_4iRect& port) {
                                 const ON_Xform inverse = ON_Xform::TranslationTransformation(-port.left / dpi, -port.top / dpi, 0.0);
                                 auto flat = indices_of(parts_of(list, selection)) | std::views::filter([parts](std::uint32_t part) { return is_flat(parts[part]); });
                                 return std::ranges::count_if(flat, [&](std::uint32_t part) { return std::exchange(evaluation.cell_inverses[part], inverse) != inverse; }) != 0;
                             })
                             .value_or(false);
    evaluation.cell_revision += changed ? 1U : 0U;
    return changed;
}

auto prepare(List& list, const View& view, Clock::time_point now) -> Evaluation& {
    Evaluation& evaluation = evaluation_for(list, view.serial);
    evaluation.frame.reset();
    return refresh(list, evaluation, view, now);
}

auto prepare_frame(List& list, const CRhinoDisplayPipeline& pipeline, const Selection& selection, Clock::time_point now) -> std::optional<Evaluation&> {
    return borrowed(pipeline.GetRhinoVP()).and_then([&](const CRhinoViewport& viewport) -> std::optional<Evaluation&> {
        Evaluation& evaluation = evaluation_for(list, viewport.RuntimeSerialNumber(), pipeline.RequiresCompleteDraw());
        const unsigned int serial = frame_serial(pipeline);
        const bool same_frame = evaluation.frame && evaluation.frame->serial == serial;
        const auto project = [&] { return same_frame ? std::optional{evaluation.frame->view} : view_of(pipeline); };
        const auto prepared = [&](const View& view) -> std::optional<Evaluation&> {
            const Clock::time_point at = same_frame ? evaluation.frame->at : now;
            const bool fitted = fit_to_port(list, evaluation, selection, view.dpi * list.rows->scale);
            const bool stale = !same_frame || fitted || evaluation.frame->list_revision != list.revision;
            const auto advanced = [&] -> Evaluation& {
                refresh(list, evaluation, view, at).frame = Frame{.view = view, .at = at, .list_revision = list.revision, .serial = serial};
                return evaluation;
            };
            return stale ? advanced() : evaluation;
        };
        return project().and_then(prepared);
    });
}

auto evaluate(const Reader& reader, const rasm_rhino_scalar& scalar) noexcept [[clang::nonallocating]] -> double {
    const std::span<const Program> programs{reader.rows().programs};
    const auto computed = [&] noexcept { return run(reader, scalar.program); };
    const auto chosen = [&] noexcept {
        const std::size_t last = last_of(scalar.program);
        const auto remembered = [&] noexcept {
            const std::uint64_t revision = reader.evaluation().revision;
            Memo& memo = reader.evaluation().memos[last];
            return (memo.revision == revision ? memo : memo = Memo{.value = computed(), .revision = revision}).value;
        };
        return reader.source() == Source::current && last < programs.size() && programs[last] == Program::shared ? remembered() : computed();
    };
    return scalar.program.count == 0U ? scalar.constant : chosen();
}

auto place_of(const Reader& reader, const rasm_rhino_place& place) -> ON_3dPoint { return ON_3dPoint{evaluate(reader, place.x), evaluate(reader, place.y), evaluate(reader, place.z)}; }

auto frame_at(const Reader& reader, const rasm_rhino_plane& axes, const rasm_rhino_place& origin) -> ON_Plane {
    return ON_Plane{place_of(reader, origin), std::bit_cast<ON_3dVector>(axes.xaxis), std::bit_cast<ON_3dVector>(axes.yaxis)};
}

auto motion_value_of(const Reader& reader, const rasm_rhino_motion& motion, std::size_t index, double value) -> double {
    const std::span<const rasm_rhino_scalar> spans = slice(reader.rows().scalars, motion.spans);
    const rasm_rhino_component& component = reader.rows().components[motion.components.first + index];
    return spans.size() >= (2U * index) + 2U ? std::lerp(evaluate(reader, spans[2U * index]), evaluate(reader, spans[(2U * index) + 1U]), scale_of(component).fraction_of(value)) : value;
}

auto motion_of(const Reader& reader, const rasm_rhino_motion& motion, std::span<const double> values) -> ON_Xform {
    return motion_at(reader, motion, [values](std::size_t index) { return values[index]; });
}

auto framing_of(const Reader& reader) -> ON_Xform { return framed(frame_at(reader, reader.row().frame, reader.row().origin)); }

auto color_at(const Reader& reader, rasm_rhino_range components, rasm_rhino_color color) -> ON_Color {
    const std::span<const rasm_rhino_scalar> hsva = slice(reader.rows().scalars, components);
    return hsva.empty() ? color_of(color) : [&] {
        ON_Color blended;
        blended.SetHSV(evaluate(reader, hsva[0]), evaluate(reader, hsva[1]), evaluate(reader, hsva[2]));
        blended.SetFractionalAlpha(1.0 - std::clamp(evaluate(reader, hsva[3]), 0.0, 1.0));
        return blended;
    }();
}

auto evaluation_of(List& list, const CRhinoDisplayPipeline& pipeline, Clock::time_point now) -> Evaluation& {
    const auto prepared = prepare_frame(list, pipeline, {}, now).transform([](Evaluation& held) { return std::ref(held); });
    return prepared ? prepared->get() : viewless(list, now);
}

auto viewless(List& list, Clock::time_point now) -> Evaluation& {
    return prepare(list,
        View{.projection = {.camera = ON_Xform::IdentityTransformation, .device = {}, .clip = ON_Xform::IdentityTransformation},
            .device = ON_Xform::IdentityTransformation,
            .local = ON_Xform::IdentityTransformation,
            .dpi = 1.0},
        now);
}

auto look_with(const Reader& reader, std::uint32_t style, rasm_rhino_style_state state, Clock::time_point now) -> Look {
    const rasm_rhino_style& row = style_of(reader, style);
    const rasm_rhino_transition& transition = std::span{row.states}[state].transition;
    const Look entered = resolve_look(reader, row, state);
    Look look = entry_of(reader, row, state, now).transform([&](double time) { return blend(resolve_look(reader, row, reader.list().changes[reader.part()].from), entered, time); }).value_or(entered);
    const double inactive = inactive_of(reader, row, now);
    const auto previewed = transition.seconds > 0.0 && !reader.evaluation().complete ? progress(transition, latest_of(reader), now) : std::nullopt;
    const auto tinted = [&tint = reader.list().marked[reader.part()].tint](const ON_Color& color) { return visible(color) ? tint.value_or(color) : color; };
    look.stroke = tinted(look.stroke);
    look.ink = tinted(look.ink);
    look.halo = previewed.transform([&](double time) { return mix(paint_of(reader, row.preview), look.halo, time); }).value_or(look.halo);
    look.width *= std::lerp(1.0, row.inactive_width, inactive);
    look.opacity *= presence_of(reader, row, inactive);
    return look;
}

auto readout_look_of(const Reader& reader, Clock::time_point now) -> Look {
    const rasm_rhino_style_state state = reader.placement().state;
    return look_with(reader, reader.row().readout_style, reader.list().interaction.focused == reader.part() && state == rasm_rhino_style_state_idle ? rasm_rhino_style_state_focused : state, now);
}

auto fade(Look look, double opacity) -> Look {
    look.opacity *= opacity;
    return look;
}

auto look_of(const Reader& reader, Clock::time_point now) -> Look { return look_with(reader, reader.row().style, reader.placement().state, now); }

auto style_look_of(const List_snapshot& list, Evaluation& evaluation, std::uint32_t style, rasm_rhino_style_state state) -> Look {
    const Reader reader{list, evaluation, 0U};
    return resolve_look(reader, style_of(reader, style), state);
}

}
