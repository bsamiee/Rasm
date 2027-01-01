#pragma once

#include <algorithm>
#include <array>
#include <concepts>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include <boost/scope/scope_exit.hpp>

#include "rhino/widgets/drawing/styles.hxx"
#include "rhino/widgets/lists/display_lists.h"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Draw_pass;
struct Path_vertices;
struct Resolved_style;
struct Rows;

struct Gradient {
    ON_GradientType type;
    ON_SimpleArray<ON_ColorStop> stops;
    ON_Line axis;
    double repeat;

    auto faded(double opacity) const -> Gradient;

    auto draw(CRhinoDisplayPipeline& pipeline, std::span<const ON_Line> lines, float width, std::optional<CRhinoCacheHandle&> cache = {}, std::optional<ON_Line> along = {}) const -> void;
};

struct Layer {
    float spread;
    std::optional<ON_Color> stroke;
    std::optional<ON_Color> accent;
    std::optional<const Gradient&> gradient{};

    auto tint(double along, const ON_3dPoint& point, double opacity, bool inked = false) const -> std::optional<ON_Color>;
};

struct Shaft {
    ON_Interval fraction;
    ON_Interval span;
};

struct Stroke {
    std::unique_ptr<ON_Curve> curve;
    std::optional<ON_NurbsCurve> nurbs{};
    ON_BoundingBox bounds{};
    std::optional<double> length{};
    CRhinoCacheHandle cache{};
    std::optional<Shaft> shaft{};
    std::vector<ON_Line> segments{};
    std::shared_ptr<Path_vertices> vertices{};
    ON_Interval segmented{ON_Interval::EmptyInterval};
    std::array<CRhinoCacheHandle, 2> head_caches{};
    std::array<ON_Arrowhead::arrow_type, 2> heads{};
    bool inked{};

    auto color(const Layer& layer) const -> std::optional<ON_Color> { return inked ? layer.accent : layer.stroke; }

    auto lines(ON_Interval span) -> std::span<const ON_Line>;
};

struct Ink {
    ON_Color color;
    float spread;
    std::optional<Layer> halo{};
    std::optional<const Gradient&> gradient{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LAYERS]

auto halo_of(const Resolved_style& style) -> std::optional<Layer>;

auto draw_translucent(CRhinoDisplayPipeline& pipeline, std::invocable auto draw) -> decltype(std::invoke(draw)) {
    pipeline.PushDepthWriting(false);
    const boost::scope::scope_exit popped{[&pipeline] noexcept { pipeline.PopDepthWriting(); }};
    return std::invoke(draw);
}

auto draw_screen_lines(CRhinoDisplayPipeline& pipeline, std::ranges::forward_range auto&& lines, const ON_Color& color, float width, const std::optional<Layer>& halo = {}) -> void {
    const auto stroke = [&](const ON_Color& tint, float thickness) {
        std::ranges::for_each(lines, [&](const ON_Line& line) {
            const ON_2fPoint from{line.from};
            const ON_2fPoint to{line.to};
            pipeline.Draw2dLine(from.x, from.y, to.x, to.y, tint, thickness, RhinoDashStyle::Solid, false);
        });
    };
    std::ranges::for_each(halo, [&](const Layer& layer) { stroke(*layer.stroke, width + layer.spread); });
    stroke(color, width);
}

// --- [CURVES]

auto nurbs_of(const ON_Curve& curve) -> std::optional<ON_NurbsCurve>;

auto polyline_of(const ON_Curve& curve, ON_Interval span) -> std::optional<ON_PolylineCurve>;

auto stroke_of(std::unique_ptr<ON_Curve> curve, decltype(Stroke::heads) heads = {}, bool inked = false) -> std::optional<Stroke>;

auto draw_outline(const Draw_pass& target, Stroke& stroke, const Ink& ink, const Resolved_style& style) -> void;

auto draw_heads(const Draw_pass& target, Stroke& stroke, const Resolved_style& style, const Layer& layer) -> void;

// --- [PANELS]

auto draw_panel(CRhinoDisplayPipeline& pipeline, const ON_4fRect& box, const Resolved_style& style, std::optional<const Rows&> rows) -> void;

auto draw_rounded_rectangle(CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, std::optional<double> spread, const Resolved_style& style, std::optional<ON_Color> fill = std::nullopt)
    -> void;

auto blit(const Rows& rows, const rhino_image& image, CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, const Resolved_style& style) -> void;

}
