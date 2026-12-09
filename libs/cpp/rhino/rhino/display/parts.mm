#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <chrono>
#include <cmath>
#include <compare>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "rhino/display/lists.h"
#include "rhino/display/lists.hpp"
#include "rhino/display/state.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/session.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::display {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Pass : std::uint8_t {
    occluded,
    tested,
    front,
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::uint16_t hidden_line_pattern = 0xCCCCU;

constexpr double hidden_line_on = std::countl_one(hidden_line_pattern);

constexpr double hidden_line_off = std::countr_zero(hidden_line_pattern);

constexpr std::int32_t foremost = std::numeric_limits<std::int32_t>::max();

// --- [MODELS] --------------------------------------------------------------------------

struct Part_frame {
    ON_Xform xform;
    ON_Xform sized;
    ON_3dPoint origin;
    bool ahead;
};

struct Seat {
    ON_Xform prefix;
    ON_Xform device;
    std::reference_wrapper<const View> view;
};

struct Order {
    std::int64_t precedence;
    double depth;
    std::uint32_t part;
    std::uint32_t primitive;
    std::uint32_t run;

    auto operator<=>(const Order&) const = default;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ROWS]

auto parts_of(const List& list, const Selection& selection) noexcept -> rasm_rhino_range {
    return selection.parts.value_or(rasm_rhino_range{.first = 0U, .count = static_cast<std::uint32_t>(list.rows.parts.size())});
}

// --- [SCALARS]

auto transform_point(const ON_Xform& xform, std::array<double, 3> point) noexcept [[clang::nonallocating]] -> std::array<double, 3> {
    const auto rows = std::bit_cast<std::array<std::array<double, 4>, 4>>(xform.m_xform);
    const auto row = [&rows, point](std::size_t index) noexcept {
        const std::array<double, 4>& entries = rows[index];
        return (entries[0] * point[0]) + (entries[1] * point[1]) + (entries[2] * point[2]) + entries[3];
    };
    const double weight = row(3U);
    return {row(0U) / weight, row(1U) / weight, row(2U) / weight};
}

auto placement_coordinate(const Reader& reader, const rasm_rhino_operation& operation) noexcept [[clang::nonallocating]] -> double {
    const ON_3dPoint& origin = reader.evaluation().placements[operation.component].origin;
    const std::array<double, 3> point{origin.x, origin.y, origin.z};
    const bool crosses = reader.row().frame_kind == rasm_rhino_frame_kind_screen && reader.rows().parts[operation.component].frame_kind != rasm_rhino_frame_kind_screen;
    return transform_point(reader.placement().inverse,
                           crosses ? transform_point(reader.evaluation().cell_inverses[reader.part()], transform_point(reader.evaluation().screen, point)) : point)[operation.axis];
}

auto next(const Reader& reader, std::span<double> stack, std::size_t top, const rasm_rhino_operation& operation) noexcept [[clang::nonallocating]] -> std::size_t {
    const auto push = [stack, top](double value) noexcept {
        stack[top] = value;
        return top + 1U;
    };
    const auto fold = [stack, top](auto combine) noexcept {
        stack[top - 2U] = combine(stack[top - 2U], stack[top - 1U]);
        return top - 1U;
    };
    switch (operation.kind) {
    case rasm_rhino_operation_kind_constant:
        return push(operation.constant);
    case rasm_rhino_operation_kind_component:
        return push(reader.source() == Source::initial ? reader.list().values[operation.component].initial : reader.list().values[operation.component].current);
    case rasm_rhino_operation_kind_initial:
        return push(reader.list().values[operation.component].initial);
    case rasm_rhino_operation_kind_requested:
        return push(reader.list().values[operation.component].requested);
    case rasm_rhino_operation_kind_placed:
        return push(placement_coordinate(reader, operation));
    case rasm_rhino_operation_kind_state:
        return push(reader.evaluation().placements[operation.component].state);
    case rasm_rhino_operation_kind_modifier:
        return push(operation.component != 0U && (reader.list().interaction.modifiers & operation.component) == operation.component ? 1.0 : 0.0);
    case rasm_rhino_operation_kind_point_size:
        return push(reader.evaluation().point_size);
    case rasm_rhino_operation_kind_add:
        return fold([](double left, double right) noexcept { return left + right; });
    case rasm_rhino_operation_kind_subtract:
        return fold([](double left, double right) noexcept { return left - right; });
    case rasm_rhino_operation_kind_multiply:
        return fold([](double left, double right) noexcept { return left * right; });
    case rasm_rhino_operation_kind_divide:
        return fold([](double left, double right) noexcept { return left / right; });
    case rasm_rhino_operation_kind_power:
        return fold([](double left, double right) noexcept { return std::pow(left, right); });
    case rasm_rhino_operation_kind_logarithm:
        return fold([](double left, double right) noexcept { return std::log(left) / std::log(right); });
    case rasm_rhino_operation_kind_minimum:
        return fold([](double left, double right) noexcept { return std::fmin(left, right); });
    case rasm_rhino_operation_kind_maximum:
        return fold([](double left, double right) noexcept { return std::fmax(left, right); });
    case rasm_rhino_operation_kind_less:
        return fold([](double left, double right) noexcept { return left < right ? 1.0 : 0.0; });
    case rasm_rhino_operation_kind_equal:
        return fold([](double left, double right) noexcept { return equal(left, right) ? 1.0 : 0.0; });
    case rasm_rhino_operation_kind_cosine:
        return fold([](double left, double right) noexcept { return left * std::cos(right); });
    case rasm_rhino_operation_kind_sine:
        return fold([](double left, double right) noexcept { return left * std::sin(right); });
    case rasm_rhino_operation_kind_arctangent:
        return fold([](double left, double right) noexcept { return std::atan2(left, right); });
    }
    unreachable_enumerator();
}

auto run(const Reader& reader, rasm_rhino_range program) noexcept [[clang::nonallocating]] -> double {
    const std::span<double> stack{reader.evaluation().stack};
    const std::size_t top = std::ranges::fold_left(
        slice(reader.rows().operations, program), std::size_t{0}, [&](std::size_t held, const rasm_rhino_operation& operation) noexcept { return next(reader, stack, held, operation); });
    return stack[top - 1U];
}

// --- [STATES]

auto state_of(const List& list, std::uint32_t part, const Interaction& interaction) -> rasm_rhino_style_state {
    const Rows& rows = list.rows;
    const std::uint32_t group = rows.parts[part].group;
    const auto grouped = [&rows, group](std::optional<std::uint32_t> held) { return held.transform([&rows](std::uint32_t index) { return rows.parts[index].group; }) == group; };
    const auto disabled = [&list, &rows](std::uint32_t index) {
        return magic_enum::enum_flags_test(rows.parts[index].flags, rasm_rhino_part_flags_disabled) || rows.facts[index].locked || list.marked[index].locked;
    };
    const auto selected = [&list](std::uint32_t index) {
        const rasm_rhino_input& input = list.rows.parts[index].input;
        return list.marked[index].selected || (input.kind == rasm_rhino_input_kind_choose && equal(list.values[input.component].current, input.choice));
    };
    const bool faulted = interaction.pressed.transform([](const Press& press) { return press.faulted; }).value_or(false);
    return magic_enum::enum_flags_test(rows.presence, rasm_rhino_presence_flags_disabled) || disabled(part) || disabled(group) ? rasm_rhino_style_state_disabled
           : grouped(interaction.held())       ? (faulted ? rasm_rhino_style_state_faulted : rasm_rhino_style_state_pressed)
           : selected(part) || selected(group) ? rasm_rhino_style_state_selected
           : grouped(interaction.hovered)      ? rasm_rhino_style_state_hover
                                               : rasm_rhino_style_state_idle;
}

auto record(List& list, std::uint32_t part, rasm_rhino_style_state from, rasm_rhino_style_state to, Clock::time_point now) -> void {
    if (from != to && list.changes[part].to != to) {
        list.changes[part] = Change{.at = now, .from = from, .to = to};
    }
}

// --- [TIMES]

auto elapsed_seconds(Clock::time_point since, Clock::time_point now) -> double { return now > since ? std::chrono::duration<double>(now - since).count() : 0.0; }

auto is_running(const rasm_rhino_transition& transition, Clock::time_point since, Clock::time_point now) -> bool {
    return transition.seconds > 0.0 && elapsed_seconds(since, now) < transition.seconds;
}

auto progress(const rasm_rhino_transition& transition, Clock::time_point since, Clock::time_point now) -> std::optional<double> {
    if (!is_running(transition, since, now)) {
        return std::nullopt;
    }
    const double time = elapsed_seconds(since, now) / transition.seconds;
    std::array<double, 3> roots{};
    const int count =
        ON_SolveCubicEquation(1.0 + (3.0 * transition.x1) - (3.0 * transition.x2), (3.0 * transition.x2) - (6.0 * transition.x1), 3.0 * transition.x1, -time, roots.data(), &roots[1], &roots[2]);
    const std::span<const double> real = std::span{roots}.first(static_cast<std::size_t>(std::clamp(count, 0, 3)));
    const auto inside = std::ranges::find_if(real, [](double root) { return root >= 0.0 && root <= 1.0; });
    const std::array<double, 4> heights{0.0, transition.y1, transition.y2, 1.0};
    double height = time;
    ON_EvaluateBezier(1, false, 4, 1, heights.data(), 0.0, 1.0, 0, inside == real.end() ? time : *inside, 1, &height);
    return height;
}

auto latest_of(const Reader& reader) -> Clock::time_point {
    return std::ranges::fold_left(
        reader.rows().facts[reader.part()].reads, Clock::time_point{}, [&reader](Clock::time_point held, std::uint32_t component) { return std::max(held, reader.list().values[component].changed); });
}

// --- [PAINTS]

auto mix(const ON_Color& from, const ON_Color& to, double time) -> ON_Color {
    ON_4fColor blended{from};
    blended.BlendTo(static_cast<float>(time), ON_4fColor{to});
    return static_cast<ON_Color>(blended);
}

auto paint_of(const Reader& reader, const rasm_rhino_paint& paint) noexcept -> ON_Color {
    const std::span<const rasm_rhino_stop> stops = slice(reader.rows().stops, paint.stops);
    const auto color = [&](const rasm_rhino_stop& stop) { return color_at(reader, stop.color_components, stop.color); };
    const auto position = [&](const rasm_rhino_stop& stop) { return evaluate(reader, stop.position); };
    if (stops.empty()) {
        return color_at(reader, paint.color_components, paint.color);
    }
    const double at = evaluate(reader, paint.at);
    const auto upper = std::ranges::find_if(stops, [&](const rasm_rhino_stop& stop) { return position(stop) >= at; });
    return upper == stops.begin() ? color(stops.front())
           : upper == stops.end() ? color(stops.back())
                                  : [&] {
                                        const rasm_rhino_stop& lower = *std::ranges::prev(upper);
                                        const double from = position(lower);
                                        const double span = position(*upper) - from;
                                        return mix(color(lower), color(*upper), span > 0.0 ? (at - from) / span : 1.0);
                                    }();
}

// --- [LOOKS]

auto resolve_look(const Reader& reader, const rasm_rhino_style& row, rasm_rhino_style_state state) -> Look {
    const rasm_rhino_state_style& surface = std::span{row.states}[state];
    const auto scalar = [&](const rasm_rhino_scalar& held) { return evaluate(reader, held); };
    const auto paint = [&](const rasm_rhino_paint& held) { return paint_of(reader, held); };
    return {
        .row = std::cref(row),
        .fill = paint(surface.fill),
        .stroke = paint(surface.stroke),
        .ink = paint(surface.ink),
        .halo = paint(surface.halo),
        .width = scalar(surface.width),
        .opacity = scalar(surface.opacity),
        .extent = scalar(surface.extent),
        .inner = scalar(surface.inner),
        .corner = scalar(surface.corner),
        .font_size = scalar(surface.font_size),
        .dpi = reader.evaluation().dpi,
        .halo_width = surface.halo_width,
        .dash_on = surface.dash_on,
        .dash_off = surface.dash_off,
    };
}

auto blend(const Look& from, const Look& to, double time) -> Look {
    const auto number = [time](double start, double end) { return std::lerp(start, end, time); };
    return {
        .row = to.row,
        .fill = mix(from.fill, to.fill, time),
        .stroke = mix(from.stroke, to.stroke, time),
        .ink = mix(from.ink, to.ink, time),
        .halo = mix(from.halo, to.halo, time),
        .width = number(from.width, to.width),
        .opacity = number(from.opacity, to.opacity),
        .extent = number(from.extent, to.extent),
        .inner = number(from.inner, to.inner),
        .corner = number(from.corner, to.corner),
        .font_size = number(from.font_size, to.font_size),
        .dpi = to.dpi,
        .halo_width = number(from.halo_width, to.halo_width),
        .dash_on = number(from.dash_on, to.dash_on),
        .dash_off = number(from.dash_off, to.dash_off),
    };
}

auto facing(const Reader& reader, const rasm_rhino_style& row) -> double {
    const rasm_rhino_input& input = reader.row().input;
    const std::span<const rasm_rhino_motion> motions =
        input.kind == rasm_rhino_input_kind_hold ? slice(reader.rows().motions, reader.rows().drags[input.drag].motions) : std::span<const rasm_rhino_motion>{};
    const std::uint32_t axes = motions.empty() ? 0U : motions.front().axes;
    const int count = std::popcount(axes);
    const auto band = std::bit_cast<ON_Interval>(row.fade);
    const bool fades = band.IsIncreasing() && count != 0 && count != 3 && motions.front().kind != rasm_rhino_motion_kind_along;
    const CRhinoViewport* const viewport = fades ? CRhinoViewport::FromRuntimeSerialNumber(reader.evaluation().viewport) : nullptr;
    if (viewport == nullptr) {
        return 1.0;
    }
    const ON_Plane plane = frame_of(motions.front().plane);
    const ON_Plane frame = frame_of(reader.row().frame);
    const std::array<ON_3dVector, 3> directions{plane.xaxis, plane.yaxis, plane.zaxis};
    const bool line = count == 1 && motions.front().kind != rasm_rhino_motion_kind_rotate;
    const double measure = [&] {
        const ON_3dVector& axis = directions[static_cast<std::size_t>(std::countr_zero(count == 2 ? (~axes & 7U) : axes))];
        ON_3dVector direction = reader.placement().xform * ON_3dVector{axis * frame.xaxis, axis * frame.yaxis, axis * frame.zaxis};
        return direction.Unitize() ? std::fabs(direction * viewport->VP().CameraZ()) : 1.0;
    }();
    const double seen = line ? 1.0 - measure : measure;
    return band.ClampedNormalizedParameterAt(seen);
}

auto inactive_of(const Reader& reader, const rasm_rhino_style& row, Clock::time_point now) -> double {
    return reader.list()
        .interaction.pressed
        .transform([&](const Press& press) {
            const Rows& rows = reader.rows();
            const std::uint32_t held = press.part;
            const bool spared = rows.parts[held].group == reader.row().group
                                || std::ranges::any_of(rows.facts[reader.part()].reads, [&](std::uint32_t component) { return std::ranges::binary_search(rows.facts[held].writes, component); });
            return spared ? 0.0 : progress(std::span{row.states}[rasm_rhino_style_state_pressed].transition, reader.list().changes[held].at, now).value_or(1.0);
        })
        .value_or(0.0);
}

auto look_with(const Reader& reader, std::uint32_t style, rasm_rhino_style_state state, Clock::time_point now) -> Look {
    const rasm_rhino_style& row = style_of(reader, style);
    const rasm_rhino_transition& transition = std::span{row.states}[state].transition;
    const Change& change = reader.list().changes[reader.part()];
    const Look entered = resolve_look(reader, row, state);
    Look look = (change.to == state ? progress(transition, change.at, now) : std::nullopt)
                    .transform([&](double time) { return blend(resolve_look(reader, row, change.from), entered, time); })
                    .value_or(entered);
    const double inactive = inactive_of(reader, row, now);
    look.halo = progress(transition, latest_of(reader), now).transform([&](double time) { return mix(paint_of(reader, row.preview), look.halo, time); }).value_or(look.halo);
    look.width *= std::lerp(1.0, row.inactive_width, inactive);
    look.opacity *= reader.placement().shown * facing(reader, row) * std::lerp(1.0, row.inactive_opacity, inactive);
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

// --- [PROJECTIONS]

auto ground_of(const CDisplayPipelineAttributes& attributes, std::optional<const CRhinoView&> view) -> ON_Color {
    switch (attributes.m_eFillMode) {
    case FBFM_SOLID_COLOR:
        return attributes.m_SolidColor;
    case FBFM_GRADIENT_2_COLOR:
    case FBFM_GRADIENT_4_COLOR:
        return mix(mix(attributes.m_GradTopLeft, attributes.m_GradTopRight, 0.5), mix(attributes.m_GradBotLeft, attributes.m_GradBotRight, 0.5), 0.5);
    case FBFM_DEFAULT_COLOR:
    case FBFM_BITMAP:
    case FBFM_RENDERER:
    case FBFM_TRANSPARENT:
        return view && view->IsPageView() ? RhinoApp().AppSettings().AppearanceSettings().m_pageview_paper_color : RhinoApp().AppSettings().ViewportBackgroundColor();
    }
    unreachable_enumerator();
}

auto dark_of(const ON_Color& ground) -> bool {
    const auto linear = [](double channel) { return channel <= 0.04045 ? channel / 12.92 : std::pow((channel + 0.055) / 1.055, 2.4); };
    const double luminance = (0.2126 * linear(ground.FractionRed())) + (0.7152 * linear(ground.FractionGreen())) + (0.0722 * linear(ground.FractionBlue()));
    const auto contrast = [](double lighter, double darker) { return (lighter + 0.05) / (darker + 0.05); };
    return contrast(1.0, luminance) >= contrast(luminance, 0.0);
}

auto port_viewport_of(const ON_4iRect& port) -> ON_Viewport {
    const double depth = std::max({std::abs(port.right - port.left), std::abs(port.bottom - port.top), 1});
    ON_Viewport pixels;
    pixels.SetProjection(ON::parallel_view);
    pixels.SetCameraLocation(ON_3dPoint{0.0, 0.0, -depth});
    pixels.SetCameraDirection(ON_3dVector::ZAxis);
    pixels.SetCameraUp(-ON_3dVector::YAxis);
    pixels.SetFrustum(port.left, port.right, -port.bottom, -port.top, 0.5 * depth, 1.5 * depth);
    pixels.SetScreenPort(port.left, port.right, port.bottom, port.top, 0, 1);
    return pixels;
}

auto projection_of(const Reader& reader, const ON_4iRect& view, const ON_4iRect& cell) -> ON_Viewport {
    const std::optional<ON_Viewport>& stated = reader.rows().facts[reader.part()].projection;
    if (!stated) {
        return port_viewport_of(view);
    }
    ON_Viewport projected{*stated};
    double aspect = 0.0;
    if (projected.SetScreenPort(cell.left, cell.right, cell.bottom, cell.top, 0, 1) && projected.GetScreenPortAspect(aspect)) {
        projected.SetFrustumAspect(aspect);
    }
    return projected;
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

// --- [VIEWS]

auto view_of(const CRhinoDisplayPipeline& pipeline) -> std::optional<View> {
    const CRhinoViewport* const rhino = pipeline.GetRhinoVP();
    const CDisplayPipelineAttributes* const attributes = pipeline.DisplayAttrs();
    const CRhinoDoc* const document = pipeline.GeometrySource();
    const CRhinoView* const window = pipeline.GetRhinoView();
    const ON_Viewport& viewport = pipeline.VP();
    ON_Xform camera;
    ON_Xform device;
    ON_Xform local;
    ON_4iRect port{};
    const bool known = rhino != nullptr && attributes != nullptr && viewport.GetXform(ON::world_cs, ON::camera_cs, camera) && viewport.GetXform(ON::world_cs, ON::screen_cs, device)
                       && viewport.GetXform(ON::screen_cs, ON::world_cs, local) && viewport.GetScreenPort(&port.left, &port.right, &port.bottom, &port.top);
    return known ? std::optional{View{
                       .viewport = viewport,
                       .document = borrowed<const CRhinoDoc>(document),
                       .camera = camera,
                       .device = device,
                       .local = local,
                       .projection = viewport.ViewProjectionContentHash(),
                       .port = port,
                       .dpi = dpi_of(pipeline),
                       .point_size = static_cast<double>(attributes->m_nPointSize),
                       .serial = rhino->RuntimeSerialNumber(),
                       .dark = dark_of(ground_of(*attributes, borrowed<const CRhinoView>(window))),
                   }}
                 : std::nullopt;
}

auto empty_view() -> View { return {.camera = ON_Xform::IdentityTransformation, .device = ON_Xform::IdentityTransformation, .local = ON_Xform::IdentityTransformation, .dpi = 1.0}; }

// --- [PLACEMENTS]

auto along(const Reader& reader, const rasm_rhino_motion& motion, const ON_Plane& plane, double value) -> ON_Xform {
    const std::array<double, 1> values{value};
    std::array<ON_3dPoint, 1> points{};
    std::array<ON_3dVector, 1> tangents{};
    sample(reader, reader.rows().rails[motion.rail], values, points, tangents);
    const ON_Xform followed = [&] {
        ON_Xform rotation = ON_Xform::IdentityTransformation;
        if (magic_enum::enum_flags_test(motion.flags, rasm_rhino_motion_flags_follows_tangent) && tangents[0].IsNotZero()) {
            rotation.Rotation(plane.xaxis, tangents[0], plane.origin);
        }
        return rotation;
    }();
    return ON_Xform::TranslationTransformation(points[0] - plane.origin) * followed;
}

template <std::invocable<std::size_t> Values>
auto motion_at(const Reader& reader, const rasm_rhino_motion& motion, Values value_at) -> ON_Xform {
    const ON_Plane plane = frame_at(reader, motion.plane, motion.origin);
    if (moves_plane(motion)) {
        return ON_Xform::RotationTransformation(plane, plane_at(value_at));
    }
    const std::array<ON_3dVector, 3> directions{plane.xaxis, plane.yaxis, plane.zaxis};
    const auto mapped = [&](std::size_t index) { return motion_value_of(reader, motion, index, value_at(index)); };
    auto axes = std::views::zip(std::views::iota(0UZ), std::views::iota(0UZ, directions.size()) | std::views::filter([mask = motion.axes](std::size_t axis) { return (mask & (1U << axis)) != 0U; }));
    switch (motion.kind) {
    case rasm_rhino_motion_kind_translate:
        return ON_Xform::TranslationTransformation(std::ranges::fold_left(axes, ON_3dVector::ZeroVector, [&](const ON_3dVector& sum, const auto& pair) {
            const auto [index, axis] = pair;
            return sum + (mapped(index) * directions[axis]);
        }));
    case rasm_rhino_motion_kind_rotate:
        return std::ranges::fold_left(axes, ON_Xform::IdentityTransformation, [&](const ON_Xform& product, const auto& pair) {
            const auto [index, axis] = pair;
            return product * ON_Xform::RotationTransformationFromAngleRadians(mapped(index), directions[axis], plane.origin);
        });
    case rasm_rhino_motion_kind_scale: {
        const std::array<double, 3> factors = std::ranges::fold_left(axes, std::array{1.0, 1.0, 1.0}, [&](std::array<double, 3> held, const auto& pair) {
            const auto [index, axis] = pair;
            held[axis] = mapped(motion.components.count == 1U ? 0U : index);
            return held;
        });
        return ON_Xform::ScaleTransformation(plane, factors[0], factors[1], factors[2]);
    }
    case rasm_rhino_motion_kind_along:
        return along(reader, motion, plane, value_at(0U));
    }
    unreachable_enumerator();
}

auto motions_of(const Reader& reader) -> ON_Xform {
    return std::ranges::fold_left(slice(reader.rows().motions, reader.row().motions), ON_Xform::IdentityTransformation, [&](const ON_Xform& product, const rasm_rhino_motion& motion) {
        const std::span<const Value> values = slice(reader.list().values, motion.components);
        return product * motion_at(reader, motion, [values, field = reader.source() == Source::initial ? &Value::initial : &Value::current](std::size_t index) { return values[index].*field; });
    });
}

auto part_frame_of(const Reader& reader, const View& view) -> Part_frame {
    const rasm_rhino_part& part = reader.row();
    const ON_Xform motion = motions_of(reader);
    const ON_Xform xform = motion * framing_of(reader);
    const ON_3dPoint placed = motion * place_of(reader, part.origin);
    double pixels = 0.0;
    const ON_Xform scaled = ON_Xform::DiagonalTransformation(view.viewport && view.viewport->GetWorldToScreenScale(placed, &pixels) && pixels > 0.0 ? reader.evaluation().dpi / pixels : 0.0);
    const bool ahead = !view.viewport || !view.viewport->IsPerspectiveProjection() || (view.camera * placed).z < 0.0;
    switch (part.frame_kind) {
    case rasm_rhino_frame_kind_model:
    case rasm_rhino_frame_kind_screen:
        return Part_frame{.xform = xform, .sized = xform, .origin = placed, .ahead = true};
    case rasm_rhino_frame_kind_sized:
        return Part_frame{.xform = xform, .sized = xform * scaled, .origin = placed, .ahead = ahead};
    case rasm_rhino_frame_kind_facing:
        return Part_frame{
            .xform = xform,
            .sized = view.viewport
                         .transform([&placed](const ON_Viewport& viewport) { return ON_Xform::RotationTransformation(ON_Plane::World_xy, ON_Plane{placed, viewport.CameraX(), viewport.CameraY()}); })
                         .value_or(ON_Xform::TranslationTransformation(placed - ON_3dPoint::Origin))
                     * scaled,
            .origin = placed,
            .ahead = ahead,
        };
    }
    unreachable_enumerator();
}

auto copy_of(const Placement& placement, std::uint32_t copy) -> ON_Xform {
    const double times = copy;
    return ON_Xform::TranslationTransformation(times * placement.offset) * ON_Xform::RotationTransformationFromAngleRadians(times * placement.rotation, ON_3dVector::ZAxis, ON_3dPoint::Origin);
}

auto place(const Reader& reader, const View& view, Clock::time_point now) -> void {
    const rasm_rhino_part& part = reader.row();
    Evaluation& evaluation = reader.evaluation();
    Placement& placement = evaluation.placements[reader.part()];
    placement.sized = ON_Xform::IdentityTransformation;
    placement.inverse = ON_Xform::IdentityTransformation;
    const Part_frame framed = part_frame_of(reader, view);
    const double target = std::clamp(evaluate(reader, part.shown), 0.0, 1.0);
    const double seconds = std::span{style_of(reader, part.style).states}[placement.state].transition.seconds;
    const double step = seconds > 0.0 ? elapsed_seconds(std::max({evaluation.at, reader.list().changes[reader.part()].at, latest_of(reader)}), now) / seconds : std::numeric_limits<double>::infinity();
    const double repeat = evaluate(reader, part.repeat);
    const long copies = std::isfinite(repeat) ? std::lround(repeat) : 1L;
    const double shown = placement.shown + std::clamp(target - placement.shown, -step, step);
    placement = Placement{
        .xform = framed.xform,
        .sized = framed.sized,
        .inverse = framed.sized.Inverse(),
        .origin = framed.origin,
        .offset = place_of(reader, part.repeat_offset) - ON_3dPoint::Origin,
        .rotation = evaluate(reader, part.repeat_rotation),
        .shown = shown,
        .copies = copies > 1L && std::in_range<std::uint32_t>(copies) ? static_cast<std::uint32_t>(copies) : 1U,
        .state = placement.state,
        .visible = framed.ahead && shown > 0.0 && !magic_enum::enum_flags_test(reader.rows().presence, rasm_rhino_presence_flags_hidden),
    };
    if (placement.visible) {
        placement.opacity = look_of(reader, now).opacity;
    }
}

auto readout_of(const Reader& reader, const View& view, Clock::time_point now) -> std::optional<Run> {
    if (reader.row().readout.count == 0U || !reader.placement().visible) {
        return std::nullopt;
    }
    const Look look = readout_look_of(reader, now);
    const rasm_rhino_style& row = look.row;
    ON_wString text = readout_text_of(reader, reader.row().readout, view.document);
    return look.opacity <= 0.0 || text.IsEmpty() ? std::nullopt : std::optional{measure(std::move(text), reader.rows().fonts[row.font], look.font_size * look.dpi, row.tracking * look.dpi, row.flags)};
}

auto resolve(List& list, Evaluation& evaluation, const View& view, Clock::time_point now, bool settled) -> void {
    for (const std::uint32_t part : indices_of(list.rows.parts)) {
        const rasm_rhino_style_state state = state_of(list, part, list.interaction);
        if (settled) {
            record(list, part, evaluation.placements[part].state, state, now);
        }
        evaluation.placements[part].state = state;
    }
    for (const std::uint32_t part : list.rows.order) {
        place(Reader{list, evaluation, part}, view, now);
    }
    for (const std::uint32_t part : indices_of(list.rows.parts)) {
        evaluation.readouts[part] = readout_of(Reader{list, evaluation, part}, view, now);
    }
    for (const auto [primitive, part] : std::views::zip(std::views::iota(0U), list.rows.owners)) {
        build(Reader{list, evaluation, part}, primitive);
    }
    const std::optional<std::uint32_t> held = list.interaction.held();
    if (!held) {
        return;
    }
    if (const Reader ghost{list, evaluation, *held, Source::initial}; style_of(ghost, ghost.row().style).ghosted_opacity > 0.0) {
        for (const std::uint32_t primitive : indices_of(ghost.row().primitives)) {
            build(ghost, primitive);
        }
    }
}

// --- [EVALUATIONS]

auto evaluation_for(List& list, unsigned int viewport) -> Evaluation& {
    const auto found = std::ranges::find(list.evaluations, viewport, &Evaluation::viewport);
    return found != list.evaluations.end() ? *found
                                           : list.evaluations.emplace_back(Evaluation{
                                                 .results = std::vector<double>(list.rows.operations.size()),
                                                 .stamps = std::vector<std::uint64_t>(list.rows.operations.size()),
                                                 .stack = std::vector<double>(std::max(list.rows.stack, std::size_t{1})),
                                                 .placements = std::vector<Placement>(list.rows.parts.size()),
                                                 .cell_inverses = std::vector<ON_Xform>(list.rows.parts.size(), ON_Xform::IdentityTransformation),
                                                 .built = std::vector<Primitive_cache>(list.rows.primitives.size()),
                                                 .ghosted = std::vector<Primitive_cache>(list.rows.primitives.size()),
                                                 .readouts = std::vector<std::optional<Run>>(list.rows.parts.size()),
                                                 .viewport = viewport,
                                             });
}

auto is_animating(const List& list, const Evaluation& evaluation, Clock::time_point now) -> bool {
    const auto recent = [&list, now](Clock::time_point since) { return elapsed_seconds(since, now) < list.rows.longest_transition; };
    return std::ranges::any_of(list.values, [&recent, now](const Value& value) { return recent(value.changed) || is_running(value.transition, value.changed, now); })
           || std::ranges::any_of(list.changes, recent, &Change::at)
           || std::ranges::any_of(evaluation.placements, [](const Placement& placement) { return placement.shown > 0.0 && placement.shown < 1.0; });
}

auto refresh(List& list, Evaluation& evaluation, const View& view, Clock::time_point now) -> void {
    for (Value& value : list.values) {
        const std::optional<double> time = progress(value.transition, value.changed, now);
        value.current = time ? std::lerp(value.from, value.requested, *time) : value.transition.seconds > 0.0 ? value.requested : value.current;
    }
    evaluation.formatting = formatting_of(view.document);
    evaluation.dpi = view.dpi * list.rows.scale;
    evaluation.point_size = view.point_size;
    evaluation.dark = view.dark;
    ON_SHA1 sha1;
    sha1.AccumulateUnsigned64(list.revision);
    sha1.AccumulateSubHash(view.projection);
    sha1.AccumulateSubHash(evaluation.formatting);
    sha1.AccumulateDouble(evaluation.dpi);
    sha1.AccumulateDouble(evaluation.point_size);
    sha1.AccumulateBool(evaluation.dark);
    if (is_animating(list, evaluation, now)) {
        sha1.AccumulateUnsigned64(static_cast<std::uint64_t>(now.time_since_epoch().count()));
    }
    if (const ON_SHA1_Hash digest = sha1.Hash(); evaluation.revision == 0U || digest != evaluation.digest) {
        const bool settled = evaluation.revision != 0U;
        evaluation.digest = digest;
        evaluation.revision += 1U;
        evaluation.screen = ON_Xform::DiagonalTransformation(1.0 / evaluation.dpi, 1.0 / evaluation.dpi, 1.0) * view.device;
        resolve(list, evaluation, view, now, settled);
        evaluation.at = now;
    }
}

auto fit_to_port(List& list, Evaluation& evaluation, const Selection& selection, double dpi) -> void {
    if (!selection.port) {
        return;
    }
    for (const std::uint32_t index : indices_of(parts_of(list, selection)) | std::views::filter([&list](std::uint32_t index) { return is_flat(list.rows.parts[index]); })) {
        const ON_Xform inverse = prefix_of(list.rows.parts[index], *selection.port, dpi).Inverse() * ON_Xform::DiagonalTransformation(dpi, dpi, 1.0);
        if (evaluation.cell_inverses[index] != inverse) {
            evaluation.cell_inverses[index] = inverse;
            list.revision += 1U;
        }
    }
}

auto prepare(List& list, const View& view, Clock::time_point now) -> Evaluation& {
    Evaluation& evaluation = evaluation_for(list, view.serial);
    refresh(list, evaluation, view, now);
    return evaluation;
}

// --- [LABELS]

auto screen_box_of(const Reader& reader, const ON_Xform& device) -> ON_BoundingBox {
    const ON_Xform flat = ON_Xform::DiagonalTransformation(1.0, 1.0, 0.0) * device * reader.placement().sized;
    return std::ranges::fold_left(indices_of(reader.row().primitives), ON_BoundingBox::EmptyBoundingBox, [&reader, &flat](ON_BoundingBox box, std::uint32_t primitive) {
        ON_BoundingBox drawn = bounds_of(reader, primitive);
        if (drawn.IsValid() && drawn.Transform(flat)) {
            box.Union(drawn);
        }
        return box;
    });
}

auto alignment_of(const Run& run, const rasm_rhino_label& label) -> ON_2dVector {
    const double across = [&] {
        switch (ON::TextHorizontalAlignmentFromUnsigned(label.horizontal)) {
        case ON::TextHorizontalAlignment::Left:
        case ON::TextHorizontalAlignment::Auto:
        case ON::TextHorizontalAlignment::Justify:
            return 0.0;
        case ON::TextHorizontalAlignment::Center:
            return -0.5 * (run.min.x + run.max.x);
        case ON::TextHorizontalAlignment::Right:
            return -run.max.x;
        }
        unreachable_enumerator();
    }();
    const double up = [&] {
        switch (ON::TextVerticalAlignmentFromUnsigned(label.vertical)) {
        case ON::TextVerticalAlignment::Top:
            return -run.max.y;
        case ON::TextVerticalAlignment::MiddleOfTop:
        case ON::TextVerticalAlignment::Middle:
        case ON::TextVerticalAlignment::MiddleOfBottom:
            return -0.5 * (run.min.y + run.max.y);
        case ON::TextVerticalAlignment::BottomOfTop:
        case ON::TextVerticalAlignment::Bottom:
            return 0.0;
        case ON::TextVerticalAlignment::BottomOfBoundingBox:
            return -run.min.y;
        }
        unreachable_enumerator();
    }();
    return ON_2dVector{across, up};
}

auto verdict_of(const Anchor& anchor, Verdict verdict) noexcept -> Verdict { return anchor.box.IsValid() ? verdict : Verdict::refused; }

auto label_of(const Reader& reader, std::uint32_t primitive, const Seat& seat, double depth, Verdict verdict) -> void {
    const rasm_rhino_label& label = reader.rows().primitives[primitive].data.label;
    const rasm_rhino_style& row = style_of(reader, reader.row().style);
    const ON_3dPoint origin = seat.device * reader.placement().sized * place_of(reader, label.at);
    const double dpi = reader.evaluation().dpi;
    for (const auto [run, lettered] : std::views::zip(std::views::iota(0U), reader.cache(primitive).runs)) {
        const ON_2dVector aligned = alignment_of(lettered, label);
        const ON_2dPoint at{origin.x + (label.offset.x * dpi) + aligned.x, origin.y - (label.offset.y * dpi) - aligned.y};
        const Anchor anchor = anchor_of(lettered, at, 0.0, row, dpi);
        reader.evaluation().candidates.push_back(Candidate{
            .anchor = anchor,
            .depth = depth,
            .part = reader.part(),
            .primitive = primitive,
            .run = run,
            .priority = label.priority,
            .claim = Claim::label,
            .verdict = verdict_of(anchor, verdict),
        });
    }
}

auto ruler_of(const Reader& reader, const CRhinoDisplayPipeline& pipeline, const View& view, std::uint32_t primitive, const Look& look, double depth, Verdict verdict) -> void {
    for (const auto [label, mark] : std::views::zip(std::views::iota(0U), marks_of(reader, primitive, look, view, pipeline).labels)) {
        reader.evaluation().candidates.push_back(Candidate{
            .anchor = mark.anchor,
            .depth = depth,
            .part = reader.part(),
            .primitive = primitive,
            .run = label,
            .claim = Claim::tick,
            .verdict = verdict_of(mark.anchor, verdict),
        });
    }
}

auto bisector_of(const Reader& reader, const ON_Xform& device) -> std::optional<ON_Line> {
    const std::span<const rasm_rhino_primitive> primitives = slice(reader.rows().primitives, reader.row().primitives);
    const auto sector = std::ranges::find(primitives, rasm_rhino_primitive_kind_sector, &rasm_rhino_primitive::kind);
    if (sector == primitives.end()) {
        return std::nullopt;
    }
    const rasm_rhino_sector& held = sector->data.sector;
    const ON_Plane plane = frame_at(reader, held.plane, held.origin);
    const double middle = 0.5 * (evaluate(reader, held.from) + evaluate(reader, held.to));
    const double outer = evaluate(reader, held.outer);
    const ON_Xform placed = device * reader.placement().sized;
    const ON_3dPoint center = placed * plane.origin;
    const ON_3dPoint rim = placed * plane.PointAt(outer * std::cos(middle), outer * std::sin(middle));
    return ON_Line{ON_3dPoint{rim.x, rim.y, 0.0}, ON_3dPoint{(2.0 * rim.x) - center.x, (2.0 * rim.y) - center.y, 0.0}};
}

auto in_model(const Reader& reader) noexcept -> bool {
    const Placement& placement = reader.placement();
    return placement.visible && placement.opacity > 0.0 && reader.row().frame_kind != rasm_rhino_frame_kind_screen;
}

auto widest_margin_of(const Reader& reader, const View& view, double radius) -> std::optional<Margin> {
    const std::span<const rasm_rhino_primitive> rows = reader.rows().primitives;
    const auto own = indices_of(reader.row().primitives);
    const auto of_kind = [rows](rasm_rhino_primitive_kind kind) { return [rows, kind](std::uint32_t primitive) { return rows[primitive].kind == kind; }; };
    const bool ruled = std::ranges::any_of(own, of_kind(rasm_rhino_primitive_kind_ruler));
    const auto point = std::ranges::find_if(own, of_kind(rasm_rhino_primitive_kind_point));
    if (!ruled && point == own.end()) {
        return std::nullopt;
    }
    const std::optional<ON_3dPoint> handle = ruled ? std::nullopt : std::optional{reader.placement().sized * place_of(reader, rows[*point].data.point)};
    return std::ranges::fold_left(std::views::zip(std::views::iota(0U), reader.rows().owners) | std::views::filter([&](const auto& owned) {
                                      const auto [primitive, part] = owned;
                                      return rows[primitive].kind == rasm_rhino_primitive_kind_ruler && (!ruled || part == reader.part()) && in_model(reader.at(part));
                                  }),
                                  std::optional<Margin>{},
                                  [&](const std::optional<Margin>& widest, const auto& owned) {
                                      const auto [primitive, part] = owned;
                                      const std::optional<Margin> margin = margin_of(reader.at(part), primitive, view, handle, radius);
                                      return !widest || (margin && margin->reach > widest->reach) ? margin : widest;
                                  });
}

auto readout_candidate(const Reader& reader, const Run& run, const ON_Xform& device, const ON_4iRect& port, const std::optional<Margin>& margin, double depth, Verdict verdict) -> Candidate {
    const rasm_rhino_style& row = style_of(reader, reader.row().readout_style);
    const double dpi = reader.evaluation().dpi;
    const ON_BoundingBox reach = anchor_of(run, ON_2dPoint::Origin, 0.0, row, dpi).box;
    const double clearance = row.gap * dpi;
    const ON_3dVector size = reach.Diagonal();
    const ON_BoundingBox drawn = screen_box_of(reader, device);
    const ON_2dPoint origin{device * reader.placement().origin};
    const ON_BoundingBox box = drawn.IsValid() ? drawn : ON_BoundingBox{origin, origin};
    const ON_2dPoint middle{box.Center()};
    const ON_2dPoint placed = margin
                                  .transform([&](const Margin& held) {
                                      const auto half = [&reach](const ON_2dVector& direction) { return ON_PlaneEquation::CreateFromPointAndNormal(reach.Center(), direction).MaximumValueAt(reach); };
                                      const ON_2dVector along{held.outward.y, -held.outward.x};
                                      const double low = held.extent[0] + half(along);
                                      const double high = held.extent[1] - half(along);
                                      const double shift = low <= high ? std::clamp(0.0, low, high) : held.extent.Mid();
                                      return held.at + (along * shift) + (held.outward * (held.reach + clearance + half(held.outward)));
                                  })
                                  .or_else([&] {
                                      return bisector_of(reader, device).and_then([&](const ON_Line& ray) {
                                          const ON_3dVector direction = ray.Tangent();
                                          return direction.IsUnitVector()
                                                     ? std::optional{ON_2dPoint{ray.from.x + (direction.x * (clearance + (0.5 * size.x))), ray.from.y + (direction.y * (clearance + (0.5 * size.y)))}}
                                                     : std::nullopt;
                                      });
                                  })
                                  .value_or([&] {
                                      const double left = box.m_max.x + clearance + size.x <= std::max(port.left, port.right) ? box.m_max.x + clearance : box.m_min.x - clearance - size.x;
                                      return ON_2dPoint{left + (0.5 * size.x), middle.y};
                                  }());
    const double top = std::min(port.top, port.bottom) + (0.5 * size.y);
    const double bottom = std::max(port.top, port.bottom) - (0.5 * size.y);
    const ON_2dPoint center{placed.x, top <= bottom ? std::clamp(placed.y, top, bottom) : placed.y};
    const Anchor anchor = anchor_of(run, center - ON_2dVector{reach.Center()}, 0.0, row, dpi);
    return {
        .anchor = anchor,
        .depth = depth,
        .part = reader.part(),
        .priority = foremost,
        .claim = Claim::readout,
        .verdict = drawn.IsValid() || reader.row().primitives.count == 0U ? verdict_of(anchor, verdict) : Verdict::refused,
    };
}

auto add_candidates(const Reader& reader, CRhinoDisplayPipeline& pipeline, const Seat& seat, const Look& look, double depth, Verdict verdict) -> void {
    for (const std::uint32_t primitive : indices_of(reader.row().primitives)) {
        const rasm_rhino_primitive_kind kind = reader.rows().primitives[primitive].kind;
        if (kind == rasm_rhino_primitive_kind_label) {
            label_of(reader, primitive, seat, depth, verdict);
        } else if (kind == rasm_rhino_primitive_kind_ruler) {
            pipeline.PushModelTransform(pipeline.ModelTransform() * seat.prefix * reader.placement().sized);
            const boost::scope::scope_exit popped{[&pipeline] noexcept { pipeline.PopModelTransform(); }};
            ruler_of(reader, pipeline, seat.view, primitive, look, depth, verdict);
        }
    }
}

auto order_of(const Candidate& candidate) noexcept -> Order {
    return Order{.precedence = -static_cast<std::int64_t>(candidate.priority), .depth = candidate.depth, .part = candidate.part, .primitive = candidate.primitive, .run = candidate.run};
}

auto collect(List& list, Evaluation& evaluation, CRhinoDisplayPipeline& pipeline, const View& view, Clock::time_point now) -> void {
    evaluation.candidates.clear();
    const std::vector<Reader> readers = indices_of(list.rows.parts)
                                        | std::views::transform([&list, &evaluation](std::uint32_t part) { return Reader{list, evaluation, part}; })
                                        | std::views::filter(in_model)
                                        | std::ranges::to<std::vector>();
    const auto depth_of = [&view](const Reader& reader) { return -(view.camera * reader.placement().origin).z; };
    const auto radius_of = [&evaluation, now](const Reader& reader) { return 0.5 * look_of(reader, now).extent * evaluation.dpi; };
    const auto active = [&list](const Reader& reader) {
        const rasm_rhino_style_state state = reader.placement().state;
        return state == rasm_rhino_style_state_pressed || state == rasm_rhino_style_state_hover || list.interaction.focused == reader.part();
    };
    for (const Reader& reader : readers) {
        const double radius = radius_of(reader);
        const auto handle = [&](std::uint32_t primitive) { return active(reader) && list.rows.primitives[primitive].kind == rasm_rhino_primitive_kind_point; };
        for (const std::uint32_t primitive : indices_of(reader.row().primitives) | std::views::filter(handle)) {
            const ON_3dPoint at = view.device * reader.placement().sized * place_of(reader, list.rows.primitives[primitive].data.point);
            evaluation.candidates.push_back(Candidate{
                .anchor = {.at = at, .box = ON_BoundingBox{ON_3dPoint{at.x - radius, at.y - radius, 0.0}, ON_3dPoint{at.x + radius, at.y + radius, 0.0}}},
                .depth = depth_of(reader),
                .part = reader.part(),
                .primitive = primitive,
                .priority = foremost,
                .claim = Claim::handle,
                .verdict = Verdict::accepted,
            });
        }
        add_candidates(reader, pipeline, Seat{.prefix = ON_Xform::IdentityTransformation, .device = view.device, .view = view}, look_of(reader, now), depth_of(reader), Verdict::pending);
    }
    for (const Reader& reader : readers) {
        if (const std::optional<Run>& run = evaluation.readouts[reader.part()]) {
            evaluation.candidates.push_back(
                readout_candidate(reader, *run, view.device, view.port, widest_margin_of(reader, view, radius_of(reader)), depth_of(reader), active(reader) ? Verdict::accepted : Verdict::pending));
        }
    }
}

auto settle(const State& state, const List& drawing, CRhinoDisplayPipeline& pipeline, const CRhinoViewport& viewport, const View& view, Clock::time_point now, unsigned int frame) -> void {
    auto listed = state.lists.entries()
                  | std::views::transform([](const auto entry) -> List& { return *entry.value.get(); })
                  | std::views::filter([&](const List& list) { return &list == &drawing || hosted(state, list.handle, viewport, &Host::shows); });
    for (List& list : listed) {
        Evaluation& evaluation = prepare(list, view, now);
        collect(list, evaluation, pipeline, view, now);
        evaluation.frame = frame;
    }
    auto board = listed
                 | std::views::transform([&view](List& list) -> std::vector<Candidate>& { return evaluation_for(list, view.serial).candidates; })
                 | std::views::join
                 | std::ranges::to<std::vector<std::reference_wrapper<Candidate>>>();
    std::ranges::stable_sort(board, {}, order_of);
    for (Candidate& candidate : board) {
        if (candidate.verdict == Verdict::pending) {
            const bool covered = std::ranges::any_of(board, [&candidate](const Candidate& held) { return held.verdict == Verdict::accepted && !held.anchor.box.IsDisjoint(candidate.anchor.box); });
            candidate.verdict = covered ? Verdict::refused : Verdict::accepted;
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

// --- [DRAWING]

auto takes(Pass pass, bool front, double occluded_opacity) noexcept -> bool {
    switch (pass) {
    case Pass::occluded:
        return !front && occluded_opacity > 0.0 && occluded_opacity < 1.0;
    case Pass::tested:
        return !front && occluded_opacity < 1.0;
    case Pass::front:
        return front || occluded_opacity >= 1.0;
    }
    unreachable_enumerator();
}

auto selects(Depth depth, double occluded_opacity) noexcept -> bool {
    switch (depth) {
    case Depth::every:
        return true;
    case Depth::tested:
        return occluded_opacity <= 0.0;
    case Depth::front:
        return occluded_opacity > 0.0;
    }
    unreachable_enumerator();
}

auto is_selected(const Reader& reader, const Selection& selection) -> bool {
    const rasm_rhino_part& part = reader.row();
    const Part_facts& facts = reader.rows().facts[reader.part()];
    const Placement& placement = reader.placement();
    const bool hosted = selection.port.has_value() || (part.frame_kind != rasm_rhino_frame_kind_screen && !facts.in_cell);
    const bool taken = !selection.inputs || ((*selection.inputs >> std::to_underlying(part.input.kind)) & 1U) != 0U;
    const bool answered = !selection.responsive || facts.responsive;
    return hosted && taken && answered && placement.visible && placement.opacity > 0.0 && selects(selection.depth, style_of(reader, part.style).occluded_opacity);
}

auto in_front(CRhinoDisplayPipeline& pipeline, bool covers, std::invocable auto drawn) -> void {
    const EDepthMode mode = pipeline.DepthMode();
    const bool clipping = pipeline.EnableClippingPlanes(false);
    pipeline.PushDepthTesting(false);
    pipeline.PushDepthWriting(covers);
    pipeline.SetDepthMode(DM_ALWAYS_IN_FRONT);
    const boost::scope::scope_exit restored{
        [&pipeline, mode, clipping] noexcept {
            pipeline.SetDepthMode(mode);
            pipeline.PopDepthWriting();
            pipeline.PopDepthTesting();
            pipeline.EnableClippingPlanes(clipping);
        },
    };
    std::invoke(drawn);
}

class Drawing final {
public:
    // --- [LIFETIME]

    Drawing(List& list [[clang::lifetimebound]],
            State& state [[clang::lifetimebound]],
            Evaluation& evaluation [[clang::lifetimebound]],
            CRhinoDisplayPipeline& pipeline [[clang::lifetimebound]],
            const View& view [[clang::lifetimebound]],
            const Selection& selection [[clang::lifetimebound]],
            Pass pass,
            Clock::time_point now)
        : list_{list}, state_{state}, evaluation_{evaluation}, pipeline_{pipeline}, view_{view}, selection_{selection}, now_{now}, pass_{pass} {
        evaluation_.points.clear();
    }

    Drawing(const Drawing&) = delete("drawing holds the points of one pass");
    Drawing(Drawing&&) = delete("drawing holds the points of one pass");
    auto operator=(const Drawing&) -> Drawing& = delete("drawing holds the points of one pass");
    auto operator=(Drawing&&) -> Drawing& = delete("drawing holds the points of one pass");

    ~Drawing() { flush(); }

    // --- [PARTS]

    auto draw(const Reader& reader) -> void {
        const rasm_rhino_part& part = reader.row();
        if (part.frame_kind != rasm_rhino_frame_kind_screen || !selection_.port) {
            draw_at(reader, Seat{.prefix = ON_Xform::IdentityTransformation, .device = view_.device, .view = view_});
            return;
        }
        flush();
        const ON_Viewport cell = projection_of(reader, view_.port, *selection_.port);
        const std::expected<Pushed, Refusal> pushed = push(pipeline_, cell, std::nullopt, part.projection.count != 0U);
        const boost::scope::scope_exit projected{[this, &pushed] noexcept { restore(pipeline_, *pushed); }, pushed.has_value()};
        const ON_Xform prefix = prefix_of(part, *selection_.port, evaluation_.dpi);
        const std::optional<ON_Xform> device = device_of(cell, prefix);
        const std::optional<View> seen = view_of(pipeline_);
        if (pushed && device && seen) {
            draw_at(reader, Seat{.prefix = prefix, .device = *device, .view = *seen});
        }
        flush();
    }

private:
    auto draw_at(const Reader& reader, const Seat& seat) -> void {
        const rasm_rhino_part& part = reader.row();
        const rasm_rhino_style& row = style_of(reader, part.style);
        const ON_Xform placed = seat.prefix * reader.placement().sized;
        Look look = look_of(reader, now_);
        if (pass_ == Pass::occluded) {
            look = fade(look, row.occluded_opacity);
            look.dash_on = hidden_line_on;
            look.dash_off = hidden_line_off;
            draw_primitives(reader, seat, placed, look);
            return;
        }
        if (list_.interaction.held() == reader.part() && row.ghosted_opacity > 0.0) {
            const Reader ghost = reader.at(Source::initial);
            draw_primitives(ghost, seat, seat.prefix * part_frame_of(ghost, seat.view).sized, fade(look, row.ghosted_opacity));
        }
        if (list_.interaction.focused == reader.part()) {
            draw_primitives(reader, seat, placed, look_with(reader, part.style, rasm_rhino_style_state_focused, now_));
        }
        if (part.frame_kind == rasm_rhino_frame_kind_screen) {
            add_candidates(reader, pipeline_, seat, look, 0.0, Verdict::accepted);
        }
        draw_primitives(reader, seat, placed, look);
    }

    auto draw_primitives(const Reader& reader, const Seat& seat, const ON_Xform& placed, const Look& look) -> void {
        const std::span<const rasm_rhino_primitive> rows = list_.rows.primitives;
        const auto drawn = [&reader, rows](std::uint32_t copy, std::uint32_t primitive) {
            const rasm_rhino_primitive_kind kind = rows[primitive].kind;
            return kind == rasm_rhino_primitive_kind_label   ? copy == 0U && reader.source() == Source::current
                   : kind == rasm_rhino_primitive_kind_ruler ? copy == 0U
                                                             : kind != rasm_rhino_primitive_kind_point;
        };
        for (const std::uint32_t copy : std::views::iota(0U, reader.placement().copies)) {
            const ON_Xform transform = placed * copy_of(reader.placement(), copy);
            for (const std::uint32_t primitive : indices_of(reader.row().primitives)) {
                if (rows[primitive].kind == rasm_rhino_primitive_kind_point) {
                    gather(look, transform * place_of(reader, rows[primitive].data.point));
                }
            }
            pipeline_.PushModelTransform(pipeline_.ModelTransform() * transform);
            const boost::scope::scope_exit popped{[this] noexcept { pipeline_.PopModelTransform(); }};
            for (const std::uint32_t primitive : indices_of(reader.row().primitives) | std::views::filter(std::bind_front(drawn, copy))) {
                display::draw(list_, state_, reader, primitive, look, seat.view, pipeline_);
            }
        }
    }

    // --- [POINTS]

    auto gather(const Look& look, const ON_3dPoint& point) -> void {
        const auto bits = [](const Look& held) {
            return std::tuple{held.row.get().point_style,
                              std::bit_cast<std::uint32_t>(held.fill),
                              std::bit_cast<std::uint32_t>(held.stroke),
                              std::bit_cast<std::uint32_t>(held.halo),
                              std::bit_cast<std::uint64_t>(held.width),
                              std::bit_cast<std::uint64_t>(held.halo_width),
                              std::bit_cast<std::uint64_t>(held.opacity),
                              std::bit_cast<std::uint64_t>(held.extent),
                              std::bit_cast<std::uint64_t>(held.inner)};
        };
        if (batch_ && bits(*batch_) != bits(look)) {
            flush();
        }
        batch_ = look;
        evaluation_.points.push_back(point);
    }

    auto flush() -> void {
        if (batch_ && !evaluation_.points.empty()) {
            display::draw(pipeline_, std::span<const ON_3dPoint>{evaluation_.points}, *batch_);
        }
        evaluation_.points.clear();
        batch_.reset();
    }

    // --- [STATE]

    List& list_;
    State& state_;
    Evaluation& evaluation_;
    CRhinoDisplayPipeline& pipeline_;
    const View& view_;
    const Selection& selection_;
    Clock::time_point now_;
    std::optional<Look> batch_;
    Pass pass_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LABELS]

auto draw_labels(const List& list, Evaluation& evaluation, CRhinoDisplayPipeline& pipeline, const View& view, const Selection& selection, Clock::time_point now) -> void {
    const auto drawn = [&](const Reader& reader) { return contains(parts_of(list, selection), reader.part()) && is_selected(reader, selection); };
    const auto readout = [&](const Reader& reader, const Run& run, const Anchor& anchor) { label(pipeline, run, anchor, readout_look_of(reader, now), list.interaction.focused == reader.part()); };
    const auto accepted = [](const Candidate& candidate) { return candidate.verdict == Verdict::accepted; };
    for (const Candidate& candidate : evaluation.candidates | std::views::filter(accepted)) {
        const Reader reader{list, evaluation, candidate.part};
        const std::optional<Run>& run = evaluation.readouts[candidate.part];
        if (!drawn(reader)) {
            continue;
        }
        switch (candidate.claim) {
        case Claim::readout:
            if (run) {
                readout(reader, *run, candidate.anchor);
            }
            break;
        case Claim::tick: {
            const Marks& marks = reader.cache(candidate.primitive).marks;
            const Mark& mark = marks.labels[candidate.run];
            const Look look = look_with(reader, list.rows.primitives[candidate.primitive].data.ruler.label_style, reader.placement().state, now);
            label(pipeline, marks.runs[mark.run], candidate.anchor, fade(look, mark.fade), false);
            break;
        }
        case Claim::label:
        case Claim::handle:
            break;
        }
    }
    for (const auto [index, run] : std::views::zip(std::views::iota(0U), evaluation.readouts)) {
        const Reader reader{list, evaluation, index};
        if (!run || !selection.port || reader.row().frame_kind != rasm_rhino_frame_kind_screen || !drawn(reader)) {
            continue;
        }
        if (const std::optional<ON_Xform> device = device_of(projection_of(reader, view.port, *selection.port), prefix_of(reader.row(), *selection.port, evaluation.dpi))) {
            readout(reader, *run, readout_candidate(reader, *run, *device, *selection.port, std::nullopt, 0.0, Verdict::accepted).anchor);
        }
    }
}

// --- [PICKING]

auto hit_of(const Reader& reader, const CRhinoViewport& viewport, const ON_Xform& camera, const Selection& selection, ON_2dPoint pointer) -> std::optional<Hit> {
    const rasm_rhino_part& part = reader.row();
    const ON_3dPoint& origin = reader.placement().origin;
    if (part.frame_kind != rasm_rhino_frame_kind_screen) {
        return std::ranges::fold_left(indices_of(part.primitives),
                                      std::optional<double>{},
                                      [&](std::optional<double> nearest, std::uint32_t primitive) {
                                          const std::optional<double> distance = distance_of(reader, primitive, viewport, pointer);
                                          return distance && (!nearest || *distance < *nearest) ? distance : nearest;
                                      })
            .transform([&](double distance) { return Hit{.distance = distance, .depth = -(camera * origin).z, .origin = origin, .part = reader.part()}; });
    }
    const double pickbox_radius = style_of(reader, part.style).pickbox_radius;
    return cell_device_of(reader, viewport, selection.port).and_then([&](const ON_Xform& transform) -> std::optional<Hit> {
        const ON_BoundingBox box = screen_box_of(reader, transform);
        const double distance = box.IsValid() ? box.MinimumDistanceTo(ON_3dPoint{pointer.x, pointer.y, 0.0}) / reader.evaluation().dpi : std::numeric_limits<double>::infinity();
        return distance <= pickbox_radius ? std::optional{Hit{.distance = distance, .depth = 0.0, .origin = origin, .part = reader.part()}} : std::nullopt;
    });
}

// --- [BOUNDS]

auto part_bounds(const Reader& reader, std::optional<const CRhinoViewport&> viewport, Clock::time_point now) -> ON_BoundingBox {
    const Placement& placement = reader.placement();
    const auto copies = std::views::iota(0U, placement.copies) | std::views::transform([&placement](std::uint32_t copy) { return placement.sized * copy_of(placement, copy); });
    return std::ranges::fold_left(indices_of(reader.row().primitives), ON_BoundingBox::EmptyBoundingBox, [&](const ON_BoundingBox& joined, std::uint32_t primitive) {
        const rasm_rhino_primitive& row = reader.rows().primitives[primitive];
        const ON_BoundingBox local = bounds_of(reader, primitive);
        const std::uint32_t style = row.kind == rasm_rhino_primitive_kind_ruler ? row.data.ruler.label_style : reader.row().style;
        const std::optional<double> height = viewport && (row.kind == rasm_rhino_primitive_kind_ruler || row.kind == rasm_rhino_primitive_kind_label)
                                                 ? std::optional{look_with(reader, style, placement.state, now).font_size * reader.evaluation().dpi}
                                                 : std::nullopt;
        return std::ranges::fold_left(copies, joined, [&](ON_BoundingBox box, const ON_Xform& transform) {
            ON_BoundingBox placed = local;
            double pixels = 0.0;
            if (placed.IsValid() && placed.Transform(transform)) {
                const double across = height && viewport->VP().GetWorldToScreenScale(placed.Center(), &pixels) && pixels > 0.0 ? *height / pixels : 0.0;
                const ON_3dVector reach{across, across, across};
                box.Union(ON_BoundingBox{placed.m_min - reach, placed.m_max + reach});
            }
            return box;
        });
    });
}

}

// --- [PARTS]

auto redraw(const List& list) -> void {
    for (const Evaluation& evaluation : list.evaluations) {
        const CRhinoViewport* const viewport = CRhinoViewport::FromRuntimeSerialNumber(evaluation.viewport);
        if (CRhinoView* const view = viewport == nullptr ? nullptr : viewport->ParentView(); view != nullptr) {
            view->Redraw();
        }
    }
}

auto redraw(const Host& host) -> void {
    CRhinoViewIterator views{CRhinoDoc::NullRuntimeSerialNumber};
    for (CRhinoView* view = views.First(); view != nullptr; view = views.Next()) {
        if (host.shows(view->ActiveViewport())) {
            view->Redraw();
        }
    }
}

auto evaluate(const Reader& reader, const rasm_rhino_scalar& scalar) noexcept [[clang::nonallocating]] -> double {
    if (scalar.program.count == 0U) {
        return scalar.constant;
    }
    const std::size_t first = scalar.program.first;
    if (reader.source() == Source::initial || reader.rows().relative[first] != 0U) {
        return run(reader, scalar.program);
    }
    Evaluation& evaluation = reader.evaluation();
    if (evaluation.stamps[first] != evaluation.revision) {
        evaluation.results[first] = run(reader, scalar.program);
        evaluation.stamps[first] = evaluation.revision;
    }
    return evaluation.results[first];
}

auto place_of(const Reader& reader, const rasm_rhino_place& place) -> ON_3dPoint { return ON_3dPoint{evaluate(reader, place.x), evaluate(reader, place.y), evaluate(reader, place.z)}; }

auto frame_at(const Reader& reader, const rasm_rhino_plane& axes, const rasm_rhino_place& origin) -> ON_Plane {
    return ON_Plane{place_of(reader, origin), std::bit_cast<ON_3dVector>(axes.xaxis), std::bit_cast<ON_3dVector>(axes.yaxis)};
}

auto motion_value_of(const Reader& reader, const rasm_rhino_motion& motion, std::size_t index, double value) -> double {
    const std::span<const rasm_rhino_scalar> spans = slice(reader.rows().scalars, motion.spans);
    const rasm_rhino_component& component = reader.rows().components[motion.components.first + index];
    return spans.size() >= (2U * index) + 2U
               ? std::lerp(evaluate(reader, spans[2U * index]),
                           evaluate(reader, spans[(2U * index) + 1U]),
                           fraction_of(std::bit_cast<ON_Interval>(component.range), magic_enum::enum_flags_test(component.flags, rasm_rhino_component_flags_logarithmic), value))
               : value;
}

auto motion_of(const Reader& reader, const rasm_rhino_motion& motion, std::span<const double> values) -> ON_Xform {
    return motion_at(reader, motion, [values](std::size_t index) { return values[index]; });
}

auto framing_of(const Reader& reader) -> ON_Xform {
    const rasm_rhino_part& row = reader.row();
    return ON_Xform::RotationTransformation(ON_Plane::World_xy, frame_at(reader, row.frame, row.origin));
}

auto color_at(const Reader& reader, rasm_rhino_range components, rasm_rhino_color color) -> ON_Color {
    const std::span<const rasm_rhino_scalar> hsva = slice(reader.rows().scalars, components);
    return hsva.empty() ? color_of(color) : [&] {
        ON_Color mixed;
        mixed.SetHSV(evaluate(reader, hsva[0]), evaluate(reader, hsva[1]), evaluate(reader, hsva[2]));
        mixed.SetFractionalAlpha(1.0 - std::clamp(evaluate(reader, hsva[3]), 0.0, 1.0));
        return mixed;
    }();
}

auto evaluation_of(List& list, const CRhinoDisplayPipeline& pipeline, Clock::time_point now) -> Evaluation& { return prepare(list, view_of(pipeline).value_or(empty_view()), now); }

auto viewless(List& list, Clock::time_point now) -> Evaluation& { return prepare(list, empty_view(), now); }

auto look_of(const Reader& reader, Clock::time_point now) -> Look { return look_with(reader, reader.row().style, reader.placement().state, now); }

auto style_look_of(const List& list, Evaluation& evaluation, std::uint32_t style, rasm_rhino_style_state state) -> Look {
    const Reader reader{list, evaluation, 0U};
    return resolve_look(reader, style_of(reader, style), state);
}

auto ease(List& list, std::uint32_t first, std::span<const double> values, const rasm_rhino_transition& transition, Clock::time_point now) -> std::expected<void, Refusal> {
    return require(std::in_range<std::uint32_t>(values.size()) && holds(list.values.size(), rasm_rhino_range{.first = first, .count = static_cast<std::uint32_t>(values.size())}),
                   Refusal::out_of_range)
        .and_then([&] { return require(std::ranges::all_of(values, [](double value) { return std::isfinite(value); }), Refusal::invalid); })
        .transform([&] {
            const std::span<const std::uint32_t> written = written_by(list);
            for (const auto [component, target] : std::views::zip(std::views::iota(first), values)) {
                if (!std::ranges::binary_search(written, component)) {
                    Value& value = list.values[component];
                    value = Value{
                        .current = transition.seconds > 0.0 ? value.current : target,
                        .initial = target,
                        .requested = target,
                        .from = value.current,
                        .changed = now,
                        .transition = transition,
                    };
                }
            }
            list.revision += 1U;
            redraw(list);
        });
}

auto track(List& list, std::uint32_t component, double current, double requested) noexcept -> void {
    Value& value = list.values[component];
    value.current = current;
    value.requested = requested;
    value.from = current;
    value.transition.seconds = 0.0;
    list.revision += 1U;
}

auto hold(List& list) noexcept -> void {
    for (Value& value : list.values) {
        value.initial = value.current;
        value.requested = value.current;
    }
    list.revision += 1U;
}

auto base_of(const List& list, const Evaluation& evaluation) -> List {
    List base{
        .rows = list.rows,
        .registration = list.registration,
        .values = list.values
                  | std::views::transform([](const Value& value) { return Value{.current = value.current, .initial = value.current, .requested = value.current, .from = value.current}; })
                  | std::ranges::to<std::vector>(),
        .interaction = list.interaction,
    };
    base.evaluations.push_back(Evaluation{
        .results = std::vector<double>(evaluation.results.size()),
        .stamps = std::vector<std::uint64_t>(evaluation.stamps.size()),
        .stack = std::vector<double>(evaluation.stack.size()),
        .placements = evaluation.placements,
        .cell_inverses = evaluation.cell_inverses,
        .screen = evaluation.screen,
        .revision = evaluation.revision,
        .dpi = evaluation.dpi,
        .point_size = evaluation.point_size,
        .viewport = evaluation.viewport,
    });
    return base;
}

auto restore(List& list) noexcept -> void {
    for (Value& value : list.values) {
        value.current = value.initial;
        value.requested = value.initial;
        value.from = value.initial;
        value.transition.seconds = 0.0;
    }
    list.revision += 1U;
}

auto mark(List& list, std::uint32_t part, Mark_state marked) noexcept -> void {
    if (list.marked[part] != marked) {
        list.marked[part] = marked;
        list.revision += 1U;
    }
}

auto enter(List& list, const Interaction& next, Clock::time_point now) -> void {
    for (const std::uint32_t part : indices_of(list.rows.parts)) {
        record(list, part, state_of(list, part, list.interaction), state_of(list, part, next), now);
    }
    list.interaction = next;
    list.revision += 1U;
    if (!list.interaction.pressed && list.pending) {
        define(list, *std::move(list.pending));
    }
}

auto draw(List& list, State& state, CRhinoDisplayPipeline& pipeline, const Selection& selection, Clock::time_point now) -> void {
    const std::optional<View> view = view_of(pipeline);
    const CRhinoViewport* const viewport = pipeline.GetRhinoVP();
    if (!view || viewport == nullptr || magic_enum::enum_flags_test(list.rows.presence, rasm_rhino_presence_flags_hidden)) {
        return;
    }
    const unsigned int frame = CRhinoDisplayPipeline::DrawFrameBufferSerialNumber();
    Evaluation& evaluation = evaluation_for(list, view->serial);
    fit_to_port(list, evaluation, selection, view->dpi * list.rows.scale);
    refresh(list, evaluation, *view, now);
    if (evaluation.frame != frame) {
        settle(state, list, pipeline, *viewport, *view, now, frame);
    }
    const bool front = pipeline.DepthMode() == DM_ALWAYS_IN_FRONT;
    for (const Pass pass : magic_enum::enum_values<Pass>()) {
        auto members = indices_of(parts_of(list, selection))
                       | std::views::transform([&list, &evaluation](std::uint32_t index) { return Reader{list, evaluation, index}; })
                       | std::views::filter([&selection, pass, front](const Reader& reader) {
                             return is_selected(reader, selection) && takes(pass, front || is_flat(reader.row()), style_of(reader, reader.row().style).occluded_opacity);
                         });
        const auto drawn = [&] {
            Drawing drawing{list, state, evaluation, pipeline, *view, selection, pass, now};
            std::ranges::for_each(members, std::bind_front(&Drawing::draw, &drawing));
        };
        if (std::ranges::empty(members)) {
            continue;
        }
        if (pass == Pass::tested) {
            pipeline.PushDepthTesting(true);
            const boost::scope::scope_exit tested{[&pipeline] noexcept { pipeline.PopDepthTesting(); }};
            drawn();
        } else {
            in_front(pipeline, pass == Pass::front, drawn);
        }
    }
    in_front(pipeline, true, [&] { draw_labels(list, evaluation, pipeline, *view, selection, now); });
    if (CRhinoView* const window = pipeline.GetRhinoView(); window != nullptr && is_animating(list, evaluation, now)) {
        window->Redraw();
    }
}

auto pick(List& list, const CRhinoViewport& viewport, ON_2dPoint pointer, const Selection& selection) -> std::optional<Hit> {
    const auto found = std::ranges::find(list.evaluations, viewport.RuntimeSerialNumber(), &Evaluation::viewport);
    ON_Xform camera;
    if (found == list.evaluations.end() || magic_enum::enum_flags_test(list.rows.presence, rasm_rhino_presence_flags_hidden) || !viewport.VP().GetXform(ON::world_cs, ON::camera_cs, camera)) {
        return std::nullopt;
    }
    Evaluation& evaluation = *found;
    return std::ranges::fold_left(indices_of(parts_of(list, selection)) | std::views::transform([&list, &evaluation](std::uint32_t index) {
                                      return Reader{list, evaluation, index};
                                  }) | std::views::filter([&selection](const Reader& reader) { return is_selected(reader, selection) && reader.placement().state != rasm_rhino_style_state_disabled; }),
                                  std::optional<Hit>{},
                                  [&](std::optional<Hit> best, const Reader& reader) {
                                      const std::optional<Hit> hit = hit_of(reader, viewport, camera, selection, pointer);
                                      return hit && (!best || hit->distance < best->distance || (!(best->distance < hit->distance) && hit->depth < best->depth)) ? hit : best;
                                  });
}

auto pick(List& list, const CRhinoPickContext& context, const Selection& selection) -> std::optional<Hit> {
    const CRhinoViewport* const viewport = context.m_view == nullptr ? nullptr : &context.m_view->ActiveViewport();
    ON_Xform screen;
    if (viewport == nullptr || !viewport->VP().GetXform(ON::world_cs, ON::screen_cs, screen)) {
        return std::nullopt;
    }
    const ON_3dPoint pointer = screen * context.m_pick_line.from;
    return pick(list, *viewport, ON_2dPoint{pointer.x, pointer.y}, selection);
}

auto pick(const CRhinoObject& object, List& list, const CRhinoPickContext& context, const Selection& selection, CRhinoObjRefArray& picked) -> int {
    return pick(list, context, selection)
        .transform([&](const Hit& hit) {
            CRhinoObjRef reference{&object, context};
            reference.SetSelectionPoint(hit.origin);
            reference.SetSelectionDepth(hit.depth);
            reference.SetSelectionDistance(hit.distance);
            picked.Append(reference);
            return 1;
        })
        .value_or(0);
}

auto bounds_of(List& list, std::optional<const CRhinoViewport&> viewport, Clock::time_point now) -> ON_BoundingBox {
    const auto found = viewport ? std::ranges::find(list.evaluations, viewport->RuntimeSerialNumber(), &Evaluation::viewport) : list.evaluations.end();
    Evaluation& evaluation = found != list.evaluations.end() ? *found : viewless(list, now);
    return std::ranges::fold_left(indices_of(list.rows.parts) | std::views::filter([&](std::uint32_t index) {
                                      return evaluation.placements[index].shown > 0.0 && list.rows.parts[index].frame_kind != rasm_rhino_frame_kind_screen;
                                  }),
                                  ON_BoundingBox::EmptyBoundingBox,
                                  [&](ON_BoundingBox box, std::uint32_t index) {
                                      box.Union(part_bounds(Reader{list, evaluation, index}, viewport, now));
                                      return box;
                                  });
}

auto span_of(List& list, const CRhinoViewport& viewport, std::optional<ON_4iRect> port, std::uint32_t part) -> std::optional<double> {
    const auto found = std::ranges::find(list.evaluations, viewport.RuntimeSerialNumber(), &Evaluation::viewport);
    if (found == list.evaluations.end() || part >= list.rows.parts.size()) {
        return std::nullopt;
    }
    Evaluation& evaluation = *found;
    const Reader reader{list, evaluation, part};
    const ON_Xform logical = ON_Xform::DiagonalTransformation(1.0 / evaluation.dpi, 1.0 / evaluation.dpi, 1.0);
    const std::optional<ON_Xform> device = reader.row().frame_kind == rasm_rhino_frame_kind_screen
                                               ? cell_device_of(reader, viewport, port).transform([&logical](const ON_Xform& cell) { return logical * cell; })
                                               : std::optional{evaluation.screen};
    const ON_BoundingBox box = device ? screen_box_of(reader, *device) : ON_BoundingBox::EmptyBoundingBox;
    const double extent = box.IsValid() ? std::max(box.m_max.x - box.m_min.x, box.m_max.y - box.m_min.y) : 0.0;
    return extent > 0.0 ? std::optional{extent} : std::nullopt;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status
rasm_rhino_display_list_values_set(rasm_rhino_session* session, rasm_rhino_handle handle, uint32_t first, const double* _Nullable values, size_t count, rasm_rhino_transition transition) noexcept {
    const Clock::time_point now = Clock::now();
    return status_of(session->display->lists.find(handle).and_then([&](std::shared_ptr<List>& held_list) {
        return elements_of(values, count).and_then([&](std::span<const double> given) {
            return transition_of(transition).and_then([&](const rasm_rhino_transition& checked) { return ease(*held_list, first, given, checked, now); });
        });
    }));
}

extern "C" rasm_rhino_status rasm_rhino_display_list_bounds_read(rasm_rhino_session* session, rasm_rhino_handle handle, rasm_rhino_bounding_box* bounds) noexcept {
    const Clock::time_point now = Clock::now();
    return status_of(
        session->display->lists.find(handle).transform([now](std::shared_ptr<List>& held_list) { return std::bit_cast<rasm_rhino_bounding_box>(bounds_of(*held_list, std::nullopt, now)); }), *bounds);
}

extern "C" rasm_rhino_status rasm_rhino_display_list_draw(rasm_rhino_session* session, rasm_rhino_handle handle, void* pipeline) noexcept {
    const Clock::time_point now = Clock::now();
    return status_of(session->display->lists.find(handle).transform(
        [&](std::shared_ptr<List>& held_list) { draw(*held_list, *session->display, *static_cast<CRhinoDisplayPipeline*>(pipeline), Selection{}, now); }));
}

}
