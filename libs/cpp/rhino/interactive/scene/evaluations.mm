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
            stack[top - 2U] = static_cast<double>(combine(stack[top - 2U], stack[top - 1U]));
            return top - 1U;
        };
        switch (operation.kind) {
        case rasm_rhino_operation_kind_constant:
            return push(operation.constant);
        case rasm_rhino_operation_kind_component:
            return push(reader.value(operation.component));
        case rasm_rhino_operation_kind_initial:
            return push(reader.list().values[operation.component].initial);
        case rasm_rhino_operation_kind_requested:
            return push(reader.list().values[operation.component].requested);
        case rasm_rhino_operation_kind_placed: {
            const auto point = std::bit_cast<std::array<double, 3>>(reader.evaluation().placements[operation.component].origin);
            const bool crosses = reader.row().frame_kind == rasm_rhino_frame_kind_screen && reader.rows().parts[operation.component].frame_kind != rasm_rhino_frame_kind_screen;
            return push(transform_point(
                reader.placement().inverse, crosses ? transform_point(reader.evaluation().cell_inverses[reader.part()], transform_point(reader.evaluation().screen, point)) : point)[operation.axis]);
        }
        case rasm_rhino_operation_kind_state:
            return push(reader.evaluation().placements[operation.component].state);
        case rasm_rhino_operation_kind_modifier:
            return push(operation.component != 0U && (reader.list().interaction.modifiers & operation.component) == operation.component ? 1.0 : 0.0);
        case rasm_rhino_operation_kind_point_size:
            return push(reader.evaluation().point_size);
        case rasm_rhino_operation_kind_add:
            return fold(std::plus{});
        case rasm_rhino_operation_kind_subtract:
            return fold(std::minus{});
        case rasm_rhino_operation_kind_multiply:
            return fold(std::multiplies{});
        case rasm_rhino_operation_kind_divide:
            return fold(std::divides{});
        case rasm_rhino_operation_kind_power:
            return fold([](double left, double right) noexcept { return std::pow(left, right); });
        case rasm_rhino_operation_kind_logarithm:
            return fold([](double left, double right) noexcept { return std::log(left) / std::log(right); });
        case rasm_rhino_operation_kind_minimum:
            return fold([](double left, double right) noexcept { return std::fmin(left, right); });
        case rasm_rhino_operation_kind_maximum:
            return fold([](double left, double right) noexcept { return std::fmax(left, right); });
        case rasm_rhino_operation_kind_less:
            return fold(std::less{});
        case rasm_rhino_operation_kind_equal:
            return fold(equal);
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
    const bool single = std::has_single_bit(axes);
    const auto band = std::bit_cast<ON_Interval>(row.fade);
    const bool fades = band.IsIncreasing() && axes != 0U && axes != (1U << coordinates) - 1U && motions.front().kind != rasm_rhino_motion_kind_along;
    return (fades ? borrowed<const CRhinoViewport>(CRhinoViewport::FromRuntimeSerialNumber(reader.evaluation().viewport)) : std::nullopt)
        .transform([&](const CRhinoViewport& viewport) {
            const ON_Plane plane = frame_of(motions.front().plane);
            const ON_Plane frame = frame_of(reader.row().frame);
            const ON_3dVector axis = std::array{plane.xaxis, plane.yaxis, plane.zaxis}[static_cast<std::size_t>(single ? std::countr_zero(axes) : std::countr_one(axes))];
            ON_3dVector direction = reader.placement().xform * ON_3dVector{axis * frame.xaxis, axis * frame.yaxis, axis * frame.zaxis};
            const double measure = direction.Unitize() ? std::fabs(direction * viewport.VP().CameraZ()) : 1.0;
            return band.ClampedNormalizedParameterAt(single && motions.front().kind != rasm_rhino_motion_kind_rotate ? 1.0 - measure : measure);
        })
        .value_or(1.0);
}

auto inactive_of(const Reader& reader, const rasm_rhino_style& row, Clock::time_point now) -> double {
    return reader.list()
        .interaction.pressed
        .transform([&](const Press& press) {
            const Rows& rows = reader.rows();
            const std::uint32_t held = press.part;
            const bool spared = rows.parts[held].group == reader.row().group
                                || std::ranges::any_of(rows.facts[reader.part()].reads, [&](std::uint32_t component) { return std::ranges::binary_search(rows.facts[held].writes, component); });
            return spared ? 0.0 : reader.evaluation().complete ? 1.0 : progress(std::span{row.states}[rasm_rhino_style_state_pressed].transition, reader.list().changes[held].at, now).value_or(1.0);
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
    const std::array<ON_3dVector, coordinates> directions{plane.xaxis, plane.yaxis, plane.zaxis};
    const auto moves = [mask = motion.axes](std::uint32_t axis) { return (mask & (1U << axis)) != 0U; };
    const auto amount = [&](std::uint32_t axis) {
        const std::size_t index = std::min(static_cast<std::uint32_t>(std::popcount(motion.axes & ((1U << axis) - 1U))), motion.components.count - 1U);
        return motion_value_of(reader, motion, index, value_at(index));
    };
    const auto factor = [&](std::uint32_t axis) { return moves(axis) ? amount(axis) : 1.0; };
    const auto each_axis = [&moves](auto step) { return std::views::indices(coordinates) | std::views::filter(moves) | std::views::transform(step); };
    const auto followed = [&](const ON_3dVector& tangent) -> ON_Xform {
        ON_Xform rotation = ON_Xform::IdentityTransformation;
        const auto direction = magic_enum::enum_flags_test(motion.flags, rasm_rhino_motion_flags_follows_tangent) && tangent.IsNotZero() ? std::optional{tangent} : std::nullopt;
        std::ranges::for_each(direction, [&](const ON_3dVector& along) { rotation.Rotation(plane.xaxis, along, plane.origin); });
        return rotation;
    };
    const auto by_kind = [&] -> ON_Xform {
        switch (motion.kind) {
        case rasm_rhino_motion_kind_translate:
            return ON_Xform::TranslationTransformation(std::ranges::fold_left(each_axis([&](std::uint32_t axis) { return amount(axis) * directions[axis]; }), ON_3dVector::ZeroVector, std::plus{}));
        case rasm_rhino_motion_kind_rotate:
            return std::ranges::fold_left(each_axis([&](std::uint32_t axis) { return ON_Xform::RotationTransformationFromAngleRadians(amount(axis), directions[axis], plane.origin); }),
                ON_Xform::IdentityTransformation,
                std::multiplies{});
        case rasm_rhino_motion_kind_scale:
            return ON_Xform::ScaleTransformation(plane, factor(0U), factor(1U), factor(2U));
        case rasm_rhino_motion_kind_along: {
            std::array<ON_3dPoint, 1> points{};
            std::array<ON_3dVector, 1> tangents{};
            sample(reader, reader.rows().rails[motion.rail], std::array{value_at(0U)}, points, tangents);
            return ON_Xform::TranslationTransformation(points[0] - plane.origin) * followed(tangents[0]);
        }
        }
        unreachable_enumerator();
    };
    return moves_plane(motion) ? ON_Xform::RotationTransformation(plane, plane_at(value_at)) : by_kind();
}

auto compute_part_frame(const Reader& reader, const View& view) -> Placement {
    const rasm_rhino_part& part = reader.row();
    const auto motion_xform = [&reader](const rasm_rhino_motion& motion) {
        return motion_at(reader, motion, [&reader, first = motion.components.first](std::size_t index) { return reader.value(first + static_cast<std::uint32_t>(index)); });
    };
    const ON_Xform moved = std::ranges::fold_left(slice(reader.rows().motions, part.motions) | std::views::transform(motion_xform), ON_Xform::IdentityTransformation, std::multiplies{});
    const ON_Xform xform = moved * framing_of(reader);
    const ON_3dPoint placed = moved * place_of(reader, part.origin);
    const auto framed = [&](const ON_Xform& sized, bool ahead) { return Placement{.xform = xform, .sized = sized, .inverse = sized.Inverse(), .origin = placed, .visible = ahead}; };
    const auto scaled = [&](const ON_Xform& frame) {
        double pixels = 0.0;
        const bool measured = view.viewport && view.viewport->GetWorldToScreenScale(placed, &pixels) && pixels > 0.0;
        return framed(
            frame * ON_Xform::DiagonalTransformation(measured ? reader.evaluation().dpi / pixels : 0.0), !view.viewport || !view.viewport->IsPerspectiveProjection() || (view.camera * placed).z < 0.0);
    };
    switch (part.frame_kind) {
    case rasm_rhino_frame_kind_model:
    case rasm_rhino_frame_kind_screen:
        return framed(xform, true);
    case rasm_rhino_frame_kind_sized:
        return scaled(xform);
    case rasm_rhino_frame_kind_facing:
        return scaled(
            view.viewport.transform([&placed](const ON_Viewport& viewport) { return ON_Xform::RotationTransformation(ON_Plane::World_xy, ON_Plane{placed, viewport.CameraX(), viewport.CameraY()}); })
                .value_or(ON_Xform::TranslationTransformation(placed - ON_3dPoint::Origin)));
    }
    unreachable_enumerator();
}

auto place(const Reader& reader, const View& view, Clock::time_point now) -> void {
    const rasm_rhino_part& part = reader.row();
    Evaluation& evaluation = reader.evaluation();
    Placement& placement = evaluation.placements[reader.part()];
    placement.inverse = ON_Xform::IdentityTransformation;
    const Placement framed = compute_part_frame(reader, view);
    const double target = std::clamp(evaluate(reader, part.shown), 0.0, 1.0);
    const double seconds = std::span{style_of(reader, part.style).states}[placement.state].transition.seconds;
    const double step = seconds > 0.0 && !evaluation.complete ? Clock::elapsed(std::max({evaluation.at, reader.list().changes[reader.part()].at, latest_of(reader)}), now) / seconds
                                                              : std::numeric_limits<double>::infinity();
    const double copies = std::round(evaluate(reader, part.repeat));
    const double shown = placement.shown + std::clamp(target - placement.shown, -step, step);
    placement = Placement{
        .xform = framed.xform,
        .sized = framed.sized,
        .inverse = framed.inverse,
        .origin = framed.origin,
        .offset = place_of(reader, part.repeat_offset) - ON_3dPoint::Origin,
        .rotation = evaluate(reader, part.repeat_rotation),
        .shown = shown,
        .copies = copies > 1.0 && copies <= std::numeric_limits<std::uint32_t>::max() ? static_cast<std::uint32_t>(copies) : 1U,
        .state = placement.state,
        .visible = framed.visible && shown > 0.0 && !reader.list().marked[reader.part()].hidden && !magic_enum::enum_flags_test(reader.rows().presence, rasm_rhino_presence_flags_hidden),
    };
    placement.opacity = placement.visible ? look_of(reader, now).opacity : 0.0;
}

auto readout_of(const Reader& reader, const View& view, Clock::time_point now) -> std::optional<Run> {
    return (reader.row().readout.count != 0U && reader.placement().visible ? std::optional{readout_look_of(reader, now)} : std::nullopt).and_then([&](const Look& look) {
        ON_wString text = readout_text_of(reader, reader.row().readout, view.document);
        return look.opacity <= 0.0 || text.IsEmpty() ? std::nullopt : std::optional{measure(std::move(text), reader.rows(), look.row, look.font_size, look.dpi)};
    });
}

auto resolve(List& list, Evaluation& evaluation, const View& view, Clock::time_point now) -> void {
    const Rows& rows = *list.rows;
    std::ranges::for_each(indices_of(rows.parts), [&](std::uint32_t part) {
        const rasm_rhino_style_state state = state_of(list, part, list.interaction, evaluation.components);
        const rasm_rhino_style_state prior = std::exchange(evaluation.placements[part].state, state);
        record(list, part, evaluation.revision > 1U && !evaluation.complete ? prior : state, state, now);
    });
    std::ranges::for_each(rows.order, [&](std::uint32_t part) { place(Reader{list, evaluation, part}, view, now); });
    std::ranges::for_each(indices_of(rows.parts), [&](std::uint32_t part) { evaluation.readouts[part] = readout_of(Reader{list, evaluation, part}, view, now); });
    std::ranges::for_each(indices_of(rows.owners), [&](std::uint32_t primitive) { build(Reader{list, evaluation, rows.owners[primitive]}, primitive); });
    std::ranges::for_each(list.interaction.held(), [&](std::uint32_t held) {
        const Reader ghost{list, evaluation, held, Source::initial};
        std::ranges::for_each(
            indices_of(style_of(ghost, ghost.row().style).ghosted_opacity > 0.0 ? ghost.row().primitives : rasm_rhino_range{}), [&](std::uint32_t primitive) { build(ghost, primitive); });
    });
}

}

// --- [STATES]

auto state_of(const List_snapshot& list, std::uint32_t part, const Interaction& interaction, std::span<const double> values) -> rasm_rhino_style_state {
    const Rows& rows = *list.rows;
    const std::uint32_t group = rows.parts[part].group;
    const auto grouped = [&rows, group](std::optional<std::uint32_t> held) { return held.transform([&rows](std::uint32_t index) { return rows.parts[index].group; }) == group; };
    const auto disabled = [&list, &rows](std::uint32_t index) {
        return magic_enum::enum_flags_test(rows.parts[index].flags, rasm_rhino_part_flags_disabled) || rows.facts[index].locked || list.marked[index].locked;
    };
    const auto selected = [&list, &rows, values](std::uint32_t index) {
        const rasm_rhino_input& input = rows.parts[index].input;
        return list.marked[index].selected || (input.kind == rasm_rhino_input_kind_choose && equal(values.empty() ? list.values[input.component].current : values[input.component], input.choice));
    };
    const bool faulted = interaction.pressed.transform([](const Press& press) { return press.faulted; }).value_or(false);
    return magic_enum::enum_flags_test(rows.presence, rasm_rhino_presence_flags_disabled) || disabled(part) || disabled(group) ? rasm_rhino_style_state_disabled
           : grouped(interaction.held())       ? (faulted ? rasm_rhino_style_state_faulted : rasm_rhino_style_state_pressed)
           : selected(part) || selected(group) ? rasm_rhino_style_state_selected
           : grouped(interaction.hovered)      ? rasm_rhino_style_state_hover
                                               : rasm_rhino_style_state_idle;
}

auto record(List& list, std::uint32_t part, rasm_rhino_style_state from, rasm_rhino_style_state to, Clock::time_point now) -> void {
    Change& change = list.changes[part];
    change = from != to && change.to != to ? Change{.at = now, .from = from, .to = to} : change;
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
    const std::optional<ON_Viewport>& stated = reader.rows().facts[reader.part()].projection;
    return stated ? fitted(*stated) : flat();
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
    const auto hashed = [&viewport, &camera, &device] {
        ON_SHA1 sha1;
        sha1.AccumulateTransformation(camera);
        const auto rows = std::bit_cast<std::array<std::array<double, 4>, 4>>(device.m_xform);
        std::ranges::for_each(std::array{0U, 1U, 3U}, [&](std::uint32_t row) { std::ranges::for_each(rows[row], [&](double value) { sha1.AccumulateDouble(value); }); });
        sha1.AccumulateTransformation(viewport.ClipModXform());
        return sha1.Hash();
    };
    return known ? std::optional{View{
                       .viewport = viewport,
                       .document = borrowed<const CRhinoDoc>(pipeline.GeometrySource()),
                       .camera = camera,
                       .device = device,
                       .local = local,
                       .projection = hashed(),
                       .port = port,
                       .dpi = dpi_of(pipeline),
                       .point_size = static_cast<double>(attributes->m_nPointSize),
                       .serial = rhino->RuntimeSerialNumber(),
                       .dark = dark_of(ground_of(*attributes, borrowed<const CRhinoView>(pipeline.GetRhinoView()))),
                   }}
                 : std::nullopt;
}

auto empty_view() -> View { return {.camera = ON_Xform::IdentityTransformation, .device = ON_Xform::IdentityTransformation, .local = ON_Xform::IdentityTransformation, .dpi = 1.0}; }

auto part_frame_of(const Reader& reader, const View& view) -> ON_Xform { return compute_part_frame(reader, view).sized; }

auto copy_of(const Placement& placement, std::uint32_t copy) -> ON_Xform {
    const double times = copy;
    return ON_Xform::TranslationTransformation(times * placement.offset) * ON_Xform::RotationTransformationFromAngleRadians(times * placement.rotation, ON_3dVector::ZAxis, ON_3dPoint::Origin);
}

// --- [EVALUATIONS]

auto evaluation_for(List& list, unsigned int viewport, bool complete) -> Evaluation& {
    const Rows& rows = *list.rows;
    const auto found = std::ranges::find_if(list.evaluations, [viewport, complete](const Evaluation& held) { return held.viewport == viewport && held.complete == complete; });
    return found != list.evaluations.end() ? *found
                                           : list.evaluations.emplace_back(Evaluation{
                                                 .results = std::vector<double>(rows.programs.size()),
                                                 .stamps = std::vector<std::uint64_t>(rows.programs.size()),
                                                 .stack = std::vector<double>(std::max(rows.stack, std::size_t{1})),
                                                 .placements = std::vector<Placement>(rows.parts.size()),
                                                 .cell_inverses = std::vector<ON_Xform>(rows.parts.size(), ON_Xform::IdentityTransformation),
                                                 .built = std::vector<Primitive_cache>(rows.primitives.size()),
                                                 .ghosted = std::vector<Primitive_cache>(rows.primitives.size()),
                                                 .readouts = std::vector<std::optional<Run>>(rows.parts.size()),
                                                 .viewport = viewport,
                                                 .complete = complete,
                                             });
}

auto is_animating(const List_snapshot& list, const Evaluation& evaluation, Clock::time_point now) -> bool {
    const double longest = list.rows->longest_transition;
    return std::ranges::any_of(list.values, [longest, now](const Value& value) { return Clock::elapsed(value.changed, now) < std::max(longest, value.transition.seconds); })
           || std::ranges::any_of(list.changes, [longest, now](const Change& change) { return Clock::elapsed(change.at, now) < longest; })
           || std::ranges::any_of(evaluation.placements, [](const Placement& placement) { return placement.shown > 0.0 && placement.shown < 1.0; });
}

auto refresh(List& list, Evaluation& evaluation, const View& view, Clock::time_point now) -> void {
    evaluation.formatting = formatting_of(view.document);
    evaluation.dpi = view.dpi * list.rows->scale;
    evaluation.point_size = view.point_size;
    evaluation.dark = view.dark;
    ON_SHA1 sha1;
    sha1.AccumulateUnsigned64(list.revision);
    sha1.AccumulateUnsigned64(evaluation.cell_revision);
    sha1.AccumulateSubHash(view.projection);
    sha1.AccumulateSubHash(evaluation.formatting);
    sha1.AccumulateDouble(evaluation.dpi);
    sha1.AccumulateDouble(evaluation.point_size);
    sha1.AccumulateBool(evaluation.dark);
    sha1.AccumulateUnsigned64(!evaluation.complete && is_animating(list, evaluation, now) ? static_cast<std::uint64_t>(now.time_since_epoch().count()) : 0U);
    const ON_SHA1_Hash digest = sha1.Hash();
    const auto rebuild = [&](const ON_SHA1_Hash& key) {
        const auto sample = [&](const Value& value) {
            const double end = value.transition.seconds > 0.0 ? value.requested : value.current;
            return evaluation.complete ? end : progress(value.transition, value.changed, now).transform([&](double time) { return std::lerp(value.from, end, time); }).value_or(end);
        };
        evaluation.components.assign_range(list.values | std::views::transform(sample));
        evaluation.sampled_revision = list.revision;
        const auto live = [&](const auto& entry) {
            auto [value, sampled] = entry;
            value.current = sampled;
        };
        const std::span<Value> updated = evaluation.complete ? std::span<Value>{} : std::span{list.values};
        std::ranges::for_each(std::views::zip(updated, evaluation.components), live);
        evaluation.revision += 1U;
        resolve(list, evaluation, view, now);
        evaluation.at = now;
        evaluation.digest = key;
    };
    evaluation.screen = ON_Xform::DiagonalTransformation(1.0 / evaluation.dpi, 1.0 / evaluation.dpi, 1.0) * view.device;
    std::ranges::for_each(evaluation.revision == 0U || digest != evaluation.digest ? std::optional{digest} : std::nullopt, rebuild);
}

auto fit_to_port(const List& list, Evaluation& evaluation, const Selection& selection, double dpi) -> bool {
    const Rows& rows = *list.rows;
    const bool changed = selection.port
                             .transform([&](const ON_4iRect& port) {
                                 auto flat = indices_of(parts_of(list, selection)) | std::views::filter([&rows](std::uint32_t index) { return is_flat(rows.parts[index]); });
                                 return std::ranges::count_if(flat, [&](std::uint32_t index) {
                                     const ON_Xform inverse = prefix_of(rows.parts[index], port, dpi).Inverse() * ON_Xform::DiagonalTransformation(dpi, dpi, 1.0);
                                     return std::exchange(evaluation.cell_inverses[index], inverse) != inverse;
                                 }) != 0;
                             })
                             .value_or(false);
    evaluation.cell_revision += changed ? 1U : 0U;
    return changed;
}

auto prepare(List& list, const View& view, Clock::time_point now) -> Evaluation& {
    Evaluation& evaluation = evaluation_for(list, view.serial);
    evaluation.frame.reset();
    refresh(list, evaluation, view, now);
    return evaluation;
}

auto prepare_frame(List& list, const CRhinoDisplayPipeline& pipeline, const Selection& selection, Clock::time_point now) -> std::optional<Evaluation&> {
    return borrowed(pipeline.GetRhinoVP()).and_then([&](const CRhinoViewport& viewport) -> std::optional<Evaluation&> {
        Evaluation& evaluation = evaluation_for(list, viewport.RuntimeSerialNumber(), pipeline.RequiresCompleteDraw());
        const unsigned int serial = CRhinoDisplayPipeline::DrawFrameBufferSerialNumber();
        const bool same_frame = evaluation.frame && evaluation.frame->serial == serial;
        const auto project = [&] { return same_frame ? std::optional{evaluation.frame->view} : view_of(pipeline); };
        const auto prepared = [&](const View& view) -> std::optional<Evaluation&> {
            const Clock::time_point at = same_frame ? evaluation.frame->at : now;
            const bool fitted = fit_to_port(list, evaluation, selection, view.dpi * list.rows->scale);
            const bool stale = !same_frame || fitted || evaluation.frame->list_revision != list.revision;
            const auto next = stale ? std::optional{Frame{.view = view, .at = at, .list_revision = list.revision, .serial = serial}} : std::nullopt;
            std::ranges::for_each(next, [&](const Frame& frame) {
                refresh(list, evaluation, frame.view, frame.at);
                evaluation.frame = frame;
            });
            return evaluation;
        };
        return project().and_then(prepared);
    });
}

auto evaluate(const Reader& reader, const rasm_rhino_scalar& scalar) noexcept [[clang::nonallocating]] -> double {
    const auto memoized = [&](std::uint32_t slot) noexcept {
        Evaluation& evaluation = reader.evaluation();
        const bool fresh = std::exchange(evaluation.stamps[slot], evaluation.revision) == evaluation.revision;
        return fresh ? evaluation.results[slot] : (evaluation.results[slot] = run(reader, scalar.program));
    };
    const auto computed = [&] noexcept {
        const auto found = reader.rows().programs.find(key_of(scalar.program));
        return found == reader.rows().programs.end() || reader.source() == Source::initial || found->second.relative ? run(reader, scalar.program) : memoized(found->second.slot);
    };
    return scalar.program.count == 0U ? scalar.constant : computed();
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

auto evaluation_of(List& list, const CRhinoDisplayPipeline& pipeline, Clock::time_point now) -> Evaluation& {
    const CRhinoViewport* const viewport = pipeline.GetRhinoVP();
    const bool ready = viewport != nullptr && prepare_frame(list, pipeline, {}, now).has_value();
    return ready ? evaluation_for(list, viewport->RuntimeSerialNumber(), pipeline.RequiresCompleteDraw()) : viewless(list, now);
}

auto viewless(List& list, Clock::time_point now) -> Evaluation& { return prepare(list, empty_view(), now); }

auto look_with(const Reader& reader, std::uint32_t style, rasm_rhino_style_state state, Clock::time_point now) -> Look {
    const rasm_rhino_style& row = style_of(reader, style);
    const rasm_rhino_transition& transition = std::span{row.states}[state].transition;
    const Change& change = reader.list().changes[reader.part()];
    const Look entered = resolve_look(reader, row, state);
    const bool complete = reader.evaluation().complete;
    Look look = (!complete && change.to == state ? progress(transition, change.at, now) : std::nullopt)
                    .transform([&](double time) { return blend(resolve_look(reader, row, change.from), entered, time); })
                    .value_or(entered);
    const double inactive = inactive_of(reader, row, now);
    look.halo =
        (complete ? std::nullopt : progress(transition, latest_of(reader), now)).transform([&](double time) { return mix(paint_of(reader, row.preview), look.halo, time); }).value_or(look.halo);
    look.width *= std::lerp(1.0, row.inactive_width, inactive);
    std::ranges::for_each(reader.list().marked[reader.part()].tint, [&](ON_Color tint) {
        look.ink = visible(look.ink) ? tint : look.ink;
        look.stroke = visible(look.stroke) ? tint : look.stroke;
    });
    return fade(look, reader.placement().shown * facing(reader, row) * std::lerp(1.0, row.inactive_opacity, inactive));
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
