#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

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

#include "rhino/display/lists.h"
#include "rhino/display/lists.hpp"
#include "rhino/display/state.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::display {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Part_frame {
    ON_Xform xform;
    ON_Xform sized;
    ON_3dPoint origin;
    bool ahead;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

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

auto run(const Reader& reader, rasm_rhino_range program) noexcept [[clang::nonallocating]] -> double {
    const std::span<double> stack{reader.evaluation().stack};
    const std::size_t depth = std::ranges::fold_left(slice(reader.rows().operations, program), std::size_t{0}, [&reader, stack](std::size_t top, const rasm_rhino_operation& operation) noexcept {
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
        case rasm_rhino_operation_kind_placed: {
            const auto point = std::bit_cast<std::array<double, 3>>(reader.evaluation().placements[operation.component].origin);
            const bool crosses = reader.row().frame_kind == rasm_rhino_frame_kind_screen && reader.rows().parts[operation.component].frame_kind != rasm_rhino_frame_kind_screen;
            return push(transform_point(reader.placement().inverse,
                                        crosses ? transform_point(reader.evaluation().cell_inverses[reader.part()], transform_point(reader.evaluation().screen, point)) : point)[operation.axis]);
        }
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
    });
    return stack[depth - 1U];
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
    const std::span<const double> real = std::span{roots}.first(static_cast<std::size_t>(std::max(count, 0)));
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
    const std::span<const rasm_rhino_motion> motions = drag_slice(reader.rows(), reader.part(), reader.rows().motions, &rasm_rhino_drag::motions);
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
    const ON_3dVector axis = std::array{plane.xaxis, plane.yaxis, plane.zaxis}[static_cast<std::size_t>(std::countr_zero(count == 2 ? (~axes & 7U) : axes))];
    ON_3dVector direction = reader.placement().xform * ON_3dVector{axis * frame.xaxis, axis * frame.yaxis, axis * frame.zaxis};
    const double measure = direction.Unitize() ? std::fabs(direction * viewport->VP().CameraZ()) : 1.0;
    return band.ClampedNormalizedParameterAt(count == 1 && motions.front().kind != rasm_rhino_motion_kind_rotate ? 1.0 - measure : measure);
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

// --- [VIEWS]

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

// --- [PLACEMENTS]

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
    case rasm_rhino_motion_kind_along: {
        const std::array<double, 1> values{value_at(0U)};
        std::array<ON_3dPoint, 1> points{};
        std::array<ON_3dVector, 1> tangents{};
        sample(reader, reader.rows().rails[motion.rail], values, points, tangents);
        ON_Xform followed = ON_Xform::IdentityTransformation;
        if (magic_enum::enum_flags_test(motion.flags, rasm_rhino_motion_flags_follows_tangent) && tangents[0].IsNotZero()) {
            followed.Rotation(plane.xaxis, tangents[0], plane.origin);
        }
        return ON_Xform::TranslationTransformation(points[0] - plane.origin) * followed;
    }
    }
    unreachable_enumerator();
}

auto compute_part_frame(const Reader& reader, const View& view) -> Part_frame {
    const rasm_rhino_part& part = reader.row();
    const ON_Xform moved = std::ranges::fold_left(slice(reader.rows().motions, part.motions), ON_Xform::IdentityTransformation, [&reader](const ON_Xform& product, const rasm_rhino_motion& motion) {
        const std::span<const Value> values = slice(reader.list().values, motion.components);
        return product * motion_at(reader, motion, [values, field = reader.source() == Source::initial ? &Value::initial : &Value::current](std::size_t index) { return values[index].*field; });
    });
    const ON_Xform xform = moved * framing_of(reader);
    const ON_3dPoint placed = moved * place_of(reader, part.origin);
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

auto place(const Reader& reader, const View& view, Clock::time_point now) -> void {
    const rasm_rhino_part& part = reader.row();
    Evaluation& evaluation = reader.evaluation();
    Placement& placement = evaluation.placements[reader.part()];
    placement.sized = ON_Xform::IdentityTransformation;
    placement.inverse = ON_Xform::IdentityTransformation;
    const Part_frame framed = compute_part_frame(reader, view);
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
    ON_wString text = readout_text_of(reader, reader.row().readout, view.document);
    return look.opacity <= 0.0 || text.IsEmpty() ? std::nullopt : std::optional{measure(std::move(text), reader.rows(), look.row, look.font_size, look.dpi)};
}

auto resolve(List& list, Evaluation& evaluation, const View& view, Clock::time_point now) -> void {
    for (const std::uint32_t part : indices_of(list.rows.parts)) {
        const rasm_rhino_style_state state = state_of(list, part, list.interaction);
        if (evaluation.revision > 1U) {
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

// --- [PROJECTIONS]

auto projection_of(const Reader& reader, const ON_4iRect& view, const ON_4iRect& cell) -> ON_Viewport {
    const std::optional<ON_Viewport>& stated = reader.rows().facts[reader.part()].projection;
    if (stated) {
        ON_Viewport projected{*stated};
        double aspect = 0.0;
        if (projected.SetScreenPort(cell.left, cell.right, cell.bottom, cell.top, 0, 1) && projected.GetScreenPortAspect(aspect)) {
            projected.SetFrustumAspect(aspect);
        }
        return projected;
    }
    const double depth = std::max({std::abs(view.right - view.left), std::abs(view.bottom - view.top), 1});
    ON_Viewport pixels;
    pixels.SetProjection(ON::parallel_view);
    pixels.SetCameraLocation(ON_3dPoint{0.0, 0.0, -depth});
    pixels.SetCameraDirection(ON_3dVector::ZAxis);
    pixels.SetCameraUp(-ON_3dVector::YAxis);
    pixels.SetFrustum(view.left, view.right, -view.bottom, -view.top, 0.5 * depth, 1.5 * depth);
    pixels.SetScreenPort(view.left, view.right, view.bottom, view.top, 0, 1);
    return pixels;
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
    if (!known) {
        return std::nullopt;
    }
    ON_SHA1 projection_sha1;
    projection_sha1.AccumulateSubHash(viewport.ViewProjectionContentHash());
    const ON_Xform clip = viewport.ClipModXform();
    std::ranges::for_each(clip.m_xform | std::views::join, [&projection_sha1](double entry) { projection_sha1.AccumulateDouble(entry); });
    return View{
        .viewport = viewport,
        .document = borrowed<const CRhinoDoc>(pipeline.GeometrySource()),
        .camera = camera,
        .device = device,
        .local = local,
        .projection = projection_sha1.Hash(),
        .port = port,
        .dpi = dpi_of(pipeline),
        .point_size = static_cast<double>(attributes->m_nPointSize),
        .serial = rhino->RuntimeSerialNumber(),
        .dark = dark_of(ground_of(*attributes, borrowed<const CRhinoView>(pipeline.GetRhinoView()))),
    };
}

auto empty_view() -> View { return {.camera = ON_Xform::IdentityTransformation, .device = ON_Xform::IdentityTransformation, .local = ON_Xform::IdentityTransformation, .dpi = 1.0}; }

auto part_frame_of(const Reader& reader, const View& view) -> ON_Xform { return compute_part_frame(reader, view).sized; }

auto copy_of(const Placement& placement, std::uint32_t copy) -> ON_Xform {
    const double times = copy;
    return ON_Xform::TranslationTransformation(times * placement.offset) * ON_Xform::RotationTransformationFromAngleRadians(times * placement.rotation, ON_3dVector::ZAxis, ON_3dPoint::Origin);
}

// --- [EVALUATIONS]

auto evaluation_for(List& list, unsigned int viewport) -> Evaluation& {
    const auto found = std::ranges::find(list.evaluations, viewport, &Evaluation::viewport);
    return found != list.evaluations.end() ? *found
                                           : list.evaluations.emplace_back(Evaluation{
                                                 .results = std::vector<double>(list.rows.programs.size()),
                                                 .stamps = std::vector<std::uint64_t>(list.rows.programs.size()),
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
        evaluation.revision += 1U;
        evaluation.screen = ON_Xform::DiagonalTransformation(1.0 / evaluation.dpi, 1.0 / evaluation.dpi, 1.0) * view.device;
        resolve(list, evaluation, view, now);
        evaluation.at = now;
        evaluation.digest = digest;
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

auto evaluate(const Reader& reader, const rasm_rhino_scalar& scalar) noexcept [[clang::nonallocating]] -> double {
    if (scalar.program.count == 0U) {
        return scalar.constant;
    }
    const auto found = reader.rows().programs.find(program_key(scalar.program));
    if (found == reader.rows().programs.end()) {
        return run(reader, scalar.program);
    }
    const Program_slot program = found->second;
    if (reader.source() == Source::initial || program.relative) {
        return run(reader, scalar.program);
    }
    Evaluation& evaluation = reader.evaluation();
    if (evaluation.stamps[program.slot] != evaluation.revision) {
        evaluation.results[program.slot] = run(reader, scalar.program);
        evaluation.stamps[program.slot] = evaluation.revision;
    }
    return evaluation.results[program.slot];
}

auto place_of(const Reader& reader, const rasm_rhino_place& place) -> ON_3dPoint { return ON_3dPoint{evaluate(reader, place.x), evaluate(reader, place.y), evaluate(reader, place.z)}; }

auto frame_at(const Reader& reader, const rasm_rhino_plane& axes, const rasm_rhino_place& origin) -> ON_Plane {
    return ON_Plane{place_of(reader, origin), std::bit_cast<ON_3dVector>(axes.xaxis), std::bit_cast<ON_3dVector>(axes.yaxis)};
}

auto motion_value_of(const Reader& reader, const rasm_rhino_motion& motion, std::size_t index, double value) -> double {
    const std::span<const rasm_rhino_scalar> spans = slice(reader.rows().scalars, motion.spans);
    const rasm_rhino_component& component = reader.rows().components[motion.components.first + index];
    return spans.size() >= (2U * index) + 2U ? std::lerp(evaluate(reader, spans[2U * index]), evaluate(reader, spans[(2U * index) + 1U]), fraction_of(component, value)) : value;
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

auto look_of(const Reader& reader, Clock::time_point now) -> Look { return look_with(reader, reader.row().style, reader.placement().state, now); }

auto style_look_of(const List& list, Evaluation& evaluation, std::uint32_t style, rasm_rhino_style_state state) -> Look {
    const Reader reader{list, evaluation, 0U};
    return resolve_look(reader, style_of(reader, style), state);
}

}
