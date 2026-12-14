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

struct Motion_frame {
    std::reference_wrapper<const Reader> reader;
    std::reference_wrapper<const rasm_rhino_motion> motion;
    ON_Plane plane;
    std::array<double, coordinates> amounts;
    double first;

    auto moves(std::uint32_t axis) const -> bool { return (motion.get().axes & (1U << axis)) != 0U; }

    auto translated() const -> ON_Xform { return ON_Xform::TranslationTransformation((amounts[0] * plane.xaxis) + (amounts[1] * plane.yaxis) + (amounts[2] * plane.zaxis)); }

    auto rotated() const -> ON_Xform {
        const std::array directions{plane.xaxis, plane.yaxis, plane.zaxis};
        auto turns = std::views::indices(coordinates)
                     | std::views::filter(std::bind_front(&Motion_frame::moves, this))
                     | std::views::transform([&](std::uint32_t axis) { return ON_Xform::RotationTransformationFromAngleRadians(amounts[axis], directions[axis], plane.origin); });
        return std::ranges::fold_left(turns, ON_Xform::IdentityTransformation, std::multiplies{});
    }

    auto scaled() const -> ON_Xform {
        const auto factor = [&](std::uint32_t axis) { return moves(axis) ? amounts[axis] : 1.0; };
        return ON_Xform::ScaleTransformation(plane, factor(0U), factor(1U), factor(2U));
    }

    auto carried() const -> ON_Xform {
        std::array<ON_3dPoint, 1> points{};
        std::array<ON_3dVector, 1> tangents{};
        sample(reader, reader.get().rows().rails[motion.get().rail], std::array{first}, points, tangents);
        const auto turned = [&] {
            ON_Xform rotation;
            rotation.Rotation(plane.xaxis, tangents[0], plane.origin);
            return rotation;
        };
        const bool follows = magic_enum::enum_flags_test(motion.get().flags, rasm_rhino_motion_flags_follows_tangent) && tangents[0].IsNotZero();
        return ON_Xform::TranslationTransformation(points[0] - plane.origin) * (follows ? turned() : ON_Xform::IdentityTransformation);
    }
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
    const auto point = std::bit_cast<std::array<double, 3>>(evaluation.placements[operation.component].origin);
    const bool crosses = reader.row().frame_kind == rasm_rhino_frame_kind_screen && reader.rows().parts[operation.component].frame_kind != rasm_rhino_frame_kind_screen;
    return transform_point(reader.placement().inverse, crosses ? transform_point(evaluation.cell_inverses[reader.part()], transform_point(evaluation.screen, point)) : point)[operation.axis];
}

constexpr std::array steps{
    &push<[](const Reader&, const rasm_rhino_operation& operation) static noexcept { return operation.constant; }>,
    &push<[](const Reader& reader, const rasm_rhino_operation& operation) static noexcept { return reader.value(operation.component); }>,
    &push<[](const Reader& reader, const rasm_rhino_operation& operation) static noexcept { return reader.list().values[operation.component].initial; }>,
    &push<[](const Reader& reader, const rasm_rhino_operation& operation) static noexcept { return reader.list().values[operation.component].requested; }>,
    &push<placed_axis>,
    &push<[](const Reader& reader, const rasm_rhino_operation& operation) static noexcept { return static_cast<double>(reader.evaluation().placements[operation.component].state); }>,
    &push<[](const Reader& reader, const rasm_rhino_operation& operation) static noexcept {
        return operation.component != 0U && (reader.list().interaction.modifiers & operation.component) == operation.component ? 1.0 : 0.0;
    }>,
    &push<[](const Reader& reader, const rasm_rhino_operation&) static noexcept { return reader.evaluation().point_size; }>,
    &fold<std::plus{}>,
    &fold<std::minus{}>,
    &fold<std::multiplies{}>,
    &fold<std::divides{}>,
    &fold<[](double left, double right) static noexcept { return std::pow(left, right); }>,
    &fold<[](double left, double right) static noexcept { return std::log(left) / std::log(right); }>,
    &fold<[](double left, double right) static noexcept { return std::fmin(left, right); }>,
    &fold<[](double left, double right) static noexcept { return std::fmax(left, right); }>,
    &fold<std::less{}>,
    &fold<equal>,
    &fold<[](double left, double right) static noexcept { return left * std::cos(right); }>,
    &fold<[](double left, double right) static noexcept { return left * std::sin(right); }>,
    &fold<[](double left, double right) static noexcept { return std::atan2(left, right); }>,
};
static_assert(steps.size() == magic_enum::enum_count<rasm_rhino_operation_kind>());

auto run(const Reader& reader, rasm_rhino_range program) noexcept [[clang::nonallocating]] -> double {
    const std::span<double> stack{reader.evaluation().stack};
    const std::size_t depth = std::ranges::fold_left(slice(reader.rows().operations, program), std::size_t{0}, [&reader, stack](std::size_t top, const rasm_rhino_operation& operation) noexcept {
        return steps[std::to_underlying(operation.kind)](reader, stack, top, operation);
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

constexpr std::array motions{&Motion_frame::translated, &Motion_frame::rotated, &Motion_frame::scaled, &Motion_frame::carried};
static_assert(motions.size() == magic_enum::enum_count<rasm_rhino_motion_kind>());

auto motion_at(const Reader& reader, const rasm_rhino_motion& motion, std::invocable<std::size_t> auto value_at) -> ON_Xform {
    const ON_Plane plane = frame_at(reader, motion.plane, motion.origin);
    const auto amount = [&](std::uint32_t axis) {
        const auto rank = static_cast<std::uint32_t>(std::popcount(motion.axes & ((1U << axis) - 1U)));
        const std::size_t index = std::min(rank, motion.components.count - 1U);
        return (motion.axes & (1U << axis)) == 0U ? 0.0 : motion_value_of(reader, motion, index, value_at(index));
    };
    const auto by_kind = [&] {
        const Motion_frame frame{.reader = reader, .motion = motion, .plane = plane, .amounts = {amount(0U), amount(1U), amount(2U)}, .first = value_at(0U)};
        return std::invoke(motions[std::to_underlying(motion.kind)], frame);
    };
    return moves_plane(motion) ? ON_Xform::RotationTransformation(plane, plane_at(value_at)) : by_kind();
}

auto compute_part_frame(const Reader& reader, const View& view) -> Placement {
    const rasm_rhino_part& part = reader.row();
    const ON_Plane frame = frame_at(reader, part.frame, part.origin);
    const ON_Xform moved = std::ranges::fold_left(slice(reader.rows().motions, part.motions) | std::views::transform([&reader](const rasm_rhino_motion& motion) {
        return motion_at(reader, motion, [&reader, first = motion.components.first](std::size_t index) { return reader.value(first + static_cast<std::uint32_t>(index)); });
    }),
        ON_Xform::IdentityTransformation,
        std::multiplies{});
    const ON_Xform xform = moved * ON_Xform::RotationTransformation(ON_Plane::World_xy, frame);
    const ON_3dPoint placed = moved * frame.origin;
    const bool faces = part.frame_kind == rasm_rhino_frame_kind_facing;
    const auto scaled = [&] {
        double pixels = 0.0;
        const bool measured = view.viewport && view.viewport->GetWorldToScreenScale(placed, &pixels) && pixels > 0.0;
        const ON_Plane facing = view.viewport.transform([&placed](const ON_Viewport& viewport) { return ON_Plane{placed, viewport.CameraX(), viewport.CameraY()}; })
                                    .value_or(ON_Plane{placed, ON_3dVector::XAxis, ON_3dVector::YAxis});
        return (faces ? ON_Xform::RotationTransformation(ON_Plane::World_xy, facing) : xform) * ON_Xform::DiagonalTransformation(measured ? reader.evaluation().dpi / pixels : 0.0);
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
        .visible = !sizes || !view.viewport || !view.viewport->IsPerspectiveProjection() || (view.camera * placed).z < 0.0,
    };
}

auto place(const Reader& reader, const View& view, Clock::time_point now) -> void {
    const rasm_rhino_part& part = reader.row();
    const List_snapshot& list = reader.list();
    Evaluation& evaluation = reader.evaluation();
    Placement& placement = evaluation.placements[reader.part()];
    const auto computed = [&] {
        // A program of the part's own origin reads coordinates before its frame exists
        placement.inverse = ON_Xform::IdentityTransformation;
        return compute_part_frame(reader, view);
    };
    const bool placed = reader.rows().facts[reader.part()].fixed && evaluation.defined == list.defined && evaluation.revision > 1U;
    const Placement framed = placed ? placement : computed();
    const double target = std::fmin(std::fmax(evaluate(reader, part.shown), 0.0), 1.0);
    const double seconds = std::span{style_of(reader, part.style).states}[placement.state].transition.seconds;
    const double step =
        seconds > 0.0 && !evaluation.complete ? Clock::elapsed(std::max({evaluation.at, list.changes[reader.part()].at, latest_of(reader)}), now) / seconds : std::numeric_limits<double>::infinity();
    const double copies = std::round(evaluate(reader, part.repeat));
    const double shown = placement.shown + std::clamp(target - placement.shown, -step, step);
    placement = Placement{
        .xform = framed.xform,
        .sized = framed.sized,
        .inverse = framed.inverse,
        .origin = framed.origin,
        .offset = framed.offset,
        .rotation = framed.rotation,
        .shown = shown,
        .copies = copies > 1.0 && copies <= std::numeric_limits<std::uint32_t>::max() ? static_cast<std::uint32_t>(copies) : 1U,
        .state = placement.state,
        .visible = (placed || framed.visible) && shown > 0.0 && !list.marked[reader.part()].hidden && !magic_enum::enum_flags_test(reader.rows().presence, rasm_rhino_presence_flags_hidden),
    };
    placement.opacity = placement.visible ? opacity_of(reader, now) : 0.0;
    evaluation.fading = evaluation.fading || !identical(shown, target);
}

auto readout_of(const Reader& reader, const View& view, Clock::time_point now) -> std::optional<Run> {
    return (reader.placement().visible ? std::optional{readout_look_of(reader, now)} : std::nullopt).and_then([&](const Look& look) {
        ON_wString text = readout_text_of(reader, reader.row().readout, view.document);
        return look.opacity <= 0.0 || text.IsEmpty() ? std::nullopt : std::optional{measure(std::move(text), reader.rows(), look.row, look.font_size, look.dpi)};
    });
}

auto resolve(List& list, Evaluation& evaluation, const View& view, Clock::time_point now) -> void {
    const Rows& rows = *list.rows;
    const bool renewed = evaluation.revision == 1U || evaluation.defined != list.defined;
    evaluation.fading = false;
    evaluation.bounds.reset();
    std::ranges::for_each(indices_of(rows.parts), [&](std::uint32_t part) {
        const rasm_rhino_style_state state = state_of(list, part, list.interaction, evaluation.components);
        const rasm_rhino_style_state prior = std::exchange(evaluation.placements[part].state, state);
        record(list, part, evaluation.revision > 1U && !evaluation.complete ? prior : state, state, now);
    });
    std::ranges::for_each(rows.order, [&](std::uint32_t part) { place(Reader{list, evaluation, part}, view, now); });
    std::ranges::for_each(rows.reporting, [&](std::uint32_t part) { evaluation.readouts[part] = readout_of(Reader{list, evaluation, part}, view, now); });
    std::ranges::for_each(renewed ? rows.built : rows.varying, [&](std::uint32_t primitive) { build(Reader{list, evaluation, rows.owners[primitive]}, primitive); });
    std::ranges::for_each(list.interaction.held(), [&](std::uint32_t held) {
        const Reader ghost{list, evaluation, held, Source::initial};
        const rasm_rhino_range ghosted = style_of(ghost, ghost.row().style).ghosted_opacity > 0.0 ? ghost.row().primitives : rasm_rhino_range{};
        evaluation.ghosted.resize(ghosted.count);
        std::ranges::for_each(indices_of(ghosted), [&](std::uint32_t primitive) { build(ghost, primitive); });
    });
    evaluation.defined = list.defined;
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
    const bool changed = from != to && change.to != to;
    change = changed ? Change{.at = now, .from = from, .to = to} : change;
    list.settled = changed ? std::max(list.settled, Clock::after(now, list.rows->longest_transition)) : list.settled;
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
        return mixed(mixed(mixed(0U, camera), std::array{rows[0], rows[1], rows[3]}), viewport.ClipModXform());
    };
    return known ? std::optional{View{
                       .viewport = viewport,
                       .document = borrowed<const CRhinoDoc>(pipeline.GeometrySource()),
                       .camera = camera,
                       .device = device,
                       .local = local,
                       .projection = projected(),
                       .port = port,
                       .dpi = dpi_of(pipeline),
                       .point_size = static_cast<double>(attributes->m_nPointSize),
                       .serial = rhino->RuntimeSerialNumber(),
                       .dark = dark_of(ground_of(*attributes, borrowed<const CRhinoView>(pipeline.GetRhinoView()))),
                   }}
                 : std::nullopt;
}

auto part_frame_of(const Reader& reader, const View& view) -> ON_Xform { return compute_part_frame(reader, view).sized; }

auto copy_of(const Placement& placement, std::uint32_t copy) -> ON_Xform {
    const double times = copy;
    return copy == 0U
               ? ON_Xform::IdentityTransformation
               : ON_Xform::TranslationTransformation(times * placement.offset) * ON_Xform::RotationTransformationFromAngleRadians(times * placement.rotation, ON_3dVector::ZAxis, ON_3dPoint::Origin);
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
                                                 .readouts = std::vector<std::optional<Run>>(rows.parts.size()),
                                                 .viewport = viewport,
                                                 .complete = complete,
                                             });
}

auto is_animating(const List_snapshot& list, const Evaluation& evaluation, Clock::time_point now) -> bool { return now < list.settled || evaluation.fading; }

auto refresh(List& list, Evaluation& evaluation, const View& view, Clock::time_point now) -> Evaluation& {
    const ON_SHA1_Hash formatting = formatting_of(view.document);
    const bool reformatted = std::exchange(evaluation.formatting, formatting) != formatting;
    evaluation.dpi = view.dpi * list.rows->scale;
    evaluation.point_size = view.point_size;
    evaluation.dark = view.dark;
    evaluation.screen = ON_Xform::DiagonalTransformation(1.0 / evaluation.dpi, 1.0 / evaluation.dpi, 1.0) * view.device;
    const auto tick = !evaluation.complete && is_animating(list, evaluation, now) ? static_cast<std::uint64_t>(now.time_since_epoch().count()) : 0U;
    const std::uint64_t digest = mixed(0U,
        std::array{
            list.revision, evaluation.cell_revision, view.projection, tick, std::uint64_t{view.dark}, std::bit_cast<std::uint64_t>(evaluation.dpi), std::bit_cast<std::uint64_t>(view.point_size)});
    const auto timed_alike = [](const Value& left, const Value& right) static { return left.changed == right.changed && identical(left.transition, right.transition); };
    const auto sampled = [&](std::span<const Value> alike) {
        const rasm_rhino_transition& transition = alike.front().transition;
        const auto time = evaluation.complete ? std::nullopt : progress(transition, alike.front().changed, now);
        evaluation.components.append_range(alike | std::views::transform([&transition, time](const Value& value) {
            const double end = transition.seconds > 0.0 ? value.requested : value.current;
            return time ? std::lerp(value.from, end, *time) : end;
        }));
    };
    const auto rebuilt = [&] -> Evaluation& {
        evaluation.components.clear();
        std::ranges::for_each(std::span<const Value>{list.values} | std::views::chunk_by(timed_alike), sampled);
        evaluation.sampled_revision = list.revision;
        std::ranges::for_each(std::views::zip(evaluation.complete ? std::span<Value>{} : std::span{list.values}, evaluation.components), [](const auto& entry) {
            auto [value, current] = entry;
            value.current = current;
        });
        evaluation.revision += 1U;
        resolve(list, evaluation, view, now);
        evaluation.at = now;
        evaluation.digest = digest;
        return evaluation;
    };
    return evaluation.revision == 0U || reformatted || digest != evaluation.digest ? rebuilt() : evaluation;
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
        // A postfix program's last operation identifies it, as no other valid program ends there
        const std::size_t last = last_of(scalar.program);
        const auto remembered = [&] noexcept {
            const std::uint64_t revision = reader.evaluation().revision;
            Memo& memo = reader.evaluation().memos[last];
            memo = memo.revision == revision ? memo : Memo{.value = computed(), .revision = revision};
            return memo.value;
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

auto framing_of(const Reader& reader) -> ON_Xform {
    const rasm_rhino_part& row = reader.row();
    return ON_Xform::RotationTransformation(ON_Plane::World_xy, frame_at(reader, row.frame, row.origin));
}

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
    return prepare_frame(list, pipeline, {}, now)
        .transform([](Evaluation& prepared) static { return std::ref(prepared); })
        .or_else([&] { return std::optional{std::ref(viewless(list, now))}; })
        ->get();
}

auto viewless(List& list, Clock::time_point now) -> Evaluation& {
    return prepare(list, View{.camera = ON_Xform::IdentityTransformation, .device = ON_Xform::IdentityTransformation, .local = ON_Xform::IdentityTransformation, .dpi = 1.0}, now);
}

auto look_with(const Reader& reader, std::uint32_t style, rasm_rhino_style_state state, Clock::time_point now) -> Look {
    const rasm_rhino_style& row = style_of(reader, style);
    const rasm_rhino_transition& transition = std::span{row.states}[state].transition;
    const Look entered = resolve_look(reader, row, state);
    const Look styled =
        entry_of(reader, row, state, now).transform([&](double time) { return blend(resolve_look(reader, row, reader.list().changes[reader.part()].from), entered, time); }).value_or(entered);
    const double inactive = inactive_of(reader, row, now);
    const auto previewed = transition.seconds > 0.0 && !reader.evaluation().complete ? progress(transition, latest_of(reader), now) : std::nullopt;
    const auto tinted = [&tint = reader.list().marked[reader.part()].tint](const ON_Color& color) { return visible(color) ? tint.value_or(color) : color; };
    return {
        .row = styled.row,
        .fill = styled.fill,
        .stroke = tinted(styled.stroke),
        .ink = tinted(styled.ink),
        .halo = previewed.transform([&](double time) { return mix(paint_of(reader, row.preview), styled.halo, time); }).value_or(styled.halo),
        .width = styled.width * std::lerp(1.0, row.inactive_width, inactive),
        .opacity = styled.opacity * presence_of(reader, row, inactive),
        .extent = styled.extent,
        .inner = styled.inner,
        .corner = styled.corner,
        .font_size = styled.font_size,
        .dpi = styled.dpi,
        .halo_width = styled.halo_width,
        .dash_on = styled.dash_on,
        .dash_off = styled.dash_off,
    };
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
