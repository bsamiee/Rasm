#include "rhino/interactive/scene/screens.hpp"

#include <os/log.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <functional>
#include <limits>
#include <optional>
#include <ranges>
#include <tuple>
#include <utility>
#include <vector>

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/projections.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.h"
#include "rhino/viewport/captures.hpp"
#include "rhino/viewport/displays.hpp"

namespace rhino::interactive::scene {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COORDINATES]

namespace {

auto text_xform_of(ON_2dPoint at, double angle) -> ON_Xform {
    return ON_Xform::RotationTransformationFromAngleRadians(-angle, ON_3dVector::ZAxis, ON_3dPoint{at}) * ON_Xform::TranslationTransformation(ON_2dVector{at})
           * ON_Xform::DiagonalTransformation(1.0, -1.0, 1.0);
}

auto ground_of(const CDisplayPipelineAttributes& attributes, std::optional<const CRhinoView&> view) -> ON_Color {
    const auto corners = [&attributes] { return lerp(lerp(attributes.m_GradTopLeft, attributes.m_GradTopRight, 0.5), lerp(attributes.m_GradBotLeft, attributes.m_GradBotRight, 0.5), 0.5); };
    const auto application = [&view] {
        const CRhinoAppSettings& settings = RhinoApp().AppSettings();
        return view && view->IsPageView() ? settings.AppearanceSettings().m_pageview_paper_color : settings.ViewportBackgroundColor();
    };
    const auto mode = attributes.m_eFillMode;
    return mode == FBFM_SOLID_COLOR ? attributes.m_SolidColor : mode == FBFM_GRADIENT_2_COLOR || mode == FBFM_GRADIENT_4_COLOR ? corners() : application();
}

auto dark_of(const ON_Color& ground) -> bool {
    const auto linear = [](double channel) { return channel <= 0.04045 ? channel / 12.92 : std::pow((channel + 0.055) / 1.055, 2.4); };
    const double luminance = (0.2126 * linear(ground.FractionRed())) + (0.7152 * linear(ground.FractionGreen())) + (0.0722 * linear(ground.FractionBlue()));
    constexpr double offset = 0.05;
    return luminance + offset <= std::sqrt((1.0 + offset) * offset);
}

}

auto view_of(const CRhinoDisplayPipeline& pipeline) -> std::optional<View> {
    const auto rhino = viewport::active_viewport_of(pipeline);
    const ON_Viewport& viewport = pipeline.VP();
    ON_Xform camera;
    ON_Xform device;
    ON_Xform local;
    ON_4iRect port{};
    const double dpi = dpi_of(pipeline);
    const bool known = viewport.GetXform(ON::world_cs, ON::camera_cs, camera) && viewport.GetXform(ON::world_cs, ON::screen_cs, device) && viewport.GetXform(ON::screen_cs, ON::world_cs, local)
                       && viewport.GetScreenPort(&port.left, &port.right, &port.bottom, &port.top) && port.left != port.right && port.top != port.bottom && ON_IsValidPositiveNumber(dpi);
    return values::borrowed(known ? pipeline.DisplayAttrs() : nullptr).transform([&](const CDisplayPipelineAttributes& attributes) {
        const CRhinoDoc* const document = pipeline.GeometrySource();
        ON_Xform clip;
        const bool clipped = viewport.GetXform(ON::world_cs, ON::clip_cs, clip);
        View view{
            .viewport = std::optional<ON_Viewport>{std::in_place},
            .document = document ? document->RuntimeSerialNumber()
                        : rhino  ? rhino->DocumentRuntimeSerialNumber()
                                 : 0U,
            .id = rhino ? rhino->ViewportId() : viewport.ViewportId(),
            .projection = {.camera = camera, .clip = clipped ? std::optional{clip} : std::nullopt},
            .device = device,
            .local = local,
            .port = port,
            .dpi = dpi,
            .point_size = static_cast<double>(attributes.m_nPointSize),
            .serial = rhino ? rhino->RuntimeSerialNumber() : 0U,
            .dark = dark_of(ground_of(attributes, values::borrowed<const CRhinoView>(pipeline.GetRhinoView())))
        };
        viewport.ShallowCopy(&*view.viewport);
        return view;
    });
}

auto view_in(const View& view, const ON_Xform& model) -> View {
    View placed = view;
    placed.projection = {.camera = view.projection.camera * model, .clip = view.projection.clip.transform([&](const ON_Xform& clip) { return clip * model; })};
    placed.device = view.device * model;
    placed.local = model.Inverse() * view.local;
    return placed;
}

auto rectangle_of(const ON_BoundingBox& box) -> ON_4fRect { return {ON_2fPoint{box.m_min}, ON_2fPoint{box.m_max}}; }

auto pixels_of(std::array<double, 4> edges) -> std::optional<ON_4iRect> {
    constexpr auto minimum = static_cast<double>(std::numeric_limits<int>::min());
    constexpr auto maximum = static_cast<double>(std::numeric_limits<int>::max());
    const auto [left, top, right, bottom] = edges;
    return std::ranges::all_of(edges, [](double coordinate) static { return coordinate >= minimum && coordinate <= maximum; }) && std::abs(right - left) <= maximum && std::abs(bottom - top) <= maximum
               ? std::optional{ON_4iRect{static_cast<int>(left), static_cast<int>(top), static_cast<int>(right), static_cast<int>(bottom)}}
               : std::nullopt;
}

auto pixels_of(const ON_4fRect& rectangle) -> ON_4iRect {
    const auto [left, right] = std::minmax(rectangle.left, rectangle.right);
    const auto [top, bottom] = std::minmax(rectangle.top, rectangle.bottom);
    const std::array edges{std::floor(double{left}), std::floor(double{top}), std::ceil(double{right}), std::ceil(double{bottom})};
    return left < right && top < bottom ? pixels_of(edges).value_or(ON_4iRect::Zero) : ON_4iRect::Zero;
}

auto shifted(ON_2dPoint at, double angle, ON_2dVector shift) -> ON_2dPoint { return text_xform_of(at, angle) * ON_2dPoint{shift}; }

// --- [DRAWING]

namespace {

auto region_of(const ON_4fRect& rectangle) -> rhino_region {
    const ON_4iRect pixels = pixels_of(rectangle);
    return {.x = pixels.left, .y = pixels.top, .width = pixels.Width(), .height = pixels.Height()};
}

auto draw_rounded_rectangle(CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, std::optional<double> spread, const Look& look, std::optional<ON_Color> fill = std::nullopt) -> void {
    struct Paint {
        std::optional<ON_Color> border;
        std::optional<ON_Color> face{};
        float width{};
        float margin{};
    };

    const float width = pixel_length(look, look.width);
    const float halo = pixel_length(look, look.halo_width);
    const auto stroke = width > 0.0F ? painted(look.stroke, look.opacity) : std::nullopt;
    const std::array paints{
        (halo > 0.0F ? painted(look.halo, look.opacity) : std::nullopt).transform([&](const ON_Color& color) { return Paint{.border = color, .width = width + (2.0F * halo), .margin = halo}; }),
        stroke || fill ? std::optional{Paint{.border = stroke, .face = fill, .width = stroke ? width : 0.0F}} : std::nullopt
    };
    std::ranges::for_each(spread, [&](double amount) {
        std::ranges::for_each(paints | std::views::join, [&](const Paint& paint) {
            const float outset = pixel_length(look, amount) + paint.margin;
            const auto radius = [&](double corner) { return std::max(0.0F, pixel_length(look, corner) + outset); };
            ON_4fRect box = rectangle;
            box.InflateRect(outset, outset);
            const auto rounded = [&](auto... corners) {
                pipeline.DrawRoundedRectangle(
                    box.CenterPoint(), box.Width(), box.Height(), radius(corners)..., paint.border.value_or(ON_Color::UnsetColor), paint.width, paint.face.value_or(ON_Color::UnsetColor));
            };
            std::apply(rounded, look.corners);
        });
    });
}

}

auto blit(const Rows& rows, const rhino_image& image, CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, const Look& look) -> void {
    const bool rendered = rows.drawing(image.image).transform([&](viewport::Drawing& drawing) { return viewport::draw(drawing, pipeline, region_of(rectangle)).has_value(); }).value_or(false);
    draw_rounded_rectangle(pipeline, rectangle, rendered ? std::nullopt : std::optional{look.inner}, look);
}

auto plate_of(const Run& run, const rhino_style& row, double dpi) -> ON_BoundingBox {
    const ON_2dVector inset = dpi * std::bit_cast<ON_2dVector>(row.inset);
    return ON_BoundingBox{ON_3dPoint{run.min - inset}, ON_3dPoint{run.max + inset}};
}

auto anchor_of(const Run& run, ON_2dPoint at, double angle, const rhino_style& row, double dpi) -> Anchor {
    const auto placed = [xform = text_xform_of(at, angle)](ON_BoundingBox box) {
        box.Transform(xform);
        return box;
    };
    const auto field = [&](const Line& line) { return Field{.component = line.field.first, .format = line.format, .box = placed(line.box), .accelerator = line.accelerator}; };
    auto fields = run.lines | std::views::filter([](const Line& line) static { return line.field.count != 0U; }) | std::views::transform(field);
    return {.at = at, .angle = angle, .box = placed(plate_of(run, row, dpi)), .fields = std::ranges::to<std::vector>(fields)};
}

auto draw_panel(CRhinoDisplayPipeline& pipeline, const ON_4fRect& box, const Look& look, std::optional<const Rows&> rows) -> void {
    const auto fill = painted(look.fill, look.opacity);
    const rhino_shadow& shadow = look.row.get().shadow;
    const auto cast = [&](viewport::Drawing& held) -> std::optional<values::Rhino_error> {
        const float blur = pixel_length(look, shadow.blur);
        ON_4fRect thrown = box;
        thrown.InflateRect(blur, blur);
        thrown.OffsetRect(ON_2fVector{std::bit_cast<ON_2dVector>(shadow.offset) * look.dpi});
        const float corner = pixel_length(look, std::ranges::max(look.corners));
        const auto result = viewport::draw_framed(held, pipeline, region_of(thrown), static_cast<int>(std::ceil(blur + corner)));
        return result ? std::nullopt : std::optional{result.error()};
    };
    const auto refusal = (fill ? rows : std::nullopt).and_then([&](const Rows& held) { return held.drawing(shadow.image); }).and_then(cast);
    std::ranges::for_each(refusal, [](values::Rhino_error reason) static { os_log_error(OS_LOG_DEFAULT, "viewport shadow draw refused: %u", static_cast<unsigned int>(reason)); });
    draw_rounded_rectangle(pipeline, box, 0.0, look, fill);
}

auto label(CRhinoDisplayPipeline& pipeline, const Run& run, const Anchor& anchor, const Look& look, bool focused, std::optional<const Rows&> rows) -> void {
    const ON_4fRect box = rectangle_of(anchor.box);
    draw_panel(pipeline, box, look, rows);
    draw_rounded_rectangle(pipeline, box, focused ? std::optional{look.inner} : std::nullopt, look);
    write(pipeline, run, anchor, look);
}

}
