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
#include <iterator>
#include <limits>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/formats.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/rulers.hpp"
#include "rhino/interactive/scene/screens.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.h"
#include "rhino/viewport/displays.hpp"

namespace rhino::interactive::scene {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto skip = [] static noexcept {};

// --- [MODELS] --------------------------------------------------------------------------

struct Step {
    rhino_operation_kind kind;
    Operand operand;
    auto (*run)(const Reader& reader, std::span<double> stack, std::size_t top, const rhino_operation& operation) noexcept [[clang::nonallocating]] -> std::size_t;
};

struct Motion_frame {
    std::reference_wrapper<const Reader> reader;
    std::reference_wrapper<const rhino_motion> motion;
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
        const std::array travelled{motion_value_of(reader, motion, 0U, values[0])};
        sample(reader, motion.get().rail, travelled, points, tangents);
        const auto turned = [&] {
            ON_Xform rotation;
            rotation.Rotation(plane.xaxis, tangents[0], plane.origin);
            return rotation;
        };
        const bool follows = magic_enum::enum_flags_test(motion.get().flags, rhino_motion_flags_follows_tangent) && tangents[0].IsNotZero();
        return ON_Xform::TranslationTransformation(points[0] - plane.origin) * (follows ? turned() : ON_Xform::IdentityTransformation);
    }

    auto raised() const -> ON_Xform {
        const ON_Plane station = station_of(reader, motion);
        const bool follows = magic_enum::enum_flags_test(motion.get().flags, rhino_motion_flags_follows_tangent);
        return ON_Xform::TranslationTransformation(motion_value_of(reader, motion, 0U, values[0]) * station.zaxis)
               * (follows ? ON_Xform{station.origin, station.xaxis, station.yaxis, station.zaxis} : ON_Xform::IdentityTransformation);
    }
};

struct Motion_row {
    rhino_motion_kind kind;
    auto (Motion_frame::*moved)() const -> ON_Xform;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SCALARS]

auto along(const ON_Xform& xform, const std::array<double, coordinates>& point, std::size_t axis) noexcept [[clang::nonallocating]] -> double {
    const auto rows = std::bit_cast<std::array<std::array<double, 4>, 4>>(xform.m_xform);
    const auto row = [&rows, &point](std::size_t index) noexcept {
        const auto [first, second, third, offset] = rows[index];
        return (first * point[0]) + (second * point[1]) + (third * point[2]) + offset;
    };
    return row(axis) / row(coordinates);
}

template <auto Operand>
auto push(const Reader& reader, std::span<double> stack, std::size_t top, const rhino_operation& operation) noexcept [[clang::nonallocating]] -> std::size_t {
    stack[top] = Operand(reader, operation);
    return top + 1U;
}

template <auto Combine>
auto fold(const Reader&, std::span<double> stack, std::size_t top, const rhino_operation&) noexcept [[clang::nonallocating]] -> std::size_t {
    stack[top - 2U] = static_cast<double>(Combine(stack[top - 2U], stack[top - 1U]));
    return top - 1U;
}

auto point_at(const Reader& reader, const rhino_operation& operation) noexcept [[clang::nonallocating]] -> double { return reader.evaluation().placements[operation.component].frame.point; }

auto proximity(const Reader& reader, std::span<double> stack, std::size_t top, const rhino_operation& operation) noexcept [[clang::nonallocating]] -> std::size_t {
    const auto& evaluation = reader.evaluation();
    const auto& pointer = reader.list().interaction.pointer;
    const auto& frame = evaluation.placements[operation.component].frame;
    const std::size_t first = top - operation.second;
    const auto distance = [&] noexcept {
        const auto placed = [&] noexcept {
            const std::array offset{stack[first], stack[first + 1U], stack[first + 2U]};
            return std::array{along(frame.sized, offset, 0U), along(frame.sized, offset, 1U), along(frame.sized, offset, 2U)};
        };
        const auto at = operation.second == 0U ? std::bit_cast<std::array<double, coordinates>>(frame.origin) : placed();
        return std::hypot(along(evaluation.screen, at, 0U) - pointer->x / evaluation.dpi, along(evaluation.screen, at, 1U) - pointer->y / evaluation.dpi);
    };
    stack[first] = pointer ? distance() : std::numeric_limits<double>::max();
    return first + 1U;
}

auto in_group(const Rows& rows, std::uint32_t group, std::optional<std::uint32_t> part) noexcept [[clang::nonallocating]] -> bool { return part && rows.parts[*part].group == group; }

auto in_state(const Reader& reader, const rhino_operation& operation) noexcept [[clang::nonallocating]] -> double {
    const auto state = reader.evaluation().placements[operation.component].state;
    const auto group = reader.rows().parts[operation.component].group;
    const auto& interaction = reader.list().interaction;
    return operation.second == 0U ? static_cast<double>(state)
                                  : static_cast<double>(operation.second == 1U + rhino_style_state_hover     ? in_group(reader.rows(), group, interaction.hovered)
                                                        : operation.second == 1U + rhino_style_state_focused ? in_group(reader.rows(), group, interaction.focused)
                                                                                                             : operation.second == 1U + std::to_underlying(state));
}

auto placed_axis(const Reader& reader, const rhino_operation& operation) noexcept [[clang::nonallocating]] -> double {
    return along(reader.placement().frame.inverse, std::bit_cast<std::array<double, coordinates>>(reader.evaluation().placements[operation.component].frame.origin), operation.axis);
}

auto state_weight(const Reader& reader, const rhino_operation& operation) noexcept [[clang::nonallocating]] -> double {
    const Placement& part = reader.evaluation().placements[operation.component];
    const auto weight = [&](rhino_style_state state) { return (operation.second & (1U << std::to_underlying(state))) != 0U ? 1.0 : 0.0; };
    return (1.0 - part.entry) * weight(part.previous_state) + part.entry * weight(part.state);
}

auto screen_axis(const Reader& reader, const rhino_operation& operation) noexcept [[clang::nonallocating]] -> double {
    const auto& evaluation = reader.evaluation();
    const auto& frame = reader.placement().frame;
    const double depth = along(evaluation.screen, std::bit_cast<std::array<double, coordinates>>(frame.origin), 2U);
    const std::array point{operation.constant, operation.ordinate, depth};
    return along(frame.inverse, {along(evaluation.unproject, point, 0U), along(evaluation.unproject, point, 1U), along(evaluation.unproject, point, 2U)}, operation.axis);
}

constexpr std::array steps{
    Step{.kind = rhino_operation_kind_constant, .operand = Operand::leaf, .run = &push<[](const Reader&, const rhino_operation& operation) static noexcept { return operation.constant; }>},
    Step{
        .kind = rhino_operation_kind_component,
        .operand = Operand::component,
        .run = &push<[](const Reader& reader, const rhino_operation& operation) static noexcept { return reader.value(operation.component); }>
    },
    Step{
        .kind = rhino_operation_kind_initial,
        .operand = Operand::component,
        .run = &push<[](const Reader& reader, const rhino_operation& operation) static noexcept { return reader.list().values[operation.component].initial; }>
    },
    Step{
        .kind = rhino_operation_kind_requested,
        .operand = Operand::component,
        .run = &push<[](const Reader& reader, const rhino_operation& operation) static noexcept { return reader.list().values[operation.component].requested; }>
    },
    Step{.kind = rhino_operation_kind_placed, .operand = Operand::placed, .run = &push<placed_axis>},
    Step{.kind = rhino_operation_kind_point_at, .operand = Operand::placed, .run = &push<point_at>},
    Step{.kind = rhino_operation_kind_state, .operand = Operand::part, .run = &push<in_state>},
    Step{
        .kind = rhino_operation_kind_seen,
        .operand = Operand::part,
        .run = &push<[](const Reader& reader, const rhino_operation& operation) static noexcept { return reader.evaluation().placements[operation.component].seen ? 1.0 : 0.0; }>
    },
    Step{.kind = rhino_operation_kind_modifier, .operand = Operand::leaf, .run = &push<[](const Reader& reader, const rhino_operation& operation) static noexcept {
             return operation.component != 0U && (reader.list().interaction.modifiers & operation.component) == operation.component ? 1.0 : 0.0;
         }>},
    Step{.kind = rhino_operation_kind_point_size, .operand = Operand::leaf, .run = &push<[](const Reader& reader, const rhino_operation&) static noexcept { return reader.evaluation().point_size; }>},
    Step{.kind = rhino_operation_kind_add, .operand = Operand::binary, .run = &fold<std::plus{}>},
    Step{.kind = rhino_operation_kind_subtract, .operand = Operand::binary, .run = &fold<std::minus{}>},
    Step{.kind = rhino_operation_kind_multiply, .operand = Operand::binary, .run = &fold<std::multiplies{}>},
    Step{.kind = rhino_operation_kind_divide, .operand = Operand::binary, .run = &fold<std::divides{}>},
    Step{.kind = rhino_operation_kind_power, .operand = Operand::binary, .run = &fold<[](double left, double right) static noexcept { return std::pow(left, right); }>},
    Step{.kind = rhino_operation_kind_logarithm, .operand = Operand::binary, .run = &fold<[](double left, double right) static noexcept { return std::log(left) / std::log(right); }>},
    Step{.kind = rhino_operation_kind_minimum, .operand = Operand::binary, .run = &fold<[](double left, double right) static noexcept { return std::fmin(left, right); }>},
    Step{.kind = rhino_operation_kind_maximum, .operand = Operand::binary, .run = &fold<[](double left, double right) static noexcept { return std::fmax(left, right); }>},
    Step{.kind = rhino_operation_kind_less, .operand = Operand::binary, .run = &fold<std::less{}>},
    Step{.kind = rhino_operation_kind_equal, .operand = Operand::binary, .run = &fold<equal>},
    Step{.kind = rhino_operation_kind_cosine, .operand = Operand::binary, .run = &fold<[](double left, double right) static noexcept { return left * std::cos(right); }>},
    Step{.kind = rhino_operation_kind_sine, .operand = Operand::binary, .run = &fold<[](double left, double right) static noexcept { return left * std::sin(right); }>},
    Step{.kind = rhino_operation_kind_arctangent, .operand = Operand::binary, .run = &fold<[](double left, double right) static noexcept { return std::atan2(left, right); }>},
    Step{.kind = rhino_operation_kind_screen, .operand = Operand::leaf, .run = &push<screen_axis>},
    Step{.kind = rhino_operation_kind_proximity, .operand = Operand::placed, .run = &proximity},
    Step{
        .kind = rhino_operation_kind_taken,
        .operand = Operand::part,
        .run = &push<[](const Reader& reader, const rhino_operation& operation) static noexcept { return reader.evaluation().placements[operation.component].second ? 1.0 : 0.0; }>
    },
    Step{.kind = rhino_operation_kind_projected, .operand = Operand::placed, .run = &push<[](const Reader& reader, const rhino_operation& operation) static noexcept {
             const Evaluation& evaluation = reader.evaluation();
             const Part_frame& frame = evaluation.placements[operation.component].frame;
             return along(evaluation.screen, std::bit_cast<std::array<double, coordinates>>(frame.origin), operation.axis);
         }>},
    Step{.kind = rhino_operation_kind_viewport_point, .operand = Operand::leaf, .run = &push<[](const Reader& reader, const rhino_operation& operation) static noexcept {
             const Evaluation& evaluation = reader.evaluation();
             const ON_4iRect& port = evaluation.port;
             const auto [first, last] = operation.axis == 0U ? std::minmax(port.left, port.right) : std::minmax(port.top, port.bottom);
             return std::lerp(static_cast<double>(first), static_cast<double>(last), operation.constant) / evaluation.dpi;
         }>},
    Step{.kind = rhino_operation_kind_state_weight, .operand = Operand::part, .run = &push<state_weight>}
};
static_assert(indexed(steps, &Step::kind));

auto run(const Reader& reader, rhino_range program) noexcept [[clang::nonallocating]] -> double {
    const std::span<double> stack{reader.evaluation().stack};
    const std::size_t depth = std::ranges::fold_left(slice(reader.rows().operations, program), std::size_t{0}, [&reader, stack](std::size_t top, const rhino_operation& operation) noexcept {
        return steps[std::to_underlying(operation.kind)].run(reader, stack, top, operation);
    });
    return stack[depth - 1U];
}

// --- [TIMES]

auto latest_of(const Reader& reader) -> Clock::time_point {
    return std::ranges::fold_left(reader.rows().facts[reader.part()].reads | std::views::transform([&reader](std::uint32_t component) { return reader.list().values[component].changed; }),
        Clock::time_point{},
        std::ranges::max);
}

// --- [PAINTS]

using std::lerp;

auto lerp(const ON_Color& from, const ON_Color& to, double time) -> ON_Color {
    ON_4fColor blended{from};
    blended.BlendTo(static_cast<float>(time), ON_4fColor{to});
    return static_cast<ON_Color>(blended);
}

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

// --- [LOOKS]

auto style_fields(const Reader& reader, const rhino_style& row, rhino_style_state state, std::optional<double> entry) {
    return [&reader, states = std::span{row.states}, state, entry](auto member) {
        const values::Overloaded resolve{
            [&reader](const rhino_scalar& value) { return evaluate(reader, value); }, [&reader](const rhino_paint& paint) { return paint_of(reader, paint); }, [](double value) static { return value; }
        };
        const auto current = resolve(std::invoke(member, states[state]));
        return entry ? lerp(resolve(std::invoke(member, states[reader.list().changes[reader.part()].from])), current, *entry) : current;
    };
}

auto resolve_look(const Reader& reader, const rhino_style& row, rhino_style_state state, std::optional<double> entry = std::nullopt) -> Look {
    const auto field = style_fields(reader, row, state, entry);
    const auto corner = [&field](std::size_t at) { return field([at](const rhino_state_style& styled) { return static_cast<double>(std::span{styled.corners}[at]); }); };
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
        .dash_on = field(&rhino_state_style::dash_on),
        .dash_off = field(&rhino_state_style::dash_off)
    };
}

auto facing(const Reader& reader, const rhino_style& row) -> double {
    const std::span<const rhino_motion> motions = drag_slice(reader.rows(), reader.part(), reader.rows().motions, &rhino_drag::motions);
    const std::uint32_t axes = motions.empty() ? 0U : motions.front().axes;
    const bool single = std::has_single_bit(axes);
    const auto band = std::bit_cast<ON_Interval>(row.fade);
    const bool fades = band.IsIncreasing() && axes != 0U && axes != (1U << coordinates) - 1U && !rides(motions.front());
    return (fades ? values::borrowed<const CRhinoViewport>(CRhinoViewport::FromRuntimeSerialNumber(reader.evaluation().viewport)) : std::nullopt)
        .transform([&](const CRhinoViewport& viewport) {
            const ON_Plane plane = frame_of(motions.front().plane);
            const ON_Plane frame = frame_of(reader.row().frame);
            const ON_3dVector axis = std::array{plane.xaxis, plane.yaxis, plane.zaxis}[static_cast<std::size_t>(single ? std::countr_zero(axes) : std::countr_one(axes))];
            ON_3dVector direction = reader.placement().frame.xform * ON_3dVector{axis * frame.xaxis, axis * frame.yaxis, axis * frame.zaxis};
            const double measure = direction.Unitize() ? std::fabs(direction * viewport.VP().CameraZ()) : 1.0;
            return band.ClampedNormalizedParameterAt(single && motions.front().kind != rhino_motion_kind_rotate ? 1.0 - measure : measure);
        })
        .value_or(1.0);
}

auto distance_to(const Reader& reader, const ON_2dPoint& pointer) -> double {
    const Evaluation& evaluation = reader.evaluation();
    return ON_2dPoint{evaluation.screen * reader.placement().frame.origin}.DistanceTo((1.0 / evaluation.dpi) * pointer);
}

auto nearness_of(const Reader& reader, ON_Interval approach) -> double {
    return reader.list()
        .interaction.pointer
        .transform([&](const ON_2dPoint& pointer) {
            const double distance = distance_to(reader, pointer);
            return distance >= approach[1] ? 0.0 : distance <= approach[0] ? 1.0 : 1.0 - approach.NormalizedParameterAt(distance);
        })
        .value_or(0.0);
}

auto revealed_of(const Reader& reader, const rhino_style& row) -> double {
    const std::uint32_t group = reader.row().group;
    switch (row.reveal) {
    case rhino_reveal_always:
        return 1.0;
    case rhino_reveal_engaged:
        return engaged(reader) ? 1.0 : 0.0;
    case rhino_reveal_held:
        return reader.list().interaction.held().transform([&reader, group](std::uint32_t held) { return reader.rows().parts[held].group == group; }).value_or(false) ? 1.0 : 0.0;
    case rhino_reveal_near:
        return engaged(reader) ? 1.0 : nearness_of(reader, std::bit_cast<ON_Interval>(row.approach));
    }
    __builtin_verbose_trap("scene", "reveal outside rhino_reveal");
}

auto entry_of(const Reader& reader, const rhino_style& row, rhino_style_state state, Clock::time_point now) -> std::optional<double> {
    const Change& change = reader.list().changes[reader.part()];
    return !reader.evaluation().complete && change.to == state ? progress(std::span{row.states}[state].transition, spans_of(reader.rows(), row).states[state], change.at, now) : std::nullopt;
}

auto inactive_of(const Reader& reader, const rhino_style& row, Clock::time_point now) -> double {
    return reader.list()
        .interaction.held()
        .transform([&](std::uint32_t held) {
            const Rows& rows = reader.rows();
            const bool spared = rows.parts[held].group == reader.row().group
                                || std::ranges::any_of(rows.facts[reader.part()].reads, [&](std::uint32_t component) { return std::ranges::binary_search(rows.facts[held].writes, component); });
            return spared ? 0.0 : reader.evaluation().complete ? 1.0
                            : progress(std::span{row.states}[rhino_style_state_pressed].transition, spans_of(rows, row).states[rhino_style_state_pressed], reader.list().changes[held].at, now).value_or(1.0);
        })
        .value_or(0.0);
}

auto presence_of(const Reader& reader, const rhino_style& row, double inactive) -> double { return reader.placement().shown * facing(reader, row) * std::lerp(1.0, row.inactive_opacity, inactive); }

auto leaving_of(const Reader& reader, const rhino_style& row, Clock::time_point now) -> double {
    return reader.list().left.transform([&](Clock::time_point left) { return progress(row.leave, spans_of(reader.rows(), row).leave, left, now).transform([](double time) static { return 1.0 - time; }).value_or(0.0); }).value_or(1.0);
}

auto opacity_of(const Reader& reader, Clock::time_point now) -> double {
    const rhino_style& row = style_of(reader, reader.row().style);
    const rhino_style_state state = reader.placement().state;
    const auto field = style_fields(reader, row, state, entry_of(reader, row, state, now));
    return field(&rhino_state_style::opacity) * presence_of(reader, row, inactive_of(reader, row, now));
}

// --- [VIEWS]

auto ground_of(const CDisplayPipelineAttributes& attributes, std::optional<const CRhinoView&> view) -> ON_Color {
    const auto corners = [&attributes] { return lerp(lerp(attributes.m_GradTopLeft, attributes.m_GradTopRight, 0.5), lerp(attributes.m_GradBotLeft, attributes.m_GradBotRight, 0.5), 0.5); };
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

constexpr std::array motion_rows{
    Motion_row{.kind = rhino_motion_kind_translate, .moved = &Motion_frame::translated},
    Motion_row{.kind = rhino_motion_kind_rotate, .moved = &Motion_frame::rotated},
    Motion_row{.kind = rhino_motion_kind_scale, .moved = &Motion_frame::scaled},
    Motion_row{.kind = rhino_motion_kind_along, .moved = &Motion_frame::carried},
    Motion_row{.kind = rhino_motion_kind_outward, .moved = &Motion_frame::raised}
};
static_assert(indexed(motion_rows, &Motion_row::kind));

auto motion_at(const Reader& reader, const rhino_motion& motion, std::invocable<std::size_t> auto value_at) -> ON_Xform {
    const ON_Plane plane = frame_at(reader, motion.plane, motion.origin);
    const auto by_kind = [&] {
        const auto value = [&value_at, last = std::size_t{motion.components.count} - 1U](std::size_t index) { return value_at(std::min(index, last)); };
        return std::invoke(motion_rows[std::to_underlying(motion.kind)].moved, Motion_frame{.reader = reader, .motion = motion, .plane = plane, .values = {value(0U), value(1U), value(2U)}});
    };
    return moves_plane(motion) ? ON_Xform::RotationTransformation(plane, plane_at(value_at)) : by_kind();
}

auto framed(const ON_Plane& plane) -> ON_Xform { return ON_Xform{plane.origin, plane.xaxis, plane.yaxis, plane.zaxis}; }

auto place(const Reader& reader, const View& view) -> void {
    Part_frame& frame = reader.evaluation().placements[reader.part()].frame;
    frame.inverse = ON_Xform::IdentityTransformation;
    frame = part_frame_of(reader, view);
}

auto show(const Reader& reader, const View& view, Clock::time_point now) -> void {
    const rhino_part& part = reader.row();
    const List_snapshot& list = reader.list();
    Evaluation& evaluation = reader.evaluation();
    Placement& placement = evaluation.placements[reader.part()];
    const bool authored = belongs_to(part, view.id);
    const double revealed = !authored || evaluation.placements[part.group].crowded ? 0.0 : revealed_of(reader, style_of(reader, part.style));
    const double target = revealed > 0.0 ? revealed * std::fmin(std::fmax(evaluate(reader, part.shown), 0.0), 1.0) : 0.0;
    const double seconds = spans_of(reader.rows(), style_of(reader, part.style)).states[placement.state];
    const double step =
        seconds > 0.0 && !evaluation.complete ? Clock::elapsed(std::max({evaluation.at, list.changes[reader.part()].at, latest_of(reader)}), now) / seconds : std::numeric_limits<double>::infinity();
    const double copies = std::round(evaluate(reader, part.repeat));
    placement.shown += std::clamp(target - placement.shown, -step, step);
    placement.copies = copies > 1.0 && copies <= std::numeric_limits<std::uint32_t>::max() ? static_cast<std::uint32_t>(copies) : 1U;
    placement.visible =
        authored && placement.frame.ahead && placement.shown > 0.0 && !list.marked[reader.part()].hidden && !magic_enum::enum_flags_test(reader.rows().presence, rhino_presence_flags_hidden);
    placement.opacity = placement.visible ? opacity_of(reader, now) : 0.0;
    evaluation.fading = evaluation.fading || !identical(placement.shown, target);
}

// --- [CROWDING]

auto crowd(const List& list, Evaluation& evaluation, const View& view) -> void {
    constexpr double apart = 15.0;

    struct Standing {
        bool waits;
        std::uint32_t rank;
        double depth;
        std::uint32_t part;
        ON_2dPoint at;
    };

    const Rows& rows = *list.rows;
    auto standings = rows.ranked | std::views::transform([&](std::uint32_t part) { return Reader{list, evaluation, part}; }) | std::views::filter([&view](const Reader& reader) {
        return belongs_to(reader.row(), view.id) && evaluate(reader, reader.row().shown) > 0.0;
    }) | std::views::transform([&evaluation](const Reader& reader) {
        const ON_3dPoint seen = evaluation.screen * reader.placement().frame.origin;
        return Standing{.waits = !engaged(reader), .rank = reader.row().rank, .depth = seen.z, .part = reader.part(), .at = ON_2dPoint{seen}};
    }) | std::ranges::to<std::vector>();
    std::ranges::sort(standings, {}, [](const Standing& held) { return std::tuple{held.waits, held.rank, held.depth, held.part}; });
    std::ranges::for_each(std::views::indices(standings.size()), [&](std::size_t index) {
        const Standing& held = standings[index];
        const bool crossed =
            std::ranges::any_of(std::span{standings}.first(index), [&](const Standing& stronger) { return !evaluation.placements[stronger.part].crowded && stronger.at.DistanceTo(held.at) < apart; });
        evaluation.placements[held.part].crowded = held.waits && (crossed || (held.rank > 1U && faces_eye(Reader{list, evaluation, held.part})));
    });
}

// --- [REFRESHING]

auto sample_values(List& list, Evaluation& evaluation, Clock::time_point now) -> void {
    const auto timed_alike = [](const Value& left, const Value& right) static {
        return (left.duration == 0.0 && right.duration == 0.0) || (identical(left.duration, right.duration) && left.changed == right.changed && identical(left.transition, right.transition));
    };
    const auto sampled = [&](std::span<const Value> alike) {
        const Value& first = alike.front();
        const auto time = evaluation.complete ? std::nullopt : progress(first.transition, first.duration, first.changed, now);
        evaluation.components.append_range(alike | std::views::transform([time](const Value& value) {
            return time ? std::lerp(value.from, value.requested, *time) : value.duration > 0.0 ? value.requested : value.current;
        }));
    };
    evaluation.components.clear();
    std::ranges::for_each(std::span<const Value>{list.values} | std::views::chunk_by(timed_alike), sampled);
    evaluation.sampled_revision = list.revision;
    const auto published = evaluation.complete ? std::span<Value>{} : std::span{list.values};
    std::ranges::copy_n(evaluation.components.begin(), std::ssize(published), (published | std::views::transform(&Value::current)).begin());
}

auto build_ghost(const List& list, Evaluation& evaluation, std::uint32_t held) -> void {
    const Reader ghost{list, evaluation, held, Source::initial};
    const rhino_range ghosted = style_of(ghost, ghost.row().style).ghosted_opacity > 0.0 ? ghost.row().primitives : rhino_range{};
    evaluation.ghosted.resize(ghosted.count);
    std::ranges::for_each(indices_of(ghosted), [&ghost](std::uint32_t primitive) { build(ghost, primitive); });
}

auto resolve(const List& list, Evaluation& evaluation, const View& view, const Refresh_rows& due, Clock::time_point now) -> Evaluation& {
    const Rows& rows = *list.rows;
    const auto reader_at = [&](std::uint32_t part) { return Reader{list, evaluation, part}; };
    evaluation.refreshes += 1U;
    evaluation.bounds.reset();
    std::ranges::for_each(due.frames, [&](std::uint32_t part) { place(reader_at(part), view); });
    crowd(list, evaluation, view);
    std::ranges::for_each(due.presences, [&](std::uint32_t part) { show(reader_at(part), view, now); });
    std::ranges::for_each(due.primitives, [&](std::uint32_t primitive) { build(reader_at(rows.owners[primitive]), primitive); });
    std::ranges::for_each(list.interaction.held(), std::bind_front(build_ghost, std::cref(list), std::ref(evaluation)));
    evaluation.at = now;
    return evaluation;
}

}

// --- [REVEALS]

auto engaged(const Reader& reader) -> bool {
    const Rows& rows = reader.rows();
    const Interaction& interaction = reader.list().interaction;
    const std::uint32_t group = reader.row().group;
    return std::ranges::any_of(std::array{interaction.hovered, interaction.held(), interaction.focused}, std::bind_front(in_group, std::cref(rows), group));
}

auto approached(const List_snapshot& list, Evaluation& evaluation, const ON_2dPoint& pointer) -> bool {
    return list.rows->tracks_pointer || std::ranges::any_of(list.rows->nearby, [&](std::uint32_t part) {
        const Reader reader{list, evaluation, part};
        const rhino_style& row = style_of(reader, reader.row().style);
        return row.reveal == rhino_reveal_near && distance_to(reader, pointer) < row.approach.t1;
    });
}

auto faces_eye(const Reader& reader) -> bool {
    constexpr double seen = 0.2;
    const std::span<const rhino_motion> motions = drag_slice(reader.rows(), reader.part(), reader.rows().motions, &rhino_drag::motions);
    const auto turning_along = [&](const rhino_motion& motion) -> std::optional<ON_3dVector> {
        ON_Arc arc;
        return track_of(reader, motion.rail).and_then([&arc](const Track& track) { return track.curve->IsArc(nullptr, &arc) ? std::optional{arc.plane.zaxis} : std::nullopt; });
    };
    const auto axis_of = [&](const rhino_motion& motion) {
        const ON_Plane plane = motion.kind == rhino_motion_kind_outward ? station_of(reader, motion) : frame_of(motion.plane);
        return std::has_single_bit(motion.axes) ? std::optional{std::array{plane.xaxis, plane.yaxis, plane.zaxis}[static_cast<std::size_t>(std::countr_zero(motion.axes))]} : std::nullopt;
    };
    const auto along_sight = [&](const ON_3dVector& axis) {
        return values::borrowed<const CRhinoViewport>(CRhinoViewport::FromRuntimeSerialNumber(reader.evaluation().viewport)).transform([&](const CRhinoViewport& viewport) {
            const ON_Viewport& view = viewport.VP();
            const ON_3dVector sight = view.IsPerspectiveProjection() ? reader.placement().frame.origin - view.CameraLocation() : view.CameraZ();
            return std::fabs(axis.UnitVector() * sight.UnitVector());
        });
    };
    const auto hidden = [&](const rhino_motion& motion) {
        const bool turns = motion.kind == rhino_motion_kind_rotate || motion.kind == rhino_motion_kind_along;
        return (motion.kind == rhino_motion_kind_along ? turning_along(motion) : axis_of(motion))
            .and_then(along_sight)
            .transform([turns](double along) { return turns ? along < seen : along > std::sqrt(1.0 - (seen * seen)); })
            .value_or(false);
    };
    return motions.size() == 1U && hidden(motions.front());
}

// --- [STATES]

auto operand_of(rhino_operation_kind kind) noexcept -> Operand { return steps[std::to_underlying(kind)].operand; }

auto is_disabled(const List_snapshot& list, std::uint32_t part) -> bool {
    const Rows& rows = *list.rows;
    const auto held = [&list, &rows](
                          std::uint32_t index) { return magic_enum::enum_flags_test(rows.parts[index].flags, rhino_part_flags_disabled) || rows.facts[index].locked || list.marked[index].locked; };
    return magic_enum::enum_flags_test(rows.presence, rhino_presence_flags_disabled) || held(part) || held(rows.parts[part].group);
}

auto state_of(const List_snapshot& list, std::uint32_t part, const Interaction& interaction, std::span<const double> values) -> rhino_style_state {
    const Rows& rows = *list.rows;
    const std::uint32_t group = rows.parts[part].group;
    const auto selected = [&list, &rows, values](std::uint32_t index) {
        const rhino_input& input = rows.parts[index].input;
        return list.marked[index].selected || (input.kind == rhino_input_kind_choose && equal(values.empty() ? list.values[input.component].current : values[input.component], input.choice));
    };
    const bool faulted = interaction.pressed.transform([](const Press& press) { return press.faulted; }).value_or(false);
    return is_disabled(list, part)                      ? rhino_style_state_disabled
           : in_group(rows, group, interaction.held())  ? (faulted ? rhino_style_state_faulted : rhino_style_state_pressed)
           : selected(part) || selected(group)          ? rhino_style_state_selected
           : in_group(rows, group, interaction.hovered) ? rhino_style_state_hover
                                                        : rhino_style_state_idle;
}

auto change_of(const List_snapshot& list, std::uint32_t part, rhino_style_state from, rhino_style_state to, Clock::time_point now) -> std::optional<Change> {
    return from != to && list.changes[part].to != to ? std::optional{Change{.at = now, .from = from, .to = to}} : std::nullopt;
}

auto record(List& list, std::uint32_t part, const Change& change) -> void {
    list.changes[part] = change;
    list.settled = std::max(list.settled, Clock::after(change.at, list.rows->longest_transition));
}

// --- [PROJECTIONS]

auto view_of(const CRhinoDisplayPipeline& pipeline) -> std::optional<View> {
    const CRhinoViewport* const rhino = pipeline.GetRhinoVP();
    const CDisplayPipelineAttributes* const attributes = pipeline.DisplayAttrs();
    const ON_Viewport& viewport = pipeline.VP();
    ON_Xform camera;
    ON_Xform device;
    ON_Xform local;
    ON_4iRect port{};
    const bool known = attributes != nullptr && viewport.GetXform(ON::world_cs, ON::camera_cs, camera) && viewport.GetXform(ON::world_cs, ON::screen_cs, device)
                       && viewport.GetXform(ON::screen_cs, ON::world_cs, local) && viewport.GetScreenPort(&port.left, &port.right, &port.bottom, &port.top);
    const auto projected = [&] {
        const auto rows = std::bit_cast<std::array<std::array<double, 4>, 4>>(device.m_xform);
        return Projection{.camera = camera, .device = {rows[0], rows[1], rows[3]}, .clip = viewport.ClipModXform()};
    };
    const auto seen = [&] {
        return View{
            .viewport = viewport,
            .document = values::borrowed<const CRhinoDoc>(pipeline.GeometrySource()),
            .id = rhino ? rhino->ViewportId() : ON_nil_uuid,
            .projection = projected(),
            .device = device,
            .local = local,
            .port = port,
            .dpi = dpi_of(pipeline),
            .point_size = static_cast<double>(attributes->m_nPointSize),
            .serial = rhino ? rhino->RuntimeSerialNumber() : 0U,
            .dark = dark_of(ground_of(*attributes, values::borrowed<const CRhinoView>(pipeline.GetRhinoView())))
        };
    };
    return known ? std::optional{seen()} : std::nullopt;
}

auto part_frame_of(const Reader& reader, const View& view) -> Part_frame {
    const rhino_part& part = reader.row();
    const ON_Plane frame = frame_at(reader, part.frame, part.origin);
    const ON_Xform moved = std::ranges::fold_left(slice(reader.rows().motions, part.motions) | std::views::transform([&reader](const rhino_motion& motion) {
        return motion_at(reader, motion, [&reader, first = motion.components.first](std::size_t index) { return reader.value(first + static_cast<std::uint32_t>(index)); });
    }),
        ON_Xform::IdentityTransformation,
        std::multiplies{});
    const ON_Xform xform = moved * framed(frame);
    const ON_3dPoint placed = moved * frame.origin;
    const bool faces = part.frame_kind == rhino_frame_kind_facing;
    double pixels = 0.0;
    const bool measured = view.viewport && view.viewport->GetWorldToScreenScale(placed, &pixels) && pixels > 0.0;
    const double point = measured ? reader.evaluation().dpi / pixels : 0.0;
    const auto scaled = [&] {
        const ON_Plane facing = view.viewport.transform([&placed](const ON_Viewport& viewport) { return ON_Plane{placed, viewport.CameraX(), viewport.CameraY()}; })
                                    .value_or(ON_Plane{placed, ON_3dVector::XAxis, ON_3dVector::YAxis});
        return (faces ? framed(facing) : xform) * ON_Xform::DiagonalTransformation(point);
    };
    const bool sizes = faces || part.frame_kind == rhino_frame_kind_sized;
    const ON_Xform sized = sizes ? scaled() : xform;
    return {
        .xform = xform,
        .sized = sized,
        .inverse = sized.Inverse(),
        .origin = placed,
        .offset = place_of(reader, part.repeat_offset) - ON_3dPoint::Origin,
        .rotation = evaluate(reader, part.repeat_rotation),
        .point = point,
        .ahead = !sizes || !view.viewport || !view.viewport->IsPerspectiveProjection() || (view.projection.camera * placed).z < 0.0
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
                                                 .built = std::vector<Primitive_cache>(rows.primitives.size()),
                                                 .tracks = decltype(Evaluation::tracks)(rows.rails.size()),
                                                 .readouts = std::vector<std::optional<Text>>(rows.parts.size()),
                                                 .viewport = viewport,
                                                 .complete = complete
                                             });
}

auto is_animating(const List_snapshot& list, const Evaluation& evaluation, Clock::time_point now) -> bool { return now < list.settled || evaluation.fading; }

auto refresh(List& list, Evaluation& evaluation, const View& view, Clock::time_point now) -> Evaluation& {
    const Rows& rows = *list.rows;
    evaluation.dpi = view.dpi * rows.scale;
    evaluation.point_size = view.point_size;
    evaluation.dark = view.dark;
    evaluation.port = view.port;
    evaluation.unproject =
        view.local
        * ON_Xform::TranslationTransformation(ON_3dVector{static_cast<double>(std::min(view.port.left, view.port.right)), static_cast<double>(std::min(view.port.top, view.port.bottom)), 0.0})
        * ON_Xform::DiagonalTransformation(std::abs(view.port.Width()), std::abs(view.port.Height()), 1.0);
    evaluation.screen = ON_Xform::DiagonalTransformation(1.0 / evaluation.dpi, 1.0 / evaluation.dpi, 1.0) * view.device;
    const Refresh_key key{
        .values =
            {.lettering = {.defined = list.defined, .formatting = formatting_of(view.document), .dark = view.dark},
                .revision = list.revision,
                .tick = !evaluation.complete && is_animating(list, evaluation, now) ? now.time_since_epoch().count() : Clock::rep{},
                .sizes = {evaluation.dpi, view.point_size}},
        .view = view.projection,
        .port = view.port
    };
    const std::optional<Refresh_key> prior = std::exchange(evaluation.refreshed, key);
    const auto resolved = [&](const Refresh_rows& due) -> Evaluation& { return resolve(list, evaluation, view, due, now); };
    const auto revalued = [&](const Refresh_rows& due) -> Evaluation& {
        sample_values(list, evaluation, now);
        evaluation.revision += 1U;
        evaluation.fading = false;
        std::ranges::for_each(indices_of(rows.parts), [&](std::uint32_t part) {
            const rhino_style_state state = state_of(list, part, list.interaction, evaluation.components);
            Placement& placed = evaluation.placements[part];
            const rhino_style_state held = std::exchange(placed.state, state);
            std::ranges::for_each(change_of(list, part, prior && !evaluation.complete ? held : state, state, now), std::bind_front(record, std::ref(list), part));
            const Reader reader{list, evaluation, part};
            placed.previous_state = list.changes[part].from;
            placed.entry = entry_of(reader, style_of(reader, rows.parts[part].style), state, now).value_or(1.0);
        });
        return resolved(due);
    };
    return !prior || prior->values.lettering.defined != list.defined ? revalued(rows.defined)
           : prior->values != key.values                             ? revalued(rows.valued)
           : prior->view != key.view || prior->port != key.port      ? resolved(rows.viewed)
                                                                     : evaluation;
}

auto prepare(List& list, const View& view, Clock::time_point now) -> Evaluation& {
    Evaluation& evaluation = evaluation_for(list, view.serial);
    evaluation.frame.reset();
    return refresh(list, evaluation, view, now);
}

auto prepare_frame(List& list, const CRhinoDisplayPipeline& pipeline, Clock::time_point now) -> std::optional<Evaluation&> {
    return view_of(pipeline).and_then([&](const View& view) -> std::optional<Evaluation&> {
        Evaluation& evaluation = evaluation_for(list, view.serial, pipeline.RequiresCompleteDraw());
        const unsigned int serial = CRhinoDisplayPipeline::DrawFrameBufferSerialNumber();
        const auto alike = [&view, serial](const Frame& held) {
            return held.serial == serial && held.view.projection == view.projection && held.view.port == view.port && held.view.dark == view.dark
                   && identical(std::array{held.view.dpi, held.view.point_size}, std::array{view.dpi, view.point_size});
        };
        const bool same_frame = evaluation.frame.transform(alike).value_or(false);
        const Clock::time_point at = same_frame ? evaluation.frame->at : now;
        const bool stale = !same_frame || evaluation.frame->list_revision != list.revision;
        const auto advanced = [&] -> Evaluation& {
            refresh(list, evaluation, view, at).frame = Frame{.view = view, .at = at, .list_revision = list.revision, .serial = serial};
            return evaluation;
        };
        return stale ? advanced() : evaluation;
    });
}

auto take(const List_snapshot& list, Evaluation& evaluation, const View& view) -> void {
    const auto fits = [&](std::uint32_t part) {
        const Part_frame& frame = evaluation.placements[part].frame;
        const ON_3dPoint at = view.device * frame.origin;
        const auto within = [](double value, int from, int to) static { return value >= std::min(from, to) && value <= std::max(from, to); };
        return frame.ahead && within(at.x, view.port.left, view.port.right) && within(at.y, view.port.top, view.port.bottom);
    };
    std::ranges::for_each(list.rows->places, [&](const std::array<std::uint32_t, 2>& place) {
        const auto [first, second] = place;
        bool& held = evaluation.placements[first].second;
        const bool flips = held ? !fits(second) && fits(first) : !fits(first) && fits(second);
        evaluation.revision += flips ? 1U : 0U;
        held = held != flips;
    });
}

auto sight(const List& list, Evaluation& evaluation, CRhinoDisplayPipeline& pipeline) -> void {
    const Rows& rows = *list.rows;
    const Frame& frame = *evaluation.frame;
    const std::uint64_t revision = evaluation.revision;
    const bool fresh = std::exchange(evaluation.sighted, frame.serial) != frame.serial;
    const bool due = fresh && !evaluation.complete;
    const auto look = [&] {
        std::ranges::for_each(rows.sighted, [&](std::uint32_t part) {
            Placement& placement = evaluation.placements[part];
            const bool seen = viewport::seen(pipeline, placement.frame.origin);
            evaluation.revision += std::exchange(placement.seen, seen) == seen ? 0U : 1U;
        });
    };
    const auto resight = [&] { resolve(list, evaluation, frame.view, rows.sighting, frame.at); };
    due ? look() : skip();
    fresh ? take(list, evaluation, frame.view) : skip();
    evaluation.revision != revision ? resight() : skip();
}

auto evaluate(const Reader& reader, const rhino_scalar& scalar) noexcept [[clang::nonallocating]] -> double {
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

auto place_of(const Reader& reader, const rhino_place& place) -> ON_3dPoint { return ON_3dPoint{evaluate(reader, place.x), evaluate(reader, place.y), evaluate(reader, place.z)}; }

auto frame_at(const Reader& reader, const rhino_plane& axes, const rhino_place& origin) -> ON_Plane {
    return ON_Plane{place_of(reader, origin), std::bit_cast<ON_3dVector>(axes.xaxis), std::bit_cast<ON_3dVector>(axes.yaxis)};
}

auto motion_value_of(const Reader& reader, const rhino_motion& motion, std::size_t index, double value) -> double {
    const std::span<const rhino_scalar> spans = slice(reader.rows().scalars, motion.spans);
    const rhino_component& component = reader.rows().components[motion.components.first + index];
    return spans.size() >= (2U * index) + 2U ? std::lerp(evaluate(reader, spans[2U * index]), evaluate(reader, spans[(2U * index) + 1U]), scale_of(component).fraction_of(value)) : value;
}

auto station_of(const Reader& reader, const rhino_motion& motion) -> ON_Plane {
    const ON_Plane stated = frame_at(reader, motion.plane, motion.origin);
    return track_of(reader, motion.rail)
        .transform([&](const Track& track) {
            const ON_Curve& curve = *track.curve;
            const std::optional<ON_3dPoint> touched = reader.list().interaction.station;
            double parameter = curve.Domain().ParameterAt(0.31);
            ON_3dPoint point = stated.origin;
            ON_3dVector tangent = stated.xaxis;
            const bool found = (!touched || curve.GetClosestPoint(*touched, &parameter)) && curve.EvTangent(parameter, point, tangent);
            return found ? ON_Plane{point, tangent, stated.zaxis - ((stated.zaxis * tangent) * tangent)} : stated;
        })
        .value_or(stated);
}

auto motion_of(const Reader& reader, const rhino_motion& motion, std::span<const double> values) -> ON_Xform {
    return motion_at(reader, motion, [values](std::size_t index) { return values[index]; });
}

auto pull_of(const Reader& reader) -> ON_2dVector {
    const std::span<const rhino_motion> motions = drag_slice(reader.rows(), reader.part(), reader.rows().motions, &rhino_drag::motions);
    const auto travelled = [&](const rhino_motion& motion) {
        std::vector<double> values = indices_of(motion.components) | std::views::transform([&reader](std::uint32_t component) { return reader.value(component); }) | std::ranges::to<std::vector>();
        const ON_3dPoint origin = reader.placement().frame.origin;
        const ON_Xform back = motion_of(reader, motion, values).Inverse();
        const ON_Xform& screen = reader.evaluation().screen;
        values.front() += 1.0e-3 * std::max(1.0, std::fabs(values.front()));
        return (ON_2dPoint{screen * (motion_of(reader, motion, values) * back * origin)} - ON_2dPoint{screen * origin}).UnitVector();
    };
    return motions.size() != 1U || motions.front().components.count != 1U ? ON_2dVector::ZeroVector : travelled(motions.front());
}

auto framing_of(const Reader& reader) -> ON_Xform { return framed(frame_at(reader, reader.row().frame, reader.row().origin)); }

auto color_at(const Reader& reader, rhino_range components, rhino_color color) -> ON_Color {
    const std::span<const rhino_scalar> hsva = slice(reader.rows().scalars, components);
    return hsva.empty() ? values::color_of(color) : [&] {
        ON_Color blended;
        blended.SetHSV(evaluate(reader, hsva[0]), evaluate(reader, hsva[1]), evaluate(reader, hsva[2]));
        blended.SetFractionalAlpha(1.0 - std::clamp(evaluate(reader, hsva[3]), 0.0, 1.0));
        return blended;
    }();
}

auto evaluation_of(List& list, const CRhinoDisplayPipeline& pipeline, Clock::time_point now) -> Evaluation& {
    const auto prepared = prepare_frame(list, pipeline, now).transform([](Evaluation& held) { return std::ref(held); });
    return prepared ? prepared->get() : viewless(list, now);
}

auto viewless(List& list, Clock::time_point now) -> Evaluation& {
    return prepare(list,
        View{
            .projection = {.camera = ON_Xform::IdentityTransformation, .device = {}, .clip = ON_Xform::IdentityTransformation},
            .device = ON_Xform::IdentityTransformation,
            .local = ON_Xform::IdentityTransformation,
            .dpi = 1.0
        },
        now);
}

auto look_with(const Reader& reader, std::uint32_t style, rhino_style_state state, Clock::time_point now) -> Look {
    const rhino_style& row = style_of(reader, style);
    const rhino_transition& transition = std::span{row.states}[state].transition;
    Look look = resolve_look(reader, row, state, entry_of(reader, row, state, now));
    const double inactive = inactive_of(reader, row, now);
    const auto previewed = reader.evaluation().complete ? std::nullopt : progress(transition, spans_of(reader.rows(), row).states[state], latest_of(reader), now);
    const auto tinted = [&tint = reader.list().marked[reader.part()].tint](const ON_Color& color) { return visible(color) ? tint.value_or(color) : color; };
    look.stroke = tinted(look.stroke);
    look.ink = tinted(look.ink);
    look.halo = previewed.transform([&](double time) { return lerp(paint_of(reader, row.preview), look.halo, time); }).value_or(look.halo);
    look.width *= std::lerp(1.0, row.inactive_width, inactive);
    look.opacity *= presence_of(reader, row, inactive) * leaving_of(reader, row, now);
    return look;
}

auto readout_look_of(const Reader& reader, Clock::time_point now) -> Look {
    const rhino_style_state state = reader.placement().state;
    const auto refused = [&](const rhino_readout_run& run) { return evaluate(reader, run.refused) > 0.0 && evaluate(reader, run.unless) <= 0.0; };
    const bool fault = std::ranges::any_of(slice(reader.rows().readout_runs, reader.row().readout), refused);
    const bool focused = reader.list().interaction.focused == reader.part() && state == rhino_style_state_idle;
    return look_with(reader, reader.row().readout_style, fault ? rhino_style_state_faulted : focused ? rhino_style_state_focused : state, now);
}

auto fade(Look look, double opacity) -> Look {
    look.opacity *= opacity;
    return look;
}

auto look_of(const Reader& reader, Clock::time_point now) -> Look { return look_with(reader, reader.row().style, reader.placement().state, now); }

auto style_look_of(const List_snapshot& list, Evaluation& evaluation, std::uint32_t style, rhino_style_state state) -> Look {
    const Reader reader{list, evaluation, 0U};
    return resolve_look(reader, style_of(reader, style), state);
}

}
