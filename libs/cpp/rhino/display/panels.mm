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
#include <utility>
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

auto draw_rounded(CRhinoDisplayPipeline& pipeline, ON_4fRect rectangle, double spread, const Look& look, const ON_Color& fill_color) -> void {
    const auto dpi = static_cast<float>(look.dpi);
    const float outset = static_cast<float>(spread) * dpi;
    const float width = static_cast<float>(look.width) * dpi;
    const float halo_width = static_cast<float>(look.halo_width) * dpi;
    rectangle.InflateRect(outset, outset);
    const float radius = std::max(0.0F, std::min((static_cast<float>(look.corner) * dpi) + outset, std::min(rectangle.Width(), rectangle.Height()) * 0.5F));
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

auto nine(CRhinoDisplayEngine& engine, Bitmap& bitmap, const ON_4iRect& frame, int corner) -> std::expected<void, Refusal> {
    const std::array<Band, 3> columns = bands_of(bitmap.width, frame.left, frame.right, corner);
    bool drawn = true;
    for (const auto [down, caches] : std::views::zip(bands_of(bitmap.height, frame.top, frame.bottom, corner), bitmap.slices)) {
        for (const auto [across, cache] : std::views::zip(columns, caches)) {
            const bool empty = down.source_size <= 0 || across.source_size <= 0 || down.destination_size <= 0 || across.destination_size <= 0;
            const std::size_t offset = (static_cast<std::size_t>(down.source) * static_cast<std::size_t>(bitmap.row_stride)) + (static_cast<std::size_t>(across.source) * 4U);
            drawn = (empty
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
                    && drawn;
        }
    }
    return require(drawn, Refusal::Declined);
}

}

auto fill(CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, const Look& look) -> void { draw_rounded(pipeline, rectangle, 0.0, look, faded(look.fill, look.opacity)); }

auto outline(CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, const Look& look) -> void { draw_rounded(pipeline, rectangle, look.inner, look, ON_Color::UnsetColor); }

auto shade(State& state, CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, const Look& look) -> std::expected<void, Refusal> {
    const RasmRhinoShadow& shadow = look.row.get().shadow;
    const auto dpi = static_cast<float>(look.dpi);
    const float reach = shadow.blur * dpi;
    const int corner = static_cast<int>(std::lround(reach + (static_cast<float>(look.corner) * dpi)));
    const ON_4iRect frame = [&] {
        ON_4fRect cast{rectangle};
        cast.OffsetRect(shadow.offset.width * dpi, shadow.offset.height * dpi);
        cast.InflateRect(reach, reach);
        return pixels_of(cast);
    }();
    return shadow.image.pool == 0U || look.opacity <= 0.0 ? std::expected<void, Refusal>{} : present(pipeline.Engine(), Refusal::Declined).and_then([&](CRhinoDisplayEngine& engine) {
        return state.images.find(shadow.image).and_then([&](Image& image) {
            return image.visit(Overloaded{
                [&](Bitmap& bitmap) { return nine(engine, bitmap, frame, corner); },
                [](const Svg&) -> std::expected<void, Refusal> { return std::unexpected{Refusal::Mismatched}; },
            });
        });
    });
}

auto write(CRhinoDisplayPipeline& pipeline, const Run& run, ON_2dPoint at, double angle, const Look& look) -> std::expected<void, Refusal> {
    const ON_Color ink = faded(look.ink, look.opacity);
    const float height = static_cast<float>(run.height);
    return !visible(ink) ? std::expected<void, Refusal>{} : present(pipeline.Engine(), Refusal::Declined).transform([&](CRhinoDisplayEngine& engine) {
        const auto placed = [at, angle](ON_2dVector offset) {
            ON_2dVector screen{offset.x, -offset.y};
            screen.Rotate(-angle);
            return at + screen;
        };
        for (const Line& line : run.lines) {
            if (line.positions.empty()) {
                engine.DrawString(line.text.Array(), ink, placed(line.origin), angle, ON::TextHorizontalAlignment::Left, ON::TextVerticalAlignment::BottomOfTop, height, &run.font.get(), true);
            }
            for (const auto [character, position] : std::views::zip(std::wstring_view{line.text.Array(), static_cast<std::size_t>(line.text.Length())}, line.positions)) {
                const std::array<wchar_t, 2> glyph{character, L'\0'};
                engine.DrawString(glyph.data(), ink, placed(line.origin + ON_2dVector{position}), angle, ON::TextHorizontalAlignment::Left, ON::TextVerticalAlignment::BottomOfTop, height, &run.font.get(), false);
            }
        }
    });
}

auto label(CRhinoDisplayPipeline& pipeline, const Run& run, const Candidate& candidate, const Look& look, bool focused) -> std::expected<void, Refusal> {
    const ON_4fRect box{static_cast<float>(candidate.min.x), static_cast<float>(candidate.min.y), static_cast<float>(candidate.max.x), static_cast<float>(candidate.max.y)};
    fill(pipeline, box, look);
    if (focused) {
        outline(pipeline, box, look);
    }
    return write(pipeline, run, candidate.at, candidate.angle, look);
}

auto blit(List& list, State& state, std::uint32_t primitive, CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle) -> std::expected<void, Refusal> {
    const RasmRhinoImage& image = list.rows.primitives[primitive].data.image;
    const ON_4iRect pixels = pixels_of(rectangle);
    const RasmRhinoViewportRectangle destination{.left = pixels.left, .top = pixels.top, .width = pixels.Width(), .height = pixels.Height()};
    return image.svg.count != 0U ? draw(list.images.try_emplace(key_of(image.svg), Svg{.text = text_of(list.rows, image.svg), .rasters = {}}).first->second, pipeline, destination)
                                 : state.images.find(image.image).and_then([&pipeline, &destination](Image& found) { return draw(found, pipeline, destination); });
}

}
