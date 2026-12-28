#include "drawings.h"

#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <climits>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "displays.hxx"
#include "rhino/arguments.hxx"
#include "rhino/boundary.hxx"
#include "rhino/enumerations.hxx"
#include "rhino/errors.h"
#include "rhino/errors.hxx"
#include "rhino/geometry.h"
#include "rhino/geometry.hxx"
#include "rhino/identities.h"
#include "rhino/identities.hxx"
#include "rhino/pixels.h"
#include "rhino/pixels.hxx"
#include "rhino/threads.hxx"

// --- [OPERATIONS] ----------------------------------------------------------------------

extern "C" {

auto CRhinoDisplayPen_New(std::int32_t color,
    std::int32_t halo,
    ON::LineCapStyle cap,
    ON::LineJoinStyle join,
    int pattern_count,
    const float* _Nullable pattern,
    float offset,
    float scale,
    bool by_segment,
    bool autoscale,
    bool world_lengths,
    int thickness_space,
    float thickness,
    float taper_position,
    float taper_thickness,
    float end_thickness,
    float halo_thickness) noexcept -> CRhinoDisplayPen* _Nonnull;

auto CRhino2dDisplayPath_New() noexcept -> CRhino2dDisplayPath* _Nullable;
auto CRhino2dDisplayPath_StartFigure(CRhino2dDisplayPath* _Nonnull path) noexcept -> void;
auto CRhino2dDisplayPath_CloseFigure(CRhino2dDisplayPath* _Nonnull path) noexcept -> void;
auto CRhino2dDisplayPath_MoveTo(CRhino2dDisplayPath* _Nonnull path, ON_2dPoint point) noexcept -> void;
auto CRhino2dDisplayPath_LineTo(CRhino2dDisplayPath* _Nonnull path, ON_2dPoint end) noexcept -> void;
auto CRhino2dDisplayPath_QuadraticBezierTo(CRhino2dDisplayPath* _Nonnull path, ON_2dPoint control, ON_2dPoint end) noexcept -> void;
auto CRhino2dDisplayPath_CubicBezierTo(CRhino2dDisplayPath* _Nonnull path, ON_2dPoint control1, ON_2dPoint control2, ON_2dPoint end) noexcept -> void;

auto CRhinoDisplayPipeline_Fill2dDisplayPath(CRhinoDisplayPipeline* _Nonnull pipeline,
    const CRhino2dDisplayPath* _Nonnull path,
    std::int32_t argb,
    bool has_transform,
    const ON_Xform2d* _Nonnull transform,
    CRhinoCacheHandle* _Nullable cache) noexcept -> void;

auto CRhinoDisplayPipeline_Fill2dDisplayPathGradient(CRhinoDisplayPipeline* _Nonnull pipeline,
    const CRhino2dDisplayPath* _Nonnull path,
    int color_count,
    const std::int32_t* _Nullable argbs,
    const double* _Nullable stops,
    ON_3dPoint start,
    ON_3dPoint end,
    bool linear,
    float repeat,
    bool has_transform,
    const ON_Xform2d* _Nonnull transform,
    CRhinoCacheHandle* _Nullable cache) noexcept -> void;

auto draw_annotation_with_pen(CRhinoDisplayPipeline& pipeline, ON_Annotation* _Nonnull annotation, const CRhinoDisplayPen& pen, CRhinoCacheHandle* _Nullable cache)
    -> void __asm__("__ZN23CRhinoAnnotationDrawing16DrawOnAnnotationER21CRhinoDisplayPipelineP13ON_AnnotationRK16CRhinoDisplayPenP17CRhinoCacheHandle");
}

using data::outcomes::all;
using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::decode_optional;
using data::outcomes::each;
using data::outcomes::Overloaded;
using data::outcomes::present;
using data::outcomes::require;

namespace rhino::viewport {

// --- [BITMAPS]

namespace {

auto bitmap_of(const rhino_pixels& pixels) -> std::expected<Drawing, values::Rhino_error> {
    return build_from(
        [&](const values::Pixel_layout& layout, std::span<const std::byte> bytes) {
            const auto row = static_cast<std::size_t>(pixels.region.width) * layout.bytes;
            const auto stride = pixels.stride == 0U ? row : pixels.stride;
            const bool laid = pixels.region.width > 0 && pixels.region.height > 0 && std::in_range<int>(stride) && stride >= row && stride % layout.bytes == 0U
                              && bytes.size() == stride * static_cast<std::size_t>(pixels.region.height);
            return require(pixels.pixel_size == layout.bytes, values::Rhino_error::mismatched).and_then([laid] { return require(laid, values::Rhino_error::invalid); }).transform([&] {
                return Drawing{Bitmap{
                    .pixels = bytes | std::ranges::to<std::vector>(),
                    .format = pixels.format,
                    .width = pixels.region.width,
                    .height = pixels.region.height,
                    .row_stride = static_cast<int>(stride),
                    .bottom_up = pixels.bottom_up
                }};
            });
        },
        values::layout_of(pixels.format),
        values::bytes_of(pixels.data, pixels.length));
}

auto draw(Bitmap& bitmap, CRhinoDisplayPipeline& pipeline, const rhino_region& destination, std::optional<int> border = std::nullopt) -> std::expected<void, values::Rhino_error> {
    const auto [left, top, width, height] = destination;
    const int slice = (std::min(bitmap.width, bitmap.height) - 1) / 2;
    return all(require(width > 0 && height > 0 && (!border || slice > 0), values::Rhino_error::invalid),
        require(std::in_range<int>(std::int64_t{left} + width) && std::in_range<int>(std::int64_t{top} + height), values::Rhino_error::out_of_range))
        .and_then([&] {
            return build_from(
                [&](CRhinoDisplayEngine& engine, const values::Pixel_layout& layout) {
                    const auto paint = [&](rhino_region source, rhino_region target, CRhinoCacheHandle& cache) {
                        const auto y = bitmap.bottom_up ? bitmap.height - source.y - source.height : source.y;
                        const auto offset = static_cast<std::size_t>(y) * static_cast<std::size_t>(bitmap.row_stride) + static_cast<std::size_t>(source.x) * layout.bytes;
                        return require(target.width == 0 || target.height == 0
                                           || engine.DrawBitmap(std::span{bitmap.pixels}.subspan(offset).data(),
                                               source.width,
                                               source.height,
                                               layout.engine,
                                               target.x,
                                               target.y,
                                               target.width,
                                               target.height,
                                               bitmap.row_stride,
                                               bitmap.bottom_up,
                                               &cache),
                            values::Rhino_error::declined);
                    };
                    const rhino_region full{.x = 0, .y = 0, .width = bitmap.width, .height = bitmap.height};
                    const auto framed = [&](int edge) {
                        const auto cuts = [](int origin, int length, int inset) static { return std::array{origin, origin + inset, origin + length - inset, origin + length}; };
                        const auto tiles = [&](rhino_region area, int inset) {
                            const auto x = cuts(area.x, area.width, inset);
                            const auto y = cuts(area.y, area.height, inset);
                            return std::views::indices(bitmap.slices.size()) | std::views::transform([x, y](std::size_t index) {
                                const auto column = index % (x.size() - 1U);
                                const auto row = index / (x.size() - 1U);
                                return rhino_region{.x = x[column], .y = y[row], .width = x[column + 1U] - x[column], .height = y[row + 1U] - y[row]};
                            });
                        };
                        return each(std::views::zip(tiles(full, slice), tiles(destination, edge), bitmap.slices), [&](auto tile) { return std::apply(paint, tile); });
                    };
                    return border ? framed(std::clamp(*border, 0, std::min(width, height) / 2)) : paint(full, destination, bitmap.cache);
                },
                present(pipeline.Engine(), values::Rhino_error::declined),
                values::layout_of(bitmap.format));
        });
}

// --- [PATHS]

auto outline_of(std::span<const rhino_path_segment> segments) -> std::expected<std::unique_ptr<CRhino2dDisplayPath, std::constant_wrapper<CRhino2dDisplayPath_Delete>>, values::Rhino_error> {
    const auto shaped = [](const rhino_path_segment& segment) static {
        const auto points = std::span{segment.points};
        return segment.point_count >= 1U && segment.point_count <= points.size() && (!segment.starts || segment.point_count == 1U)
               && std::ranges::all_of(points.first(segment.point_count), [](const rhino_vector2d& point) static { return std::bit_cast<ON_2dPoint>(point).IsValid(); });
    };
    static constexpr auto append = [](CRhino2dDisplayPath& outline, const rhino_path_segment& segment) static {
        const auto point = [&segment](std::size_t index) { return std::bit_cast<ON_2dPoint>(std::span{segment.points}[index]); };
        const auto moved = [&] {
            CRhino2dDisplayPath_StartFigure(&outline);
            CRhino2dDisplayPath_MoveTo(&outline, point(0U));
        };
        segment.starts              ? moved()
        : segment.point_count == 1U ? CRhino2dDisplayPath_LineTo(&outline, point(0U))
        : segment.point_count == 2U ? CRhino2dDisplayPath_QuadraticBezierTo(&outline, point(0U), point(1U))
                                    : CRhino2dDisplayPath_CubicBezierTo(&outline, point(0U), point(1U), point(2U));
    };
    static constexpr auto finish = [](CRhino2dDisplayPath& outline, const rhino_path_segment& segment) static {
        append(outline, segment);
        CRhino2dDisplayPath_CloseFigure(&outline);
    };
    return require(!segments.empty() && segments.front().starts && std::ranges::all_of(segments, shaped), values::Rhino_error::invalid).and_then([segments] {
        std::unique_ptr<CRhino2dDisplayPath, std::constant_wrapper<CRhino2dDisplayPath_Delete>> outline{CRhino2dDisplayPath_New()};
        return require(outline != nullptr, values::Rhino_error::out_of_memory).transform([&] {
            std::ranges::for_each(segments, [&](const rhino_path_segment& segment) { (segment.closes ? finish : append)(*outline, segment); });
            return std::move(outline);
        });
    });
}

auto gradient_of(const rhino_path_gradient& gradient) -> std::expected<Path::Fill, values::Rhino_error> {
    return require(gradient.count > 0U && std::in_range<int>(gradient.count), values::Rhino_error::invalid).and_then([&gradient] {
        return build_from(
            [&gradient](std::span<const rhino_color> colors, std::span<const float> stops) -> std::expected<Path::Fill, values::Rhino_error> {
                const auto ramp = [&] {
                    const ON_3dPoint from{gradient.from.x, gradient.from.y, 0.0};
                    const ON_3dPoint to{gradient.to.x, gradient.to.y, 0.0};
                    const bool valid = from.IsValid() && to.IsValid() && from != to && std::isfinite(gradient.repeat)
                                       && std::ranges::all_of(stops, [](float stop) static { return std::isfinite(stop); }) && std::ranges::is_sorted(stops);
                    return require(valid, values::Rhino_error::invalid).transform([&] {
                        return Path::Fill{Path::Gradient{
                            .colors = colors | std::views::transform([](rhino_color color) static { return std::bit_cast<std::int32_t>(color.argb); }) | std::ranges::to<std::vector>(),
                            .stops = stops | std::ranges::to<std::vector<double>>(),
                            .from = from,
                            .to = to,
                            .repeat = gradient.repeat,
                            .linear = !gradient.radial
                        }};
                    });
                };
                return colors.size() == 1U ? Path::Fill{colors.front()} : ramp();
            },
            values::elements_of(gradient.colors, gradient.count),
            values::elements_of(gradient.stops, gradient.count));
    });
}

auto image_of(Bitmap& bitmap) -> std::expected<std::unique_ptr<CRhinoDib>, values::Rhino_error> {
    return values::layout_of(bitmap.format)
        .and_then([](const values::Pixel_layout& layout) static { return require(layout.bytes == sizeof(std::uint32_t), values::Rhino_error::unsupported); })
        .and_then([&] {
            const rhino_pixels source{
                .data = bitmap.pixels.data(),
                .length = bitmap.pixels.size(),
                .stride = static_cast<std::size_t>(bitmap.row_stride),
                .region = {.x = 0, .y = 0, .width = bitmap.width, .height = bitmap.height},
                .format = bitmap.format,
                .pixel_size = sizeof(std::uint32_t),
                .bottom_up = bitmap.bottom_up,
                .reserved = {}
            };
            auto image = std::make_unique<CRhinoDib>(bitmap.width, bitmap.height, static_cast<int>(source.pixel_size * CHAR_BIT));
            return values::write_dib_pixels(*image, std::bind_front(values::copy_pixels, std::cref(source))).transform([&image] { return std::move(image); });
        });
}

auto texture_of(decltype(Displays::drawings)& drawings, const rhino_path_texture& texture) -> std::expected<Path::Fill, values::Rhino_error> {
    return require(texture.opacity >= 0.0F && texture.opacity <= 1.0F, values::Rhino_error::out_of_range).and_then([&] {
        return build_from([&texture](std::unique_ptr<CRhinoDib> image,
                              const ON_Xform& placement) { return Path::Fill{Path::Texture{.image = std::move(image), .placement = placement, .opacity = texture.opacity}}; },
            drawings.copy(texture.bitmap).and_then([](const std::shared_ptr<Drawing>& found) static {
                return found->visit(Overloaded{
                    [](Bitmap& bitmap) static { return image_of(bitmap); },
                    [](const Path&) static -> std::expected<std::unique_ptr<CRhinoDib>, values::Rhino_error> { return std::unexpected{values::Rhino_error::missing}; }
                });
            }),
            values::check(std::bit_cast<ON_Xform>(texture.placement)));
    });
}

auto fill_of(decltype(Displays::drawings)& drawings, const rhino_path_fill& fill) -> std::expected<Path::Fill, values::Rhino_error> {
    return values::visit_enumerator(fill.kind,
        Overloaded{
            [](magic_enum::enum_constant<rhino_path_fill_kind_none>) static -> std::expected<Path::Fill, values::Rhino_error> { return {}; },
            [&fill](magic_enum::enum_constant<rhino_path_fill_kind_color>) -> std::expected<Path::Fill, values::Rhino_error> { return Path::Fill{fill.data.color}; },
            [&fill](magic_enum::enum_constant<rhino_path_fill_kind_gradient>) -> std::expected<Path::Fill, values::Rhino_error> { return gradient_of(fill.data.gradient); },
            [&](magic_enum::enum_constant<rhino_path_fill_kind_texture>) -> std::expected<Path::Fill, values::Rhino_error> { return texture_of(drawings, fill.data.texture); }
        });
}

auto path_of(decltype(Displays::drawings)& drawings, const rhino_path_drawing& path) -> std::expected<Drawing, values::Rhino_error> {
    return require(path.fill.kind != rhino_path_fill_kind_none || path.stroke != nullptr, values::Rhino_error::invalid).and_then([&] {
        return build_from(
            [](auto outline, auto pen, Path::Fill fill) static {
                return Drawing{Path{.outline = std::move(outline), .stroke = std::move(pen).transform([](auto held) static { return Path::Stroke{.pen = std::move(held)}; }), .fill = std::move(fill)}};
            },
            values::elements_of(path.segments, path.count).and_then(outline_of),
            decode_optional(borrowed(path.stroke), make_pen),
            fill_of(drawings, path.fill));
    });
}

auto draw(Path& path, CRhinoDisplayPipeline& pipeline, const rhino_region& destination) -> std::expected<void, values::Rhino_error> {
    const ON_Xform2d placed = ON_Xform2d::TranslationTransformation(destination.x, destination.y);
    return present(pipeline.Engine(), values::Rhino_error::declined).transform([&](CRhinoDisplayEngine& engine) {
        path.fill.visit(Overloaded{
            [](std::monostate) static {},
            [&](rhino_color color) { CRhinoDisplayPipeline_Fill2dDisplayPath(&pipeline, path.outline.get(), std::bit_cast<std::int32_t>(color.argb), true, &placed, &path.fill_cache); },
            [&](const Path::Gradient& gradient) {
                const auto& [colors, stops, from, to, repeat, linear] = gradient;
                CRhinoDisplayPipeline_Fill2dDisplayPathGradient(
                    &pipeline, path.outline.get(), static_cast<int>(colors.size()), colors.data(), stops.data(), from, to, linear, repeat, true, &placed, &path.fill_cache);
            },
            [&](const Path::Texture& texture) { engine.Fill2dDisplayPath(*path.outline, *texture.image, texture.opacity, placed.ToXform() * texture.placement, &placed); }
        });
        std::ranges::for_each(path.stroke, [&](Path::Stroke& stroke) { engine.Draw2dDisplayPath(*path.outline, *stroke.pen, &placed, &stroke.cache); });
    });
}

}

// --- [DRAWINGS]

auto make_pen(const rhino_pen& pen) -> std::expected<std::unique_ptr<CRhinoDisplayPen, std::constant_wrapper<CRhinoDisplayPen_Delete>>, values::Rhino_error> {
    const bool stated = std::in_range<int>(pen.pattern_count) && std::in_range<std::underlying_type_t<ON::LineCapStyle>>(pen.cap) && std::in_range<std::underlying_type_t<ON::LineJoinStyle>>(pen.join)
                        && magic_enum::enum_contains<ON::coordinate_system>(pen.thickness_space);
    return require(stated, values::Rhino_error::invalid).and_then([&pen] {
        return build_from(
            [&pen](std::span<const float> pattern, ON::LineCapStyle cap, ON::LineJoinStyle join) {
                return std::unique_ptr<CRhinoDisplayPen, std::constant_wrapper<CRhinoDisplayPen_Delete>>{CRhinoDisplayPen_New(std::bit_cast<std::int32_t>(pen.color.argb),
                    std::bit_cast<std::int32_t>(pen.halo.argb),
                    cap,
                    join,
                    static_cast<int>(pattern.size()),
                    pattern.empty() ? nullptr : pattern.data(),
                    pen.pattern_offset,
                    pen.pattern_scale,
                    pen.pattern_by_segment,
                    pen.pattern_autoscale,
                    pen.pattern_world_lengths,
                    static_cast<int>(pen.thickness_space),
                    pen.thickness,
                    pen.taper_position,
                    pen.taper_thickness,
                    pen.end_thickness,
                    pen.halo_thickness)};
            },
            values::elements_of(pen.pattern, pen.pattern_count),
            values::enumerator_of(static_cast<ON::LineCapStyle>(pen.cap)),
            values::enumerator_of(static_cast<ON::LineJoinStyle>(pen.join)));
    });
}

auto draw_annotation(CRhinoDisplayPipeline& pipeline, ON_Annotation& drawn, rhino_color color, float thickness, std::optional<CRhinoCacheHandle&> cache) -> std::expected<void, values::Rhino_error> {
    return build_from([&](const CRhinoDisplayEngine&, const auto& pen) { draw_annotation_with_pen(pipeline, &drawn, *pen, cache ? &*cache : nullptr); },
        present(pipeline.Engine(), values::Rhino_error::declined),
        values::positive(static_cast<double>(thickness)).and_then([&](double) {
            return make_pen(
                {.color = color,
                    .thickness_space = std::to_underlying(ON::coordinate_system::screen_cs),
                    .pattern_scale = 1.0F,
                    .thickness = thickness,
                    .taper_thickness = -1.0F,
                    .end_thickness = -1.0F});
        }));
}

auto add_drawing(Displays& displays, const rhino_drawing& drawing) -> std::expected<rhino_handle, values::Rhino_error> {
    return displays.drawings.add([&] {
        return values::visit_enumerator(drawing.kind,
            Overloaded{
                [&](magic_enum::enum_constant<rhino_drawing_kind_bitmap>) -> std::expected<Drawing, values::Rhino_error> { return bitmap_of(drawing.data.bitmap); },
                [&](magic_enum::enum_constant<rhino_drawing_kind_path>) -> std::expected<Drawing, values::Rhino_error> { return path_of(displays.drawings, drawing.data.path); }
            })
            .transform([](Drawing held) static { return std::shared_ptr<Drawing>{new Drawing{std::move(held)}, values::Release_on_main_thread<Drawing>{}}; });
    });
}

auto draw(const Displays& displays, CRhinoDisplayPipeline& pipeline, rhino_handle drawing, const rhino_region& destination) -> std::expected<void, values::Rhino_error> {
    return displays.drawings.copy(drawing).and_then([&](const std::shared_ptr<Drawing>& found) { return draw(*found, pipeline, destination); });
}

auto draw(Drawing& drawing, CRhinoDisplayPipeline& pipeline, const rhino_region& destination) -> std::expected<void, values::Rhino_error> {
    return drawing.visit([&](auto& held) { return draw(held, pipeline, destination); });
}

auto draw_framed(Drawing& drawing, CRhinoDisplayPipeline& pipeline, const rhino_region& destination, int border) -> std::expected<void, values::Rhino_error> {
    return drawing.visit(Overloaded{
        [&](Bitmap& image) { return draw(image, pipeline, destination, border); },
        [](const Path&) static -> std::expected<void, values::Rhino_error> { return std::unexpected{values::Rhino_error::mismatched}; }
    });
}

// --- [PREVIEWS]

namespace {

auto zebra_of(const rhino_zebra_preview& settings) -> CRhinoZebraAnalysisSettings {
    CRhinoZebraAnalysisSettings zebra = CRhinoZebraAnalysisSettings::Default;
    zebra.m_stripe_direction = settings.vertical ? BYTE{1} : BYTE{0};
    zebra.m_show_isoparms = settings.isocurves ? BYTE{1} : BYTE{0};
    zebra.m_stripe_color = values::color_of(settings.stripe);
    zebra.m_stripe_thickness = settings.thickness;
    zebra.Validate();
    return zebra;
}

auto curvature_of(const rhino_curvature_preview& settings) -> std::expected<CRhinoCurvatureAnalysisSettings, values::Rhino_error> {
    CRhinoCurvatureAnalysisSettings curvature = CRhinoCurvatureAnalysisSettings::Default;
    return values::enumerator_of(static_cast<decltype(curvature.m_style)>(settings.style)).transform([&](auto selected) {
        curvature.m_style = selected;
        curvature.m_gauss_range = std::bit_cast<ON_Interval>(settings.gaussian);
        curvature.m_mean_range = std::bit_cast<ON_Interval>(settings.mean);
        curvature.m_minradius_range = std::bit_cast<ON_Interval>(settings.minimum_radius);
        curvature.m_maxradius_range = std::bit_cast<ON_Interval>(settings.maximum_radius);
        curvature.m_show_isoparms = settings.isocurves;
        curvature.Validate();
        return curvature;
    });
}

auto draft_angle_of(const rhino_draft_angle_preview& settings) -> CRhinoDraftAngleAnalysisSettings {
    CRhinoDraftAngleAnalysisSettings draft = CRhinoDraftAngleAnalysisSettings::Default;
    draft.SetAngleRangeDegrees(std::bit_cast<ON_Interval>(settings.degrees));
    draft.m_up = std::bit_cast<ON_3dVector>(settings.up);
    draft.m_show_isoparms = settings.isocurves;
    draft.Validate();
    return draft;
}

auto draw_preview(CRhinoDisplayPipeline& target, const rhino_preview& preview, const auto& analysis) -> std::expected<void, values::Rhino_error> {
    const ON_Color tint = values::color_of(preview.color);
    const auto draw = Overloaded{
        [&](const CRhinoZebraAnalysisSettings& settings, const auto& object, const auto&... mesh) { target.DrawZebraPreview(&object, settings, mesh..., tint, nullptr); },
        [&](const CRhinoCurvatureAnalysisSettings& settings, const auto& object, const auto&... mesh) { target.DrawCurvaturePreview(&object, settings, mesh..., tint, nullptr); },
        [&](const CRhinoDraftAngleAnalysisSettings& settings, const auto& object, const auto&... mesh) { target.DrawDraftAnglePreview(&object, settings, mesh..., tint, nullptr); }
    };
    return present(preview.geometry, values::Rhino_error::invalid).and_then([&](const ON_Geometry& subject) {
        return present(ON_Mesh::Cast(&subject), values::Rhino_error::unsupported).transform([&](const ON_Mesh& mesh) { draw(analysis, mesh); }).or_else([&](values::Rhino_error) {
            return present(ON_Brep::Cast(&subject), values::Rhino_error::unsupported).transform([&](const ON_Brep& brep) {
                draw(analysis, brep, borrowed(preview.mesh_parameters).value_or(ON_MeshParameters::DefaultMesh));
            });
        });
    });
}

auto fill_fields(const ON_TextContent& text, const CRhinoAnnotation& owner) -> void {
    const bool filled = text.ContainsTextFields() && CRhinoAnnotation::ParseFields(&text, &owner, &owner, true);
    const auto wrapped = [&] { return filled && text.TextIsWrapped() ? std::optional{text.FormattingRectangleWidth()} : std::nullopt; };
    std::ranges::for_each(wrapped(), [&text](double width) { std::ignore = text.WrapText(width); });
}

auto preview_annotation(CRhinoDisplayPipeline& target, const ON_Annotation& stated, std::optional<const CRhinoAnnotation&> owner, const rhino_annotation_preview& settings, rhino_color color)
    -> std::expected<void, values::Rhino_error> {
    const std::unique_ptr<ON_Geometry> held{stated.Duplicate()};
    const auto size = [&](ON_Annotation& drawn) {
        const auto* const document = target.GeometrySource();
        return present(CRhinoDimStyle::ParentDimstyle(document, drawn.DimensionStyleId()), values::Rhino_error::missing).and_then([&](const ON_DimStyle& parent) {
            const ON_DimStyle& style = drawn.DimensionStyle(parent);
            return values::positive(settings.height / (style.TextHeight() * CRhinoAnnotation::GetAnnotationScale(document, &style, target.GetRhinoVP()))).transform([&](double scale) {
                drawn.ScaleOverrideDimstyle(&parent, scale);
            });
        });
    };
    return present(ON_Annotation::Cast(held.get()), values::Rhino_error::out_of_memory).and_then([&](ON_Annotation& drawn) {
        std::ranges::for_each(
            owner, [&drawn](const CRhinoAnnotation& holder) { std::ranges::for_each(borrowed(std::as_const(drawn).Text()), [&holder](const ON_TextContent& text) { fill_fields(text, holder); }); });
        return (settings.height == 0.0 ? all<values::Rhino_error>() : size(drawn)).and_then([&] { return draw_annotation(target, drawn, color, settings.thickness); });
    });
}

auto outlined(const rhino_object& object) -> std::expected<std::reference_wrapper<const CRhinoObject>, values::Rhino_error> {
    return require(!ON_UuidIsNil(std::bit_cast<ON_UUID>(object.id)), values::Rhino_error::invalid).and_then([&object] { return values::object_of(object); });
}

}

extern "C" rhino_status rhino_preview_draw(CRhinoDisplayPipeline* pipeline, const rhino_preview* preview) noexcept {
    return values::boundary(values::main_thread_only([](CRhinoDisplayPipeline& target, const rhino_preview& described) static {
        return values::visit_enumerator(described.kind,
            Overloaded{
                [&](magic_enum::enum_constant<rhino_preview_kind_zebra>) { return draw_preview(target, described, zebra_of(described.data.zebra)); },
                [&](magic_enum::enum_constant<rhino_preview_kind_curvature>) {
                    return curvature_of(described.data.curvature).and_then([&](const auto& curvature) { return draw_preview(target, described, curvature); });
                },
                [&](magic_enum::enum_constant<rhino_preview_kind_draft_angle>) { return draw_preview(target, described, draft_angle_of(described.data.draft_angle)); },
                [&](magic_enum::enum_constant<rhino_preview_kind_silhouette>) {
                    const rhino_silhouette_preview& settings = described.data.silhouette;
                    return outlined(described.object).and_then([&](const CRhinoObject& object) {
                        return require(target.DrawSilhouette(&object, settings.thickness, values::color_of(described.color), settings.pattern), values::Rhino_error::declined);
                    });
                },
                [&](magic_enum::enum_constant<rhino_preview_kind_technical_wires>) {
                    const rhino_technical_preview& settings = described.data.technical_wires;
                    return outlined(described.object).and_then([&](const CRhinoObject& object) {
                        return present(target.Engine(), values::Rhino_error::declined).transform([&](CRhinoDisplayEngine& engine) {
                            engine.DrawTechnicalWires(object, values::color_of(described.color), settings.border, settings.silhouette, settings.crease);
                        });
                    });
                },
                [&](magic_enum::enum_constant<rhino_preview_kind_annotation>) {
                    const auto owner = outlined(described.object).transform([](const CRhinoObject& object) static { return borrowed(CRhinoAnnotation::Cast(&object)); }).value_or(std::nullopt);
                    return present(described.geometry, values::Rhino_error::invalid)
                        .and_then([](const ON_Geometry& subject) static { return present(ON_Annotation::Cast(&subject), values::Rhino_error::unsupported); })
                        .and_then([&](const ON_Annotation& stated) { return preview_annotation(target, stated, owner, described.data.annotation, described.color); });
                }
            });
    }),
        borrowed(pipeline),
        borrowed(preview));
}

}
