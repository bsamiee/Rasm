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

#include "rhino/display/drawing.h"
#include "rhino/display/drawing.hpp"
#include "rhino/display/frames.hpp"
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
    Behind,
    Tested,
    Front,
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto passes = std::to_array<Pass>({Pass::Behind, Pass::Tested, Pass::Front});

constexpr std::uint16_t behind_pattern = 0xCCCCU;

constexpr float behind_on = static_cast<float>(std::countl_one(behind_pattern));

constexpr float behind_off = static_cast<float>(std::countr_zero(behind_pattern));

constexpr std::int32_t foremost = std::numeric_limits<std::int32_t>::max();

// --- [MODELS] --------------------------------------------------------------------------

struct Framed {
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

// --- [SERVICES] ------------------------------------------------------------------------

class PushedDepth {
public:
    PushedDepth(CRhinoDisplayPipeline& pipeline, Pass pass)
        : pipeline_{pipeline}, mode_{pipeline.DepthMode()}, front_{pass != Pass::Tested}, clipping_{front_ && pipeline.EnableClippingPlanes(false)} {
        pipeline.PushDepthTesting(!front_);
        if (front_) {
            pipeline.PushDepthWriting(false);
            pipeline.SetDepthMode(DM_ALWAYS_IN_FRONT);
        }
    }

    PushedDepth(const PushedDepth&) = delete("a depth pass restores the pipeline state it pushed");
    PushedDepth(PushedDepth&&) = delete("a depth pass restores the pipeline state it pushed");
    auto operator=(const PushedDepth&) -> PushedDepth& = delete("a depth pass restores the pipeline state it pushed");
    auto operator=(PushedDepth&&) -> PushedDepth& = delete("a depth pass restores the pipeline state it pushed");

    ~PushedDepth() {
        if (front_) {
            static_cast<void>(pipeline_.EnableClippingPlanes(clipping_));
            pipeline_.SetDepthMode(mode_);
            pipeline_.PopDepthWriting();
        }
        pipeline_.PopDepthTesting();
    }

private:
    CRhinoDisplayPipeline& pipeline_;
    EDepthMode mode_;
    bool front_;
    bool clipping_;
};

class PushedTransform {
public:
    PushedTransform(CRhinoDisplayPipeline& pipeline, const ON_Xform& transform)
        : pipeline_{pipeline} {
        pipeline.PushModelTransform(pipeline.ModelTransform() * transform);
    }

    PushedTransform(const PushedTransform&) = delete("a model transform pops in the scope that pushed it");
    PushedTransform(PushedTransform&&) = delete("a model transform pops in the scope that pushed it");
    auto operator=(const PushedTransform&) -> PushedTransform& = delete("a model transform pops in the scope that pushed it");
    auto operator=(PushedTransform&&) -> PushedTransform& = delete("a model transform pops in the scope that pushed it");

    ~PushedTransform() { pipeline_.PopModelTransform(); }

private:
    CRhinoDisplayPipeline& pipeline_;
};

class PushedProjection {
public:
    PushedProjection(CRhinoDisplayPipeline& pipeline, const ON_Viewport& projection, bool clears_depth)
        : pipeline_{pipeline}, prior_{push(pipeline, projection, std::nullopt, clears_depth)} {}

    PushedProjection(const PushedProjection&) = delete("a projection pops in the scope that pushed it");
    PushedProjection(PushedProjection&&) = delete("a projection pops in the scope that pushed it");
    auto operator=(const PushedProjection&) -> PushedProjection& = delete("a projection pops in the scope that pushed it");
    auto operator=(PushedProjection&&) -> PushedProjection& = delete("a projection pops in the scope that pushed it");

    ~PushedProjection() {
        if (prior_) {
            restore(pipeline_, *std::move(prior_));
        }
    }

    explicit operator bool() const noexcept { return prior_.has_value(); }

private:
    CRhinoDisplayPipeline& pipeline_;
    std::expected<std::unique_ptr<RasmRhinoPriorFrame>, Refusal> prior_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ROWS]

auto every(std::size_t count) noexcept { return std::views::indices(static_cast<std::uint32_t>(count)); }

auto held_by_cell(const Rows& rows, std::uint32_t part) noexcept -> bool {
    return std::ranges::any_of(rows.cells, [part](const RasmRhinoCell& cell) noexcept { return contains(cell.parts, part); });
}

// --- [SCALARS]

auto applied(const ON_Xform& xform, std::array<double, 3> point) noexcept [[clang::nonallocating]] -> std::array<double, 3> {
    const auto rows = std::bit_cast<std::array<std::array<double, 4>, 4>>(xform.m_xform);
    const auto row = [&rows, point](std::size_t index) noexcept {
        const std::array<double, 4>& entries = rows[index];
        return (entries[0] * point[0]) + (entries[1] * point[1]) + (entries[2] * point[2]) + entries[3];
    };
    const double weight = row(3U);
    return {row(0U) / weight, row(1U) / weight, row(2U) / weight};
}

auto placed(const List& list, const Evaluation& evaluation, std::uint32_t reader, const RasmRhinoOperation& operation) noexcept [[clang::nonallocating]] -> double {
    const ON_3dPoint& origin = evaluation.placements[operation.component].origin;
    const std::array<double, 3> point{origin.x, origin.y, origin.z};
    const bool crosses = list.rows.parts[reader].frame_kind == RasmRhinoFrameKindScreen && list.rows.parts[operation.component].frame_kind != RasmRhinoFrameKindScreen;
    return applied(evaluation.placements[reader].inverse, crosses ? applied(evaluation.cell_inverses[reader], applied(evaluation.screen, point)) : point)[operation.axis];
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
        return push(placed(list, evaluation, part, operation));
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
    __builtin_verbose_trap("rasm-rhino", "an enumeration value past its cases reached a display list switch");
}

auto run(const List& list, Evaluation& evaluation, std::uint32_t part, RasmRhinoRange program, Source source) noexcept [[clang::nonallocating]] -> double {
    const std::span<double> stack{evaluation.stack};
    const std::size_t top = std::ranges::fold_left(slice(list.rows.operations, program), std::size_t{0}, [&](std::size_t held, const RasmRhinoOperation& operation) noexcept {
        return next(list, evaluation, part, source, stack, held, operation);
    });
    return stack[top - 1U];
}

// --- [STATES]

auto locked(const Rows& rows, const RasmRhinoInput& input) -> bool {
    const auto any = [&rows](RasmRhinoRange components) {
        return std::ranges::any_of(slice(rows.components, components), [](const RasmRhinoComponent& component) { return has_flag(component.flags, RasmRhinoComponentFlagBitsLocked); });
    };
    switch (input.kind) {
    case RasmRhinoInputKindPassive:
    case RasmRhinoInputKindPress:
    case RasmRhinoInputKindCarry:
        return false;
    case RasmRhinoInputKindChoose:
        return any(RasmRhinoRange{.first = input.component, .count = 1U});
    case RasmRhinoInputKindHold:
        return std::ranges::any_of(slice(rows.motions, rows.drags[input.drag].motions), [&any](const RasmRhinoMotion& motion) { return any(motion.components); });
    case RasmRhinoInputKindEnclose:
        return std::ranges::any_of(slice(rows.joins, input.joins), [&any](const RasmRhinoJoin& join) { return any(RasmRhinoRange{.first = join.component, .count = 1U}); });
    }
    __builtin_verbose_trap("rasm-rhino", "an enumeration value past its cases reached a display list switch");
}

auto state_of(const List& list, std::uint32_t part, const Interaction& interaction) -> RasmRhinoStyleState {
    const Rows& rows = list.rows;
    const std::uint32_t group = rows.parts[part].group;
    const auto grouped = [&rows, group](std::optional<std::uint32_t> held) { return held.transform([&rows](std::uint32_t index) { return rows.parts[index].group; }) == group; };
    const auto disabled = [&list, &rows](std::uint32_t index) {
        return has_flag(rows.parts[index].flags, RasmRhinoPartFlagBitsDisabled) || locked(rows, rows.parts[index].input) || list.marked[index].locked;
    };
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

auto readout_state(const List& list, std::uint32_t part, RasmRhinoStyleState state) -> RasmRhinoStyleState {
    return list.interaction.focused == part && state == RasmRhinoStyleStateIdle ? RasmRhinoStyleStateFocused : state;
}

// --- [TIMES]

auto elapsed_of(Clock::time_point since, Clock::time_point now) -> double { return std::chrono::duration<double>(now - since).count(); }

auto running(const RasmRhinoTransition& transition, Clock::time_point since, Clock::time_point now) -> bool { return transition.seconds > 0.0 && elapsed_of(since, now) < transition.seconds; }

auto eased(const RasmRhinoTransition& transition, double time) -> double {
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

auto progress(const RasmRhinoTransition& transition, Clock::time_point since, Clock::time_point now) -> std::optional<double> {
    return running(transition, since, now) ? std::optional{eased(transition, std::max(elapsed_of(since, now), 0.0) / transition.seconds)} : std::nullopt;
}

auto latest_of(const List& list, std::uint32_t part) -> Clock::time_point {
    return std::ranges::fold_left(list.rows.reads[part], Clock::time_point{}, [&list](Clock::time_point held, std::uint32_t component) { return std::max(held, list.values[component].changed); });
}

auto advance(List& list, Clock::time_point now) -> void {
    for (Value& value : list.values) {
        const std::optional<double> time = progress(value.transition, value.changed, now);
        value.current = time ? std::lerp(value.from, value.requested, *time) : value.transition.seconds > 0.0 ? value.requested : value.current;
    }
}

// --- [PAINTS]

auto mixed(const ON_Color& from, const ON_Color& to, double time) -> ON_Color {
    ON_4fColor blended{from};
    blended.BlendTo(static_cast<float>(time), ON_4fColor{to});
    return static_cast<ON_Color>(blended);
}

// --- [LOOKS]

auto resolved_of(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoStyle& row, RasmRhinoStyleState state) -> Look {
    const RasmRhinoSurface& surface = surface_of(row, state);
    const auto scalar = [&](const RasmRhinoScalar& held) { return evaluate(list, evaluation, part, held); };
    const auto paint = [&](const RasmRhinoPaint& held) { return paint_of(list, evaluation, part, held); };
    return {
        .row = std::cref(row),
        .fill = paint(surface.fill),
        .stroke = paint(surface.stroke),
        .ink = paint(surface.ink),
        .halo = paint(surface.halo),
        .width = scalar(surface.width),
        .scale = scalar(surface.scale),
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

auto blended(const Look& from, const Look& to, double time) -> Look {
    const auto number = [time](double start, double end) { return std::lerp(start, end, time); };
    const auto length = [time](float start, float end) { return std::lerp(start, end, static_cast<float>(time)); };
    return {
        .row = to.row,
        .fill = mixed(from.fill, to.fill, time),
        .stroke = mixed(from.stroke, to.stroke, time),
        .ink = mixed(from.ink, to.ink, time),
        .halo = mixed(from.halo, to.halo, time),
        .width = number(from.width, to.width),
        .scale = number(from.scale, to.scale),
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
    const CRhinoViewport* const viewport = CRhinoViewport::FromRuntimeSerialNumber(evaluation.viewport);
    const std::span<const RasmRhinoMotion> motions = input.kind == RasmRhinoInputKindHold ? slice(list.rows.motions, list.rows.drags[input.drag].motions) : std::span<const RasmRhinoMotion>{};
    const std::uint32_t axes = motions.empty() ? 0U : motions.front().axes;
    const int count = std::popcount(axes);
    if (row.fade_high <= row.fade_low || viewport == nullptr || count == 0 || count == 3 || motions.front().kind == RasmRhinoMotionKindAlong) {
        return 1.0;
    }
    const ON_Plane plane = frame_of(motions.front().plane);
    const ON_Plane frame = frame_of(list.rows.parts[part].frame);
    const std::array<ON_3dVector, 3> directions{plane.xaxis, plane.yaxis, plane.zaxis};
    const bool line = count == 1 && motions.front().kind != RasmRhinoMotionKindTurn;
    const double measure = [&] {
        const ON_3dVector& axis = directions[static_cast<std::size_t>(std::countr_zero(count == 2 ? (~axes & 7U) : axes))];
        ON_3dVector direction = evaluation.placements[part].xform * ON_3dVector{axis * frame.xaxis, axis * frame.yaxis, axis * frame.zaxis};
        return direction.Unitize() ? std::fabs(direction * viewport->VP().CameraZ()) : 1.0;
    }();
    const double seen = line ? 1.0 - measure : measure;
    return std::clamp((seen - static_cast<double>(row.fade_low)) / static_cast<double>(row.fade_high - row.fade_low), 0.0, 1.0);
}

auto subdued_of(const List& list, std::uint32_t part, const RasmRhinoStyle& row, Clock::time_point now) -> double {
    return list.interaction.pressed
        .transform([&](const Press& press) {
            const std::uint32_t held = press.part;
            const bool spared = list.rows.parts[held].group == list.rows.parts[part].group
                                || std::ranges::any_of(list.rows.reads[part], [&](std::uint32_t component) { return std::ranges::binary_search(list.rows.writes[held], component); });
            return spared ? 0.0 : progress(surface_of(row, RasmRhinoStyleStatePressed).transition, list.changes[held].at, now).value_or(1.0);
        })
        .value_or(0.0);
}

auto look_with(const List& list, Evaluation& evaluation, std::uint32_t part, std::uint32_t style, RasmRhinoStyleState state, Clock::time_point now) -> Look {
    const RasmRhinoStyle& row = style_of(list, evaluation, style);
    const RasmRhinoTransition& transition = surface_of(row, state).transition;
    const Change& change = list.changes[part];
    const Look entered = resolved_of(list, evaluation, part, row, state);
    Look look = (change.to == state ? progress(transition, change.at, now) : std::nullopt)
                    .transform([&](double time) { return blended(resolved_of(list, evaluation, part, row, change.from), entered, time); })
                    .value_or(entered);
    const double subdued = subdued_of(list, part, row, now);
    look.halo = progress(transition, latest_of(list, part), now).transform([&](double time) { return mixed(paint_of(list, evaluation, part, row.preview), look.halo, time); }).value_or(look.halo);
    look.width *= std::lerp(1.0, static_cast<double>(row.subdued_width), subdued);
    look.opacity *= evaluation.placements[part].shown * facing(list, evaluation, part, row) * std::lerp(1.0, static_cast<double>(row.subdued), subdued);
    return look;
}

auto through(Look look, float behind) -> Look {
    look.opacity *= static_cast<double>(behind);
    look.dash_on = behind_on;
    look.dash_off = behind_off;
    return look;
}

auto faint(Look look, float ghost) -> Look {
    look.opacity *= static_cast<double>(ghost);
    return look;
}

// --- [PROJECTIONS]

auto ground_of(const CDisplayPipelineAttributes& attributes, std::optional<const CRhinoView&> view) -> ON_Color {
    switch (attributes.m_eFillMode) {
    case FBFM_SOLID_COLOR:
        return attributes.m_SolidColor;
    case FBFM_GRADIENT_2_COLOR:
    case FBFM_GRADIENT_4_COLOR:
        return mixed(mixed(attributes.m_GradTopLeft, attributes.m_GradTopRight, 0.5), mixed(attributes.m_GradBotLeft, attributes.m_GradBotRight, 0.5), 0.5);
    case FBFM_DEFAULT_COLOR:
    case FBFM_BITMAP:
    case FBFM_RENDERER:
    case FBFM_TRANSPARENT:
        return view && view->IsPageView() ? RhinoApp().AppSettings().AppearanceSettings().m_pageview_paper_color : RhinoApp().AppSettings().ViewportBackgroundColor();
    }
    __builtin_verbose_trap("rasm-rhino", "an enumeration value past its cases reached a display list switch");
}

auto dark_of(const ON_Color& ground) -> bool {
    const auto linear = [](double channel) { return channel <= 0.04045 ? channel / 12.92 : std::pow((channel + 0.055) / 1.055, 2.4); };
    const double luminance = (0.2126 * linear(ground.FractionRed())) + (0.7152 * linear(ground.FractionGreen())) + (0.0722 * linear(ground.FractionBlue()));
    const auto contrast = [](double lighter, double darker) { return (lighter + 0.05) / (darker + 0.05); };
    return contrast(1.0, luminance) >= contrast(luminance, 0.0);
}

auto pixels_of(const ON_4iRect& port) -> ON_Viewport {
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

auto projection_of(const List& list, const RasmRhinoPart& part, const ON_4iRect& view, const ON_4iRect& cell) -> ON_Viewport {
    if (part.projection.count == 0U) {
        return pixels_of(view);
    }
    const std::expected<std::reference_wrapper<const ON_Viewport>, Refusal> stated = cast<ON_Viewport>(*list.rows.geometries[part.projection.first]);
    if (!stated) {
        __builtin_verbose_trap("rasm-rhino", "a decoded part projection names geometry that is no ON_Viewport");
    }
    ON_Viewport projected{stated->get()};
    double aspect = 0.0;
    if (projected.SetScreenPort(cell.left, cell.right, cell.bottom, cell.top, 0, 1) && projected.GetScreenPortAspect(aspect)) {
        static_cast<void>(projected.SetFrustumAspect(aspect));
    }
    return projected;
}

auto prefix_of(const RasmRhinoPart& part, const ON_4iRect& cell, double dpi) -> ON_Xform {
    return part.projection.count == 0U ? ON_Xform::TranslationTransformation(static_cast<double>(cell.left), static_cast<double>(cell.top), 0.0) * ON_Xform::DiagonalTransformation(dpi, dpi, 1.0)
                                       : ON_Xform::IdentityTransformation;
}

auto device_of(const ON_Viewport& projection, const ON_Xform& prefix) -> std::optional<ON_Xform> {
    ON_Xform screen;
    return projection.GetXform(ON::world_cs, ON::screen_cs, screen) ? std::optional{screen * prefix} : std::nullopt;
}

auto cell_device_of(const List& list, const Evaluation& evaluation, const CRhinoViewport& viewport, const RasmRhinoPart& part, std::optional<ON_4iRect> cell) -> std::optional<ON_Xform> {
    ON_4iRect port{0, 0, 0, 0};
    return cell && viewport.VP().GetScreenPort(&port.left, &port.right, &port.bottom, &port.top) ? device_of(projection_of(list, part, port, *cell), prefix_of(part, *cell, evaluation.dpi))
                                                                                                 : std::nullopt;
}

// --- [PLACEMENTS]

auto along(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoMotion& motion, const ON_Plane& plane, double value) -> ON_Xform {
    const std::array<double, 1> values{value};
    std::array<ON_3dPoint, 1> points{};
    std::array<ON_3dVector, 1> tangents{};
    sample(list, evaluation, part, list.rows.rails[motion.rail], values, points, tangents);
    const ON_Xform turned = [&] {
        ON_Xform rotation = ON_Xform::IdentityTransformation;
        if (has_flag(motion.flags, RasmRhinoMotionFlagBitsTurns) && tangents[0].IsNotZero()) {
            rotation.Rotation(plane.xaxis, tangents[0], plane.origin);
        }
        return rotation;
    }();
    return ON_Xform::TranslationTransformation(points[0] - plane.origin) * turned;
}

template <std::invocable<std::size_t> Values>
auto motion_at(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoMotion& motion, Values value_at, Source source) -> ON_Xform {
    const ON_Plane plane = frame_at(list, evaluation, part, motion.plane, motion.origin, source);
    const std::array<ON_3dVector, 3> directions{plane.xaxis, plane.yaxis, plane.zaxis};
    const auto mapped = [&](std::size_t index) { return mapped_of(list, evaluation, part, motion, index, value_at(index), source); };
    auto axes = std::views::zip(std::views::iota(0UZ), std::views::iota(0UZ, directions.size()) | std::views::filter([mask = motion.axes](std::size_t axis) { return (mask & (1U << axis)) != 0U; }));
    switch (motion.kind) {
    case RasmRhinoMotionKindTranslate:
        return motion.components.count >= plane_components
                   ? ON_Xform::RotationTransformation(
                         plane,
                         ON_Plane{ON_3dPoint{value_at(0U), value_at(1U), value_at(2U)}, ON_3dVector{value_at(3U), value_at(4U), value_at(5U)}, ON_3dVector{value_at(6U), value_at(7U), value_at(8U)}})
                   : ON_Xform::TranslationTransformation(std::ranges::fold_left(axes, ON_3dVector::ZeroVector, [&](const ON_3dVector& sum, const auto& pair) {
                         const auto [index, axis] = pair;
                         return sum + (mapped(index) * directions[axis]);
                     }));
    case RasmRhinoMotionKindTurn:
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
    __builtin_verbose_trap("rasm-rhino", "an enumeration value past its cases reached a display list switch");
}

auto motions_of(const List& list, Evaluation& evaluation, std::uint32_t part, RasmRhinoRange motions, Source source) -> ON_Xform {
    return std::ranges::fold_left(slice(list.rows.motions, motions), ON_Xform::IdentityTransformation, [&](const ON_Xform& product, const RasmRhinoMotion& motion) {
        const std::span<const Value> values = std::span{list.values}.subspan(motion.components.first, motion.components.count);
        return product * motion_at(list, evaluation, part, motion, [values, source](std::size_t index) { return source == Source::Initial ? values[index].initial : values[index].current; }, source);
    });
}

auto framed_of(const List& list, Evaluation& evaluation, const View& view, std::uint32_t index, Source source) -> Framed {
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
        return Framed{.xform = xform, .sized = xform, .origin = placed, .ahead = true};
    case RasmRhinoFrameKindSized:
        return Framed{.xform = xform, .sized = xform * scaled, .origin = placed, .ahead = ahead};
    case RasmRhinoFrameKindFacing:
        return Framed{
            .xform = xform,
            .sized = view.viewport
                         .transform([&placed](const ON_Viewport& viewport) { return ON_Xform::RotationTransformation(ON_Plane::World_xy, ON_Plane{placed, viewport.CameraX(), viewport.CameraY()}); })
                         .value_or(ON_Xform::TranslationTransformation(placed - ON_3dPoint::Origin))
                     * scaled,
            .origin = placed,
            .ahead = ahead,
        };
    }
    __builtin_verbose_trap("rasm-rhino", "an enumeration value past its cases reached a display list switch");
}

auto copies_of(double count) -> std::uint32_t {
    const long rounded = std::isfinite(count) ? std::lround(count) : 1L;
    return rounded > 1L && std::in_range<std::uint32_t>(rounded) ? static_cast<std::uint32_t>(rounded) : 1U;
}

auto copy_of(const Placement& placement, std::uint32_t copy) -> ON_Xform {
    const auto times = static_cast<double>(copy);
    return ON_Xform::TranslationTransformation(times * placement.offset) * ON_Xform::RotationTransformationFromAngleRadians(times * placement.turn, ON_3dVector::ZAxis, ON_3dPoint::Origin);
}

auto place(List& list, Evaluation& evaluation, const View& view, std::uint32_t index, Clock::time_point now) -> void {
    const RasmRhinoPart& part = list.rows.parts[index];
    evaluation.placements[index].sized = ON_Xform::IdentityTransformation;
    evaluation.placements[index].inverse = ON_Xform::IdentityTransformation;
    const Framed framed = framed_of(list, evaluation, view, index, Source::Current);
    const double target = std::clamp(evaluate(list, evaluation, index, part.shown), 0.0, 1.0);
    const double seconds = surface_of(style_of(list, evaluation, part.style), evaluation.placements[index].state).transition.seconds;
    const double step = seconds > 0.0 ? elapsed_of(std::max({evaluation.at, list.changes[index].at, latest_of(list, index)}), now) / seconds : std::numeric_limits<double>::infinity();
    const ON_3dVector offset = place_of(list, evaluation, index, part.repeat_offset, Source::Current) - ON_3dPoint::Origin;
    const double turn = evaluate(list, evaluation, index, part.repeat_turn);
    const std::uint32_t copies = copies_of(evaluate(list, evaluation, index, part.repeat));
    Placement& placement = evaluation.placements[index];
    const double shown = placement.shown + std::clamp(target - placement.shown, -step, step);
    placement = Placement{
        .xform = framed.xform,
        .sized = framed.sized,
        .inverse = framed.sized.Inverse(),
        .origin = framed.origin,
        .offset = offset,
        .turn = turn,
        .shown = shown,
        .opacity = 0.0,
        .copies = copies,
        .state = placement.state,
        .visible = framed.ahead && shown > 0.0 && !has_flag(list.rows.presence, RasmRhinoPresenceFlagBitsHidden),
    };
    if (placement.visible) {
        const Look look = look_of(list, evaluation, index, now);
        placement.sized = framed.sized * ON_Xform::DiagonalTransformation(look.scale);
        placement.inverse = placement.sized.Inverse();
        placement.opacity = look.opacity;
    }
}

auto readout_of(const List& list, Evaluation& evaluation, const View& view, std::uint32_t index, Clock::time_point now) -> std::optional<Run> {
    const RasmRhinoPart& part = list.rows.parts[index];
    const Placement& placement = evaluation.placements[index];
    if (part.readout.count == 0U || !placement.visible) {
        return std::nullopt;
    }
    const Look look = look_with(list, evaluation, index, part.readout_style, readout_state(list, index, placement.state), now);
    const RasmRhinoStyle& row = look.row.get();
    return look.opacity <= 0.0 ? std::nullopt
                               : std::optional{measure(reading_of(list, evaluation, index, part.readout, view.document),
                                                       list.rows.fonts[row.font],
                                                       look.font_size * evaluation.dpi,
                                                       static_cast<double>(row.tracking) * evaluation.dpi,
                                                       row.flags)};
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
    if (held && style_of(list, evaluation, list.rows.parts[*held].style).ghost > 0.0F) {
        for (const std::uint32_t primitive : indices_of(list.rows.parts[*held].primitives)) {
            build(list, evaluation, primitive, Source::Initial, evaluation.ghost[primitive]);
        }
    }
}

// --- [EVALUATIONS]

template <typename Element>
auto reserved(std::size_t count) -> std::vector<Element> {
    std::vector<Element> elements;
    elements.reserve(count);
    return elements;
}

auto fresh(const Rows& rows, unsigned int viewport) -> Evaluation {
    const Placement rest{
        .xform = ON_Xform::IdentityTransformation,
        .sized = ON_Xform::IdentityTransformation,
        .inverse = ON_Xform::IdentityTransformation,
        .origin = ON_3dPoint::Origin,
        .offset = ON_3dVector::ZeroVector,
        .turn = 0.0,
        .shown = 0.0,
        .opacity = 0.0,
        .copies = 1U,
        .state = RasmRhinoStyleStateIdle,
        .visible = false,
    };
    return Evaluation{
        .results = std::vector<double>(rows.operations.size()),
        .stamps = std::vector<std::uint64_t>(rows.operations.size()),
        .stack = std::vector<double>(std::max(rows.stack, std::size_t{1})),
        .placements = std::vector<Placement>(rows.parts.size(), rest),
        .cell_inverses = std::vector<ON_Xform>(rows.parts.size(), ON_Xform::IdentityTransformation),
        .built = std::vector<Built>(rows.primitives.size()),
        .ghost = std::vector<Built>(rows.primitives.size()),
        .marks = std::vector<Marks>(rows.primitives.size()),
        .readouts = std::vector<std::optional<Run>>(rows.parts.size()),
        .candidates = reserved<Candidate>(rows.primitives.size() + rows.parts.size()),
        .points = reserved<ON_3dPoint>(rows.primitives.size()),
        .screen = ON_Xform::IdentityTransformation,
        .projection = ON_SHA1_Hash::ZeroDigest,
        .at = Clock::time_point{},
        .revision = 0U,
        .dpi = 1.0,
        .point_size = 0.0,
        .viewport = viewport,
        .frame = 0U,
        .dark = false,
    };
}

auto held(List& list, unsigned int viewport) -> Evaluation& {
    const auto found = std::ranges::find(list.evaluations, viewport, &Evaluation::viewport);
    Evaluation& evaluation = found == list.evaluations.end() ? list.evaluations.emplace_back(fresh(list.rows, viewport)) : *found;
    const bool sized = evaluation.placements.size() == list.rows.parts.size() && evaluation.results.size() == list.rows.operations.size() && evaluation.marks.size() == list.rows.primitives.size()
                       && evaluation.built.size() == list.rows.primitives.size() && evaluation.stack.size() >= list.rows.stack;
    return sized ? evaluation : (evaluation = fresh(list.rows, viewport));
}

auto view_digest_of(const List& list, const Evaluation& evaluation, std::optional<Clock::time_point> moving) -> std::uint64_t {
    ON_SHA1 sha1;
    sha1.AccumulateUnsigned64(list.revision);
    sha1.AccumulateSubHash(evaluation.projection);
    sha1.AccumulateDouble(evaluation.dpi);
    sha1.AccumulateDouble(evaluation.point_size);
    sha1.AccumulateBool(evaluation.dark);
    sha1.AccumulateUnsigned64(moving.transform([](Clock::time_point at) { return static_cast<std::uint64_t>(at.time_since_epoch().count()); }).value_or(0U));
    return digest_of(sha1);
}

auto animating_of(const List& list, const Evaluation& evaluation, Clock::time_point now) -> bool {
    const double longest = std::ranges::fold_left(list.rows.styles | std::views::transform(&RasmRhinoStyle::states) | std::views::join, 0.0, [](double held, const RasmRhinoSurface& surface) {
        return std::max(held, surface.transition.seconds);
    });
    const Clock::time_point changed = std::ranges::fold_left(list.values | std::views::transform(&Value::changed), Clock::time_point{}, std::ranges::max);
    const Clock::time_point last = std::ranges::fold_left(list.changes | std::views::transform(&Change::at), changed, std::ranges::max);
    return elapsed_of(last, now) < longest
           || std::ranges::any_of(
               list.values, [now](const Value& value) { return running(value.transition, value.changed, now); })
           || std::ranges::any_of(evaluation.placements, [](const Placement& placement) { return placement.shown > 0.0 && placement.shown < 1.0; });
}

auto refresh(List& list, Evaluation& evaluation, const View& view, Clock::time_point now) -> void {
    advance(list, now);
    evaluation.projection = view.projection;
    evaluation.dpi = view.dpi * list.rows.scale;
    evaluation.point_size = view.point_size;
    evaluation.dark = view.dark;
    const std::uint64_t digest = view_digest_of(list, evaluation, animating_of(list, evaluation, now) ? std::optional{now} : std::nullopt);
    if (digest != evaluation.revision) {
        const bool settled = evaluation.revision != 0U;
        evaluation.revision = digest;
        evaluation.screen = ON_Xform::DiagonalTransformation(1.0 / evaluation.dpi, 1.0 / evaluation.dpi, 1.0) * view.device;
        resolve(list, evaluation, view, now, settled);
        evaluation.at = now;
    }
}

auto seat(List& list, Evaluation& evaluation, const Selection& selection, double dpi) -> void {
    if (!selection.port) {
        return;
    }
    const auto seated = [&list](std::uint32_t index) { return list.rows.parts[index].frame_kind == RasmRhinoFrameKindScreen && list.rows.parts[index].projection.count == 0U; };
    for (const std::uint32_t index : indices_of(selection.parts) | std::views::filter(seated)) {
        const ON_Xform inverse = prefix_of(list.rows.parts[index], *selection.port, dpi).Inverse() * ON_Xform::DiagonalTransformation(dpi, dpi, 1.0);
        if (evaluation.cell_inverses[index] != inverse) {
            evaluation.cell_inverses[index] = inverse;
            list.revision += 1U;
        }
    }
}

auto prepare(List& list, const View& view, Clock::time_point now) -> Evaluation& {
    Evaluation& evaluation = held(list, view.serial);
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

auto turned_of(const Run& run, ON_2dPoint at, double angle, double inset_x, double inset_y) -> ON_BoundingBox {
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

auto aligned_of(const Run& run, const RasmRhinoLabel& label) -> ON_2dVector {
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
        __builtin_verbose_trap("rasm-rhino", "an enumeration value past its cases reached a display list switch");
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
        __builtin_verbose_trap("rasm-rhino", "an enumeration value past its cases reached a display list switch");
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
        const ON_2dVector aligned = aligned_of(lettered, label);
        const ON_2dPoint at{anchor.x + (static_cast<double>(label.offset.width) * dpi) + aligned.x, anchor.y - (static_cast<double>(label.offset.height) * dpi) - aligned.y};
        const ON_BoundingBox box = turned_of(lettered, at, 0.0, static_cast<double>(row.inset_x) * dpi, static_cast<double>(row.inset_y) * dpi);
        evaluation.candidates.push_back(Candidate{
            .at = at,
            .min = box.m_min,
            .max = box.m_max,
            .angle = 0.0,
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

auto ruler_of(List& list, Evaluation& evaluation, const CRhinoDisplayPipeline& pipeline, std::uint32_t index, std::uint32_t primitive, const Look& look, double depth, Verdict verdict) -> void {
    const RasmRhinoStyle& row = style_of(list, evaluation, list.rows.primitives[primitive].data.ruler.label_style);
    const Marks& marks = marks_of(list, evaluation, primitive, look, pipeline);
    const double dpi = evaluation.dpi;
    for (const auto [label, mark] : std::views::zip(std::views::iota(0U), marks.labels)) {
        const ON_BoundingBox box = turned_of(marks.runs[mark.run], mark.at, mark.angle, static_cast<double>(row.inset_x) * dpi, static_cast<double>(row.inset_y) * dpi);
        evaluation.candidates.push_back(Candidate{
            .at = mark.at,
            .min = box.m_min,
            .max = box.m_max,
            .angle = mark.angle,
            .depth = depth,
            .part = index,
            .primitive = primitive,
            .run = label,
            .priority = 0,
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

auto ticked_of(const List& list, const Evaluation& evaluation, std::uint32_t index, const ON_Xform& device) -> std::optional<ON_2dVector> {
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
        ticked_of(list, evaluation, index, device)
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
    const ON_BoundingBox drawn = turned_of(run, at, 0.0, inset_x, inset_y);
    return {
        .at = at,
        .min = drawn.m_min,
        .max = drawn.m_max,
        .angle = 0.0,
        .depth = depth,
        .part = index,
        .primitive = 0U,
        .run = 0U,
        .priority = foremost,
        .claim = Claim::Readout,
        .verdict = verdict_of(drawn, verdict),
    };
}

auto enlist(List& list, Evaluation& evaluation, CRhinoDisplayPipeline& pipeline, std::uint32_t index, const ON_Xform& placed, const ON_Xform& device, const Look& look, double depth, Verdict verdict)
    -> void {
    for (const std::uint32_t primitive : indices_of(list.rows.parts[index].primitives)) {
        if (list.rows.primitives[primitive].kind == RasmRhinoPrimitiveKindLabel) {
            label_of(list, evaluation, index, primitive, device, depth, verdict);
        } else if (list.rows.primitives[primitive].kind == RasmRhinoPrimitiveKindRuler) {
            const PushedTransform pushed{pipeline, placed};
            ruler_of(list, evaluation, pipeline, index, primitive, look, depth, verdict);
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
        const bool active = placement.state == RasmRhinoStyleStatePressed || placement.state == RasmRhinoStyleStateHover || list.interaction.focused == index;
        const auto handle = [&list, active](std::uint32_t primitive) { return active && list.rows.primitives[primitive].kind == RasmRhinoPrimitiveKindPoint; };
        for (const std::uint32_t primitive : indices_of(part.primitives) | std::views::filter(handle)) {
            const ON_3dPoint at = view.device * placement.sized * place_of(list, evaluation, index, list.rows.primitives[primitive].data.point, Source::Current);
            const double half = 0.5 * look.extent * evaluation.dpi;
            evaluation.candidates.push_back(Candidate{
                .at = at,
                .min = ON_2dPoint{at.x - half, at.y - half},
                .max = ON_2dPoint{at.x + half, at.y + half},
                .angle = 0.0,
                .depth = depth,
                .part = index,
                .primitive = primitive,
                .run = 0U,
                .priority = foremost,
                .claim = Claim::Handle,
                .verdict = Verdict::Accepted,
            });
        }
        enlist(list, evaluation, pipeline, index, placement.sized, view.device, look, depth, Verdict::Pending);
        if (const std::optional<Run>& run = evaluation.readouts[index]) {
            evaluation.candidates.push_back(readout_candidate(list, evaluation, index, *run, view.device, view.port, depth, active ? Verdict::Accepted : Verdict::Pending));
        }
    }
    std::ranges::sort(evaluation.candidates, {}, order_of);
}

auto decided(const Candidate& candidate) noexcept [[clang::nonallocating]] -> bool { return candidate.verdict != Verdict::Pending; }

auto overlaps(const Candidate& left, const Candidate& right) noexcept [[clang::nonallocating]] -> bool {
    return left.min.x <= right.max.x && right.min.x <= left.max.x && left.min.y <= right.max.y && right.min.y <= left.max.y;
}

auto board_of(List& list, unsigned int viewport, unsigned int frame) noexcept [[clang::nonallocating]] -> std::span<Candidate> {
    const auto found = std::ranges::find(list.evaluations, viewport, &Evaluation::viewport);
    return found == list.evaluations.end() || found->frame != frame ? std::span<Candidate>{} : std::span<Candidate>{found->candidates};
}

auto overlapped(const State& state, unsigned int viewport, unsigned int frame, const Candidate& tested) noexcept [[clang::nonallocating]] -> bool {
    for (const auto entry : state.lists.entries()) {
        for (const Candidate& candidate : board_of(*entry.value.get(), viewport, frame)) {
            if (candidate.verdict == Verdict::Accepted && overlaps(candidate, tested)) {
                return true;
            }
        }
    }
    return false;
}

auto head_of(const State& state, unsigned int viewport, unsigned int frame) noexcept [[clang::nonallocating]] -> std::optional<Candidate&> {
    std::optional<Candidate&> best;
    for (const auto entry : state.lists.entries()) {
        const std::span<Candidate> board = board_of(*entry.value.get(), viewport, frame);
        const auto head = std::ranges::find_if(board, [](const Candidate& candidate) noexcept { return !decided(candidate); });
        if (head != board.end() && (!best || order_of(*head) < order_of(*best))) {
            best.emplace(*head);
        }
    }
    return best;
}

auto accept(const State& state, unsigned int viewport, unsigned int frame) noexcept [[clang::nonallocating]] -> void {
    for (std::optional<Candidate&> head = head_of(state, viewport, frame); head; head = head_of(state, viewport, frame)) {
        head->verdict = overlapped(state, viewport, frame, *head) ? Verdict::Refused : Verdict::Accepted;
    }
}

auto shows(const State& state, RasmRhinoHandle list, const CRhinoViewport& viewport) -> bool {
    return std::ranges::any_of(hosts_of(state, list), [&viewport](const auto host) { return host.value.get()->shows(viewport); });
}

auto labels(const State& state, List& drawing, CRhinoDisplayPipeline& pipeline, const CRhinoViewport& viewport, const View& view, Clock::time_point now, unsigned int frame) -> void {
    for (const auto entry : state.lists.entries()) {
        List& list = *entry.value.get();
        if (&list == &drawing || shows(state, entry.handle, viewport)) {
            Evaluation& evaluation = prepare(list, view, now);
            collect(list, evaluation, pipeline, view, now);
            evaluation.frame = frame;
        }
    }
    accept(state, view.serial, frame);
}

// --- [DRAWING]

auto takes(Pass pass, float behind) noexcept -> bool {
    switch (pass) {
    case Pass::Behind:
        return behind > 0.0F && behind < 1.0F;
    case Pass::Tested:
        return behind < 1.0F;
    case Pass::Front:
        return behind >= 1.0F;
    }
    __builtin_verbose_trap("rasm-rhino", "an enumeration value past its cases reached a display list switch");
}

auto selects(Depth depth, float behind) noexcept -> bool {
    switch (depth) {
    case Depth::Every:
        return true;
    case Depth::Tested:
        return behind <= 0.0F;
    case Depth::Front:
        return behind > 0.0F;
    }
    __builtin_verbose_trap("rasm-rhino", "an enumeration value past its cases reached a display list switch");
}

auto selected(const List& list, const Evaluation& evaluation, const Selection& selection, std::uint32_t index) -> bool {
    const RasmRhinoPart& part = list.rows.parts[index];
    const Placement& placement = evaluation.placements[index];
    const bool hosted = selection.port.has_value() || (part.frame_kind != RasmRhinoFrameKindScreen && !held_by_cell(list.rows, index));
    const bool taken = !selection.inputs || ((*selection.inputs >> std::to_underlying(part.input.kind)) & 1U) != 0U;
    return hosted && taken && placement.visible && placement.opacity > 0.0 && selects(selection.depth, style_of(list, evaluation, part.style).behind);
}

auto same(const Look& left, const Look& right) -> bool {
    const auto bits = [](const Look& look) {
        return std::tuple{look.row.get().point_style,
                          std::bit_cast<std::uint32_t>(look.fill),
                          std::bit_cast<std::uint32_t>(look.stroke),
                          std::bit_cast<std::uint32_t>(look.halo),
                          std::bit_cast<std::uint64_t>(look.width),
                          std::bit_cast<std::uint32_t>(look.halo_width),
                          std::bit_cast<std::uint64_t>(look.opacity),
                          std::bit_cast<std::uint64_t>(look.extent),
                          std::bit_cast<std::uint64_t>(look.inner)};
    };
    return bits(left) == bits(right);
}

auto flush(CRhinoDisplayPipeline& pipeline, Evaluation& evaluation, std::optional<Look>& batch) -> void {
    if (batch && !evaluation.points.empty()) {
        draw(pipeline, std::span<const ON_3dPoint>{evaluation.points}, *batch);
    }
    evaluation.points.clear();
    batch.reset();
}

auto gather(CRhinoDisplayPipeline& pipeline, Evaluation& evaluation, std::optional<Look>& batch, const Look& look, const ON_3dPoint& point) -> void {
    if (batch && !same(*batch, look)) {
        flush(pipeline, evaluation, batch);
    }
    batch = look;
    evaluation.points.push_back(point);
}

auto draw_primitives(
    List& list, State& state, Evaluation& evaluation, CRhinoDisplayPipeline& pipeline, std::uint32_t index, const ON_Xform& placed, const Look& look, Source source, std::optional<Look>& batch)
    -> void {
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
        const PushedTransform pushed{pipeline, transform};
        for (const std::uint32_t primitive : indices_of(list.rows.parts[index].primitives) | std::views::filter(drawn)) {
            draw(list, state, evaluation, primitive, source, look, pipeline);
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
    const Look look = pass == Pass::Behind ? through(look_of(list, evaluation, index, now), row.behind) : look_of(list, evaluation, index, now);
    const bool primary = pass != Pass::Behind;
    const std::optional<ON_Viewport> cell =
        part.frame_kind == RasmRhinoFrameKindScreen ? selection.port.transform([&](const ON_4iRect& port) { return projection_of(list, part, view.port, port); }) : std::nullopt;
    std::optional<PushedProjection> projected;
    if (cell) {
        flush(pipeline, evaluation, batch);
        projected.emplace(pipeline, *cell, part.projection.count != 0U);
    }
    const ON_Xform prefix = cell ? prefix_of(part, *selection.port, evaluation.dpi) : ON_Xform::IdentityTransformation;
    const std::optional<ON_Xform> device = cell ? device_of(*cell, prefix) : std::optional{view.device};
    if ((projected && !*projected) || !device) {
        return;
    }
    const ON_Xform placed = prefix * evaluation.placements[index].sized;
    if (primary && list.interaction.pressed.transform([](const Press& press) { return press.part; }) == index && row.ghost > 0.0F) {
        draw_primitives(list,
                        state,
                        evaluation,
                        pipeline,
                        index,
                        prefix * framed_of(list, evaluation, view, index, Source::Initial).sized * ON_Xform::DiagonalTransformation(look.scale),
                        faint(look, row.ghost),
                        Source::Initial,
                        batch);
    }
    if (primary && list.interaction.focused == index) {
        draw_primitives(list, state, evaluation, pipeline, index, placed, look_with(list, evaluation, index, part.style, RasmRhinoStyleStateFocused, now), Source::Current, batch);
    }
    if (primary && cell) {
        enlist(list, evaluation, pipeline, index, placed, *device, look, 0.0, Verdict::Accepted);
    }
    draw_primitives(list, state, evaluation, pipeline, index, placed, look, Source::Current, batch);
    if (cell) {
        flush(pipeline, evaluation, batch);
    }
}

auto draw_pass(List& list, State& state, Evaluation& evaluation, CRhinoDisplayPipeline& pipeline, const View& view, const Selection& selection, Pass pass, Clock::time_point now) -> void {
    auto members = indices_of(selection.parts) | std::views::filter([&](std::uint32_t index) {
                       return selected(list, evaluation, selection, index) && takes(pass, style_of(list, evaluation, list.rows.parts[index].style).behind);
                   });
    if (std::ranges::empty(members)) {
        return;
    }
    const PushedDepth depth{pipeline, pass};
    std::optional<Look> batch;
    evaluation.points.clear();
    for (const std::uint32_t index : members) {
        draw_part(list, state, evaluation, pipeline, view, selection, pass, index, now, batch);
    }
    flush(pipeline, evaluation, batch);
}

auto draw_labels(List& list, Evaluation& evaluation, CRhinoDisplayPipeline& pipeline, const View& view, const Selection& selection, Clock::time_point now) -> void {
    const auto chosen = [&](std::uint32_t index) { return contains(selection.parts, index) && selected(list, evaluation, selection, index); };
    for (const Candidate& candidate : evaluation.candidates | std::views::filter([&chosen](const Candidate& held) { return held.verdict == Verdict::Accepted && chosen(held.part); })) {
        const RasmRhinoStyleState state = evaluation.placements[candidate.part].state;
        switch (candidate.claim) {
        case Claim::Readout:
            if (const std::optional<Run>& run = evaluation.readouts[candidate.part]) {
                label(pipeline,
                      *run,
                      candidate,
                      look_with(list, evaluation, candidate.part, list.rows.parts[candidate.part].readout_style, readout_state(list, candidate.part, state), now),
                      list.interaction.focused == candidate.part);
            }
            break;
        case Claim::Tick: {
            const Marks& marks = evaluation.marks[candidate.primitive];
            const Mark& mark = marks.labels[candidate.run];
            label(pipeline,
                  marks.runs[mark.run],
                  candidate,
                  faint(look_with(list, evaluation, candidate.part, list.rows.primitives[candidate.primitive].data.ruler.label_style, state, now), static_cast<float>(mark.fade)),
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
    for (const std::uint32_t index :
         indices_of(selection.parts) | std::views::filter([&](std::uint32_t held_index) { return list.rows.parts[held_index].frame_kind == RasmRhinoFrameKindScreen && chosen(held_index); })) {
        const RasmRhinoPart& part = list.rows.parts[index];
        const std::optional<ON_Xform> device = device_of(projection_of(list, part, view.port, *selection.port), prefix_of(part, *selection.port, evaluation.dpi));
        if (const std::optional<Run>& run = evaluation.readouts[index]; run && device) {
            label(pipeline,
                  *run,
                  readout_candidate(list, evaluation, index, *run, *device, *selection.port, 0.0, Verdict::Accepted),
                  look_with(list, evaluation, index, part.readout_style, readout_state(list, index, evaluation.placements[index].state), now),
                  list.interaction.focused == index);
        }
    }
}

// --- [PICKING]

auto nearer(const Hit& left, const Hit& right) noexcept -> bool { return left.distance < right.distance || (!(right.distance < left.distance) && left.depth < right.depth); }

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
            .transform([&](double distance) { return Hit{.distance = distance, .depth = -(camera * placement.origin).z, .part = index}; });
    }
    const auto reach = static_cast<double>(style_of(list, evaluation, part.style).reach);
    return cell_device_of(list, evaluation, viewport, part, selection.port).and_then([&](const ON_Xform& transform) -> std::optional<Hit> {
        const ON_BoundingBox box = screen_box_of(list, evaluation, index, transform);
        const double distance =
            box.IsValid()
                ? ON_BoundingBox{ON_3dPoint{box.m_min.x, box.m_min.y, 0.0}, ON_3dPoint{box.m_max.x, box.m_max.y, 0.0}}.MinimumDistanceTo(ON_3dPoint{pointer.x, pointer.y, 0.0}) / evaluation.dpi
                : std::numeric_limits<double>::infinity();
        return distance <= reach ? std::optional{Hit{.distance = distance, .depth = 0.0, .part = index}} : std::nullopt;
    });
}

// --- [BOUNDS]

auto widened_of(const List& list, Evaluation& evaluation, std::uint32_t index, std::uint32_t primitive, std::optional<const CRhinoViewport&> viewport, ON_BoundingBox box, Clock::time_point now)
    -> ON_BoundingBox {
    const RasmRhinoPrimitive& row = list.rows.primitives[primitive];
    const bool lettered = row.kind == RasmRhinoPrimitiveKindRuler || row.kind == RasmRhinoPrimitiveKindLabel;
    double pixels = 0.0;
    if (!lettered || !viewport || !box.IsValid() || !viewport->VP().GetWorldToScreenScale(box.Center(), &pixels) || pixels <= 0.0) {
        return box;
    }
    const std::uint32_t style = row.kind == RasmRhinoPrimitiveKindRuler ? row.data.ruler.label_style : list.rows.parts[index].style;
    const double height = look_with(list, evaluation, index, style, evaluation.placements[index].state, now).font_size * evaluation.dpi / pixels;
    const ON_3dVector reach{height, height, height};
    return ON_BoundingBox{box.m_min - reach, box.m_max + reach};
}

auto part_bounds(List& list, Evaluation& evaluation, std::uint32_t index, std::optional<const CRhinoViewport&> viewport, Clock::time_point now) -> ON_BoundingBox {
    const Placement& placement = evaluation.placements[index];
    return std::ranges::fold_left(std::views::iota(0U, placement.copies), ON_BoundingBox::EmptyBoundingBox, [&](ON_BoundingBox box, std::uint32_t copy) {
        const ON_Xform transform = placement.sized * copy_of(placement, copy);
        for (const std::uint32_t primitive : indices_of(list.rows.parts[index].primitives)) {
            ON_BoundingBox local = bounds_of(list, evaluation, primitive);
            if (local.IsValid() && local.Transform(transform)) {
                static_cast<void>(box.Union(widened_of(list, evaluation, index, primitive, viewport, local, now)));
            }
        }
        return box;
    });
}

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
    ON_4iRect port{0, 0, 0, 0};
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

auto unviewed() -> View {
    return {
        .viewport = std::nullopt,
        .document = std::nullopt,
        .camera = ON_Xform::IdentityTransformation,
        .device = ON_Xform::IdentityTransformation,
        .local = ON_Xform::IdentityTransformation,
        .projection = ON_SHA1_Hash::ZeroDigest,
        .port = ON_4iRect::Zero,
        .dpi = 1.0,
        .point_size = 0.0,
        .serial = 0U,
        .dark = false,
    };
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
    const ON_Plane plane = frame_of(axes);
    return ON_Plane{place_of(list, evaluation, part, origin, source), plane.xaxis, plane.yaxis};
}

auto mapped_of(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoMotion& motion, std::size_t index, double value, Source source) -> double {
    const std::span<const RasmRhinoScalar> spans = slice(list.rows.scalars, motion.spans);
    const RasmRhinoComponent& component = list.rows.components[motion.components.first + index];
    return spans.size() >= (2U * index) + 2U ? std::lerp(scalar_of(list, evaluation, part, spans[2U * index], source),
                                                         scalar_of(list, evaluation, part, spans[(2U * index) + 1U], source),
                                                         fraction_of(ON_Interval{component.range.t0, component.range.t1}, has_flag(component.flags, RasmRhinoComponentFlagBitsLogarithmic), value))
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
                                        return mixed(color(lower), color(*upper), span > 0.0 ? (at - from) / span : 1.0);
                                    }();
}

auto evaluation_of(List& list, const CRhinoDisplayPipeline& pipeline, Clock::time_point now) -> Evaluation& { return prepare(list, view_of(pipeline).value_or(unviewed()), now); }

auto viewless(List& list, Clock::time_point now) -> Evaluation& { return prepare(list, unviewed(), now); }

auto look_of(const List& list, Evaluation& evaluation, std::uint32_t part, Clock::time_point now) -> Look {
    return look_with(list, evaluation, part, list.rows.parts[part].style, evaluation.placements[part].state, now);
}

auto style_look_of(const List& list, Evaluation& evaluation, std::uint32_t style, RasmRhinoStyleState state) -> Look {
    return resolved_of(list, evaluation, std::uint32_t{0}, style_of(list, evaluation, style), state);
}

auto ease(List& list, std::uint32_t first, std::span<const double> values, const RasmRhinoTransition& transition, Clock::time_point now) -> std::expected<void, Refusal> {
    return require(std::in_range<std::uint32_t>(values.size()) && holds(list.values.size(), RasmRhinoRange{.first = first, .count = static_cast<std::uint32_t>(values.size())}), Refusal::Outside)
        .and_then([&] { return require(std::ranges::all_of(values, [](double value) { return std::isfinite(value); }), Refusal::Invalid); })
        .transform([&] {
            for (const auto [component, target] : std::views::zip(std::views::iota(first), values)) {
                if (!list.interaction.pressed.transform([&](const Press& press) { return std::ranges::binary_search(list.rows.writes[press.part], component); }).value_or(false)) {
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

auto restore(List& list) noexcept -> void {
    for (Value& value : list.values) {
        value.current = value.initial;
        value.requested = value.initial;
        value.from = value.initial;
        value.transition.seconds = 0.0;
    }
    list.revision += 1U;
}

auto mark(List& list, std::uint32_t part, Marked marked) noexcept -> void {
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
}

auto draw(List& list, State& state, CRhinoDisplayPipeline& pipeline, const Selection& selection, Clock::time_point now) -> void {
    const std::optional<View> view = view_of(pipeline);
    const CRhinoViewport* const viewport = pipeline.GetRhinoVP();
    if (!view || viewport == nullptr || has_flag(list.rows.presence, RasmRhinoPresenceFlagBitsHidden)) {
        return;
    }
    const unsigned int frame = CRhinoDisplayPipeline::DrawFrameBufferSerialNumber();
    Evaluation& evaluation = held(list, view->serial);
    seat(list, evaluation, selection, view->dpi * list.rows.scale);
    refresh(list, evaluation, *view, now);
    if (evaluation.frame != frame) {
        labels(state, list, pipeline, *viewport, *view, now, frame);
    }
    for (const Pass pass : passes) {
        draw_pass(list, state, evaluation, pipeline, *view, selection, pass, now);
    }
    draw_labels(list, evaluation, pipeline, *view, selection, now);
    if (CRhinoView* const window = pipeline.GetRhinoView(); window != nullptr && animating_of(list, evaluation, now)) {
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
    return std::ranges::fold_left(indices_of(selection.parts) | std::views::filter([&](std::uint32_t index) {
                                      return selected(list, evaluation, selection, index) && evaluation.placements[index].state != RasmRhinoStyleStateDisabled;
                                  }),
                                  std::optional<Hit>{},
                                  [&](std::optional<Hit> best, std::uint32_t index) {
                                      const std::optional<Hit> hit = hit_of(list, evaluation, viewport, camera, selection, pointer, index);
                                      return hit && (!best || nearer(*hit, *best)) ? hit : best;
                                  });
}

auto bounds_of(List& list, std::optional<const CRhinoViewport&> viewport, Clock::time_point now) -> ON_BoundingBox {
    const auto found = viewport.transform([&list](const CRhinoViewport& held_viewport) { return std::ranges::find(list.evaluations, held_viewport.RuntimeSerialNumber(), &Evaluation::viewport); });
    Evaluation& evaluation = found && *found != list.evaluations.end() ? **found : viewless(list, now);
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
                                               ? cell_device_of(list, evaluation, viewport, row, port).transform([&logical](const ON_Xform& cell) { return logical * cell; })
                                               : std::optional{evaluation.screen};
    const ON_BoundingBox box = device ? screen_box_of(list, evaluation, part, *device) : ON_BoundingBox::EmptyBoundingBox;
    const double extent = box.IsValid() ? std::max(box.m_max.x - box.m_min.x, box.m_max.y - box.m_min.y) : 0.0;
    return extent > 0.0 ? std::optional{extent} : std::nullopt;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus
rasm_rhino_display_list_values_set(RasmRhinoSession* _Nonnull session, RasmRhinoHandle handle, uint32_t first, const double* _Nullable values, size_t count, RasmRhinoTransition transition) noexcept {
    const Clock::time_point now = Clock::now();
    return status_of(session->display->lists.find(handle).and_then([&](std::shared_ptr<List>& held_list) {
        return elements_of(values, count).and_then([&](std::span<const double> given) {
            return transition_of(transition).and_then([&](const RasmRhinoTransition& checked) { return ease(*held_list, first, given, checked, now); });
        });
    }));
}

extern "C" RasmRhinoStatus rasm_rhino_display_list_bounds_read(RasmRhinoSession* _Nonnull session, RasmRhinoHandle handle, RasmRhinoBoundingBox* _Nonnull bounds) noexcept {
    const Clock::time_point now = Clock::now();
    return status_of(session->display->lists.find(handle).transform([now](std::shared_ptr<List>& held_list) { return std::bit_cast<RasmRhinoBoundingBox>(bounds_of(*held_list, std::nullopt, now)); }),
                     *bounds);
}

extern "C" RasmRhinoStatus rasm_rhino_display_list_draw(RasmRhinoSession* _Nonnull session, RasmRhinoHandle handle, void* _Nonnull pipeline) noexcept {
    const Clock::time_point now = Clock::now();
    return status_of(session->display->lists.find(handle).transform([&](std::shared_ptr<List>& held_list) {
        draw(*held_list,
             *session->display,
             *static_cast<CRhinoDisplayPipeline*>(pipeline),
             Selection{.port = std::nullopt, .inputs = std::nullopt, .parts = {.first = 0U, .count = static_cast<std::uint32_t>(held_list->rows.parts.size())}, .depth = Depth::Every},
             now);
    }));
}

}
