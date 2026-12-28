#include "layers.hpp"

#include <optional>

#include "rhino/widgets/styles/styles.hpp"

namespace rhino::widgets {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LAYERS]

auto halo_of(const Resolved_style& style) -> std::optional<Layer> {
    const float spread = pixel_length(style, 2.0 * style.halo_width);
    return painted(style.halo, spread > 0.0F ? style.opacity : 0.0).transform([spread](const ON_Color& color) { return Layer{.spread = spread, .stroke = color, .accent = color}; });
}

// --- [PRIMITIVES]

auto point_style(const Resolved_style& resolved, bool visible) -> std::optional<ERhinoPointStyle> {
    const auto style = point_styles.decode(resolved.row.get().point_style);
    return visible && style ? std::optional{*style} : std::nullopt;
}

}
