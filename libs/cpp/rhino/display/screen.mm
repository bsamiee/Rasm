#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <initializer_list>
#include <memory>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <string_view>
#include <utility>
#include <vector>

#include "rhino/display/display.h"
#include "rhino/display/lists.h"
#include "rhino/display/lists.hpp"
#include "rhino/display/state.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::display {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Line_metrics {
    Line line;
    ON_2dPoint min;
    ON_2dPoint max;
};

struct Band {
    int source;
    int source_size;
    int destination;
    int destination_size;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto measure_line(ON_wString text, const ON_Font& font, std::optional<int> tabular, double scale, double spacing, double baseline) -> Line_metrics {
    ON_TextBox box;
    ON_SimpleArray<const ON_FontGlyph*> found;
    const int lines = ON_FontGlyph::GetGlyphList(text.Array(), &font, ON_UnicodeCodePoint::ON_InvalidCodePoint, found, true, 1.0, box);
    const bool laid = lines > 0 && box.IsSet();
    const std::span<const ON_FontGlyph* const> glyphs =
        laid && lines == 1 ? elements_of(found.Array(), found.UnsignedCount()).value_or(std::span<const ON_FontGlyph* const>{}) : std::span<const ON_FontGlyph* const>{};
    const auto numeral = [](const ON_FontGlyph* glyph) { return glyph->CodePoint() >= ON__UINT32{'0'} && glyph->CodePoint() <= ON__UINT32{'9'}; };
    const auto width = [&tabular, &numeral](const ON_FontGlyph* glyph) { return numeral(glyph) ? tabular.value_or(glyph->GlyphBox().m_advance.i) : glyph->GlyphBox().m_advance.i; };
    const std::span<const ON_FontGlyph* const> cells =
        std::cmp_equal(glyphs.size(), text.Length()) && (std::fabs(spacing) > 0.0 || (tabular && std::ranges::any_of(glyphs, numeral))) ? glyphs : std::span<const ON_FontGlyph* const>{};
    std::vector<double> starts(cells.size());
    std::transform_exclusive_scan(cells.begin(), cells.end(), starts.begin(), 0.0, std::plus{}, [scale, &width](const ON_FontGlyph* glyph) { return scale * width(glyph); });
    const double left = laid ? scale * box.m_bbmin.i : 0.0;
    const double right = !cells.empty() ? starts.back() + (scale * width(cells.back())) + (static_cast<double>(cells.size() - 1U) * spacing) : laid ? scale * box.m_bbmax.i : 0.0;
    return Line_metrics{
        .line =
            Line{
                .text = std::move(text),
                .positions = std::views::zip(std::views::indices(cells.size()), cells, starts)
                             | std::views::transform([&](const auto& glyph) {
                                   const auto& [index, held, start] = glyph;
                                   return ON_2dPoint{start + (static_cast<double>(index) * spacing) + (0.5 * scale * (width(held) - held->GlyphBox().m_advance.i)), 0.0};
                               })
                             | std::ranges::to<std::vector>(),
                .origin = ON_2dVector{0.0, -baseline},
            },
        .min = ON_2dPoint{std::min(left, 0.0), (scale * font.FontMetrics().Descent()) - baseline},
        .max = ON_2dPoint{right, (scale * font.FontMetrics().Ascent()) - baseline},
    };
}

auto draw_rounded_rectangle(CRhinoDisplayPipeline& pipeline, ON_4fRect rectangle, double spread, const Look& look, const ON_Color& fill_color) -> void {
    const auto outset = static_cast<float>(spread * look.dpi);
    const auto width = static_cast<float>(look.width * look.dpi);
    const auto halo_width = static_cast<float>(look.halo_width * look.dpi);
    rectangle.InflateRect(outset, outset);
    const float radius = std::max(0.0F, std::min({static_cast<float>(look.corner * look.dpi) + outset, rectangle.Width() * 0.5F, rectangle.Height() * 0.5F}));
    const ON_Color halo = with_opacity(look.halo, look.opacity);
    const ON_Color stroke = with_opacity(look.stroke, look.opacity);
    const bool stroked = visible(stroke) && width > 0.0F;
    if (visible(halo) && halo_width > 0.0F) {
        pipeline.DrawRoundedRectangle(rectangle.CenterPoint(), rectangle.Width(), rectangle.Height(), radius, halo, width + (2.0F * halo_width));
    }
    if (stroked || visible(fill_color)) {
        pipeline.DrawRoundedRectangle(rectangle.CenterPoint(), rectangle.Width(), rectangle.Height(), radius, stroke, stroked ? width : 0.0F, visible(fill_color) ? fill_color : ON_Color::UnsetColor);
    }
}

auto bands_of(int image, int from, int to, int corner) -> std::array<Band, 3> {
    const int edge = (image - 1) / 2;
    const int outer = std::max(0, std::min(corner, (to - from) / 2));
    return {
        {
            {.source = 0, .source_size = edge, .destination = from, .destination_size = outer},
            {.source = edge, .source_size = image - (2 * edge), .destination = from + outer, .destination_size = to - from - (2 * outer)},
            {.source = image - edge, .source_size = edge, .destination = to - outer, .destination_size = outer},
        },
    };
}

auto draw_nine_slice(CRhinoDisplayEngine& engine, Bitmap& bitmap, const ON_4iRect& frame, int corner) -> void {
    const std::array<Band, 3> columns = bands_of(bitmap.width, frame.left, frame.right, corner);
    for (const auto [down, caches] : std::views::zip(bands_of(bitmap.height, frame.top, frame.bottom, corner), bitmap.slices)) {
        for (const auto [across, cache] : std::views::zip(columns, caches)) {
            if (down.source_size > 0 && across.source_size > 0 && down.destination_size > 0 && across.destination_size > 0) {
                const std::size_t offset = (static_cast<std::size_t>(down.source) * static_cast<std::size_t>(bitmap.row_stride)) + (static_cast<std::size_t>(across.source) * 4U);
                engine.DrawBitmap(std::span{bitmap.pixels}.subspan(offset).data(),
                                  across.source_size,
                                  down.source_size,
                                  CRhinoDisplayEngine::PixelFormat::BGRA8,
                                  across.destination,
                                  down.destination,
                                  across.destination_size,
                                  down.destination_size,
                                  bitmap.row_stride,
                                  false,
                                  &cache);
            }
        }
    }
}

}

auto measure(ON_wString text, const ON_Font& font, double height, double tracking, rasm_rhino_style_flags flags) -> Run {
    const double scale = height / static_cast<double>(ON_Font::Constants::AnnotationFontCellHeight);
    const double leading = scale * font.FontMetrics().LineSpace();
    const std::vector<int> numerals = std::views::iota(ON__UINT32{'0'}, ON__UINT32{'9'} + 1U)
                                      | std::views::transform([&font](ON__UINT32 point) {
                                            const ON_FontGlyph* const glyph = font.CodePointGlyph(point);
                                            return glyph == nullptr ? std::nullopt : std::optional{glyph->GlyphBox().m_advance.i};
                                        })
                                      | std::views::join
                                      | std::ranges::to<std::vector>();
    const std::optional<int> tabular = numerals.empty() || std::ranges::min(numerals) == std::ranges::max(numerals) ? std::nullopt : std::optional{std::ranges::max(numerals)};
    ON_wString cased = magic_enum::enum_flags_test(flags, rasm_rhino_style_flags_uppercase) ? text.MapString(ON_Locale::CurrentCulture, ON_StringMapType::UpperCase) : std::move(text);
    if (cased.FindOneOf(L"\r\u2028\u2029") >= 0) {
        for (const wchar_t* const breaking : {L"\r\n", L"\r", L"\u2028", L"\u2029"}) {
            cased.Replace(breaking, L"\n");
        }
    }
    const std::wstring_view whole{static_cast<const wchar_t*>(cased), static_cast<std::size_t>(cased.Length())};
    std::vector<Line_metrics> measured =
        std::views::zip(std::views::iota(0UZ), whole | std::views::split(L'\n'))
        | std::views::transform([&](const auto& row) {
              const auto& [index, line] = row;
              return measure_line(ON_wString{std::to_address(line.begin()), static_cast<int>(std::ranges::distance(line))}, font, tabular, scale, tracking, static_cast<double>(index) * leading);
          })
        | std::ranges::to<std::vector>();
    const ON_BoundingBox box = std::ranges::fold_left(measured, ON_BoundingBox::EmptyBoundingBox, [](ON_BoundingBox held, const Line_metrics& line) {
        held.Set(line.min, true);
        held.Set(line.max, true);
        return held;
    });
    return Run{
        .lines = measured | std::views::as_rvalue | std::views::transform(&Line_metrics::line) | std::ranges::to<std::vector>(),
        .font = font,
        .min = box.IsValid() ? ON_2dPoint{box.m_min} : ON_2dPoint::Origin,
        .max = box.IsValid() ? ON_2dPoint{box.m_max} : ON_2dPoint::Origin,
        .height = height,
    };
}

auto rectangle_of(const ON_BoundingBox& box) -> ON_4fRect { return {ON_2fPoint{box.m_min}, ON_2fPoint{box.m_max}}; }

auto pixels_of(const ON_4fRect& rectangle) -> ON_4iRect {
    const auto pixel = [](float coordinate) { return static_cast<int>(std::lround(coordinate)); };
    return {pixel(rectangle.left), pixel(rectangle.top), pixel(rectangle.right), pixel(rectangle.bottom)};
}

auto fill(CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, const Look& look) -> void { draw_rounded_rectangle(pipeline, rectangle, 0.0, look, with_opacity(look.fill, look.opacity)); }

auto outline(CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, const Look& look) -> void { draw_rounded_rectangle(pipeline, rectangle, look.inner, look, ON_Color::UnsetColor); }

auto shade(State& state, const CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, const Look& look) -> void {
    const rasm_rhino_shadow& shadow = look.row.get().shadow;
    CRhinoDisplayEngine* const engine = pipeline.Engine();
    const std::expected<std::reference_wrapper<Image>, Refusal> image = state.images.find(shadow.image);
    if (engine == nullptr || !image || look.opacity <= 0.0) {
        return;
    }
    const double reach = shadow.blur * look.dpi;
    const auto corner = static_cast<int>(std::lround(reach + (look.corner * look.dpi)));
    const ON_4iRect frame = [&] {
        ON_4fRect cast{rectangle};
        const auto spread = static_cast<float>(reach);
        cast.OffsetRect(ON_2fVector{look.dpi * std::bit_cast<ON_2dVector>(shadow.offset)});
        cast.InflateRect(spread, spread);
        return pixels_of(cast);
    }();
    image->get().visit(Overloaded{
        [&](Bitmap& bitmap) { draw_nine_slice(*engine, bitmap, frame, corner); },
        [](const Svg&) { __builtin_verbose_trap("rasm-rhino", "shadow image not a bitmap"); },
    });
}

auto write(const CRhinoDisplayPipeline& pipeline, const Run& run, ON_2dPoint at, double angle, const Look& look) -> void {
    const ON_Color ink = with_opacity(look.ink, look.opacity);
    CRhinoDisplayEngine* const engine = pipeline.Engine();
    if (engine == nullptr || !visible(ink)) {
        return;
    }
    const auto height = static_cast<float>(run.height);
    const auto placed = [at, angle](ON_2dVector offset) {
        ON_2dVector screen{offset.x, -offset.y};
        screen.Rotate(-angle);
        return at + screen;
    };
    for (const Line& line : run.lines) {
        if (line.positions.empty()) {
            engine->DrawString(line.text.Array(), ink, placed(line.origin), angle, ON::TextHorizontalAlignment::Left, ON::TextVerticalAlignment::BottomOfTop, height, &run.font.get(), true);
        }
        for (const auto [character, position] : std::views::zip(std::wstring_view{line.text.Array(), static_cast<std::size_t>(line.text.Length())}, line.positions)) {
            const std::array<wchar_t, 2> glyph{character, L'\0'};
            engine->DrawString(
                glyph.data(), ink, placed(line.origin + ON_2dVector{position}), angle, ON::TextHorizontalAlignment::Left, ON::TextVerticalAlignment::BottomOfTop, height, &run.font.get(), false);
        }
    }
}

auto anchor_of(const Run& run, ON_2dPoint at, double angle, const rasm_rhino_style& row, double dpi) -> Anchor {
    const ON_2dVector inset = dpi * std::bit_cast<ON_2dVector>(row.inset);
    const ON_2dPoint low = run.min - inset;
    const ON_2dPoint high = run.max + inset;
    ON_BoundingBox box{ON_3dPoint{at.x + low.x, at.y - high.y, 0.0}, ON_3dPoint{at.x + high.x, at.y - low.y, 0.0}};
    box.Transform(ON_Xform::RotationTransformationFromAngleRadians(-angle, ON_3dVector::ZAxis, ON_3dPoint{at}));
    return {.at = at, .angle = angle, .box = box};
}

auto label(CRhinoDisplayPipeline& pipeline, const Run& run, const Anchor& anchor, const Look& look, bool focused) -> void {
    const ON_4fRect box = rectangle_of(anchor.box);
    fill(pipeline, box, look);
    if (focused) {
        outline(pipeline, box, look);
    }
    write(pipeline, run, anchor.at, anchor.angle, look);
}

auto blit(List& list, State& state, std::uint32_t primitive, CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, const Look& look) -> void {
    const rasm_rhino_image& image = list.rows.primitives[primitive].data.image;
    const ON_4iRect pixels = pixels_of(rectangle);
    const rasm_rhino_viewport_rectangle destination{.left = pixels.left, .top = pixels.top, .width = pixels.Width(), .height = pixels.Height()};
    const std::expected<void, Refusal> drawn = image.svg.count != 0U ? draw(list.images.try_emplace(key_of(image.svg), Svg{.text = text_of(list.rows, image.svg)}).first->second, pipeline, destination)
                                                                     : state.images.find(image.image).and_then([&](Image& found) { return draw(found, pipeline, destination); });
    if (!drawn) {
        outline(pipeline, rectangle, look);
    }
}

}
