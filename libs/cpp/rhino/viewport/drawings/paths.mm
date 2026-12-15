#include "rhino/viewport/drawings/paths.h"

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
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/records.h"
#include "rhino/viewport/drawings/pens.hpp"
#include "rhino/viewport/state.hpp"

extern "C" auto create_native_path() -> CRhino2dDisplayPath* _Nonnull asm("_CRhino2dDisplayPath_New");

extern "C" auto destroy_native_path(CRhino2dDisplayPath* _Nonnull path) noexcept -> void asm("_CRhino2dDisplayPath_Delete");

extern "C" auto start_native_figure(CRhino2dDisplayPath* _Nonnull path) -> void asm("_CRhino2dDisplayPath_StartFigure");

extern "C" auto close_native_figure(CRhino2dDisplayPath* _Nonnull path) -> void asm("_CRhino2dDisplayPath_CloseFigure");

extern "C" auto move_native_path(CRhino2dDisplayPath* _Nonnull path, ON_2dPoint point) -> void asm("_CRhino2dDisplayPath_MoveTo");

extern "C" auto line_native_path(CRhino2dDisplayPath* _Nonnull path, ON_2dPoint end) -> void asm("_CRhino2dDisplayPath_LineTo");

extern "C" auto quadratic_native_path(CRhino2dDisplayPath* _Nonnull path, ON_2dPoint control, ON_2dPoint end) -> void asm("_CRhino2dDisplayPath_QuadraticBezierTo");

extern "C" auto cubic_native_path(CRhino2dDisplayPath* _Nonnull path, ON_2dPoint control1, ON_2dPoint control2, ON_2dPoint end) -> void asm("_CRhino2dDisplayPath_CubicBezierTo");

extern "C" auto fill_native_path(
    CRhinoDisplayPipeline* _Nonnull pipeline, const CRhino2dDisplayPath* _Nonnull path, std::int32_t argb, bool has_transform, const ON_Xform2d* _Nonnull transform, CRhinoCacheHandle* _Nullable cache)
    -> void asm("_CRhinoDisplayPipeline_Fill2dDisplayPath");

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
    CRhinoCacheHandle* _Nullable cache) -> void asm("_CRhinoDisplayPipeline_Fill2dDisplayPathGradient");

namespace rhino::viewport {

// --- [SERVICES] ------------------------------------------------------------------------

auto Release_path::operator()(CRhino2dDisplayPath* _Nonnull path) noexcept -> void { destroy_native_path(path); }

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

// --- [OUTLINES]

constexpr auto corner = [](const rasm_rhino_path_segment& segment, std::size_t index) static { return std::bit_cast<ON_2dPoint>(segment.points[index]); };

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
        drawings.find(texture.bitmap).and_then([](Drawing& found) static { return values::present(std::get_if<Bitmap>(&found), values::Rhino_error::missing); }).and_then(image_of),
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

}
