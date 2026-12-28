#include <array>
#include <concepts>
#include <expected>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "fills.hpp"
#include "layers.hpp"
#include "rhino/errors.hpp"
#include "rhino/viewport/passes.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/styles/styles.hpp"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Scene;
struct View;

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
