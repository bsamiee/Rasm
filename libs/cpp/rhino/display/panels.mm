#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <ranges>
#include <span>
#include <string_view>
#include <tuple>
#include <variant>

#include "rhino/display/display.h"
#include "rhino/display/drawing.h"
#include "rhino/display/drawing.hpp"
#include "rhino/display/state.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::display {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Band {
    int source;
    int source_size;
    int destination;
    int destination_size;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto pixels_of(const ON_4fRect& rectangle) -> ON_4iRect {
    const auto pixel = [](float coordinate) { return static_cast<int>(std::lround(coordinate)); };
    return {pixel(rectangle.left), pixel(rectangle.top), pixel(rectangle.right), pixel(rectangle.bottom)};
}

auto draw_rounded(CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, float corner, const Look& look, const ON_Color& fill_color) -> void {
    const float dpi = pipeline.DpiScale();
    const float width = static_cast<float>(look.width) * dpi;
    const float halo_width = static_cast<float>(look.halo_width) * dpi;
    const float radius = std::max(0.0F, std::min(corner, std::min(rectangle.Width(), rectangle.Height()) * 0.5F));
    const ON_Color halo = faded(look.halo, look.opacity);
    const ON_Color stroke = faded(look.stroke, look.opacity);
    const bool stroked = visible(stroke) && width > 0.0F;
    if (visible(halo) && halo_width > 0.0F) {
        pipeline.DrawRoundedRectangle(rectangle.CenterPoint(), rectangle.Width(), rectangle.Height(), radius, halo, width + (2.0F * halo_width), ON_Color::UnsetColor);
    }
    if (stroked || visible(fill_color)) {
        pipeline.DrawRoundedRectangle(rectangle.CenterPoint(), rectangle.Width(), rectangle.Height(), radius, stroke, stroked ? width : 0.0F, visible(fill_color) ? fill_color : ON_Color::UnsetColor);
    }
}

auto bands_of(int image, int from, int to, int corner) -> std::array<Band, 3> {
    const int edge = (image - 1) / 2;
    const int outer = std::max(0, std::min(corner, (to - from) / 2));
    return {{
        {.source = 0, .source_size = edge, .destination = from, .destination_size = outer},
        {.source = edge, .source_size = image - (2 * edge), .destination = from + outer, .destination_size = to - from - (2 * outer)},
        {.source = image - edge, .source_size = edge, .destination = to - outer, .destination_size = outer},
    }};
}

auto nine(CRhinoDisplayEngine& engine, Bitmap& bitmap, const ON_4iRect& frame, int corner) -> bool {
    const std::array<Band, 3> rows = bands_of(bitmap.height, frame.top, frame.bottom, corner);
    const std::array<Band, 3> columns = bands_of(bitmap.width, frame.left, frame.right, corner);
    return std::ranges::fold_left(std::views::zip(rows, bitmap.slices), true, [&](bool drawn, const auto& row) {
        const auto& [down, caches] = row;
        return std::ranges::fold_left(std::views::zip(columns, caches), drawn, [&](bool so_far, const auto& cell) {
            const auto& [across, cache] = cell;
            const bool empty = down.source_size <= 0 || across.source_size <= 0 || down.destination_size <= 0 || across.destination_size <= 0;
            const std::size_t offset = (static_cast<std::size_t>(down.source) * static_cast<std::size_t>(bitmap.row_stride)) + (static_cast<std::size_t>(across.source) * 4U);
            return (empty
                    || engine.DrawBitmap(std::span{bitmap.pixels}.subspan(offset).data(),
                                         across.source_size,
                                         down.source_size,
                                         CRhinoDisplayEngine::PixelFormat::BGRA8,
                                         across.destination,
                                         down.destination,
                                         across.destination_size,
                                         down.destination_size,
                                         bitmap.row_stride,
                                         false,
                                         &cache))
                   && so_far;
        });
    });
}

auto image_of(List& list, RasmRhinoRange svg) -> Image& {
    const std::uint64_t key = key_of(svg);
    const auto held = list.images.find(key);
    return held != list.images.end() ? held->second : list.images.emplace(key, Svg{.text = text_of(list.rows, svg), .rasters = {}}).first->second;
}

}

auto fill(CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, const Look& look) -> void {
    draw_rounded(pipeline, rectangle, static_cast<float>(look.corner) * pipeline.DpiScale(), look, faded(look.fill, look.opacity));
}

auto outline(CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, const Look& look) -> void {
    const float dpi = pipeline.DpiScale();
    const float spread = static_cast<float>(look.inner) * dpi;
    draw_rounded(pipeline,
                 ON_4fRect{rectangle.left - spread, rectangle.top - spread, rectangle.right + spread, rectangle.bottom + spread},
                 (static_cast<float>(look.corner) * dpi) + spread,
                 look,
                 ON_Color::UnsetColor);
}

auto shade(State& state, CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, const Look& look) -> std::expected<void, Refusal> {
    const RasmRhinoShadow& shadow = look.row.get().shadow;
    const float dpi = pipeline.DpiScale();
    const float reach = shadow.blur * dpi;
    const float across = shadow.offset.width * dpi;
    const float down = shadow.offset.height * dpi;
    const ON_4iRect frame = pixels_of(ON_4fRect{rectangle.left + across - reach, rectangle.top + down - reach, rectangle.right + across + reach, rectangle.bottom + down + reach});
    const int corner = static_cast<int>(std::lround(reach + (static_cast<float>(look.corner) * dpi)));
    return shadow.image.pool == 0U || look.opacity <= 0.0 ? std::expected<void, Refusal>{} : present(pipeline.Engine(), Refusal::Declined).and_then([&](CRhinoDisplayEngine& engine) {
        return state.images.find(shadow.image).and_then([&](Image& image) {
            return image.visit(Overloaded{
                [&](Bitmap& bitmap) { return require(nine(engine, bitmap, frame, corner), Refusal::Declined); },
                [](const Svg&) -> std::expected<void, Refusal> { return std::unexpected{Refusal::Mismatched}; },
            });
        });
    });
}

auto write(CRhinoDisplayPipeline& pipeline, const Run& run, ON_2dPoint at, double angle, const Look& look) -> std::expected<void, Refusal> {
    const ON_Color ink = faded(look.ink, look.opacity);
    const float height = static_cast<float>(run.height);
    return !visible(ink) ? std::expected<void, Refusal>{} : present(pipeline.Engine(), Refusal::Declined).transform([&](CRhinoDisplayEngine& engine) {
        if (run.positions.empty()) {
            engine.DrawString(static_cast<const wchar_t*>(run.text), ink, at, angle, ON::TextHorizontalAlignment::Left, ON::TextVerticalAlignment::BottomOfTop, height, &run.font.get(), true);
        }
        for (const auto& [character, position] : std::views::zip(std::wstring_view{static_cast<const wchar_t*>(run.text)}, run.positions)) {
            const std::array<wchar_t, 2> glyph{character, L'\0'};
            ON_2dVector offset{position};
            offset.Rotate(-angle);
            engine.DrawString(glyph.data(), ink, at + offset, angle, ON::TextHorizontalAlignment::Left, ON::TextVerticalAlignment::BottomOfTop, height, &run.font.get(), false);
        }
    });
}

auto blit(List& list, State& state, std::uint32_t primitive, CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle) -> std::expected<void, Refusal> {
    const RasmRhinoImage& image = list.rows.primitives[primitive].data.image;
    const ON_4iRect pixels = pixels_of(rectangle);
    const RasmRhinoViewportRectangle destination{.left = pixels.left, .top = pixels.top, .width = pixels.Width(), .height = pixels.Height()};
    return image.svg.count != 0U ? draw(image_of(list, image.svg), pipeline, destination)
                                 : state.images.find(image.image).and_then([&pipeline, &destination](Image& found) { return draw(found, pipeline, destination); });
}

}
