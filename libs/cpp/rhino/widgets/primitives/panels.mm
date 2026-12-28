#include "panels.hpp"

#include <os/log.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <optional>
#include <ranges>
#include <tuple>

#include "rhino/errors.hpp"
#include "rhino/viewport/displays.hpp"
#include "rhino/widgets/drawing/views.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/styles/styles.hpp"

namespace rhino::widgets {

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto region_of(const ON_4fRect& rectangle) -> rhino_region {
    const ON_4iRect pixels = pixels_of(rectangle);
    return {.x = pixels.left, .y = pixels.top, .width = pixels.Width(), .height = pixels.Height()};
}

}

auto draw_rounded_rectangle(CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, std::optional<double> spread, const Resolved_style& style, std::optional<ON_Color> fill) -> void {
    struct Paint {
        std::optional<ON_Color> border;
        std::optional<ON_Color> face{};
        float width{};
        float margin{};
    };

    const float width = pixel_length(style, style.width);
    const float halo = pixel_length(style, style.halo_width);
    const auto stroke = width > 0.0F ? painted(style.stroke, style.opacity) : std::nullopt;
    const std::array paints{
        (halo > 0.0F ? painted(style.halo, style.opacity) : std::nullopt).transform([&](const ON_Color& color) { return Paint{.border = color, .width = width + (2.0F * halo), .margin = halo}; }),
        stroke || fill ? std::optional{Paint{.border = stroke, .face = fill, .width = stroke ? width : 0.0F}} : std::nullopt
    };
    std::ranges::for_each(spread, [&](double amount) {
        std::ranges::for_each(paints | std::views::join, [&](const Paint& paint) {
            const float outset = pixel_length(style, amount) + paint.margin;
            const auto radius = [&](double corner) { return std::max(0.0F, pixel_length(style, corner) + outset); };
            ON_4fRect box = rectangle;
            box.InflateRect(outset, outset);
            const auto rounded = [&](auto... corners) {
                pipeline.DrawRoundedRectangle(
                    box.CenterPoint(), box.Width(), box.Height(), radius(corners)..., paint.border.value_or(ON_Color::UnsetColor), paint.width, paint.face.value_or(ON_Color::UnsetColor));
            };
            std::apply(rounded, style.corners);
        });
    });
}

auto blit(const Rows& rows, const rhino_image& image, CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, const Resolved_style& style) -> void {
    const bool rendered = rows.drawing(image.image).transform([&](viewport::Drawing& drawing) { return viewport::draw(drawing, pipeline, region_of(rectangle)).has_value(); }).value_or(false);
    draw_rounded_rectangle(pipeline, rectangle, rendered ? std::nullopt : std::optional{style.inner}, style);
}

auto draw_panel(CRhinoDisplayPipeline& pipeline, const ON_4fRect& box, const Resolved_style& style, std::optional<const Rows&> rows) -> void {
    const auto fill = painted(style.fill, style.opacity);
    const rhino_shadow& shadow = style.row.get().shadow;
    const auto cast = [&](viewport::Drawing& held) -> std::optional<values::Rhino_error> {
        const float blur = pixel_length(style, shadow.blur);
        ON_4fRect thrown = box;
        thrown.InflateRect(blur, blur);
        thrown.OffsetRect(ON_2fVector{std::bit_cast<ON_2dVector>(shadow.offset) * style.dpi});
        const float corner = pixel_length(style, std::ranges::max(style.corners));
        const auto result = viewport::draw_framed(held, pipeline, region_of(thrown), static_cast<int>(std::ceil(blur + corner)));
        return result ? std::nullopt : std::optional{result.error()};
    };
    const auto refusal = (fill ? rows : std::nullopt).and_then([&](const Rows& held) { return held.drawing(shadow.image); }).and_then(cast);
    std::ranges::for_each(refusal, [](values::Rhino_error reason) static { os_log_error(OS_LOG_DEFAULT, "viewport shadow draw refused: %u", static_cast<unsigned int>(reason)); });
    draw_rounded_rectangle(pipeline, box, 0.0, style, fill);
}

}
