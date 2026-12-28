#pragma once

#include <boost/scope/scope_exit.hpp>

#include <algorithm>
#include <concepts>
#include <functional>
#include <optional>

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Resolved_style;

struct Layer {
    float spread;
    std::optional<ON_Color> stroke;
    std::optional<ON_Color> accent;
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

}
