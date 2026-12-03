#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>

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
    Occluded,
    Tested,
    Front,
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::uint16_t hidden_line_pattern = 0xCCCCU;

constexpr float hidden_line_on = static_cast<float>(std::countl_one(hidden_line_pattern));

constexpr float hidden_line_off = static_cast<float>(std::countr_zero(hidden_line_pattern));

constexpr std::int32_t foremost = std::numeric_limits<std::int32_t>::max();

// --- [MODELS] --------------------------------------------------------------------------

struct PartFrame {
    ON_Xform xform;
    ON_Xform sized;
    ON_3dPoint origin;
    bool ahead;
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

auto every(std::size_t count) noexcept { return std::views::indices(static_cast<std::uint32_t>(count)); }

auto parts_of(const List& list, const Selection& selection) noexcept -> RasmRhinoRange {
    return selection.parts.value_or(RasmRhinoRange{.first = 0U, .count = static_cast<std::uint32_t>(list.rows.parts.size())});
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

auto placement_coordinate(const List& list, const Evaluation& evaluation, std::uint32_t reader, const RasmRhinoOperation& operation) noexcept [[clang::nonallocating]] -> double {
    const ON_3dPoint& origin = evaluation.placements[operation.component].origin;
    const std::array<double, 3> point{origin.x, origin.y, origin.z};
    const bool crosses = list.rows.parts[reader].frame_kind == RasmRhinoFrameKindScreen && list.rows.parts[operation.component].frame_kind != RasmRhinoFrameKindScreen;
    return transform_point(evaluation.placements[reader].inverse, crosses ? transform_point(evaluation.cell_inverses[reader], transform_point(evaluation.screen, point)) : point)[operation.axis];
}

auto next(const List& list, const Evaluation& evaluation, std::uint32_t part, Source source, std::span<double> stack, std::size_t top, const RasmRhinoOperation& operation) noexcept
    [[clang::nonallocating]] -> std::size_t {
    const auto push = [stack, top](double value) noexcept {
        stack[top] = value;
        return top + 1U;
    };
    const auto fold = [stack, top](auto combine) noexcept {
        stack[top - 2U] = combine(stack[top - 2U], stack[top - 1U]);
        return top - 1U;
    };
    switch (operation.kind) {
    case RasmRhinoOperationKindConstant:
        return push(operation.constant);
    case RasmRhinoOperationKindComponent:
        return push(source == Source::Initial ? list.values[operation.component].initial : list.values[operation.component].current);
    case RasmRhinoOperationKindInitial:
        return push(list.values[operation.component].initial);
    case RasmRhinoOperationKindRequested:
        return push(list.values[operation.component].requested);
    case RasmRhinoOperationKindPlaced:
        return push(placement_coordinate(list, evaluation, part, operation));
    case RasmRhinoOperationKindState:
        return push(static_cast<double>(std::to_underlying(evaluation.placements[operation.component].state)));
    case RasmRhinoOperationKindModifier:
        return push(operation.component != 0U && (list.interaction.modifiers & operation.component) == operation.component ? 1.0 : 0.0);
    case RasmRhinoOperationKindPointSize:
        return push(evaluation.point_size);
    case RasmRhinoOperationKindAdd:
        return fold([](double left, double right) noexcept { return left + right; });
    case RasmRhinoOperationKindSubtract:
        return fold([](double left, double right) noexcept { return left - right; });
    case RasmRhinoOperationKindMultiply:
        return fold([](double left, double right) noexcept { return left * right; });
    case RasmRhinoOperationKindDivide:
        return fold([](double left, double right) noexcept { return left / right; });
    case RasmRhinoOperationKindPower:
        return fold([](double left, double right) noexcept { return std::pow(left, right); });
    case RasmRhinoOperationKindLogarithm:
        return fold([](double left, double right) noexcept { return std::log(left) / std::log(right); });
    case RasmRhinoOperationKindMinimum:
        return fold([](double left, double right) noexcept { return std::fmin(left, right); });
    case RasmRhinoOperationKindMaximum:
        return fold([](double left, double right) noexcept { return std::fmax(left, right); });
    case RasmRhinoOperationKindLess:
        return fold([](double left, double right) noexcept { return left < right ? 1.0 : 0.0; });
    case RasmRhinoOperationKindEqual:
        return fold([](double left, double right) noexcept { return equal(left, right) ? 1.0 : 0.0; });
    case RasmRhinoOperationKindCosine:
        return fold([](double left, double right) noexcept { return left * std::cos(right); });
    case RasmRhinoOperationKindSine:
        return fold([](double left, double right) noexcept { return left * std::sin(right); });
    case RasmRhinoOperationKindArctangent:
        return fold([](double left, double right) noexcept { return std::atan2(left, right); });
    }
    unreachable_enumerator();
}

auto run(const List& list, Evaluation& evaluation, std::uint32_t part, RasmRhinoRange program, Source source) noexcept [[clang::nonallocating]] -> double {
    const std::span<double> stack{evaluation.stack};
    const std::size_t top = std::ranges::fold_left(slice(list.rows.operations, program), std::size_t{0}, [&](std::size_t held, const RasmRhinoOperation& operation) noexcept {
        return next(list, evaluation, part, source, stack, held, operation);
    });
    return stack[top - 1U];
}

// --- [STATES]

auto state_of(const List& list, std::uint32_t part, const Interaction& interaction) -> RasmRhinoStyleState {
    const Rows& rows = list.rows;
    const std::uint32_t group = rows.parts[part].group;
    const auto grouped = [&rows, group](std::optional<std::uint32_t> held) { return held.transform([&rows](std::uint32_t index) { return rows.parts[index].group; }) == group; };
    const auto disabled = [&list, &rows](std::uint32_t index) { return has_flag(rows.parts[index].flags, RasmRhinoPartFlagBitsDisabled) || rows.facts[index].locked || list.marked[index].locked; };
    const auto selected = [&list](std::uint32_t index) {
        const RasmRhinoInput& input = list.rows.parts[index].input;
        return list.marked[index].selected || (input.kind == RasmRhinoInputKindChoose && equal(list.values[input.component].current, input.choice));
    };
    const std::optional<std::uint32_t> held = interaction.pressed.transform([](const Press& press) { return press.part; });
    const bool faulted = interaction.pressed.transform([](const Press& press) { return press.faulted; }).value_or(false);
    return has_flag(rows.presence, RasmRhinoPresenceFlagBitsDisabled) || disabled(part) || disabled(group) ? RasmRhinoStyleStateDisabled
           : grouped(held)                                                                                 ? (faulted ? RasmRhinoStyleStateFaulted : RasmRhinoStyleStatePressed)
           : selected(part) || selected(group)                                                             ? RasmRhinoStyleStateSelected
           : grouped(interaction.hovered)                                                                  ? RasmRhinoStyleStateHover
                                                                                                           : RasmRhinoStyleStateIdle;
}

auto record(List& list, std::uint32_t part, RasmRhinoStyleState from, RasmRhinoStyleState to, Clock::time_point now) -> void {
    if (from != to && list.changes[part].to != to) {
        list.changes[part] = Change{.at = now, .from = from, .to = to};
    }
}

// --- [TIMES]

auto elapsed_seconds(Clock::time_point since, Clock::time_point now) -> double { return now > since ? std::chrono::duration<double>(now - since).count() : 0.0; }

auto is_running(const RasmRhinoTransition& transition, Clock::time_point since, Clock::time_point now) -> bool { return transition.seconds > 0.0 && elapsed_seconds(since, now) < transition.seconds; }

auto progress(const RasmRhinoTransition& transition, Clock::time_point since, Clock::time_point now) -> std::optional<double> {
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
    static_cast<void>(ON_EvaluateBezier(1, false, 4, 1, heights.data(), 0.0, 1.0, 0, inside == real.end() ? time : *inside, 1, &height));
    return height;
}

auto latest_of(const List& list, std::uint32_t part) -> Clock::time_point {
    return std::ranges::fold_left(
        list.rows.facts[part].reads, Clock::time_point{}, [&list](Clock::time_point held, std::uint32_t component) { return std::max(held, list.values[component].changed); });
}

// --- [PAINTS]

auto mix(const ON_Color& from, const ON_Color& to, double time) -> ON_Color {
    ON_4fColor blended{from};
    blended.BlendTo(static_cast<float>(time), ON_4fColor{to});
    return static_cast<ON_Color>(blended);
}

auto paint_of(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoPaint& paint) noexcept -> ON_Color {
    const std::span<const RasmRhinoStop> stops = slice(list.rows.stops, paint.stops);
    const auto color = [&](const RasmRhinoStop& stop) { return color_at(list, evaluation, part, stop.color_components, stop.color); };
    const auto position = [&](const RasmRhinoStop& stop) { return evaluate(list, evaluation, part, stop.position); };
    if (stops.empty()) {
        return color_at(list, evaluation, part, paint.color_components, paint.color);
    }
    const double at = evaluate(list, evaluation, part, paint.at);
    const auto upper = std::ranges::find_if(stops, [&](const RasmRhinoStop& stop) { return position(stop) >= at; });
    return upper == stops.begin() ? color(stops.front())
           : upper == stops.end() ? color(stops.back())
                                  : [&] {
                                        const RasmRhinoStop& lower = *std::ranges::prev(upper);
                                        const double from = position(lower);
                                        const double span = position(*upper) - from;
                                        return mix(color(lower), color(*upper), span > 0.0 ? (at - from) / span : 1.0);
                                    }();
}

// --- [LOOKS]

auto state_style_of(const RasmRhinoStyle& row [[clang::lifetimebound]], RasmRhinoStyleState state) noexcept -> const RasmRhinoStateStyle& { return std::span{row.states}[std::to_underlying(state)]; }

auto resolve_look(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoStyle& row, RasmRhinoStyleState state) -> Look {
    const RasmRhinoStateStyle& surface = state_style_of(row, state);
    const auto scalar = [&](const RasmRhinoScalar& held) { return evaluate(list, evaluation, part, held); };
    const auto paint = [&](const RasmRhinoPaint& held) { return paint_of(list, evaluation, part, held); };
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
        .dpi = evaluation.dpi,
        .halo_width = surface.halo_width,
        .dash_on = surface.dash_on,
        .dash_off = surface.dash_off,
    };
}

auto blend(const Look& from, const Look& to, double time) -> Look {
    const auto number = [time](double start, double end) { return std::lerp(start, end, time); };
    const auto length = [time](float start, float end) { return std::lerp(start, end, static_cast<float>(time)); };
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
        .halo_width = length(from.halo_width, to.halo_width),
        .dash_on = length(from.dash_on, to.dash_on),
        .dash_off = length(from.dash_off, to.dash_off),
    };
}

auto facing(const List& list, const Evaluation& evaluation, std::uint32_t part, const RasmRhinoStyle& row) -> double {
    const RasmRhinoInput& input = list.rows.parts[part].input;
    const std::span<const RasmRhinoMotion> motions = input.kind == RasmRhinoInputKindHold ? slice(list.rows.motions, list.rows.drags[input.drag].motions) : std::span<const RasmRhinoMotion>{};
    const std::uint32_t axes = motions.empty() ? 0U : motions.front().axes;
    const int count = std::popcount(axes);
    const bool fades = row.fade_high > row.fade_low && count != 0 && count != 3 && motions.front().kind != RasmRhinoMotionKindAlong;
    const CRhinoViewport* const viewport = fades ? CRhinoViewport::FromRuntimeSerialNumber(evaluation.viewport) : nullptr;
    if (viewport == nullptr) {
        return 1.0;
    }
    const ON_Plane plane = frame_of(motions.front().plane);
    const ON_Plane frame = frame_of(list.rows.parts[part].frame);
    const std::array<ON_3dVector, 3> directions{plane.xaxis, plane.yaxis, plane.zaxis};
    const bool line = count == 1 && motions.front().kind != RasmRhinoMotionKindRotate;
    const double measure = [&] {
        const ON_3dVector& axis = directions[static_cast<std::size_t>(std::countr_zero(count == 2 ? (~axes & 7U) : axes))];
        ON_3dVector direction = evaluation.placements[part].xform * ON_3dVector{axis * frame.xaxis, axis * frame.yaxis, axis * frame.zaxis};
        return direction.Unitize() ? std::fabs(direction * viewport->VP().CameraZ()) : 1.0;
    }();
    const double seen = line ? 1.0 - measure : measure;
    return std::clamp((seen - static_cast<double>(row.fade_low)) / static_cast<double>(row.fade_high - row.fade_low), 0.0, 1.0);
}

auto inactive_of(const List& list, std::uint32_t part, const RasmRhinoStyle& row, Clock::time_point now) -> double {
    return list.interaction.pressed
        .transform([&](const Press& press) {
            const std::uint32_t held = press.part;
            const bool spared = list.rows.parts[held].group == list.rows.parts[part].group
                                || std::ranges::any_of(list.rows.facts[part].reads, [&](std::uint32_t component) { return std::ranges::binary_search(list.rows.facts[held].writes, component); });
            return spared ? 0.0 : progress(state_style_of(row, RasmRhinoStyleStatePressed).transition, list.changes[held].at, now).value_or(1.0);
        })
        .value_or(0.0);
}

auto look_with(const List& list, Evaluation& evaluation, std::uint32_t part, std::uint32_t style, RasmRhinoStyleState state, Clock::time_point now) -> Look {
    const RasmRhinoStyle& row = style_of(list, evaluation, style);
    const RasmRhinoTransition& transition = state_style_of(row, state).transition;
    const Change& change = list.changes[part];
    const Look entered = resolve_look(list, evaluation, part, row, state);
    Look look = (change.to == state ? progress(transition, change.at, now) : std::nullopt)
                    .transform([&](double time) { return blend(resolve_look(list, evaluation, part, row, change.from), entered, time); })
                    .value_or(entered);
    const double inactive = inactive_of(list, part, row, now);
    look.halo = progress(transition, latest_of(list, part), now).transform([&](double time) { return mix(paint_of(list, evaluation, part, row.preview), look.halo, time); }).value_or(look.halo);
    look.width *= std::lerp(1.0, static_cast<double>(row.inactive_width), inactive);
    look.opacity *= evaluation.placements[part].shown * facing(list, evaluation, part, row) * std::lerp(1.0, static_cast<double>(row.inactive_opacity), inactive);
    return look;
}

auto readout_look_of(const List& list, Evaluation& evaluation, std::uint32_t part, Clock::time_point now) -> Look {
    const RasmRhinoStyleState state = evaluation.placements[part].state;
    return look_with(list, evaluation, part, list.rows.parts[part].readout_style, list.interaction.focused == part && state == RasmRhinoStyleStateIdle ? RasmRhinoStyleStateFocused : state, now);
}

auto fade(Look look, float opacity) -> Look {
    look.opacity *= static_cast<double>(opacity);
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
    const double depth = static_cast<double>(std::max({std::abs(port.right - port.left), std::abs(port.bottom - port.top), 1}));
    ON_Viewport pixels;
    pixels.SetProjection(ON::parallel_view);
    pixels.SetCameraLocation(ON_3dPoint{0.0, 0.0, -depth});
    pixels.SetCameraDirection(ON_3dVector::ZAxis);
    pixels.SetCameraUp(-ON_3dVector::YAxis);
    pixels.SetFrustum(static_cast<double>(port.left), static_cast<double>(port.right), -static_cast<double>(port.bottom), -static_cast<double>(port.top), 0.5 * depth, 1.5 * depth);
    pixels.SetScreenPort(port.left, port.right, port.bottom, port.top, 0, 1);
    return pixels;
}

auto projection_of(const List& list, std::uint32_t part, const ON_4iRect& view, const ON_4iRect& cell) -> ON_Viewport {
    const std::optional<ON_Viewport>& stated = list.rows.facts[part].projection;
    if (!stated) {
        return port_viewport_of(view);
    }
    ON_Viewport projected{*stated};
    double aspect = 0.0;
    if (projected.SetScreenPort(cell.left, cell.right, cell.bottom, cell.top, 0, 1) && projected.GetScreenPortAspect(aspect)) {
        static_cast<void>(projected.SetFrustumAspect(aspect));
    }
    return projected;
}

auto is_flat(const RasmRhinoPart& part) noexcept -> bool { return part.frame_kind == RasmRhinoFrameKindScreen && part.projection.count == 0U; }

auto prefix_of(const RasmRhinoPart& part, const ON_4iRect& cell, double dpi) -> ON_Xform {
    return part.projection.count == 0U ? ON_Xform::TranslationTransformation(static_cast<double>(cell.left), static_cast<double>(cell.top), 0.0) * ON_Xform::DiagonalTransformation(dpi, dpi, 1.0)
                                       : ON_Xform::IdentityTransformation;
}

auto device_of(const ON_Viewport& projection, const ON_Xform& prefix) -> std::optional<ON_Xform> {
    ON_Xform screen;
    return projection.GetXform(ON::world_cs, ON::screen_cs, screen) ? std::optional{screen * prefix} : std::nullopt;
}

auto cell_device_of(const List& list, const Evaluation& evaluation, const CRhinoViewport& viewport, std::uint32_t part, std::optional<ON_4iRect> cell) -> std::optional<ON_Xform> {
    ON_4iRect port{};
    return cell && viewport.VP().GetScreenPort(&port.left, &port.right, &port.bottom, &port.top)
               ? device_of(projection_of(list, part, port, *cell), prefix_of(list.rows.parts[part], *cell, evaluation.dpi))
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
                       .document = document == nullptr ? std::nullopt : std::optional<const CRhinoDoc&>{*document},
                       .camera = camera,
                       .device = device,
                       .local = local,
                       .projection = viewport.ViewProjectionContentHash(),
                       .port = port,
                       .dpi = static_cast<double>(pipeline.DpiScale()),
                       .point_size = static_cast<double>(attributes->m_nPointSize),
                       .serial = rhino->RuntimeSerialNumber(),
                       .dark = dark_of(ground_of(*attributes, window == nullptr ? std::nullopt : std::optional<const CRhinoView&>{*window})),
                   }}
                 : std::nullopt;
}

auto empty_view() -> View { return {.camera = ON_Xform::IdentityTransformation, .device = ON_Xform::IdentityTransformation, .local = ON_Xform::IdentityTransformation, .dpi = 1.0}; }

// --- [PLACEMENTS]

auto along(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoMotion& motion, const ON_Plane& plane, double value) -> ON_Xform {
    const std::array<double, 1> values{value};
    std::array<ON_3dPoint, 1> points{};
    std::array<ON_3dVector, 1> tangents{};
    sample(list, evaluation, part, list.rows.rails[motion.rail], values, points, tangents);
    const ON_Xform followed = [&] {
        ON_Xform rotation = ON_Xform::IdentityTransformation;
        if (has_flag(motion.flags, RasmRhinoMotionFlagBitsFollowsTangent) && tangents[0].IsNotZero()) {
            rotation.Rotation(plane.xaxis, tangents[0], plane.origin);
        }
        return rotation;
    }();
    return ON_Xform::TranslationTransformation(points[0] - plane.origin) * followed;
}

template <std::invocable<std::size_t> Values>
auto motion_at(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoMotion& motion, Values value_at, Source source) -> ON_Xform {
    const ON_Plane plane = frame_at(list, evaluation, part, motion.plane, motion.origin, source);
    if (moves_plane(motion)) {
        return ON_Xform::RotationTransformation(plane, plane_at(value_at));
    }
    const std::array<ON_3dVector, 3> directions{plane.xaxis, plane.yaxis, plane.zaxis};
    const auto mapped = [&](std::size_t index) { return motion_value_of(list, evaluation, part, motion, index, value_at(index), source); };
    auto axes = std::views::zip(std::views::iota(0UZ), std::views::iota(0UZ, directions.size()) | std::views::filter([mask = motion.axes](std::size_t axis) { return (mask & (1U << axis)) != 0U; }));
    switch (motion.kind) {
    case RasmRhinoMotionKindTranslate:
        return ON_Xform::TranslationTransformation(std::ranges::fold_left(axes, ON_3dVector::ZeroVector, [&](const ON_3dVector& sum, const auto& pair) {
            const auto [index, axis] = pair;
            return sum + (mapped(index) * directions[axis]);
        }));
    case RasmRhinoMotionKindRotate:
        return std::ranges::fold_left(axes, ON_Xform::IdentityTransformation, [&](const ON_Xform& product, const auto& pair) {
            const auto [index, axis] = pair;
            return product * ON_Xform::RotationTransformationFromAngleRadians(mapped(index), directions[axis], plane.origin);
        });
    case RasmRhinoMotionKindScale: {
        const std::array<double, 3> factors = std::ranges::fold_left(axes, std::array{1.0, 1.0, 1.0}, [&](std::array<double, 3> held, const auto& pair) {
            const auto [index, axis] = pair;
            held[axis] = mapped(motion.components.count == 1U ? 0U : index);
            return held;
        });
        return ON_Xform::ScaleTransformation(plane, factors[0], factors[1], factors[2]);
    }
    case RasmRhinoMotionKindAlong:
        return along(list, evaluation, part, motion, plane, value_at(0U));
    }
    unreachable_enumerator();
}

auto motions_of(const List& list, Evaluation& evaluation, std::uint32_t part, RasmRhinoRange motions, Source source) -> ON_Xform {
    return std::ranges::fold_left(slice(list.rows.motions, motions), ON_Xform::IdentityTransformation, [&](const ON_Xform& product, const RasmRhinoMotion& motion) {
        const std::span<const Value> values = slice(list.values, motion.components);
        return product * motion_at(list, evaluation, part, motion, [values, source](std::size_t index) { return source == Source::Initial ? values[index].initial : values[index].current; }, source);
    });
}

auto part_frame_of(const List& list, Evaluation& evaluation, const View& view, std::uint32_t index, Source source) -> PartFrame {
    const RasmRhinoPart& part = list.rows.parts[index];
    const ON_Xform motion = motions_of(list, evaluation, index, part.motions, source);
    const ON_Xform xform = motion * framing_of(list, evaluation, index, source);
    const ON_3dPoint placed = motion * place_of(list, evaluation, index, part.origin, source);
    double pixels = 0.0;
    const ON_Xform scaled = ON_Xform::DiagonalTransformation(view.viewport && view.viewport->GetWorldToScreenScale(placed, &pixels) && pixels > 0.0 ? evaluation.dpi / pixels : 0.0);
    const bool ahead = !view.viewport || !view.viewport->IsPerspectiveProjection() || (view.camera * placed).z < 0.0;
    switch (part.frame_kind) {
    case RasmRhinoFrameKindModel:
    case RasmRhinoFrameKindScreen:
        return PartFrame{.xform = xform, .sized = xform, .origin = placed, .ahead = true};
    case RasmRhinoFrameKindSized:
        return PartFrame{.xform = xform, .sized = xform * scaled, .origin = placed, .ahead = ahead};
    case RasmRhinoFrameKindFacing:
        return PartFrame{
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
    const auto times = static_cast<double>(copy);
    return ON_Xform::TranslationTransformation(times * placement.offset) * ON_Xform::RotationTransformationFromAngleRadians(times * placement.rotation, ON_3dVector::ZAxis, ON_3dPoint::Origin);
}

auto place(List& list, Evaluation& evaluation, const View& view, std::uint32_t index, Clock::time_point now) -> void {
    const RasmRhinoPart& part = list.rows.parts[index];
    Placement& placement = evaluation.placements[index];
    placement.sized = ON_Xform::IdentityTransformation;
    placement.inverse = ON_Xform::IdentityTransformation;
    const PartFrame framed = part_frame_of(list, evaluation, view, index, Source::Current);
    const double target = std::clamp(evaluate(list, evaluation, index, part.shown), 0.0, 1.0);
    const double seconds = state_style_of(style_of(list, evaluation, part.style), placement.state).transition.seconds;
    const double step = seconds > 0.0 ? elapsed_seconds(std::max({evaluation.at, list.changes[index].at, latest_of(list, index)}), now) / seconds : std::numeric_limits<double>::infinity();
    const double repeat = evaluate(list, evaluation, index, part.repeat);
    const long copies = std::isfinite(repeat) ? std::lround(repeat) : 1L;
    const double shown = placement.shown + std::clamp(target - placement.shown, -step, step);
    placement = Placement{
        .xform = framed.xform,
        .sized = framed.sized,
        .inverse = framed.sized.Inverse(),
        .origin = framed.origin,
        .offset = place_of(list, evaluation, index, part.repeat_offset, Source::Current) - ON_3dPoint::Origin,
        .rotation = evaluate(list, evaluation, index, part.repeat_rotation),
        .shown = shown,
        .copies = copies > 1L && std::in_range<std::uint32_t>(copies) ? static_cast<std::uint32_t>(copies) : 1U,
        .state = placement.state,
        .visible = framed.ahead && shown > 0.0 && !has_flag(list.rows.presence, RasmRhinoPresenceFlagBitsHidden),
    };
    if (placement.visible) {
        placement.opacity = look_of(list, evaluation, index, now).opacity;
    }
}

auto readout_of(const List& list, Evaluation& evaluation, const View& view, std::uint32_t index, Clock::time_point now) -> std::optional<Run> {
    const RasmRhinoPart& part = list.rows.parts[index];
    const Placement& placement = evaluation.placements[index];
    if (part.readout.count == 0U || !placement.visible) {
        return std::nullopt;
    }
    const Look look = readout_look_of(list, evaluation, index, now);
    const RasmRhinoStyle& row = look.row.get();
    ON_wString text = readout_text_of(list, evaluation, index, part.readout, view.document);
    return look.opacity <= 0.0 || text.IsEmpty()
               ? std::nullopt
               : std::optional{measure(std::move(text), list.rows.fonts[row.font], look.font_size * evaluation.dpi, static_cast<double>(row.tracking) * evaluation.dpi, row.flags)};
}

auto resolve(List& list, Evaluation& evaluation, const View& view, Clock::time_point now, bool settled) -> void {
    for (const std::uint32_t part : every(list.rows.parts.size())) {
        const RasmRhinoStyleState state = state_of(list, part, list.interaction);
        if (settled) {
            record(list, part, evaluation.placements[part].state, state, now);
        }
        evaluation.placements[part].state = state;
    }
    for (const std::uint32_t part : list.rows.order) {
        place(list, evaluation, view, part, now);
    }
    for (const std::uint32_t part : every(list.rows.parts.size())) {
        evaluation.readouts[part] = readout_of(list, evaluation, view, part, now);
    }
    for (const std::uint32_t primitive : every(list.rows.primitives.size())) {
        build(list, evaluation, primitive, Source::Current, evaluation.built[primitive]);
    }
    const std::optional<std::uint32_t> held = list.interaction.pressed.transform([](const Press& press) { return press.part; });
    if (held && style_of(list, evaluation, list.rows.parts[*held].style).ghosted_opacity > 0.0F) {
        for (const std::uint32_t primitive : indices_of(list.rows.parts[*held].primitives)) {
            build(list, evaluation, primitive, Source::Initial, evaluation.ghosted[primitive]);
        }
    }
}

// --- [EVALUATIONS]

auto evaluation_for(List& list, unsigned int viewport) -> Evaluation& {
    const auto found = std::ranges::find(list.evaluations, viewport, &Evaluation::viewport);
    return found != list.evaluations.end() ? *found
                                           : list.evaluations.emplace_back(Evaluation{
                                                 .results = std::vector<double>(list.rows.operations.size()),
                                                 .stamps = std::vector<std::optional<std::uint64_t>>(list.rows.operations.size()),
                                                 .stack = std::vector<double>(std::max(list.rows.stack, std::size_t{1})),
                                                 .placements = std::vector<Placement>(list.rows.parts.size()),
                                                 .cell_inverses = std::vector<ON_Xform>(list.rows.parts.size(), ON_Xform::IdentityTransformation),
                                                 .built = std::vector<PrimitiveCache>(list.rows.primitives.size()),
                                                 .ghosted = std::vector<PrimitiveCache>(list.rows.primitives.size()),
                                                 .marks = std::vector<Marks>(list.rows.primitives.size()),
                                                 .readouts = std::vector<std::optional<Run>>(list.rows.parts.size()),
                                                 .candidates = {},
                                                 .points = {},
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
    evaluation.projection = view.projection;
    evaluation.dpi = view.dpi * list.rows.scale;
    evaluation.point_size = view.point_size;
    evaluation.dark = view.dark;
    ON_SHA1 sha1;
    sha1.AccumulateUnsigned64(list.revision);
    sha1.AccumulateSubHash(evaluation.projection);
    sha1.AccumulateDouble(evaluation.dpi);
    sha1.AccumulateDouble(evaluation.point_size);
    sha1.AccumulateBool(evaluation.dark);
    if (is_animating(list, evaluation, now)) {
        sha1.AccumulateUnsigned64(static_cast<std::uint64_t>(now.time_since_epoch().count()));
    }
    if (const std::uint64_t digest = digest_of(sha1); digest != evaluation.revision) {
        const bool settled = evaluation.revision.has_value();
        evaluation.revision = digest;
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

auto screen_box_of(const List& list, Evaluation& evaluation, std::uint32_t index, const ON_Xform& device) -> ON_BoundingBox {
    const ON_Xform placed = device * evaluation.placements[index].sized;
    return std::ranges::fold_left(indices_of(list.rows.parts[index].primitives), ON_BoundingBox::EmptyBoundingBox, [&](ON_BoundingBox box, std::uint32_t primitive) {
        const ON_BoundingBox local = bounds_of(list, evaluation, primitive);
        std::array<ON_3dPoint, 8> corners{};
        if (local.IsValid() && local.GetCorners(corners.data())) {
            for (const ON_3dPoint& corner : corners) {
                const ON_3dPoint point = placed * corner;
                static_cast<void>(box.Set(ON_2dPoint{point.x, point.y}, true));
            }
        }
        return box;
    });
}

auto rotated_box_of(const Run& run, ON_2dPoint at, double angle, double inset_x, double inset_y) -> ON_BoundingBox {
    const std::array<ON_2dPoint, 4> corners{
        ON_2dPoint{run.min.x - inset_x, run.min.y - inset_y},
        ON_2dPoint{run.max.x + inset_x, run.min.y - inset_y},
        ON_2dPoint{run.max.x + inset_x, run.max.y + inset_y},
        ON_2dPoint{run.min.x - inset_x, run.max.y + inset_y},
    };
    return std::ranges::fold_left(corners, ON_BoundingBox::EmptyBoundingBox, [at, angle](ON_BoundingBox box, const ON_2dPoint& corner) {
        ON_2dPoint point{at.x + corner.x, at.y - corner.y};
        point.Rotate(-angle, at);
        static_cast<void>(box.Set(point, true));
        return box;
    });
}

auto alignment_of(const Run& run, const RasmRhinoLabel& label) -> ON_2dVector {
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

auto verdict_of(const ON_BoundingBox& box, Verdict verdict) noexcept -> Verdict { return box.IsValid() ? verdict : Verdict::Refused; }

auto label_of(List& list, Evaluation& evaluation, std::uint32_t index, std::uint32_t primitive, const ON_Xform& device, double depth, Verdict verdict) -> void {
    const RasmRhinoLabel& label = list.rows.primitives[primitive].data.label;
    const RasmRhinoStyle& row = style_of(list, evaluation, list.rows.parts[index].style);
    const ON_3dPoint anchor = device * evaluation.placements[index].sized * place_of(list, evaluation, index, label.at, Source::Current);
    const double dpi = evaluation.dpi;
    for (const auto [run, lettered] : std::views::zip(std::views::iota(0U), evaluation.built[primitive].runs)) {
        const ON_2dVector aligned = alignment_of(lettered, label);
        const ON_2dPoint at{anchor.x + (static_cast<double>(label.offset.width) * dpi) + aligned.x, anchor.y - (static_cast<double>(label.offset.height) * dpi) - aligned.y};
        const ON_BoundingBox box = rotated_box_of(lettered, at, 0.0, static_cast<double>(row.inset_x) * dpi, static_cast<double>(row.inset_y) * dpi);
        evaluation.candidates.push_back(Candidate{
            .at = at,
            .min = box.m_min,
            .max = box.m_max,
            .depth = depth,
            .part = index,
            .primitive = primitive,
            .run = run,
            .priority = label.priority,
            .claim = Claim::Label,
            .verdict = verdict_of(box, verdict),
        });
    }
}

auto ruler_of(
    List& list, Evaluation& evaluation, const CRhinoDisplayPipeline& pipeline, const View& view, std::uint32_t index, std::uint32_t primitive, const Look& look, double depth, Verdict verdict)
    -> void {
    const RasmRhinoStyle& row = style_of(list, evaluation, list.rows.primitives[primitive].data.ruler.label_style);
    const Marks& marks = marks_of(list, evaluation, primitive, look, view, pipeline);
    const double dpi = evaluation.dpi;
    for (const auto [label, mark] : std::views::zip(std::views::iota(0U), marks.labels)) {
        const ON_BoundingBox box = rotated_box_of(marks.runs[mark.run], mark.at, mark.angle, static_cast<double>(row.inset_x) * dpi, static_cast<double>(row.inset_y) * dpi);
        evaluation.candidates.push_back(Candidate{
            .at = mark.at,
            .min = box.m_min,
            .max = box.m_max,
            .angle = mark.angle,
            .depth = depth,
            .part = index,
            .primitive = primitive,
            .run = label,
            .claim = Claim::Tick,
            .verdict = verdict_of(box, verdict),
        });
    }
}

auto bisector_of(const List& list, Evaluation& evaluation, std::uint32_t index, const ON_Xform& device) -> std::optional<ON_Line> {
    const std::span<const RasmRhinoPrimitive> primitives = slice(list.rows.primitives, list.rows.parts[index].primitives);
    const auto sector = std::ranges::find(primitives, RasmRhinoPrimitiveKindSector, &RasmRhinoPrimitive::kind);
    if (sector == primitives.end()) {
        return std::nullopt;
    }
    const RasmRhinoSector& held = sector->data.sector;
    const ON_Plane plane = frame_at(list, evaluation, index, held.plane, held.origin, Source::Current);
    const double middle = 0.5 * (evaluate(list, evaluation, index, held.from) + evaluate(list, evaluation, index, held.to));
    const double outer = evaluate(list, evaluation, index, held.outer);
    const ON_Xform placed = device * evaluation.placements[index].sized;
    const ON_3dPoint center = placed * plane.origin;
    const ON_3dPoint rim = placed * plane.PointAt(outer * std::cos(middle), outer * std::sin(middle));
    return ON_Line{ON_3dPoint{rim.x, rim.y, 0.0}, ON_3dPoint{(2.0 * rim.x) - center.x, (2.0 * rim.y) - center.y, 0.0}};
}

auto tick_direction_of(const List& list, const Evaluation& evaluation, std::uint32_t index, const ON_Xform& device) -> std::optional<ON_2dVector> {
    const ON_Xform placed = device * evaluation.placements[index].sized;
    const auto ruler = [&list](std::uint32_t primitive) { return list.rows.primitives[primitive].kind == RasmRhinoPrimitiveKindRuler; };
    ON_2dVector outward =
        std::ranges::fold_left(indices_of(list.rows.parts[index].primitives) | std::views::filter(ruler)
                                   | std::views::transform([&evaluation](std::uint32_t primitive) -> const std::vector<ON_Line>& { return evaluation.marks[primitive].lines; }) | std::views::join,
                               ON_2dVector::ZeroVector,
                               [&placed](const ON_2dVector& sum, const ON_Line& tick) {
                                   const ON_3dVector reach = (placed * tick.to) - (placed * tick.from);
                                   return sum + ON_2dVector{reach.x, reach.y};
                               });
    return outward.Unitize() ? std::optional{outward} : std::nullopt;
}

auto readout_candidate(const List& list, Evaluation& evaluation, std::uint32_t index, const Run& run, const ON_Xform& device, const ON_4iRect& port, double depth, Verdict verdict) -> Candidate {
    const RasmRhinoStyle& row = style_of(list, evaluation, list.rows.parts[index].readout_style);
    const double dpi = evaluation.dpi;
    const double inset_x = static_cast<double>(row.inset_x) * dpi;
    const double inset_y = static_cast<double>(row.inset_y) * dpi;
    const double clearance = static_cast<double>(row.gap) * dpi;
    const double width = run.max.x - run.min.x + (2.0 * inset_x);
    const double height = run.max.y - run.min.y + (2.0 * inset_y);
    const ON_BoundingBox box = [&] {
        const ON_BoundingBox drawn = screen_box_of(list, evaluation, index, device);
        const ON_3dPoint origin = device * evaluation.placements[index].origin;
        return drawn.IsValid() ? drawn : ON_BoundingBox{ON_3dPoint{origin.x, origin.y, 0.0}, ON_3dPoint{origin.x, origin.y, 0.0}};
    }();
    const ON_2dPoint middle{0.5 * (box.m_min.x + box.m_max.x), 0.5 * (box.m_min.y + box.m_max.y)};
    const ON_2dPoint placed =
        tick_direction_of(list, evaluation, index, device)
            .transform([&](const ON_2dVector& outward) {
                const auto half = [&outward](double across, double up) { return 0.5 * ((std::fabs(outward.x) * across) + (std::fabs(outward.y) * up)); };
                return middle - (outward * (half(box.m_max.x - box.m_min.x, box.m_max.y - box.m_min.y) + clearance + half(width, height)));
            })
            .or_else([&] {
                return bisector_of(list, evaluation, index, device).and_then([&](const ON_Line& ray) -> std::optional<ON_2dPoint> {
                    ON_3dVector direction = ray.Direction();
                    return direction.Unitize() ? std::optional{ON_2dPoint{ray.from.x + (direction.x * (clearance + (0.5 * width))), ray.from.y + (direction.y * (clearance + (0.5 * height)))}}
                                               : std::nullopt;
                });
            })
            .value_or([&] {
                const double left = box.m_max.x + clearance + width <= static_cast<double>(std::max(port.left, port.right)) ? box.m_max.x + clearance : box.m_min.x - clearance - width;
                return ON_2dPoint{left + (0.5 * width), middle.y};
            }());
    const double top = static_cast<double>(std::min(port.top, port.bottom)) + (0.5 * height);
    const double bottom = static_cast<double>(std::max(port.top, port.bottom)) - (0.5 * height);
    const ON_2dPoint center{placed.x, top <= bottom ? std::clamp(placed.y, top, bottom) : placed.y};
    const ON_2dPoint at{center.x - (0.5 * width) + inset_x - run.min.x, center.y + (0.5 * (run.max.y + run.min.y))};
    const ON_BoundingBox drawn = rotated_box_of(run, at, 0.0, inset_x, inset_y);
    return {
        .at = at,
        .min = drawn.m_min,
        .max = drawn.m_max,
        .depth = depth,
        .part = index,
        .priority = foremost,
        .claim = Claim::Readout,
        .verdict = verdict_of(drawn, verdict),
    };
}

auto add_candidates(List& list,
                    Evaluation& evaluation,
                    CRhinoDisplayPipeline& pipeline,
                    const View& view,
                    std::uint32_t index,
                    const ON_Xform& placed,
                    const ON_Xform& device,
                    const Look& look,
                    double depth,
                    Verdict verdict) -> void {
    for (const std::uint32_t primitive : indices_of(list.rows.parts[index].primitives)) {
        if (list.rows.primitives[primitive].kind == RasmRhinoPrimitiveKindLabel) {
            label_of(list, evaluation, index, primitive, device, depth, verdict);
        } else if (list.rows.primitives[primitive].kind == RasmRhinoPrimitiveKindRuler) {
            pipeline.PushModelTransform(pipeline.ModelTransform() * placed);
            const boost::scope::scope_exit popped{[&pipeline] noexcept { pipeline.PopModelTransform(); }};
            ruler_of(list, evaluation, pipeline, view, index, primitive, look, depth, verdict);
        }
    }
}

auto order_of(const Candidate& candidate) noexcept [[clang::nonallocating]] -> Order {
    return Order{.precedence = -static_cast<std::int64_t>(candidate.priority), .depth = candidate.depth, .part = candidate.part, .primitive = candidate.primitive, .run = candidate.run};
}

auto collect(List& list, Evaluation& evaluation, CRhinoDisplayPipeline& pipeline, const View& view, Clock::time_point now) -> void {
    evaluation.candidates.clear();
    for (const std::uint32_t index : every(list.rows.parts.size())) {
        const RasmRhinoPart& part = list.rows.parts[index];
        const Placement& placement = evaluation.placements[index];
        if (!placement.visible || placement.opacity <= 0.0 || part.frame_kind == RasmRhinoFrameKindScreen) {
            continue;
        }
        const Look look = look_of(list, evaluation, index, now);
        const double depth = -(view.camera * placement.origin).z;
        const double half = 0.5 * look.extent * evaluation.dpi;
        const bool active = placement.state == RasmRhinoStyleStatePressed || placement.state == RasmRhinoStyleStateHover || list.interaction.focused == index;
        const auto handle = [&list, active](std::uint32_t primitive) { return active && list.rows.primitives[primitive].kind == RasmRhinoPrimitiveKindPoint; };
        for (const std::uint32_t primitive : indices_of(part.primitives) | std::views::filter(handle)) {
            const ON_3dPoint at = view.device * placement.sized * place_of(list, evaluation, index, list.rows.primitives[primitive].data.point, Source::Current);
            evaluation.candidates.push_back(Candidate{
                .at = at,
                .min = ON_2dPoint{at.x - half, at.y - half},
                .max = ON_2dPoint{at.x + half, at.y + half},
                .depth = depth,
                .part = index,
                .primitive = primitive,
                .priority = foremost,
                .claim = Claim::Handle,
                .verdict = Verdict::Accepted,
            });
        }
        add_candidates(list, evaluation, pipeline, view, index, placement.sized, view.device, look, depth, Verdict::Pending);
        if (const std::optional<Run>& run = evaluation.readouts[index]) {
            evaluation.candidates.push_back(readout_candidate(list, evaluation, index, *run, view.device, view.port, depth, active ? Verdict::Accepted : Verdict::Pending));
        }
    }
    std::ranges::sort(evaluation.candidates, {}, order_of);
}

auto candidates_of(List& list, unsigned int viewport, unsigned int frame) noexcept [[clang::nonallocating]] -> std::span<Candidate> {
    const auto found = std::ranges::find(list.evaluations, viewport, &Evaluation::viewport);
    return found == list.evaluations.end() || found->frame != frame ? std::span<Candidate>{} : std::span<Candidate>{found->candidates};
}

auto next_candidate(const State& state, unsigned int viewport, unsigned int frame) noexcept [[clang::nonallocating]] -> std::optional<Candidate&> {
    return std::ranges::fold_left(state.lists.entries(), std::optional<Candidate&>{}, [viewport, frame](std::optional<Candidate&> best, const auto entry) noexcept {
        const std::span<Candidate> board = candidates_of(*entry.value.get(), viewport, frame);
        const auto head = std::ranges::find(board, Verdict::Pending, &Candidate::verdict);
        return head != board.end() && (!best || order_of(*head) < order_of(*best)) ? std::optional<Candidate&>{*head} : best;
    });
}

auto accept(const State& state, unsigned int viewport, unsigned int frame) noexcept [[clang::nonallocating]] -> void {
    for (std::optional<Candidate&> head = next_candidate(state, viewport, frame); head; head = next_candidate(state, viewport, frame)) {
        const bool covered = std::ranges::any_of(state.lists.entries(), [&head, viewport, frame](const auto entry) noexcept {
            return std::ranges::any_of(candidates_of(*entry.value.get(), viewport, frame), [&head](const Candidate& held) noexcept {
                return held.verdict == Verdict::Accepted && held.min.x <= head->max.x && head->min.x <= held.max.x && held.min.y <= head->max.y && head->min.y <= held.max.y;
            });
        });
        head->verdict = covered ? Verdict::Refused : Verdict::Accepted;
    }
}

auto labels(const State& state, List& drawing, Evaluation& drawn, CRhinoDisplayPipeline& pipeline, const CRhinoViewport& viewport, const View& view, Clock::time_point now, unsigned int frame)
    -> void {
    for (const auto entry : state.lists.entries()) {
        List& list = *entry.value.get();
        if (&list == &drawing || hosted(state, entry.handle, viewport, &Host::shows)) {
            Evaluation& evaluation = &list == &drawing ? drawn : prepare(list, view, now);
            collect(list, evaluation, pipeline, view, now);
            evaluation.frame = frame;
        }
    }
    accept(state, view.serial, frame);
}

// --- [DRAWING]

auto takes(Pass pass, bool front, float occluded_opacity) noexcept -> bool {
    switch (pass) {
    case Pass::Occluded:
        return !front && occluded_opacity > 0.0F && occluded_opacity < 1.0F;
    case Pass::Tested:
        return !front && occluded_opacity < 1.0F;
    case Pass::Front:
        return front || occluded_opacity >= 1.0F;
    }
    unreachable_enumerator();
}

auto selects(Depth depth, float occluded_opacity) noexcept -> bool {
    switch (depth) {
    case Depth::Every:
        return true;
    case Depth::Tested:
        return occluded_opacity <= 0.0F;
    case Depth::Front:
        return occluded_opacity > 0.0F;
    }
    unreachable_enumerator();
}

auto is_selected(const List& list, const Evaluation& evaluation, const Selection& selection, std::uint32_t index) -> bool {
    const RasmRhinoPart& part = list.rows.parts[index];
    const Placement& placement = evaluation.placements[index];
    const bool hosted = selection.port.has_value() || (part.frame_kind != RasmRhinoFrameKindScreen && !list.rows.facts[index].in_cell);
    const bool taken = !selection.inputs || ((*selection.inputs >> std::to_underlying(part.input.kind)) & 1U) != 0U;
    const bool answered = !selection.responsive || list.rows.facts[index].responsive;
    return hosted && taken && answered && placement.visible && placement.opacity > 0.0 && selects(selection.depth, style_of(list, evaluation, part.style).occluded_opacity);
}

auto flush(CRhinoDisplayPipeline& pipeline, Evaluation& evaluation, std::optional<Look>& batch) -> void {
    if (batch && !evaluation.points.empty()) {
        draw(pipeline, std::span<const ON_3dPoint>{evaluation.points}, *batch);
    }
    evaluation.points.clear();
    batch.reset();
}

auto gather(CRhinoDisplayPipeline& pipeline, Evaluation& evaluation, std::optional<Look>& batch, const Look& look, const ON_3dPoint& point) -> void {
    const auto bits = [](const Look& held) {
        return std::tuple{held.row.get().point_style,
                          std::bit_cast<std::uint32_t>(held.fill),
                          std::bit_cast<std::uint32_t>(held.stroke),
                          std::bit_cast<std::uint32_t>(held.halo),
                          std::bit_cast<std::uint64_t>(held.width),
                          std::bit_cast<std::uint32_t>(held.halo_width),
                          std::bit_cast<std::uint64_t>(held.opacity),
                          std::bit_cast<std::uint64_t>(held.extent),
                          std::bit_cast<std::uint64_t>(held.inner)};
    };
    if (batch && bits(*batch) != bits(look)) {
        flush(pipeline, evaluation, batch);
    }
    batch = look;
    evaluation.points.push_back(point);
}

auto draw_primitives(List& list,
                     State& state,
                     Evaluation& evaluation,
                     CRhinoDisplayPipeline& pipeline,
                     const View& view,
                     std::uint32_t index,
                     const ON_Xform& placed,
                     const Look& look,
                     Source source,
                     std::optional<Look>& batch) -> void {
    const auto pointed = [&list](std::uint32_t primitive) { return list.rows.primitives[primitive].kind == RasmRhinoPrimitiveKindPoint; };
    for (const std::uint32_t copy : std::views::iota(0U, evaluation.placements[index].copies)) {
        const ON_Xform transform = placed * copy_of(evaluation.placements[index], copy);
        for (const std::uint32_t primitive : indices_of(list.rows.parts[index].primitives) | std::views::filter(pointed)) {
            gather(pipeline, evaluation, batch, look, transform * place_of(list, evaluation, index, list.rows.primitives[primitive].data.point, source));
        }
        const auto drawn = [&list, copy](std::uint32_t primitive) {
            const RasmRhinoPrimitiveKind kind = list.rows.primitives[primitive].kind;
            return kind != RasmRhinoPrimitiveKindPoint && (copy == 0U || (kind != RasmRhinoPrimitiveKindLabel && kind != RasmRhinoPrimitiveKindRuler));
        };
        pipeline.PushModelTransform(pipeline.ModelTransform() * transform);
        const boost::scope::scope_exit popped{[&pipeline] noexcept { pipeline.PopModelTransform(); }};
        for (const std::uint32_t primitive : indices_of(list.rows.parts[index].primitives) | std::views::filter(drawn)) {
            draw(list, state, evaluation, primitive, source, look, view, pipeline);
        }
    }
}

auto draw_part(List& list,
               State& state,
               Evaluation& evaluation,
               CRhinoDisplayPipeline& pipeline,
               const View& view,
               const Selection& selection,
               Pass pass,
               std::uint32_t index,
               Clock::time_point now,
               std::optional<Look>& batch) -> void {
    const RasmRhinoPart& part = list.rows.parts[index];
    const RasmRhinoStyle& row = style_of(list, evaluation, part.style);
    const bool primary = pass != Pass::Occluded;
    const Look look = primary ? look_of(list, evaluation, index, now) : [&] {
        Look hidden = fade(look_of(list, evaluation, index, now), row.occluded_opacity);
        hidden.dash_on = hidden_line_on;
        hidden.dash_off = hidden_line_off;
        return hidden;
    }();
    const std::optional<ON_Viewport> cell =
        part.frame_kind == RasmRhinoFrameKindScreen ? selection.port.transform([&](const ON_4iRect& port) { return projection_of(list, index, view.port, port); }) : std::nullopt;
    const auto seated = [&](const ON_Xform& prefix, const ON_Xform& device, const View& seen) {
        const ON_Xform placed = prefix * evaluation.placements[index].sized;
        if (primary && list.interaction.pressed.transform([](const Press& press) { return press.part; }) == index && row.ghosted_opacity > 0.0F) {
            draw_primitives(list,
                            state,
                            evaluation,
                            pipeline,
                            seen,
                            index,
                            prefix * part_frame_of(list, evaluation, view, index, Source::Initial).sized,
                            fade(look, row.ghosted_opacity),
                            Source::Initial,
                            batch);
        }
        if (primary && list.interaction.focused == index) {
            draw_primitives(list, state, evaluation, pipeline, seen, index, placed, look_with(list, evaluation, index, part.style, RasmRhinoStyleStateFocused, now), Source::Current, batch);
        }
        if (primary && cell) {
            add_candidates(list, evaluation, pipeline, seen, index, placed, device, look, 0.0, Verdict::Accepted);
        }
        draw_primitives(list, state, evaluation, pipeline, seen, index, placed, look, Source::Current, batch);
    };
    if (!cell) {
        seated(ON_Xform::IdentityTransformation, view.device, view);
        return;
    }
    flush(pipeline, evaluation, batch);
    const std::expected<Pushed, Refusal> pushed = push(pipeline, *cell, std::nullopt, part.projection.count != 0U);
    const boost::scope::scope_exit projected{[&pipeline, &pushed] noexcept { restore(pipeline, *pushed); }, pushed.has_value()};
    const ON_Xform prefix = prefix_of(part, *selection.port, evaluation.dpi);
    const std::optional<ON_Xform> device = device_of(*cell, prefix);
    const std::optional<View> seen = view_of(pipeline);
    if (pushed && device && seen) {
        seated(prefix, *device, *seen);
    }
    flush(pipeline, evaluation, batch);
}

auto in_front(CRhinoDisplayPipeline& pipeline, bool covers, std::invocable auto drawn) -> void {
    const EDepthMode mode = pipeline.DepthMode();
    const bool clipping = pipeline.EnableClippingPlanes(false);
    pipeline.PushDepthTesting(false);
    pipeline.PushDepthWriting(covers);
    pipeline.SetDepthMode(DM_ALWAYS_IN_FRONT);
    const boost::scope::scope_exit restored{[&pipeline, mode, clipping] noexcept {
        pipeline.SetDepthMode(mode);
        pipeline.PopDepthWriting();
        pipeline.PopDepthTesting();
        static_cast<void>(pipeline.EnableClippingPlanes(clipping));
    }};
    std::invoke(drawn);
}

auto draw_pass(List& list, State& state, Evaluation& evaluation, CRhinoDisplayPipeline& pipeline, const View& view, const Selection& selection, Pass pass, Clock::time_point now) -> void {
    const bool front = pipeline.DepthMode() == DM_ALWAYS_IN_FRONT;
    auto members = indices_of(parts_of(list, selection)) | std::views::filter([&list, &evaluation, &selection, pass, front](std::uint32_t index) {
                       const RasmRhinoPart& part = list.rows.parts[index];
                       return is_selected(list, evaluation, selection, index) && takes(pass, front || is_flat(part), style_of(list, evaluation, part.style).occluded_opacity);
                   });
    if (std::ranges::empty(members)) {
        return;
    }
    const auto drawn = [&] {
        std::optional<Look> batch;
        evaluation.points.clear();
        for (const std::uint32_t index : members) {
            draw_part(list, state, evaluation, pipeline, view, selection, pass, index, now, batch);
        }
        flush(pipeline, evaluation, batch);
    };
    if (pass == Pass::Tested) {
        pipeline.PushDepthTesting(true);
        const boost::scope::scope_exit tested{[&pipeline] noexcept { pipeline.PopDepthTesting(); }};
        drawn();
    } else {
        in_front(pipeline, pass == Pass::Front, drawn);
    }
}

auto draw_labels(List& list, Evaluation& evaluation, CRhinoDisplayPipeline& pipeline, const View& view, const Selection& selection, Clock::time_point now) -> void {
    const RasmRhinoRange parts = parts_of(list, selection);
    const auto chosen = [&](const Candidate& held) { return held.verdict == Verdict::Accepted && contains(parts, held.part) && is_selected(list, evaluation, selection, held.part); };
    for (const Candidate& candidate : evaluation.candidates | std::views::filter(chosen)) {
        switch (candidate.claim) {
        case Claim::Readout:
            if (const std::optional<Run>& run = evaluation.readouts[candidate.part]) {
                label(pipeline, *run, candidate, readout_look_of(list, evaluation, candidate.part, now), list.interaction.focused == candidate.part);
            }
            break;
        case Claim::Tick: {
            const Marks& marks = evaluation.marks[candidate.primitive];
            const Mark& mark = marks.labels[candidate.run];
            label(pipeline,
                  marks.runs[mark.run],
                  candidate,
                  fade(look_with(list, evaluation, candidate.part, list.rows.primitives[candidate.primitive].data.ruler.label_style, evaluation.placements[candidate.part].state, now),
                       static_cast<float>(mark.fade)),
                  false);
            break;
        }
        case Claim::Label:
        case Claim::Handle:
            break;
        }
    }
    if (!selection.port) {
        return;
    }
    const auto cell_readout = [&](std::uint32_t index) {
        return list.rows.parts[index].frame_kind == RasmRhinoFrameKindScreen && evaluation.readouts[index].has_value() && is_selected(list, evaluation, selection, index);
    };
    for (const std::uint32_t index : indices_of(parts) | std::views::filter(cell_readout)) {
        const RasmRhinoPart& part = list.rows.parts[index];
        const Run& run = *evaluation.readouts[index];
        if (const std::optional<ON_Xform> device = device_of(projection_of(list, index, view.port, *selection.port), prefix_of(part, *selection.port, evaluation.dpi))) {
            label(pipeline,
                  run,
                  readout_candidate(list, evaluation, index, run, *device, *selection.port, 0.0, Verdict::Accepted),
                  readout_look_of(list, evaluation, index, now),
                  list.interaction.focused == index);
        }
    }
}

// --- [PICKING]

auto hit_of(const List& list, Evaluation& evaluation, const CRhinoViewport& viewport, const ON_Xform& camera, const Selection& selection, ON_2dPoint pointer, std::uint32_t index)
    -> std::optional<Hit> {
    const RasmRhinoPart& part = list.rows.parts[index];
    const Placement& placement = evaluation.placements[index];
    if (part.frame_kind != RasmRhinoFrameKindScreen) {
        return std::ranges::fold_left(indices_of(part.primitives),
                                      std::optional<double>{},
                                      [&](std::optional<double> nearest, std::uint32_t primitive) {
                                          const std::optional<double> distance = distance_of(list, evaluation, primitive, viewport, pointer);
                                          return distance && (!nearest || *distance < *nearest) ? distance : nearest;
                                      })
            .transform([&](double distance) { return Hit{.distance = distance, .depth = -(camera * placement.origin).z, .origin = placement.origin, .part = index}; });
    }
    const auto pickbox_radius = static_cast<double>(style_of(list, evaluation, part.style).pickbox_radius);
    return cell_device_of(list, evaluation, viewport, index, selection.port).and_then([&](const ON_Xform& transform) -> std::optional<Hit> {
        const ON_BoundingBox box = screen_box_of(list, evaluation, index, transform);
        const double distance =
            box.IsValid()
                ? ON_BoundingBox{ON_3dPoint{box.m_min.x, box.m_min.y, 0.0}, ON_3dPoint{box.m_max.x, box.m_max.y, 0.0}}.MinimumDistanceTo(ON_3dPoint{pointer.x, pointer.y, 0.0}) / evaluation.dpi
                : std::numeric_limits<double>::infinity();
        return distance <= pickbox_radius ? std::optional{Hit{.distance = distance, .depth = 0.0, .origin = placement.origin, .part = index}} : std::nullopt;
    });
}

// --- [BOUNDS]

auto part_bounds(List& list, Evaluation& evaluation, std::uint32_t index, std::optional<const CRhinoViewport&> viewport, Clock::time_point now) -> ON_BoundingBox {
    const Placement& placement = evaluation.placements[index];
    const auto copies = std::views::iota(0U, placement.copies) | std::views::transform([&placement](std::uint32_t copy) { return placement.sized * copy_of(placement, copy); });
    return std::ranges::fold_left(indices_of(list.rows.parts[index].primitives), ON_BoundingBox::EmptyBoundingBox, [&](const ON_BoundingBox& joined, std::uint32_t primitive) {
        const RasmRhinoPrimitive& row = list.rows.primitives[primitive];
        const ON_BoundingBox local = bounds_of(list, evaluation, primitive);
        const std::uint32_t style = row.kind == RasmRhinoPrimitiveKindRuler ? row.data.ruler.label_style : list.rows.parts[index].style;
        const std::optional<double> height = viewport && (row.kind == RasmRhinoPrimitiveKindRuler || row.kind == RasmRhinoPrimitiveKindLabel)
                                                 ? std::optional{look_with(list, evaluation, index, style, placement.state, now).font_size * evaluation.dpi}
                                                 : std::nullopt;
        return std::ranges::fold_left(copies, joined, [&](ON_BoundingBox box, const ON_Xform& transform) {
            ON_BoundingBox placed = local;
            double pixels = 0.0;
            if (placed.IsValid() && placed.Transform(transform)) {
                const double across = height && viewport->VP().GetWorldToScreenScale(placed.Center(), &pixels) && pixels > 0.0 ? *height / pixels : 0.0;
                const ON_3dVector reach{across, across, across};
                static_cast<void>(box.Union(ON_BoundingBox{placed.m_min - reach, placed.m_max + reach}));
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

auto evaluate(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoScalar& scalar) noexcept [[clang::nonallocating]] -> double {
    if (scalar.program.count == 0U) {
        return scalar.constant;
    }
    const std::size_t first = scalar.program.first;
    if (list.rows.relative[first] != 0U) {
        return run(list, evaluation, part, scalar.program, Source::Current);
    }
    if (evaluation.stamps[first] != evaluation.revision) {
        evaluation.results[first] = run(list, evaluation, part, scalar.program, Source::Current);
        evaluation.stamps[first] = evaluation.revision;
    }
    return evaluation.results[first];
}

auto scalar_of(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoScalar& scalar, Source source) noexcept [[clang::nonallocating]] -> double {
    return source == Source::Initial && scalar.program.count != 0U ? run(list, evaluation, part, scalar.program, Source::Initial) : evaluate(list, evaluation, part, scalar);
}

auto place_of(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoPlace& place, Source source) -> ON_3dPoint {
    return ON_3dPoint{scalar_of(list, evaluation, part, place.x, source), scalar_of(list, evaluation, part, place.y, source), scalar_of(list, evaluation, part, place.z, source)};
}

auto frame_at(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoPlane& axes, const RasmRhinoPlace& origin, Source source) -> ON_Plane {
    return ON_Plane{place_of(list, evaluation, part, origin, source), std::bit_cast<ON_3dVector>(axes.xaxis), std::bit_cast<ON_3dVector>(axes.yaxis)};
}

auto motion_value_of(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoMotion& motion, std::size_t index, double value, Source source) -> double {
    const std::span<const RasmRhinoScalar> spans = slice(list.rows.scalars, motion.spans);
    const RasmRhinoComponent& component = list.rows.components[motion.components.first + index];
    return spans.size() >= (2U * index) + 2U ? std::lerp(scalar_of(list, evaluation, part, spans[2U * index], source),
                                                         scalar_of(list, evaluation, part, spans[(2U * index) + 1U], source),
                                                         fraction_of(std::bit_cast<ON_Interval>(component.range), has_flag(component.flags, RasmRhinoComponentFlagBitsLogarithmic), value))
                                             : value;
}

auto motion_of(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoMotion& motion, std::span<const double> values) -> ON_Xform {
    return motion_at(list, evaluation, part, motion, [values](std::size_t index) { return values[index]; }, Source::Current);
}

auto framing_of(const List& list, Evaluation& evaluation, std::uint32_t part, Source source) -> ON_Xform {
    const RasmRhinoPart& row = list.rows.parts[part];
    return ON_Xform::RotationTransformation(ON_Plane::World_xy, frame_at(list, evaluation, part, row.frame, row.origin, source));
}

auto color_at(const List& list, Evaluation& evaluation, std::uint32_t part, RasmRhinoRange components, RasmRhinoColor color) -> ON_Color {
    const std::span<const RasmRhinoScalar> hsva = slice(list.rows.scalars, components);
    return hsva.empty() ? color_of(color) : [&] {
        ON_Color mixed;
        mixed.SetHSV(evaluate(list, evaluation, part, hsva[0]), evaluate(list, evaluation, part, hsva[1]), evaluate(list, evaluation, part, hsva[2]));
        mixed.SetFractionalAlpha(1.0 - std::clamp(evaluate(list, evaluation, part, hsva[3]), 0.0, 1.0));
        return mixed;
    }();
}

auto evaluation_of(List& list, const CRhinoDisplayPipeline& pipeline, Clock::time_point now) -> Evaluation& { return prepare(list, view_of(pipeline).value_or(empty_view()), now); }

auto viewless(List& list, Clock::time_point now) -> Evaluation& { return prepare(list, empty_view(), now); }

auto look_of(const List& list, Evaluation& evaluation, std::uint32_t part, Clock::time_point now) -> Look {
    return look_with(list, evaluation, part, list.rows.parts[part].style, evaluation.placements[part].state, now);
}

auto style_look_of(const List& list, Evaluation& evaluation, std::uint32_t style, RasmRhinoStyleState state) -> Look {
    return resolve_look(list, evaluation, std::uint32_t{0}, style_of(list, evaluation, style), state);
}

auto ease(List& list, std::uint32_t first, std::span<const double> values, const RasmRhinoTransition& transition, Clock::time_point now) -> std::expected<void, Refusal> {
    return require(std::in_range<std::uint32_t>(values.size()) && holds(list.values.size(), RasmRhinoRange{.first = first, .count = static_cast<std::uint32_t>(values.size())}), Refusal::OutOfRange)
        .and_then([&] { return require(std::ranges::all_of(values, [](double value) { return std::isfinite(value); }), Refusal::Invalid); })
        .transform([&] {
            const std::span<const std::uint32_t> written =
                list.interaction.pressed.transform([&list](const Press& press) { return std::span<const std::uint32_t>{list.rows.facts[press.part].writes}; })
                    .value_or(std::span<const std::uint32_t>{});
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
        .values = list.values | std::views::transform([](const Value& value) { return Value{.current = value.current, .initial = value.current, .requested = value.current, .from = value.current}; })
                  | std::ranges::to<std::vector>(),
        .interaction = list.interaction,
    };
    base.evaluations.push_back(Evaluation{
        .results = std::vector<double>(evaluation.results.size()),
        .stamps = std::vector<std::optional<std::uint64_t>>(evaluation.stamps.size()),
        .stack = std::vector<double>(evaluation.stack.size()),
        .placements = evaluation.placements,
        .cell_inverses = evaluation.cell_inverses,
        .built = {},
        .ghosted = {},
        .marks = {},
        .readouts = {},
        .candidates = {},
        .points = {},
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

auto mark(List& list, std::uint32_t part, MarkState marked) noexcept -> void {
    if (list.marked[part] != marked) {
        list.marked[part] = marked;
        list.revision += 1U;
    }
}

auto enter(List& list, const Interaction& next, Clock::time_point now) -> void {
    for (const std::uint32_t part : every(list.rows.parts.size())) {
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
    if (!view || viewport == nullptr || has_flag(list.rows.presence, RasmRhinoPresenceFlagBitsHidden)) {
        return;
    }
    const unsigned int frame = CRhinoDisplayPipeline::DrawFrameBufferSerialNumber();
    Evaluation& evaluation = evaluation_for(list, view->serial);
    fit_to_port(list, evaluation, selection, view->dpi * list.rows.scale);
    refresh(list, evaluation, *view, now);
    if (evaluation.frame != frame) {
        labels(state, list, evaluation, pipeline, *viewport, *view, now, frame);
    }
    for (const Pass pass : magic_enum::enum_values<Pass>()) {
        draw_pass(list, state, evaluation, pipeline, *view, selection, pass, now);
    }
    in_front(pipeline, true, [&] { draw_labels(list, evaluation, pipeline, *view, selection, now); });
    if (CRhinoView* const window = pipeline.GetRhinoView(); window != nullptr && is_animating(list, evaluation, now)) {
        window->Redraw();
    }
}

auto pick(List& list, const CRhinoViewport& viewport, ON_2dPoint pointer, const Selection& selection) -> std::optional<Hit> {
    const auto found = std::ranges::find(list.evaluations, viewport.RuntimeSerialNumber(), &Evaluation::viewport);
    ON_Xform camera;
    if (found == list.evaluations.end() || has_flag(list.rows.presence, RasmRhinoPresenceFlagBitsHidden) || !viewport.VP().GetXform(ON::world_cs, ON::camera_cs, camera)) {
        return std::nullopt;
    }
    Evaluation& evaluation = *found;
    return std::ranges::fold_left(indices_of(parts_of(list, selection)) | std::views::filter([&](std::uint32_t index) {
                                      return is_selected(list, evaluation, selection, index) && evaluation.placements[index].state != RasmRhinoStyleStateDisabled;
                                  }),
                                  std::optional<Hit>{},
                                  [&](std::optional<Hit> best, std::uint32_t index) {
                                      const std::optional<Hit> hit = hit_of(list, evaluation, viewport, camera, selection, pointer, index);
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
    return std::ranges::fold_left(every(list.rows.parts.size()) | std::views::filter([&](std::uint32_t index) {
                                      return evaluation.placements[index].shown > 0.0 && list.rows.parts[index].frame_kind != RasmRhinoFrameKindScreen;
                                  }),
                                  ON_BoundingBox::EmptyBoundingBox,
                                  [&](ON_BoundingBox box, std::uint32_t index) {
                                      static_cast<void>(box.Union(part_bounds(list, evaluation, index, viewport, now)));
                                      return box;
                                  });
}

auto span_of(List& list, const CRhinoViewport& viewport, std::optional<ON_4iRect> port, std::uint32_t part) -> std::optional<double> {
    const auto found = std::ranges::find(list.evaluations, viewport.RuntimeSerialNumber(), &Evaluation::viewport);
    if (found == list.evaluations.end() || part >= list.rows.parts.size()) {
        return std::nullopt;
    }
    Evaluation& evaluation = *found;
    const RasmRhinoPart& row = list.rows.parts[part];
    const ON_Xform logical = ON_Xform::DiagonalTransformation(1.0 / evaluation.dpi, 1.0 / evaluation.dpi, 1.0);
    const std::optional<ON_Xform> device = row.frame_kind == RasmRhinoFrameKindScreen
                                               ? cell_device_of(list, evaluation, viewport, part, port).transform([&logical](const ON_Xform& cell) { return logical * cell; })
                                               : std::optional{evaluation.screen};
    const ON_BoundingBox box = device ? screen_box_of(list, evaluation, part, *device) : ON_BoundingBox::EmptyBoundingBox;
    const double extent = box.IsValid() ? std::max(box.m_max.x - box.m_min.x, box.m_max.y - box.m_min.y) : 0.0;
    return extent > 0.0 ? std::optional{extent} : std::nullopt;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus
rasm_rhino_display_list_values_set(RasmRhinoSession* session, RasmRhinoHandle handle, uint32_t first, const double* _Nullable values, size_t count, RasmRhinoTransition transition) noexcept {
    const Clock::time_point now = Clock::now();
    return status_of(session->display->lists.find(handle).and_then([&](std::shared_ptr<List>& held_list) {
        return elements_of(values, count).and_then([&](std::span<const double> given) {
            return transition_of(transition).and_then([&](const RasmRhinoTransition& checked) { return ease(*held_list, first, given, checked, now); });
        });
    }));
}

extern "C" RasmRhinoStatus rasm_rhino_display_list_bounds_read(RasmRhinoSession* session, RasmRhinoHandle handle, RasmRhinoBoundingBox* bounds) noexcept {
    const Clock::time_point now = Clock::now();
    return status_of(session->display->lists.find(handle).transform([now](std::shared_ptr<List>& held_list) { return std::bit_cast<RasmRhinoBoundingBox>(bounds_of(*held_list, std::nullopt, now)); }),
                     *bounds);
}

extern "C" RasmRhinoStatus rasm_rhino_display_list_draw(RasmRhinoSession* session, RasmRhinoHandle handle, void* pipeline) noexcept {
    const Clock::time_point now = Clock::now();
    return status_of(session->display->lists.find(handle).transform(
        [&](std::shared_ptr<List>& held_list) { draw(*held_list, *session->display, *static_cast<CRhinoDisplayPipeline*>(pipeline), Selection{}, now); }));
}

}
