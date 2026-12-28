#pragma once

#include <boost/scope/scope_exit.hpp>

#include <algorithm>
#include <array>
#include <concepts>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/errors.hpp"
#include "rhino/viewport/passes.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/styles/styles.hpp"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Resolved_style;
struct Scene;
struct View;

struct Layer {
    float spread;
    std::optional<ON_Color> stroke;
    std::optional<ON_Color> accent;
};

struct Gradient {
    ON_GradientType type;
    ON_SimpleArray<ON_ColorStop> stops;
    ON_3dPoint from;
    ON_3dPoint to;
    double repeat;
};

struct Shaft {
    std::array<float, 2> key;
    std::optional<ON_Interval> span;
};

struct Stroke {
    std::unique_ptr<ON_Curve> curve;
    std::optional<ON_NurbsCurve> nurbs{};
    ON_BoundingBox bounds{};
    std::optional<double> length{};
    CRhinoCacheHandle cache{};
    std::optional<Shaft> shaft{};
    std::vector<ON_Line> segments{};
    ON_Interval segmented{ON_Interval::EmptyInterval};
    std::array<CRhinoCacheHandle, 2> head_caches{};
    std::array<ON_Arrowhead::arrow_type, 2> heads{};
    bool inked{};

    auto lines(ON_Interval span) -> std::span<const ON_Line>;
};

struct Trace {
    std::span<const ON_Line> lines;
    ON_Interval fraction{ON_Interval::ZeroToOne};
    std::optional<ON_Color> ink{};
    std::optional<const Gradient&> gradient{};
    std::optional<ON_Color> halo{};
};

struct Ink {
    ON_Color color;
    float spread;
    std::optional<Layer> halo{};
    std::optional<const Gradient&> gradient{};
};

struct Head {
    ON_Xform transform;
    double trim{};
};

struct Shaft_span {
    ON_Interval span;
    ON_Interval fraction{ON_Interval::ZeroToOne};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LAYERS]

auto halo_of(const Resolved_style& style) -> std::optional<Layer>;

auto draw_translucent(CRhinoDisplayPipeline& pipeline, std::invocable auto draw) -> decltype(std::invoke(draw)) {
    pipeline.PushDepthWriting(false);
    const boost::scope::scope_exit popped{[&pipeline] noexcept { pipeline.PopDepthWriting(); }};
    return std::invoke(draw);
}

auto draw_layers(CRhinoDisplayPipeline& pipeline, const std::optional<Layer>& halo, const Layer& base, std::invocable<const Layer&> auto draw) -> void {
    std::ranges::for_each(halo, [&](const Layer& layer) { draw_translucent(pipeline, [&] { std::invoke(draw, layer); }); });
    std::invoke(draw, base);
}

// --- [PRIMITIVES]

auto point_style(const Resolved_style& style, bool visible) -> std::optional<ERhinoPointStyle>;

auto polyline_of(const ON_Curve& curve, ON_Interval span) -> std::optional<ON_PolylineCurve>;

// --- [PRIMITIVES]

auto draw_stroke(Scene& state, const Trace& trace, const Resolved_style& style, viewport::Depth_test::Shown shown, const View& view, CRhinoDisplayPipeline& pipeline)
    -> std::expected<void, values::Rhino_error>;

// --- [BUILDS]

auto nurbs_of(const ON_Curve& curve) -> std::optional<ON_NurbsCurve>;

auto stroke_of(std::unique_ptr<ON_Curve> curve, decltype(Stroke::heads) heads = {}, bool inked = false) -> std::optional<Stroke>;

// --- [CURVES]

auto gathered(std::same_as<std::optional<Stroke>> auto... strokes) -> std::vector<Stroke> {
    return std::array{std::move(strokes)...} | std::views::join | std::views::as_rvalue | std::ranges::to<std::vector>();
}

auto strokes_of(std::ranges::input_range auto&& curves) -> std::vector<Stroke> {
    return curves
           | std::views::transform([](std::unique_ptr<ON_Curve> curve) static { return stroke_of(std::move(curve)); })
           | std::views::join
           | std::views::as_rvalue
           | std::ranges::to<std::vector>();
}

// --- [BUILDS]

auto heads_of(rhino_arrow_type start, rhino_arrow_type end) -> decltype(Stroke::heads);

// --- [HEADS]

auto heads_of(Scene& state, const CRhinoDisplayPipeline& pipeline, const Stroke& stroke, double extent) -> std::array<std::optional<Head>, 2>;

auto shaft_of(Stroke& stroke, const std::array<std::optional<Head>, 2>& heads) -> std::optional<Shaft_span>;

// --- [STROKES]

auto draw_outline(
    Scene& state, Stroke& stroke, const Shaft_span& shaft, const Ink& ink, const Resolved_style& style, viewport::Depth_test::Shown shown, const View& view, CRhinoDisplayPipeline& pipeline) -> void;

}
