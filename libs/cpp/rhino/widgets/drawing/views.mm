#include "views.hxx"

#include <algorithm>
#include <array>
#include <cmath>
#include <limits>
#include <optional>
#include <ranges>
#include <span>

#include "data/outcomes/borrowed.hxx"
#include "graphics/shading/color/spaces.h"
#include "rhino/viewport/displays.hxx"
#include "rhino/widgets/lists/display_lists.hxx"
#include "rhino/widgets/lists/rows.hxx"

#include "styles.hxx"

using data::outcomes::borrowed;

namespace rhino::widgets {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PROJECTIONS]

auto sections_of(const Reader& reader, const CRhinoDisplayPipeline& pipeline, const ON_Xform& model) -> ON_SimpleArray<ON_PlaneEquation> {
    const auto passes = passes_of(pipeline.DepthMode() == DM_ALWAYS_IN_FRONT, style_of(reader, reader.row().style));
    const auto sections = [&] {
        const ON_Xform inverse = model.Inverse();
        return viewport::clip_planes(pipeline, inverse);
    };
    return std::ranges::contains(passes, viewport::Depth_test::Shown::always) ? ON_SimpleArray<ON_PlaneEquation>{} : sections();
}

namespace {

auto clip_half_space(std::optional<ON_Interval> interval, const std::array<double, 2>& distances) -> std::optional<ON_Interval> {
    const auto [from, to] = distances;
    const auto crossing = [&] {
        const double at = from / (from - to);
        const ON_Interval kept{from < 0.0 ? std::max((*interval)[0], at) : (*interval)[0], to < 0.0 ? std::min((*interval)[1], at) : (*interval)[1]};
        return kept.IsValid() && kept.IsIncreasing() ? std::optional{kept} : std::nullopt;
    };
    return !interval || (from < 0.0 && to < 0.0) ? std::nullopt : from >= 0.0 && to >= 0.0 ? interval : crossing();
}

}

auto section_interval(const ON_Line& line, std::span<const ON_PlaneEquation> planes, ON_Interval depth) -> std::optional<ON_Interval> {
    const auto section = [&](const ON_PlaneEquation& plane) { return std::array{-plane.ValueAt(line.from), -plane.ValueAt(line.to)}; };
    return std::ranges::fold_left(planes | std::views::transform(section), std::optional{depth}, clip_half_space);
}

auto clip_interval(const ON_Xform& projection, const ON_Line& line, std::span<const ON_PlaneEquation> planes, bool viewport) -> std::optional<ON_Interval> {
    const ON_4dPoint first = projection * ON_4dPoint{line.from};
    const ON_4dPoint last = projection * ON_4dPoint{line.to};
    constexpr std::array axes{&ON_4dPoint::z, &ON_4dPoint::x, &ON_4dPoint::y};
    const auto sides = [&](double ON_4dPoint::* axis) { return std::array{std::array{first.w - first.*axis, last.w - last.*axis}, std::array{first.w + first.*axis, last.w + last.*axis}}; };
    auto bounds = std::span{axes}.first(viewport ? axes.size() : 1UZ) | std::views::transform(sides) | std::views::join;
    const auto start = first.IsValid() && last.IsValid() ? std::optional{ON_Interval::ZeroToOne} : std::nullopt;
    return std::ranges::fold_left(bounds, start, clip_half_space).and_then([&](ON_Interval depth) { return section_interval(line, planes, depth); });
}

// --- [EVALUATIONS]

auto View::matches(const View& other) const -> bool {
    return serial == other.serial && id == other.id && document == other.document && projection == other.projection && device == other.device && local == other.local && port == other.port
           && drawn == other.drawn && dark == other.dark && viewport.has_value() == other.viewport.has_value() && identical(std::array{dpi, point_size}, std::array{other.dpi, other.point_size});
}

namespace {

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
    const auto linear = [](double channel) static { return shading_srgb_decoded(static_cast<float>(channel)); };
    const float luminance = shading_luminance({.x = linear(ground.FractionRed()), .y = linear(ground.FractionGreen()), .z = linear(ground.FractionBlue())});
    constexpr float offset = 0.05F;
    return luminance + offset <= std::sqrt((1.0F + offset) * offset);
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
    return borrowed(known ? pipeline.DisplayAttrs() : nullptr).transform([&](const CDisplayPipelineAttributes& attributes) {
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
            .port = viewport::whole_port_of(pipeline, port),
            .drawn = port,
            .dpi = dpi,
            .point_size = static_cast<double>(attributes.m_nPointSize),
            .serial = rhino ? rhino->RuntimeSerialNumber() : 0U,
            .dark = dark_of(ground_of(attributes, borrowed<const CRhinoView>(pipeline.GetRhinoView())))
        };
        viewport.ShallowCopy(&*view.viewport);
        return view;
    });
}

auto document_of(const View& view) -> std::optional<const CRhinoDoc&> { return borrowed<const CRhinoDoc>(CRhinoDoc::FromRuntimeSerialNumber(view.document)); }

auto screen_pipeline_of(const CRhinoViewport& viewport) -> std::optional<CRhinoDisplayPipeline&> {
    return borrowed(viewport.DisplayPipeline()).and_then([&](CRhinoDisplayPipeline& pipeline) {
        const auto active = rhino::viewport::active_viewport_of(pipeline);
        return borrowed(active && &*active == &viewport && !viewport::output_pass(pipeline) ? &pipeline : nullptr);
    });
}

// --- [COORDINATES]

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

auto screen_rate(const ON_Xform& device, const ON_3dPoint& point, const ON_3dPoint& screen, const ON_3dVector& direction) -> ON_2dVector {
    const ON_4dPoint delta = device * ON_4dPoint{direction.x, direction.y, direction.z, 0.0};
    const ON_4dPoint origin = device * ON_4dPoint{point};
    return ON_2dVector{delta.x - screen.x * delta.w, delta.y - screen.y * delta.w} / origin.w;
}

auto room_of(const View& view, double margin) -> ON_BoundingBox {
    const auto [left, right] = std::ranges::minmax({view.port.left, view.port.right});
    const auto [top, bottom] = std::ranges::minmax({view.port.top, view.port.bottom});
    return ON_BoundingBox{ON_3dPoint{left + margin, top + margin, 0.0}, ON_3dPoint{right - margin, bottom - margin, 0.0}};
}

}
