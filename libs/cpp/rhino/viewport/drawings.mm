#include "rhino/viewport/drawings.h"

#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <climits>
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

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"
#include "rhino/viewport/state.hpp"

extern "C" auto create_native_path() noexcept -> CRhino2dDisplayPath* _Nonnull asm("_CRhino2dDisplayPath_New");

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

auto bitmap_of(const rasm_rhino_pixels& pixels) -> std::expected<Drawing, values::Rhino_error> {
    return values::build_from(
        [&pixels](std::span<const std::byte> bytes, CRhinoDisplayEngine::PixelFormat format) -> std::expected<Drawing, values::Rhino_error> {
            const std::size_t bpp = bytes_per_pixel(format);
            const std::size_t rows = pixels.region.height > 0 ? static_cast<std::size_t>(pixels.region.height) : 0U;
            const std::size_t stride = pixels.stride;
            const bool laid = pixels.region.width > 0 && rows != 0U && bytes.size() == stride * rows && stride % bpp == 0U && stride >= static_cast<std::size_t>(pixels.region.width) * bpp
                              && std::in_range<int>(stride);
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
        values::enumerator_of(static_cast<CRhinoDisplayEngine::PixelFormat>(pixels.format)));
}

auto draw(Bitmap& bitmap, CRhinoDisplayPipeline& pipeline, const rasm_rhino_region& destination) -> std::expected<void, values::Rhino_error> {
    return values::require(destination.width > 0 && destination.height > 0, values::Rhino_error::invalid)
        .and_then([&] { return values::present(pipeline.Engine(), values::Rhino_error::declined); })
        .and_then([&](CRhinoDisplayEngine& engine) {
            return values::require(engine.DrawBitmap(bitmap.pixels.data(),
                                       bitmap.width,
                                       bitmap.height,
                                       bitmap.format,
                                       destination.x,
                                       destination.y,
                                       destination.width,
                                       destination.height,
                                       bitmap.row_stride,
                                       bitmap.bottom_up,
                                       &bitmap.cache),
                values::Rhino_error::declined);
        });
}

auto framed(Bitmap& bitmap, CRhinoDisplayPipeline& pipeline, const rasm_rhino_region& destination, int border) -> std::expected<void, values::Rhino_error> {
    const int slice = (std::min(bitmap.width, bitmap.height) - 1) / 2;
    const int edge = std::clamp(border, 0, std::min(destination.width, destination.height) / 2);
    const auto cuts = [](int start, int whole, int end) { return std::array{std::array{start, end}, std::array{start + end, whole - (2 * end)}, std::array{start + whole - end, end}}; };
    const auto sources_x = cuts(0, bitmap.width, slice);
    const auto sources_y = cuts(0, bitmap.height, slice);
    const auto targets_x = cuts(destination.x, destination.width, edge);
    const auto targets_y = cuts(destination.y, destination.height, edge);
    const std::size_t pixel = [&bitmap] -> std::size_t {
        switch (bitmap.format) {
        case CRhinoDisplayEngine::PixelFormat::RGBA32F:
            return 16U;
        case CRhinoDisplayEngine::PixelFormat::RGBA16F:
            return 8U;
        case CRhinoDisplayEngine::PixelFormat::RGBA8:
        case CRhinoDisplayEngine::PixelFormat::BGRA8:
            return 4U;
        }
        __builtin_verbose_trap("viewport", "pixel format outside CRhinoDisplayEngine::PixelFormat");
    }();
    return values::require(slice > 0 && destination.width > 0 && destination.height > 0, values::Rhino_error::invalid)
        .and_then([&] { return values::present(pipeline.Engine(), values::Rhino_error::declined); })
        .and_then([&](CRhinoDisplayEngine& engine) {
            return values::require(std::ranges::all_of(std::views::indices(bitmap.slices.size()),
                                       [&](std::size_t index) {
                                           const std::size_t column = index % 3U;
                                           const std::size_t row = index / 3U;
                                           const auto [source_x, source_width] = sources_x[column];
                                           const auto [source_y, source_height] = sources_y[bitmap.bottom_up ? 2U - row : row];
                                           const auto [target_x, target_width] = targets_x[column];
                                           const auto [target_y, target_height] = targets_y[row];
                                           const std::size_t offset = (static_cast<std::size_t>(source_y) * static_cast<std::size_t>(bitmap.row_stride)) + (static_cast<std::size_t>(source_x) * pixel);
                                           return target_width <= 0 || target_height <= 0
                                                  || engine.DrawBitmap(std::span{bitmap.pixels}.subspan(offset).data(),
                                                      source_width,
                                                      source_height,
                                                      bitmap.format,
                                                      target_x,
                                                      target_y,
                                                      target_width,
                                                      target_height,
                                                      bitmap.row_stride,
                                                      bitmap.bottom_up,
                                                      &bitmap.slices[index]);
                                       }),
                values::Rhino_error::declined);
        });
}

// --- [OUTLINES]

constexpr auto corner = [](const rasm_rhino_path_segment& segment, std::size_t index) static { return std::bit_cast<ON_2dPoint>(std::span{segment.points}[index]); };

constexpr auto opens = +[](CRhino2dDisplayPath& outline, const rasm_rhino_path_segment& segment) static {
    start_native_figure(&outline);
    move_native_path(&outline, corner(segment, 0U));
};

constexpr auto extensions = std::to_array<decltype(opens)>(
    {[](CRhino2dDisplayPath& outline, const rasm_rhino_path_segment& segment) static { line_native_path(&outline, corner(segment, 0U)); },
        [](CRhino2dDisplayPath& outline, const rasm_rhino_path_segment& segment) static { quadratic_native_path(&outline, corner(segment, 0U), corner(segment, 1U)); },
        [](CRhino2dDisplayPath& outline, const rasm_rhino_path_segment& segment) static { cubic_native_path(&outline, corner(segment, 0U), corner(segment, 1U), corner(segment, 2U)); }});

constexpr auto closings = std::to_array<decltype(opens)>(
    {[](CRhino2dDisplayPath&, const rasm_rhino_path_segment&) static {}, [](CRhino2dDisplayPath& outline, const rasm_rhino_path_segment&) static { close_native_figure(&outline); }});

auto outline_of(std::span<const rasm_rhino_path_segment> segments) -> std::expected<std::unique_ptr<CRhino2dDisplayPath, Release_path>, values::Rhino_error> {
    const auto shaped = [](const rasm_rhino_path_segment& segment) static {
        return segment.point_count >= 1U && segment.point_count <= extensions.size() && (!segment.starts || segment.point_count == 1U);
    };
    const auto append = [](CRhino2dDisplayPath& outline, const rasm_rhino_path_segment& segment) static {
        std::ranges::for_each(std::array{segment.starts ? opens : extensions[segment.point_count - 1U], closings[segment.closes ? 1U : 0U]}, [&](auto step) { step(outline, segment); });
    };
    return values::require(!segments.empty() && segments.front().starts && std::ranges::all_of(segments, shaped), values::Rhino_error::invalid).transform([segments, append] {
        std::unique_ptr<CRhino2dDisplayPath, Release_path> outline{create_native_path()};
        std::ranges::for_each(segments, std::bind_front(append, std::ref(*outline)));
        return outline;
    });
}

// --- [FILLS]

auto gradient_of(const rasm_rhino_path_gradient& gradient) -> std::expected<Path::Fill, values::Rhino_error> {
    return values::require(std::in_range<int>(gradient.count), values::Rhino_error::invalid).and_then([&gradient] {
        return values::build_from(
            [&gradient](std::span<const rasm_rhino_color> colors, std::span<const float> stops) {
                return Path::Fill{Path::Gradient{
                    .colors = colors | std::views::transform([](rasm_rhino_color color) static { return std::bit_cast<std::int32_t>(color.argb); }) | std::ranges::to<std::vector>(),
                    .stops = stops | std::views::transform([](float stop) static { return static_cast<double>(stop); }) | std::ranges::to<std::vector>(),
                    .from = ON_3dPoint{gradient.from.x, gradient.from.y, 0.0},
                    .to = ON_3dPoint{gradient.to.x, gradient.to.y, 0.0},
                    .repeat = gradient.repeat,
                    .linear = !gradient.radial
                }};
            },
            values::elements_of(gradient.colors, gradient.count),
            values::elements_of(gradient.stops, gradient.count));
    });
}

auto image_of(Bitmap& bitmap) -> std::expected<std::unique_ptr<CRhinoDib>, values::Rhino_error> {
    const rasm_rhino_pixels source{
        .data = bitmap.pixels.data(),
        .length = bitmap.pixels.size(),
        .stride = static_cast<std::size_t>(bitmap.row_stride),
        .region = {.x = 0, .y = 0, .width = bitmap.width, .height = bitmap.height},
        .format = std::to_underlying(bitmap.format),
        .pixel_size = sizeof(std::uint32_t),
        .bottom_up = bitmap.bottom_up,
        .reserved = {}
    };
    return values::require(bitmap.format == CRhinoDisplayEngine::PixelFormat::BGRA8, values::Rhino_error::unsupported).and_then([&] {
        auto image = std::make_unique<CRhinoDib>(bitmap.width, bitmap.height, static_cast<int>(source.pixel_size * CHAR_BIT));
        return values::pixels_of(*image)
            .and_then([&source](const rasm_rhino_pixels& target) {
                return values::build_from(
                    [](auto to, auto from) { std::ranges::for_each(std::views::zip(from, to), [](const auto& rows) static { std::ranges::copy(std::get<0>(rows), std::get<1>(rows).begin()); }); },
                    values::rows_of(target),
                    values::rows_of(source));
            })
            .transform([&image] { return std::move(image); });
    });
}

auto texture_of(decltype(State::drawings)& drawings, const rasm_rhino_path_texture& texture) -> std::expected<Path::Fill, values::Rhino_error> {
    return values::build_from(
        [&texture](std::unique_ptr<CRhinoDib> image, const ON_Xform& placement) { return Path::Fill{Path::Texture{.image = std::move(image), .placement = placement, .opacity = texture.opacity}}; },
        drawings.find(texture.bitmap)
            .and_then([](Drawing& found) static {
                return found.visit(values::Overloaded{
                    [](Bitmap& bitmap) static -> std::expected<std::reference_wrapper<Bitmap>, values::Rhino_error> { return bitmap; },
                    [](const Path&) static -> std::expected<std::reference_wrapper<Bitmap>, values::Rhino_error> { return std::unexpected{values::Rhino_error::missing}; }
                });
            })
            .and_then(image_of),
        values::check(std::bit_cast<ON_Xform>(texture.placement)));
}

auto fill_of(decltype(State::drawings)& drawings, const rasm_rhino_path_fill& fill) -> std::expected<Path::Fill, values::Rhino_error> {
    return values::visit_enumerator(fill.kind,
        values::Overloaded{
            [](magic_enum::enum_constant<rasm_rhino_path_fill_kind_none>) static -> std::expected<Path::Fill, values::Rhino_error> { return {}; },
            [&fill](magic_enum::enum_constant<rasm_rhino_path_fill_kind_color>) -> std::expected<Path::Fill, values::Rhino_error> {
                return Path::Fill{Path::Color{.argb = std::bit_cast<std::int32_t>(fill.data.color.argb)}};
            },
            [&fill](magic_enum::enum_constant<rasm_rhino_path_fill_kind_gradient>) -> std::expected<Path::Fill, values::Rhino_error> { return gradient_of(fill.data.gradient); },
            [&](magic_enum::enum_constant<rasm_rhino_path_fill_kind_texture>) -> std::expected<Path::Fill, values::Rhino_error> { return texture_of(drawings, fill.data.texture); }
        });
}

// --- [PATHS]

auto path_of(decltype(State::drawings)& drawings, const rasm_rhino_path_drawing& path) -> std::expected<Drawing, values::Rhino_error> {
    return values::require(path.fill.kind != rasm_rhino_path_fill_kind_none || path.stroke != nullptr, values::Rhino_error::invalid).and_then([&] {
        return values::build_from(
            [](std::unique_ptr<CRhino2dDisplayPath, Release_path> outline, std::optional<std::unique_ptr<CRhinoDisplayPen, Release_pen>> pen, Path::Fill fill) static {
                return Drawing{Path{
                    .outline = std::move(outline),
                    .stroke = std::move(pen).transform([](std::unique_ptr<CRhinoDisplayPen, Release_pen> held) static { return Path::Stroke{.pen = std::move(held)}; }),
                    .fill = std::move(fill)
                }};
            },
            values::elements_of(path.segments, path.count).and_then(outline_of),
            values::decode_optional(values::borrowed(path.stroke), make_pen),
            fill_of(drawings, path.fill));
    });
}

auto draw(Path& path, CRhinoDisplayPipeline& pipeline, const rasm_rhino_region& destination) -> std::expected<void, values::Rhino_error> {
    const ON_Xform2d placed = ON_Xform2d::TranslationTransformation(destination.x, destination.y);
    return values::present(pipeline.Engine(), values::Rhino_error::declined).transform([&](CRhinoDisplayEngine& engine) {
        path.fill.visit(values::Overloaded{
            [](std::monostate) static {},
            [&](Path::Color& color) { fill_native_path(&pipeline, path.outline.get(), color.argb, true, &placed, &color.cache); },
            [&](Path::Gradient& gradient) {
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
                    &gradient.cache);
            },
            [&](const Path::Texture& texture) { engine.Fill2dDisplayPath(*path.outline, *texture.image, texture.opacity, placed.ToXform() * texture.placement, &placed); }
        });
        std::ranges::for_each(path.stroke, [&](Path::Stroke& stroke) { engine.Draw2dDisplayPath(*path.outline, *stroke.pen, &placed, &stroke.cache); });
    });
}

// --- [PREVIEWS]

auto zebra_of(const rasm_rhino_zebra_preview& settings) -> std::expected<CRhinoZebraAnalysisSettings, values::Rhino_error> {
    CRhinoZebraAnalysisSettings zebra = CRhinoZebraAnalysisSettings::Default;
    zebra.m_stripe_direction = settings.vertical ? BYTE{1} : BYTE{0};
    zebra.m_show_isoparms = settings.isocurves ? BYTE{1} : BYTE{0};
    zebra.m_stripe_color = values::color_of(settings.stripe);
    zebra.m_stripe_thickness = settings.thickness;
    zebra.Validate();
    return zebra;
}

auto curvature_of(const rasm_rhino_curvature_preview& settings) -> std::expected<CRhinoCurvatureAnalysisSettings, values::Rhino_error> {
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

auto draft_angle_of(const rasm_rhino_draft_angle_preview& settings) -> std::expected<CRhinoDraftAngleAnalysisSettings, values::Rhino_error> {
    CRhinoDraftAngleAnalysisSettings draft = CRhinoDraftAngleAnalysisSettings::Default;
    draft.SetAngleRangeDegrees(std::bit_cast<ON_Interval>(settings.degrees));
    draft.m_up = std::bit_cast<ON_3dVector>(settings.up);
    draft.m_show_isoparms = settings.isocurves;
    draft.Validate();
    return draft;
}

template <typename Analysis>
auto draw_preview(CRhinoDisplayPipeline& target, const rasm_rhino_preview& preview, const std::expected<Analysis, values::Rhino_error>& analysis, auto draw)
    -> std::expected<void, values::Rhino_error> {
    const ON_Color tint = values::color_of(preview.color);
    return values::build_from(
        [&](const ON_Geometry& subject, const Analysis& settings, const ON_MeshParameters& meshing) {
            return values::present(ON_Mesh::Cast(&subject), values::Rhino_error::unsupported)
                .transform([&](const ON_Mesh& mesh) { std::invoke(draw, target, &mesh, settings, tint, nullptr); })
                .or_else([&](values::Rhino_error) {
                    return values::present(ON_Brep::Cast(&subject), values::Rhino_error::unsupported).transform([&](const ON_Brep& brep) {
                        std::invoke(draw, target, &brep, settings, meshing, tint, nullptr);
                    });
                });
        },
        values::as<ON_Geometry>(preview.geometry),
        analysis,
        values::mesh_parameters_of(preview.mesh_parameters));
}

auto outlined(const rasm_rhino_object& object) -> std::expected<std::reference_wrapper<const CRhinoObject>, values::Rhino_error> {
    return values::require(!ON_UuidIsNil(std::bit_cast<ON_UUID>(object.id)), values::Rhino_error::invalid).and_then([&object] { return values::object_of(object); });
}

}

// --- [DRAWINGS]

auto add_drawing(State& state, const rasm_rhino_drawing& drawing) -> std::expected<rasm_rhino_handle, values::Rhino_error> {
    return state.drawings.add([&](rasm_rhino_handle) {
        return values::visit_enumerator(drawing.kind,
            values::Overloaded{
                [&](magic_enum::enum_constant<rasm_rhino_drawing_kind_bitmap>) -> std::expected<Drawing, values::Rhino_error> { return bitmap_of(drawing.data.bitmap); },
                [&](magic_enum::enum_constant<rasm_rhino_drawing_kind_path>) -> std::expected<Drawing, values::Rhino_error> { return path_of(state.drawings, drawing.data.path); }
            });
    });
}

auto draw(State& state, CRhinoDisplayPipeline& pipeline, rasm_rhino_handle drawing, const rasm_rhino_region& destination) -> std::expected<void, values::Rhino_error> {
    return state.drawings.find(drawing).and_then([&](Drawing& found) { return found.visit([&](auto& held) { return draw(held, pipeline, destination); }); });
}

auto draw_framed(State& state, CRhinoDisplayPipeline& pipeline, rasm_rhino_handle drawing, const rasm_rhino_region& destination, int border) -> std::expected<void, values::Rhino_error> {
    return state.drawings.find(drawing).and_then([&](Drawing& found) {
        return found.visit(values::Overloaded{
            [&](Bitmap& bitmap) { return framed(bitmap, pipeline, destination, border); },
            [](const Path&) -> std::expected<void, values::Rhino_error> { return std::unexpected{values::Rhino_error::mismatched}; }
        });
    });
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_preview_draw(void* pipeline, const rasm_rhino_preview* preview) noexcept {
    return values::boundary(
        [](CRhinoDisplayPipeline& target, const rasm_rhino_preview& described) static {
            return values::visit_enumerator(described.kind,
                values::Overloaded{
                    [&](magic_enum::enum_constant<rasm_rhino_preview_kind_zebra>) -> std::expected<void, values::Rhino_error> {
                        return draw_preview(
                            target, described, zebra_of(described.data.zebra), [](CRhinoDisplayPipeline& host, const auto&... arguments) static { host.DrawZebraPreview(arguments...); });
                    },
                    [&](magic_enum::enum_constant<rasm_rhino_preview_kind_curvature>) -> std::expected<void, values::Rhino_error> {
                        return draw_preview(
                            target, described, curvature_of(described.data.curvature), [](CRhinoDisplayPipeline& host, const auto&... arguments) static { host.DrawCurvaturePreview(arguments...); });
                    },
                    [&](magic_enum::enum_constant<rasm_rhino_preview_kind_draft_angle>) -> std::expected<void, values::Rhino_error> {
                        return draw_preview(target, described, draft_angle_of(described.data.draft_angle), [](CRhinoDisplayPipeline& host, const auto&... arguments) static {
                            host.DrawDraftAnglePreview(arguments...);
                        });
                    },
                    [&](magic_enum::enum_constant<rasm_rhino_preview_kind_silhouette>) -> std::expected<void, values::Rhino_error> {
                        const rasm_rhino_silhouette_preview& settings = described.data.silhouette;
                        return outlined(described.object).and_then([&](const CRhinoObject& object) {
                            return values::require(target.DrawSilhouette(&object, settings.thickness, values::color_of(described.color), settings.pattern), values::Rhino_error::declined);
                        });
                    },
                    [&](magic_enum::enum_constant<rasm_rhino_preview_kind_technical_wires>) -> std::expected<void, values::Rhino_error> {
                        const rasm_rhino_technical_preview& settings = described.data.technical_wires;
                        return values::build_from(
                            [&](const CRhinoObject& object, CRhinoDisplayEngine& engine) {
                                engine.DrawTechnicalWires(object, values::color_of(described.color), settings.border, settings.silhouette, settings.crease);
                            },
                            outlined(described.object),
                            values::present(target.Engine(), values::Rhino_error::declined));
                    }
                });
        },
        values::borrowed(static_cast<CRhinoDisplayPipeline*>(pipeline)),
        values::borrowed(preview));
}

}
