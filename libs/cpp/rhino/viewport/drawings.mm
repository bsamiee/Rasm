#include "rhino/viewport/drawings.h"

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
#include <utility>
#include <variant>
#include <vector>

#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/geometry.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.h"
#include "rhino/viewport/displays.hpp"

extern "C" auto create_native_path() noexcept -> CRhino2dDisplayPath* _Nullable asm("_CRhino2dDisplayPath_New");

extern "C" auto destroy_native_path(CRhino2dDisplayPath* _Nonnull path) noexcept -> void asm("_CRhino2dDisplayPath_Delete");

extern "C" auto start_native_figure(CRhino2dDisplayPath* _Nonnull path) noexcept -> void asm("_CRhino2dDisplayPath_StartFigure");

extern "C" auto close_native_figure(CRhino2dDisplayPath* _Nonnull path) noexcept -> void asm("_CRhino2dDisplayPath_CloseFigure");

extern "C" auto move_native_path(CRhino2dDisplayPath* _Nonnull path, ON_2dPoint point) noexcept -> void asm("_CRhino2dDisplayPath_MoveTo");

extern "C" auto line_native_path(CRhino2dDisplayPath* _Nonnull path, ON_2dPoint end) noexcept -> void asm("_CRhino2dDisplayPath_LineTo");

extern "C" auto quadratic_native_path(CRhino2dDisplayPath* _Nonnull path, ON_2dPoint control, ON_2dPoint end) noexcept -> void asm("_CRhino2dDisplayPath_QuadraticBezierTo");

extern "C" auto cubic_native_path(CRhino2dDisplayPath* _Nonnull path, ON_2dPoint control1, ON_2dPoint control2, ON_2dPoint end) noexcept -> void asm("_CRhino2dDisplayPath_CubicBezierTo");

extern "C" auto fill_native_path(CRhinoDisplayPipeline* _Nonnull pipeline,
    const CRhino2dDisplayPath* _Nonnull path,
    std::int32_t argb,
    bool has_transform,
    const ON_Xform2d* _Nonnull transform,
    CRhinoCacheHandle* _Nullable cache) noexcept -> void asm("_CRhinoDisplayPipeline_Fill2dDisplayPath");

extern "C" auto shade_native_path(CRhinoDisplayPipeline* _Nonnull pipeline,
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
    CRhinoCacheHandle* _Nullable cache) noexcept -> void asm("_CRhinoDisplayPipeline_Fill2dDisplayPathGradient");

namespace rhino::viewport {

// --- [SERVICES] ------------------------------------------------------------------------

auto Release_path::operator()(CRhino2dDisplayPath* _Nonnull path) noexcept -> void { destroy_native_path(path); }

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [BITMAPS]

constexpr auto bytes_per_pixel(CRhinoDisplayEngine::PixelFormat format) noexcept -> std::size_t {
    switch (format) {
    case CRhinoDisplayEngine::PixelFormat::RGBA32F:
        return 16U;
    case CRhinoDisplayEngine::PixelFormat::RGBA16F:
        return 8U;
    case CRhinoDisplayEngine::PixelFormat::RGBA8:
    case CRhinoDisplayEngine::PixelFormat::BGRA8:
        return 4U;
    }
    std::unreachable();
}

constexpr auto display_format(rhino_pixel_format format) noexcept -> std::expected<CRhinoDisplayEngine::PixelFormat, values::Rhino_error> {
    switch (format) {
    case rhino_pixel_format_rgba32f:
        return CRhinoDisplayEngine::PixelFormat::RGBA32F;
    case rhino_pixel_format_rgba16f:
        return CRhinoDisplayEngine::PixelFormat::RGBA16F;
    case rhino_pixel_format_rgba8:
        return CRhinoDisplayEngine::PixelFormat::RGBA8;
    case rhino_pixel_format_bgra8:
        return CRhinoDisplayEngine::PixelFormat::BGRA8;
    }
    return std::unexpected{values::Rhino_error::unsupported};
}

auto bitmap_of(const rhino_pixels& pixels) -> std::expected<Drawing, values::Rhino_error> {
    return values::build_from(
        [&pixels](std::span<const std::byte> bytes, CRhinoDisplayEngine::PixelFormat format) -> std::expected<Drawing, values::Rhino_error> {
            const std::size_t bpp = bytes_per_pixel(format);
            const auto row = static_cast<std::size_t>(pixels.region.width) * bpp;
            const auto stride = pixels.stride == 0U ? row : pixels.stride;
            const bool laid = pixels.region.width > 0 && pixels.region.height > 0 && std::in_range<int>(stride) && stride >= row && stride % bpp == 0U
                              && bytes.size() == stride * static_cast<std::size_t>(pixels.region.height);
            return values::require(pixels.pixel_size == bpp, values::Rhino_error::mismatched).and_then([laid] { return values::require(laid, values::Rhino_error::invalid); }).transform([&] {
                return Drawing{Bitmap{
                    .pixels = bytes | std::ranges::to<std::vector>(),
                    .format = format,
                    .width = pixels.region.width,
                    .height = pixels.region.height,
                    .row_stride = static_cast<int>(stride),
                    .bottom_up = pixels.bottom_up
                }};
            });
        },
        values::elements_of(static_cast<const std::byte*>(pixels.data), pixels.length),
        display_format(pixels.format));
}

auto draw_bitmap(Bitmap& bitmap, CRhinoDisplayPipeline& pipeline, const rhino_region& destination, auto&& render) -> std::expected<void, values::Rhino_error> {
    return values::require(destination.width > 0 && destination.height > 0, values::Rhino_error::invalid)
        .and_then([&] {
            return values::require(
                std::in_range<int>(std::int64_t{destination.x} + destination.width) && std::in_range<int>(std::int64_t{destination.y} + destination.height), values::Rhino_error::out_of_range);
        })
        .and_then([&] { return values::present(pipeline.Engine(), values::Rhino_error::declined); })
        .and_then([&](CRhinoDisplayEngine& engine) {
            const auto pixels = std::span{bitmap.pixels};
            const std::size_t pixel = bytes_per_pixel(bitmap.format);
            const auto paint = [&](rhino_region source, rhino_region target, CRhinoCacheHandle& cache) {
                const auto offset = static_cast<std::size_t>(source.y) * static_cast<std::size_t>(bitmap.row_stride) + static_cast<std::size_t>(source.x) * pixel;
                return values::require(
                    target.width == 0 || target.height == 0
                        || engine.DrawBitmap(
                            pixels.subspan(offset).data(), source.width, source.height, bitmap.format, target.x, target.y, target.width, target.height, bitmap.row_stride, bitmap.bottom_up, &cache),
                    values::Rhino_error::declined);
            };
            return std::invoke(std::forward<decltype(render)>(render), paint);
        });
}

auto draw(Bitmap& bitmap, CRhinoDisplayPipeline& pipeline, const rhino_region& destination) -> std::expected<void, values::Rhino_error> {
    return draw_bitmap(bitmap, pipeline, destination, [&](const auto& paint) { return paint({.x = 0, .y = 0, .width = bitmap.width, .height = bitmap.height}, destination, bitmap.cache); });
}

auto draw_framed_bitmap(Bitmap& bitmap, CRhinoDisplayPipeline& pipeline, const rhino_region& destination, int border) -> std::expected<void, values::Rhino_error> {
    const int slice = (std::min(bitmap.width, bitmap.height) - 1) / 2;
    return values::require(slice > 0, values::Rhino_error::invalid).and_then([&] {
        return draw_bitmap(bitmap, pipeline, destination, [&](const auto& paint) {
            const int edge = std::clamp(border, 0, std::min(destination.width, destination.height) / 2);
            const auto cuts = [](int start, int whole, int end) static { return std::array{std::pair{start, end}, std::pair{start + end, whole - 2 * end}, std::pair{start + whole - end, end}}; };
            const auto sources_x = cuts(0, bitmap.width, slice);
            const auto sources_y = cuts(0, bitmap.height, slice);
            const auto targets_x = cuts(destination.x, destination.width, edge);
            const auto targets_y = cuts(destination.y, destination.height, edge);
            return values::each(std::views::indices(bitmap.slices.size()), [&](std::size_t index) {
                const std::size_t column = index % targets_x.size();
                const std::size_t row = index / targets_x.size();
                const auto [source_x, source_width] = sources_x[column];
                const auto [source_y, source_height] = sources_y[bitmap.bottom_up ? sources_y.size() - 1U - row : row];
                const auto [target_x, target_width] = targets_x[column];
                const auto [target_y, target_height] = targets_y[row];
                return paint({.x = source_x, .y = source_y, .width = source_width, .height = source_height},
                    {.x = target_x, .y = target_y, .width = target_width, .height = target_height},
                    bitmap.slices[index]);
            });
        });
    });
}

// --- [OUTLINES]

auto outline_of(std::span<const rhino_path_segment> segments) -> std::expected<std::unique_ptr<CRhino2dDisplayPath, Release_path>, values::Rhino_error> {
    const auto shaped = [](const rhino_path_segment& segment) static {
        const auto points = std::span{segment.points};
        return segment.point_count >= 1U && segment.point_count <= points.size() && (!segment.starts || segment.point_count == 1U)
               && std::ranges::all_of(points.first(segment.point_count), [](const rhino_vector2d& point) static { return std::bit_cast<ON_2dPoint>(point).IsValid(); });
    };
    const auto append = [](CRhino2dDisplayPath& outline, const rhino_path_segment& segment) static {
        const auto point = [&segment](std::size_t index) { return std::bit_cast<ON_2dPoint>(std::span{segment.points}[index]); };
        const auto moved = [&] {
            start_native_figure(&outline);
            move_native_path(&outline, point(0U));
        };
        segment.starts              ? moved()
        : segment.point_count == 1U ? line_native_path(&outline, point(0U))
        : segment.point_count == 2U ? quadratic_native_path(&outline, point(0U), point(1U))
                                    : cubic_native_path(&outline, point(0U), point(1U), point(2U));
        constexpr auto skip = [] static noexcept {};
        const auto close_figure = [&outline] noexcept { close_native_figure(&outline); };
        segment.closes ? close_figure() : skip();
    };
    return values::require(!segments.empty() && segments.front().starts && std::ranges::all_of(segments, shaped), values::Rhino_error::invalid).and_then([segments, append] {
        std::unique_ptr<CRhino2dDisplayPath, Release_path> outline{create_native_path()};
        return values::require(outline != nullptr, values::Rhino_error::out_of_memory).transform([&] {
            std::ranges::for_each(segments, std::bind_front(append, std::ref(*outline)));
            return std::move(outline);
        });
    });
}

// --- [FILLS]

auto gradient_of(const rhino_path_gradient& gradient) -> std::expected<Path::Fill, values::Rhino_error> {
    return values::require(gradient.count > 0U && std::in_range<int>(gradient.count), values::Rhino_error::invalid).and_then([&gradient] {
        return values::build_from(
            [&gradient](std::span<const rhino_color> colors, std::span<const float> stops) -> std::expected<Path::Fill, values::Rhino_error> {
                const auto ramp = [&] {
                    const ON_3dPoint from{gradient.from.x, gradient.from.y, 0.0};
                    const ON_3dPoint to{gradient.to.x, gradient.to.y, 0.0};
                    const bool valid = from.IsValid() && to.IsValid() && from != to && std::isfinite(gradient.repeat)
                                       && std::ranges::all_of(stops, [](float stop) static { return std::isfinite(stop); }) && std::ranges::is_sorted(stops);
                    return values::require(valid, values::Rhino_error::invalid).transform([&] {
                        return Path::Fill{Path::Gradient{
                            .colors = colors | std::views::transform([](rhino_color color) static { return std::bit_cast<std::int32_t>(color.argb); }) | std::ranges::to<std::vector>(),
                            .stops = stops | std::views::transform([](float stop) static { return static_cast<double>(stop); }) | std::ranges::to<std::vector>(),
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
    const bool bgra = bitmap.format == CRhinoDisplayEngine::PixelFormat::BGRA8;
    const rhino_pixels source{
        .data = bitmap.pixels.data(),
        .length = bitmap.pixels.size(),
        .stride = static_cast<std::size_t>(bitmap.row_stride),
        .region = {.x = 0, .y = 0, .width = bitmap.width, .height = bitmap.height},
        .format = bgra ? rhino_pixel_format_bgra8 : rhino_pixel_format_rgba8,
        .pixel_size = sizeof(std::uint32_t),
        .bottom_up = bitmap.bottom_up,
        .reserved = {}
    };
    return values::require(bgra || bitmap.format == CRhinoDisplayEngine::PixelFormat::RGBA8, values::Rhino_error::unsupported).and_then([&] {
        auto image = std::make_unique<CRhinoDib>(bitmap.width, bitmap.height, static_cast<int>(source.pixel_size * CHAR_BIT));
        return values::writable_dib_pixels(*image)
            .and_then([&source, bgra](const rhino_pixels& target) {
                return values::build_from(
                    [bgra](auto to, auto from) {
                        const auto row_copy = bgra ? +[](std::span<const std::byte> input, std::span<std::byte> output) static { std::ranges::copy(input, output.begin()); }
                                                   : +[](std::span<const std::byte> input, std::span<std::byte> output) static {
                                                         constexpr auto pixel = sizeof(std::uint32_t);
                                                         std::ranges::for_each(std::views::indices(input.size() / pixel), [&](std::size_t index) {
                                                             const auto offset = index * pixel;
                                                             const auto rgba = input.subspan(offset, pixel);
                                                             std::ranges::copy(std::array{rgba[2], rgba[1], rgba[0], rgba[3]}, output.subspan(offset, pixel).begin());
                                                         });
                                                     };
                        std::ranges::for_each(std::views::zip(from, to), [row_copy](const auto& row) { std::apply(row_copy, row); });
                    },
                    values::rows_of(target),
                    values::rows_of(source));
            })
            .transform([&image] { return std::move(image); });
    });
}

auto texture_of(decltype(Displays::drawings)& drawings, const rhino_path_texture& texture) -> std::expected<Path::Fill, values::Rhino_error> {
    return values::require(texture.opacity >= 0.0F && texture.opacity <= 1.0F, values::Rhino_error::out_of_range).and_then([&] {
        return values::build_from([&texture](std::unique_ptr<CRhinoDib> image,
                                      const ON_Xform& placement) { return Path::Fill{Path::Texture{.image = std::move(image), .placement = placement, .opacity = texture.opacity}}; },
            drawings.find(texture.bitmap)
                .and_then([](const std::shared_ptr<Drawing>& found) static {
                    return found->visit(values::Overloaded{
                        [](Bitmap& bitmap) static -> std::expected<std::reference_wrapper<Bitmap>, values::Rhino_error> { return bitmap; },
                        [](const Path&) static -> std::expected<std::reference_wrapper<Bitmap>, values::Rhino_error> { return std::unexpected{values::Rhino_error::missing}; }
                    });
                })
                .and_then(image_of),
            values::check(std::bit_cast<ON_Xform>(texture.placement)));
    });
}

auto fill_of(decltype(Displays::drawings)& drawings, const rhino_path_fill& fill) -> std::expected<Path::Fill, values::Rhino_error> {
    return values::visit_enumerator(fill.kind,
        values::Overloaded{
            [](magic_enum::enum_constant<rhino_path_fill_kind_none>) static -> std::expected<Path::Fill, values::Rhino_error> { return {}; },
            [&fill](magic_enum::enum_constant<rhino_path_fill_kind_color>) -> std::expected<Path::Fill, values::Rhino_error> { return Path::Fill{fill.data.color}; },
            [&fill](magic_enum::enum_constant<rhino_path_fill_kind_gradient>) -> std::expected<Path::Fill, values::Rhino_error> { return gradient_of(fill.data.gradient); },
            [&](magic_enum::enum_constant<rhino_path_fill_kind_texture>) -> std::expected<Path::Fill, values::Rhino_error> { return texture_of(drawings, fill.data.texture); }
        });
}

// --- [PATHS]

auto path_of(decltype(Displays::drawings)& drawings, const rhino_path_drawing& path) -> std::expected<Drawing, values::Rhino_error> {
    return values::require(path.fill.kind != rhino_path_fill_kind_none || path.stroke != nullptr, values::Rhino_error::invalid).and_then([&] {
        return values::build_from(
            [](std::unique_ptr<CRhino2dDisplayPath, Release_path> outline, std::optional<std::unique_ptr<CRhinoDisplayPen, Release_pen>> pen, Path::Fill fill) static {
                return Drawing{Path{.outline = std::move(outline), .stroke = std::move(pen).transform([](auto held) static { return Path::Stroke{.pen = std::move(held)}; }), .fill = std::move(fill)}};
            },
            values::elements_of(path.segments, path.count).and_then(outline_of),
            values::decode_optional(values::borrowed(path.stroke), make_pen),
            fill_of(drawings, path.fill));
    });
}

auto draw(Path& path, CRhinoDisplayPipeline& pipeline, const rhino_region& destination) -> std::expected<void, values::Rhino_error> {
    const ON_Xform2d placed = ON_Xform2d::TranslationTransformation(destination.x, destination.y);
    return values::present(pipeline.Engine(), values::Rhino_error::declined).transform([&](CRhinoDisplayEngine& engine) {
        path.fill.visit(values::Overloaded{
            [](std::monostate) static {},
            [&](rhino_color color) { fill_native_path(&pipeline, path.outline.get(), std::bit_cast<std::int32_t>(color.argb), true, &placed, &path.fill_cache); },
            [&](const Path::Gradient& gradient) {
                shade_native_path(&pipeline,
                    path.outline.get(),
                    static_cast<int>(gradient.colors.size()),
                    gradient.colors.data(),
                    gradient.stops.data(),
                    gradient.from,
                    gradient.to,
                    gradient.linear,
                    gradient.repeat,
                    true,
                    &placed,
                    &path.fill_cache);
            },
            [&](const Path::Texture& texture) { engine.Fill2dDisplayPath(*path.outline, *texture.image, texture.opacity, placed.ToXform() * texture.placement, &placed); }
        });
        std::ranges::for_each(path.stroke, [&](Path::Stroke& stroke) { engine.Draw2dDisplayPath(*path.outline, *stroke.pen, &placed, &stroke.cache); });
    });
}

// --- [PREVIEWS]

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

auto draw_preview(CRhinoDisplayPipeline& target, const rhino_preview& preview, const auto& analysis, auto draw) -> std::expected<void, values::Rhino_error> {
    const ON_Color tint = values::color_of(preview.color);
    return values::build_from(
        [&](const ON_Geometry& subject, const ON_MeshParameters& meshing) {
            return values::present(ON_Mesh::Cast(&subject), values::Rhino_error::unsupported)
                .transform([&](const ON_Mesh& mesh) { std::invoke(draw, target, &mesh, analysis, tint, nullptr); })
                .or_else([&](values::Rhino_error) {
                    return values::present(ON_Brep::Cast(&subject), values::Rhino_error::unsupported).transform([&](const ON_Brep& brep) {
                        std::invoke(draw, target, &brep, analysis, meshing, tint, nullptr);
                    });
                });
        },
        values::as<ON_Geometry>(preview.geometry),
        values::mesh_parameters_of(values::borrowed(preview.mesh_parameters)));
}

auto outlined(const rhino_object& object) -> std::expected<std::reference_wrapper<const CRhinoObject>, values::Rhino_error> {
    return values::all(values::require_main_thread(), values::require(!ON_UuidIsNil(std::bit_cast<ON_UUID>(object.id)), values::Rhino_error::invalid)).and_then([&object] {
        return values::object_of(object);
    });
}

}

// --- [DRAWINGS]

auto add_drawing(Displays& displays, const rhino_drawing& drawing) -> std::expected<rhino_handle, values::Rhino_error> {
    return displays.drawings.add([&](rhino_handle) {
        return values::visit_enumerator(drawing.kind,
            values::Overloaded{
                [&](magic_enum::enum_constant<rhino_drawing_kind_bitmap>) -> std::expected<Drawing, values::Rhino_error> { return bitmap_of(drawing.data.bitmap); },
                [&](magic_enum::enum_constant<rhino_drawing_kind_path>) -> std::expected<Drawing, values::Rhino_error> { return path_of(displays.drawings, drawing.data.path); }
            })
            .transform([](Drawing held) static { return std::shared_ptr<Drawing>{new Drawing{std::move(held)}, values::Release_on_main_thread<Drawing>{}}; });
    });
}

auto draw(Displays& displays, CRhinoDisplayPipeline& pipeline, rhino_handle drawing, const rhino_region& destination) -> std::expected<void, values::Rhino_error> {
    return displays.drawings.find(drawing).and_then([&](const std::shared_ptr<Drawing>& found) { return draw(*found, pipeline, destination); });
}

auto draw(Drawing& drawing, CRhinoDisplayPipeline& pipeline, const rhino_region& destination) -> std::expected<void, values::Rhino_error> {
    return drawing.visit([&](auto& held) { return draw(held, pipeline, destination); });
}

auto draw_framed(Drawing& drawing, CRhinoDisplayPipeline& pipeline, const rhino_region& destination, int border) -> std::expected<void, values::Rhino_error> {
    return drawing.visit(values::Overloaded{
        [&](Bitmap& bitmap) { return draw_framed_bitmap(bitmap, pipeline, destination, border); },
        [](const Path&) -> std::expected<void, values::Rhino_error> { return std::unexpected{values::Rhino_error::mismatched}; }
    });
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rhino_status rhino_preview_draw(void* pipeline, const rhino_preview* preview) noexcept {
    return values::boundary(
        [](CRhinoDisplayPipeline& target, const rhino_preview& described) static {
            return values::visit_enumerator(described.kind,
                values::Overloaded{
                    [&](magic_enum::enum_constant<rhino_preview_kind_zebra>) -> std::expected<void, values::Rhino_error> {
                        return draw_preview(
                            target, described, zebra_of(described.data.zebra), [](CRhinoDisplayPipeline& host, const auto&... arguments) static { host.DrawZebraPreview(arguments...); });
                    },
                    [&](magic_enum::enum_constant<rhino_preview_kind_curvature>) -> std::expected<void, values::Rhino_error> {
                        return curvature_of(described.data.curvature).and_then([&](const CRhinoCurvatureAnalysisSettings& curvature) {
                            return draw_preview(target, described, curvature, [](CRhinoDisplayPipeline& host, const auto&... arguments) static { host.DrawCurvaturePreview(arguments...); });
                        });
                    },
                    [&](magic_enum::enum_constant<rhino_preview_kind_draft_angle>) -> std::expected<void, values::Rhino_error> {
                        return draw_preview(target, described, draft_angle_of(described.data.draft_angle), [](CRhinoDisplayPipeline& host, const auto&... arguments) static {
                            host.DrawDraftAnglePreview(arguments...);
                        });
                    },
                    [&](magic_enum::enum_constant<rhino_preview_kind_silhouette>) -> std::expected<void, values::Rhino_error> {
                        const rhino_silhouette_preview& settings = described.data.silhouette;
                        return outlined(described.object).and_then([&](const CRhinoObject& object) {
                            return values::require(target.DrawSilhouette(&object, settings.thickness, values::color_of(described.color), settings.pattern), values::Rhino_error::declined);
                        });
                    },
                    [&](magic_enum::enum_constant<rhino_preview_kind_technical_wires>) -> std::expected<void, values::Rhino_error> {
                        const rhino_technical_preview& settings = described.data.technical_wires;
                        return outlined(described.object).and_then([&](const CRhinoObject& object) {
                            return values::present(target.Engine(), values::Rhino_error::declined).transform([&](CRhinoDisplayEngine& engine) {
                                engine.DrawTechnicalWires(object, values::color_of(described.color), settings.border, settings.silhouette, settings.crease);
                            });
                        });
                    }
                });
        },
        values::borrowed(static_cast<CRhinoDisplayPipeline*>(pipeline)),
        values::borrowed(preview));
}

}
